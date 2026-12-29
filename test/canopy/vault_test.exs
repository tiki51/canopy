defmodule Canopy.VaultTest do
  use Canopy.DataCase

  import Canopy.Fixtures

  alias Canopy.Vault
  alias Canopy.Vault.{Location, Mutex}

  setup :vault

  defp read(note), do: File.read!(note.path)

  describe "write/4" do
    test "create, replace, append and delete (to .trash/)", %{vault_dir: dir} do
      Vault.subscribe()

      {:ok, %{note: note}} =
        Vault.write(
          :team,
          "E2E Gotchas",
          %{title: "E2E gotchas", body: "One run at a time.", tags: "e2e, tests"},
          mode: :create,
          author: :user
        )

      assert note.slug == "e2e-gotchas"
      assert note.relpath == "team/e2e-gotchas.md"
      assert note.tags == ["e2e", "tests"]
      assert note.updated_by == :user
      assert read(note) =~ "title: E2E gotchas\n"
      assert_receive {:vault, :note_changed, %{slug: "e2e-gotchas", author: :user}}

      assert {:error, :exists} = Vault.write(:team, "e2e-gotchas", %{}, mode: :create)

      {:ok, %{note: replaced}} =
        Vault.write(:team, "e2e-gotchas", %{body: "Two runs now."},
          mode: :replace,
          base_rev: note.rev
        )

      assert read(replaced) =~ "Two runs now."
      assert replaced.title == "E2E gotchas"

      {:ok, %{note: appended}} =
        Vault.write(:team, "e2e-gotchas", %{body: "More."}, mode: :append)

      assert read(appended) =~ ~r/Two runs now\.\n\n## \d{4}-\d{2}-\d{2}\nMore\./

      {:ok, _} = Vault.write(:team, "e2e-gotchas", %{}, mode: :delete, base_rev: appended.rev)
      assert_receive {:vault, :note_deleted, %{slug: "e2e-gotchas"}}
      refute File.exists?(appended.path)
      assert File.exists?(Path.join([dir, ".trash", "team/e2e-gotchas.md"]))
      assert {:error, :not_found, _} = Vault.get(:team, "e2e-gotchas")
    end

    test "a symlinked .trash is refused: the note stays and a warning shows", %{vault_dir: dir} do
      outside = Path.join(Path.dirname(dir), "trash-#{System.unique_integer([:positive])}")
      File.mkdir_p!(outside)
      on_exit(fn -> File.rm_rf(outside) end)
      File.ln_s!(outside, Path.join(dir, ".trash"))

      {:ok, %{note: note}} = Vault.write(:team, "keep", %{body: "Stay."}, mode: :create)

      assert {:error, {:io, :trash_symlink}} =
               Vault.write(:team, "keep", %{}, mode: :delete, base_rev: note.rev)

      assert File.exists?(note.path)
      assert File.ls!(outside) == []
      assert {:ok, _} = Vault.get(:team, "keep")
      assert Enum.any?(Vault.stats().warnings, &(&1 =~ ".trash is a symlink"))
    end

    test "a stale base_rev is a conflict carrying the current note" do
      note = note_fixture(%{slug: "x", body: "One."})
      write_note_file!(:team, "x", "---\ntitle: X\n---\nTheirs.\n")

      assert {:error, :conflict, %{current: current}} =
               Vault.write(:team, "x", %{body: "Mine."}, mode: :replace, base_rev: note.rev)

      assert current.body =~ "Theirs."
      assert current.updated_by == :outside
    end

    test "append after an outside edit keeps both" do
      _ = note_fixture(%{slug: "x", body: "One."})
      write_note_file!(:team, "x", "---\ntitle: X\n---\nTheirs.\n")
      {:ok, %{note: note}} = Vault.write(:team, "x", %{body: "## Mine\nMine."}, mode: :append)
      assert read(note) =~ "Theirs.\n\n## Mine\nMine."
    end

    test "with the scope sweep throttled, a write still sees outside edits to its own target" do
      Application.put_env(:canopy, :vault_sweep_ms, 60_000)
      on_exit(fn -> Application.put_env(:canopy, :vault_sweep_ms, 0) end)

      note = note_fixture(%{slug: "x", body: "One."})
      # takes the scope's turn: the writes below don't sweep it again
      Canopy.Vault.Indexer.sweep(Vault.dir(), [:team])

      write_note_file!(:team, "x", "---\ntitle: X\n---\nTheirs, longer.\n")

      assert {:error, :conflict, %{current: current}} =
               Vault.write(:team, "x", %{body: "Mine."}, mode: :replace, base_rev: note.rev)

      assert current.body =~ "Theirs, longer."

      write_note_file!(:team, "made", "Made in Obsidian.\n")
      assert {:error, :exists} = Vault.write(:team, "made", %{body: "Mine."}, mode: :create)

      File.rm!(Path.join(Vault.dir(), "team/x.md"))
      assert {:error, :not_found} = Vault.write(:team, "x", %{body: "More."}, mode: :append)
    end

    test "a write to a hand-made file stays in that file and keeps unknown lines" do
      path =
        write_note_file!(
          :team,
          "team/My Note.md",
          "---\ntitle: Mine\ncustom: {a: 1}\n---\nHand.\n"
        )

      Vault.sweep([:team])
      {:ok, %{note: found}} = Vault.get(:team, "my-note")
      assert found.relpath == "team/My Note.md"

      {:ok, %{note: note}} =
        Vault.write(:team, "My Note", %{description: "d"}, mode: :replace, base_rev: found.rev)

      assert note.path == path
      assert File.read!(path) =~ "custom: {a: 1}\n"
      assert File.read!(path) =~ "description: d\n"
      refute File.exists?(Path.join(Path.dirname(path), "my-note.md"))
    end

    test "unreadable frontmatter refuses replace and appends raw bytes" do
      write_note_file!(:team, "broken", "---\ntitle: [unclosed\n---\nStill.\n")
      {:ok, %{note: note}} = Vault.get(:team, "broken")

      assert {:error, :frontmatter_unreadable} =
               Vault.write(:team, "broken", %{body: "x"}, mode: :replace, base_rev: note.rev)

      {:ok, %{note: after_append}} =
        Vault.write(:team, "broken", %{body: "Added."}, mode: :append)

      assert read(after_append) == "---\ntitle: [unclosed\n---\nStill.\n\nAdded.\n"
    end

    test "a symlinked target is refused", %{vault_dir: dir} do
      outside = Path.join(dir, "outside.md")
      File.write!(outside, "secret")
      File.mkdir_p!(Path.join(dir, "team"))
      File.ln_s!(outside, Path.join(dir, "team/link.md"))
      Vault.sweep([:team])
      assert {:error, :not_found, _} = Vault.get(:team, "link")
      assert {:error, {:io, :symlink}} = Vault.write(:team, "link", %{body: "x"}, mode: :create)
      assert File.read!(outside) == "secret"
    end

    test "too large, invalid slugs and the pin budget" do
      assert {:error, :too_large, %{max: 16_384}} =
               Vault.write(:team, "big", %{body: String.duplicate("x", 16_385)}, mode: :create)

      assert {:error, :invalid_slug} = Vault.write(:team, "!!!", %{}, mode: :create)

      _ = note_fixture(%{slug: "a", pinned: true, body: String.duplicate("a", 1_000)})

      assert {:error, :pin_budget, %{used: 1_600, max: 1_500}} =
               Vault.write(:team, "b", %{pinned: true, body: String.duplicate("b", 600)},
                 mode: :create
               )
    end

    test "agents may write their own, their repository's and the team's notes" do
      agent = agent_fixture()
      other = agent_fixture()
      repo = repository_fixture()
      ctx = %{agent: agent, repository: repo}

      assert {:ok, _} =
               Vault.write({:agent, agent.id}, "a", %{},
                 mode: :create,
                 ctx: ctx,
                 author: {:agent, agent.id}
               )

      assert {:ok, _} =
               Vault.write({:repo, repo.id}, "a", %{},
                 mode: :create,
                 ctx: ctx,
                 author: {:agent, agent.id}
               )

      assert {:ok, _} =
               Vault.write(:team, "a", %{}, mode: :create, ctx: ctx, author: {:agent, agent.id})

      assert {:error, :forbidden} =
               Vault.write({:agent, other.id}, "a", %{}, mode: :create, ctx: ctx)
    end

    test "two concurrent writers to one vault serialise" do
      note = note_fixture(%{slug: "x", body: "One."})
      parent = self()

      tasks =
        for body <- ["A.", "B."] do
          Task.async(fn ->
            send(parent, :started)
            Vault.write(:team, "x", %{body: body}, mode: :replace, base_rev: note.rev)
          end)
        end

      results = Task.await_many(tasks)
      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert Enum.count(results, &match?({:error, :conflict, _}, &1)) == 1
    end
  end

  describe "the vault lock (N1)" do
    test "a nested take keeps the lock held: another process waits for the outer one", %{
      vault_dir: dir
    } do
      parent = self()

      Mutex.run(dir, fn ->
        # what migration, template import, rename and reset do: take the lock,
        # then write notes, which take it again
        _ = note_fixture(%{slug: "inner"})
        assert Mutex.held?(dir)

        other =
          Task.async(fn ->
            Location.own(dir)
            send(parent, :waiting)
            Mutex.run(dir, fn -> send(parent, :other_got_it) end)
          end)

        assert_receive :waiting
        refute_receive :other_got_it, 100
        send(parent, {:other, other})
      end)

      assert_receive {:other, other}
      assert_receive :other_got_it, 10_000
      Task.await(other)
      refute Mutex.held?(dir)
    end
  end

  describe "reading" do
    test "a note made on disk a moment after a sweep opens by slug and by path" do
      Application.put_env(:canopy, :vault_sweep_ms, 60_000)
      on_exit(fn -> Application.put_env(:canopy, :vault_sweep_ms, 0) end)

      assert {:error, :not_found, _} = Vault.get(:team, "fresh")
      write_note_file!(:team, "fresh", "Made in Obsidian.\n")
      assert {:ok, %{note: %{body: "Made in Obsidian.\n"}}} = Vault.get(:team, "fresh")

      write_note_file!(:team, "by-path", "Also.\n")
      assert {:ok, _} = Vault.get_by_path("team/by-path.md")
    end

    test "list returns total and bytes for the whole filtered set" do
      for i <- 1..3, do: note_fixture(%{slug: "t#{i}", body: "abcd", tags: ["e2e"]})
      _ = note_fixture(%{slug: "other", body: "abcdefgh"})

      assert %{notes: [_], total: 3, bytes: 12} = Vault.list([:team], tag: "e2e", limit: 1)
      assert %{total: 4, bytes: 20} = Vault.list(:all)
    end

    test "superseded notes are hidden unless asked for" do
      _ = note_fixture(%{slug: "old-way", superseded_by: "new-way"})
      assert Vault.list([:team]).total == 0
      assert Vault.list([:team], include_superseded: true).total == 1
    end

    test "search ranks, snippets and filters scopes" do
      agent = agent_fixture()
      _ = note_fixture(%{slug: "sqlite-locks", body: "busy_timeout keeps tests waiting"})
      _ = note_fixture(%{scope: {:agent, agent.id}, slug: "mine", body: "busy_timeout too"})

      assert %{total: 2} = Vault.search("busy_timeout")

      assert %{results: [%{note: %{slug: "sqlite-locks"}, snippet: snippet}]} =
               Vault.search("busy_timeout", scopes: [:team])

      assert snippet =~ "busy"
    end

    test "backlinks, neighbours and dangling links that resolve on create" do
      source = note_fixture(%{slug: "e2e-gotchas", body: "See [[test-lock]]."})
      {:ok, %{links: [%{slug: "test-lock", exists?: false}]}} = Vault.get(:team, "e2e-gotchas")
      assert Vault.dangling(source) == ["test-lock"]

      _ = note_fixture(%{slug: "test-lock", description: "One run at a time"})

      {:ok, %{neighbours: [%{slug: "test-lock", description: "One run at a time"}]}} =
        Vault.get(:team, "e2e-gotchas")

      {:ok, %{backlinks: [%{slug: "e2e-gotchas"}], note: target}} = Vault.get(:team, "test-lock")
      assert target.link_count == 1
    end

    test "tags are sorted by count, then tag" do
      _ = note_fixture(%{tags: ["b", "a"]})
      _ = note_fixture(%{tags: ["b"]})
      assert Vault.tags(:all) == [{"b", 2}, {"a", 1}]
    end

    test "complete carries link text: bare from the same scope, path form otherwise" do
      agent = agent_fixture(%{name: "linker"})
      _ = note_fixture(%{slug: "test-lock", title: "Test lock"})

      assert [%{slug: "test-lock", link: "test-lock"}] = Vault.complete("test", from: :team)
      assert [%{link: "team/test-lock"}] = Vault.complete("test")
      assert [%{link: "test-lock"}] = Vault.complete("Test", from: {:agent, agent.id})

      _ = note_fixture(%{scope: {:agent, agent.id}, slug: "test-lock"})

      links =
        Vault.complete("test", from: {:agent, agent.id}) |> Enum.map(& &1.link) |> Enum.sort()

      assert links == ["team/test-lock", "test-lock"]
    end

    test "link_text uses the file stem when it isn't the slug" do
      write_note_file!(:team, "team/My Note.md", "Hand-made.\n")
      Vault.sweep([:team])
      {:ok, %{note: note}} = Vault.get(:team, "my-note")
      assert Vault.link_text(nil, note) == "team/My Note"
      assert Vault.link_text(:team, note) == "My Note"
    end

    test "resolve: bare names by scope order, path form, and stems" do
      agent = agent_fixture(%{name: "resolver"})
      _ = note_fixture(%{slug: "x", title: "Team x"})
      _ = note_fixture(%{scope: {:agent, agent.id}, slug: "x", title: "Agent x"})

      assert {:ok, %{title: "Agent x"}} =
               Vault.resolve("x", %{agent_id: agent.id, repository_id: nil})

      assert {:ok, %{title: "Team x"}} = Vault.resolve("x", %{agent_id: nil, repository_id: nil})
      assert {:ok, %{title: "Team x"}} = Vault.resolve("team/x", %{agent_id: agent.id})
      assert {:ok, %{title: "Agent x"}} = Vault.resolve("agents/resolver/X", %{})
      assert :error = Vault.resolve("team/../x", %{})
      assert :error = Vault.resolve("nope", %{})
    end

    test "get_by_path reaches a duplicate and refuses traversal" do
      _ = note_fixture(%{slug: "my-note", title: "My note"})
      write_note_file!(:team, "team/My Note.md", "The copy.\n")
      Vault.sweep([:team])

      [dupe] = Vault.list([:team]).notes |> Enum.filter(&is_nil(&1.slug))
      assert dupe.frontmatter_error == "same name as [[my-note]]"
      assert {:ok, %{note: %{body: "The copy.\n"}}} = Vault.get_by_path("team/My Note.md")
      assert {:error, :not_found, []} = Vault.get_by_path("team/../team/My Note.md")
      assert {:error, :not_found, []} = Vault.get_by_path("/etc/passwd")

      assert "1 note file shares a name with another in the same folder; rename it in Obsidian." in Vault.stats().warnings

      write_note_file!(:team, "team/My_Note.md", "Another copy.\n")
      Vault.sweep([:team])

      assert "2 note files share a name with others in the same folder; rename them in Obsidian." in Vault.stats().warnings
    end

    test "deleting a contested slug's owner hands the slug and its links to the duplicate" do
      owner = note_fixture(%{slug: "my-note", title: "My note"})
      linker = note_fixture(%{slug: "linker", body: "See [[my-note]]."})
      write_note_file!(:team, "team/My Note.md", "The copy.\n")
      Vault.sweep([:team])

      {:ok, _} = Vault.write(:team, "my-note", %{}, mode: :delete, base_rev: owner.rev)

      assert {:ok, %{note: heir}} = Vault.get(:team, "my-note")
      assert heir.relpath == "team/My Note.md"
      assert heir.frontmatter_error == nil

      assert [%{to_id: to_id}] =
               Repo.all(from l in Canopy.Vault.Link, where: l.from_id == ^linker.id)

      assert to_id == heir.id
      refute Vault.stats().warnings |> Enum.any?(&(&1 =~ "share a name"))
    end

    test "not found suggests close names" do
      _ = note_fixture(%{slug: "e2e-gotchas"})
      assert {:error, :not_found, ["e2e-gotchas"]} = Vault.get(:team, "e2e-gotcha")
    end

    test "stats counts per scope, and history is off without git" do
      agent = agent_fixture()
      _ = note_fixture(%{scope: {:agent, agent.id}, body: "abc"})
      _ = note_fixture(%{body: "de"})

      assert %{notes: 2, bytes: 5, git?: false, by_scope: by_scope} = Vault.stats()
      assert by_scope[{:agent, agent.id}] == %{notes: 1, bytes: 3}
      assert {:error, :no_git} = Vault.history(:team, "nope")
    end

    test "the topic is this vault's: another vault's writes aren't heard" do
      Vault.subscribe()
      parent = self()

      Task.async(fn ->
        Location.own(
          Path.join(
            Application.fetch_env!(:canopy, :vault_dir),
            "elsewhere-#{System.unique_integer([:positive])}"
          )
        )

        Vault.write(:team, "far", %{}, mode: :create)
        send(parent, :done)
      end)
      |> Task.await()

      assert_receive :done
      refute_received {:vault, :note_changed, _}
    end

    test "obsidian_url encodes the path" do
      note = note_fixture(%{slug: "x"})
      assert Vault.obsidian_url(note) =~ "obsidian://open?path=%2F"
      assert Vault.obsidian_url(nil) =~ "obsidian://open?path="
    end
  end

  describe "renames" do
    test "an agent rename moves its folder and keeps the notes' ids" do
      agent = agent_fixture(%{name: "before"})
      note = note_fixture(%{scope: {:agent, agent.id}, slug: "x"})

      {:ok, _} = Canopy.Agents.update(agent, %{name: "after"})
      {:ok, %{note: moved}} = Vault.get({:agent, agent.id}, "x")
      assert moved.id == note.id
      assert moved.relpath == "agents/after/x.md"
      # the search entry follows the path
      assert [%{note: %{id: id}}] =
               Vault.search("agents/after", scopes: [{:agent, agent.id}]).results

      assert id == note.id
    end

    test "a rename into an existing notes folder is refused", %{vault_dir: dir} do
      agent = agent_fixture(%{name: "first"})
      _ = note_fixture(%{scope: {:agent, agent.id}, slug: "x"})
      File.mkdir_p!(Path.join([dir, "agents", "taken"]))

      assert {:error, changeset} = Canopy.Agents.update(agent, %{name: "taken"})

      assert errors_on(changeset).name ==
               [
                 "a notes folder named taken already exists in the vault. Move or rename it first."
               ]

      assert Canopy.Agents.get(agent.id).name == "first"
    end

    test "with the vault off, a rename still moves the folder; a clash leaves it and renames anyway",
         %{vault_dir: dir} do
      agent = agent_fixture(%{name: "offbefore"})
      note = note_fixture(%{scope: {:agent, agent.id}, slug: "x"})
      vault_off()

      {:ok, agent} = Canopy.Agents.update(agent, %{name: "offafter"})
      assert File.exists?(Path.join([dir, "agents", "offafter", "x.md"]))
      refute File.exists?(Path.join([dir, "agents", "offbefore"]))

      vault_on()
      {:ok, %{note: moved}} = Vault.get({:agent, agent.id}, "x")
      assert moved.id == note.id
      vault_off()

      # off, the vault never refuses a rename, as on main; the folder left
      # behind is logged
      File.mkdir_p!(Path.join([dir, "agents", "offtaken"]))

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:ok, %{name: "offtaken"}} = Canopy.Agents.update(agent, %{name: "offtaken"})
        end)

      assert File.exists?(Path.join([dir, "agents", "offafter", "x.md"]))
      assert log =~ "@offafter was renamed to @offtaken while the memory vault was off"
      assert log =~ "agents/offafter/ stayed"
    end

    test "an agent with no notes is refused an orphan folder, so it never adopts old notes", %{
      vault_dir: dir
    } do
      agent = agent_fixture(%{name: "newcomer"})
      File.mkdir_p!(Path.join([dir, "agents", "gone"]))
      File.write!(Path.join([dir, "agents", "gone", "secret.md"]), "Someone else's.\n")

      assert {:error, _} = Canopy.Agents.update(agent, %{name: "gone"})
      assert Canopy.Agents.get(agent.id).name == "newcomer"
    end
  end

  test "a test without its own vault may not write" do
    task =
      Task.async(fn ->
        Location.disown()

        try do
          Vault.write(:team, "x", %{}, mode: :create)
        rescue
          e -> {:raised, Exception.message(e)}
        end
      end)

    # the task inherits this test's vault through $callers; a process with
    # neither sees the fallback
    assert {:ok, _} = Task.await(task)

    spawned =
      spawn_monitor(fn ->
        exit(
          try do
            Vault.write(:team, "x", %{}, mode: :create)
          rescue
            e -> {:raised, Exception.message(e)}
          end
        )
      end)

    {_, ref} = spawned
    assert_receive {:DOWN, ^ref, :process, _, {:raised, message}}
    assert message =~ "setup :vault"
  end
end
