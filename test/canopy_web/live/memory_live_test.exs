defmodule CanopyWeb.MemoryLiveTest do
  use CanopyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Canopy.{Fixtures, Settings, Vault}
  alias CanopyWeb.MemoryLive

  setup [:vault, :vault_on]

  setup do
    {:ok, _} = Settings.mark_onboarded()
    :ok
  end

  defp open(conn, path) do
    {:ok, view, _html} = live(conn, path)
    view
  end

  defp note_url(note), do: MemoryLive.note_path(note.scope, note.slug)

  defp file(note), do: Path.join(Vault.dir(), note.relpath)

  defp textarea(view) do
    view
    |> element("#note-body-input")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
  end

  describe "the list" do
    test "empty, then pinned and recently updated, with the filter's size", %{conn: conn} do
      view = open(conn, ~p"/memory")
      assert has_element?(view, "#memory-empty", "No notes yet.")
      assert has_element?(view, "#memory-footer", "0 notes")

      pinned = note_fixture(%{slug: "steven-prefs", title: "Steven prefs", pinned: true})
      recent = note_fixture(%{slug: "e2e-gotchas", title: "E2E gotchas", body: "One run."})

      # the page follows the vault's broadcasts
      assert has_element?(view, "#memory-pinned #note-row-#{pinned.id}", "Steven prefs")
      assert has_element?(view, "#memory-recent #note-row-#{recent.id}", "E2E gotchas")
      assert has_element?(view, "#memory-footer", "2 notes")

      assert has_element?(
               view,
               ~s(#note-row-#{recent.id}[href="/memory?vault=team&note=e2e-gotchas"])
             )
    end

    test "shows 50, then more", %{conn: conn} do
      for i <- 1..51, do: note_fixture(%{slug: "note-#{i}", title: "Note #{i}"})

      view = open(conn, ~p"/memory")
      assert has_element?(view, "#memory-footer", "51 notes")

      assert view
             |> render()
             |> LazyHTML.from_document()
             |> LazyHTML.query("[id^=note-row-]")
             |> Enum.count() == 50

      view |> element("#memory-more") |> render_click()

      assert view
             |> render()
             |> LazyHTML.from_document()
             |> LazyHTML.query("[id^=note-row-]")
             |> Enum.count() == 51

      refute has_element?(view, "#memory-more")
    end

    test "filters round-trip through the URL", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "keeper"})

      mine =
        note_fixture(%{scope: {:agent, agent.id}, slug: "mine", title: "Mine", tags: ["e2e"]})

      team =
        note_fixture(%{slug: "shared", title: "Shared", body: "a longer body", tags: ["e2e"]})

      _other = note_fixture(%{slug: "untagged", title: "Untagged"})

      view = open(conn, ~p"/memory")

      view |> form("#memory-filters", filters: %{scope: "agent"}) |> render_change()
      assert_patch(view, ~p"/memory?scope=agent")
      assert has_element?(view, "#note-row-#{mine.id}")
      refute has_element?(view, "#note-row-#{team.id}")

      view
      |> form("#memory-filters", filters: %{scope: "agent", agent: agent.id})
      |> render_change()

      assert_patch(view, "/memory?scope=agent&agent=#{agent.id}")
      assert has_element?(view, "#note-row-#{mine.id}")

      # a tag across every scope: the footer counts the filtered set
      view = open(conn, ~p"/memory?tag=e2e")
      assert has_element?(view, "#memory-tag option[selected]", "#e2e (2)")
      assert has_element?(view, "#note-row-#{mine.id}")
      assert has_element?(view, "#note-row-#{team.id}")
      assert has_element?(view, "#memory-footer", "2 notes")

      # unknown values are dropped
      view = open(conn, ~p"/memory?scope=nope&agent=agt_nope")
      assert has_element?(view, "#memory-scope-all[checked]")
    end

    test "search ranks notes with snippets; nothing found offers to create it", %{conn: conn} do
      note =
        note_fixture(%{
          slug: "test-lock",
          title: "Test lock",
          body: "Only one e2e run at a time."
        })

      _ = note_fixture(%{slug: "other", title: "Other", body: "Unrelated."})

      view = open(conn, ~p"/memory?q=e2e")
      assert has_element?(view, "#memory-results #note-row-#{note.id} mark")
      assert has_element?(view, "#memory-footer", "1 result")

      view |> form("#memory-search", %{q: "zebra"}) |> render_change()
      assert_patch(view, ~p"/memory?q=zebra")
      assert has_element?(view, "#memory-none", "No notes match")
      assert has_element?(view, ~s(#memory-create-q[href="/memory?new=1&title=zebra"]))
    end

    test "a new agent's first note opens from a page that was already open", %{conn: conn} do
      view = open(conn, ~p"/memory")
      agent = Fixtures.agent_fixture(%{name: "newcomer"})
      note = note_fixture(%{scope: {:agent, agent.id}, slug: "hello", title: "Hello"})

      assert has_element?(view, "#note-row-#{note.id}", "@newcomer")
      view |> element("#note-row-#{note.id}") |> render_click()
      assert has_element?(view, "#note-view", "Hello")
    end

    test "superseded notes hide until asked for", %{conn: conn} do
      old = note_fixture(%{slug: "old-way", title: "Old way", superseded_by: "new-way"})
      view = open(conn, ~p"/memory")
      refute has_element?(view, "#note-row-#{old.id}")

      view |> form("#memory-filters", filters: %{superseded: "true"}) |> render_change()
      assert_patch(view, ~p"/memory?superseded=1")
      assert has_element?(view, "#note-row-#{old.id}", "superseded")
    end
  end

  describe "a note" do
    test "renders its body with chips, backlinks and its meta line", %{conn: conn} do
      target = note_fixture(%{slug: "test-lock", title: "Test lock", body: "Take the lock."})

      source =
        note_fixture(%{
          slug: "e2e-gotchas",
          title: "E2E gotchas",
          tags: ["e2e"],
          body: "See [[test-lock]], [[team/test-lock|the lock]] and [[not-yet]]."
        })

      view = open(conn, note_url(source))
      assert has_element?(view, "#note-title", "E2E gotchas")
      assert has_element?(view, "#note-meta", "team")
      assert has_element?(view, "#note-meta", "#e2e")

      assert has_element?(
               view,
               ~s(#note-meta a[href="/memory?tag=e2e&vault=team&note=e2e-gotchas"])
             )

      assert has_element?(
               view,
               ~s(#note-body a.note-chip[href="#{note_url(target)}"]),
               "Test lock"
             )

      assert has_element?(view, "#note-body a.note-chip", "the lock")
      # a link to a note that doesn't exist yet creates it
      assert has_element?(view, ~s(#note-body a[href="/memory?new=1&title=not-yet"]), "not-yet")
      assert has_element?(view, "#note-backlinks", "No notes link here yet.")
      # no git in tests: no history
      refute has_element?(view, "#note-history")
      assert has_element?(view, ~s(#note-link-text[data-copy="[[team/e2e-gotchas]]"]))

      view = open(conn, note_url(target))
      assert has_element?(view, "#note-backlinks a.note-chip", "E2E gotchas")
    end

    test "an unknown note shows suggestions and Create it", %{conn: conn} do
      _ = note_fixture(%{slug: "e2e-gotchas", title: "E2E gotchas"})
      view = open(conn, ~p"/memory?vault=team&note=e2e-gotcha")
      assert has_element?(view, "#note-not-found", "No note")
      assert has_element?(view, "#suggestion-0", "e2e-gotchas")
      assert has_element?(view, ~s(#not-found-create[href="/memory?new=1&title=e2e-gotcha"]))
    end

    test "a duplicate opens by path, read-only, with its reason", %{conn: conn} do
      _ = note_fixture(%{slug: "my-note", title: "My note"})
      write_note_file!(:team, "team/My Note.md", "---\ntitle: My Note copy\n---\nThe copy.\n")
      Vault.sweep([:team])

      [dupe] = Vault.list([:team]).notes |> Enum.filter(&is_nil(&1.slug))
      view = open(conn, ~p"/memory")
      assert has_element?(view, "#note-row-#{dupe.id} .badge-warning")

      view = open(conn, MemoryLive.link_to(dupe))
      assert has_element?(view, "#note-view", "The copy.")
      assert has_element?(view, "#note-frontmatter-error", "same name as")
      assert has_element?(view, "#note-read-only")
      refute has_element?(view, "#edit-note")
      refute has_element?(view, "#note-menu")

      # edit=1 on it is ignored
      view = open(conn, MemoryLive.link_to(dupe) <> "&edit=1")
      refute has_element?(view, "#note-form")

      # a path that leaves the vault, or isn't there, is not found
      assert has_element?(open(conn, ~p"/memory?path=../outside.md"), "#note-not-found")
      assert has_element?(open(conn, ~p"/memory?path=team/nope.md"), "#note-not-found")
    end

    test "an outside edit is labelled outside Canopy, and a rescan shows it", %{conn: conn} do
      note = note_fixture(%{slug: "prefs", title: "Prefs", body: "Before."})
      view = open(conn, note_url(note))
      refute has_element?(view, "#note-meta", "outside Canopy")

      write_note_file!(:team, "prefs", "---\ntitle: Prefs\n---\nAfter, from Obsidian.\n")
      render_hook(view, "rescan", %{})

      assert has_element?(view, "#note-body", "After, from Obsidian.")
      assert has_element?(view, "#note-meta", "outside Canopy")
    end

    test "an unreadable frontmatter shows a badge, and Pin says why it can't", %{conn: conn} do
      write_note_file!(:team, "broken", "---\ntitle: [unclosed\n---\nStill readable.\n")
      Vault.sweep([:team])

      view = open(conn, ~p"/memory?vault=team&note=broken")
      assert has_element?(view, "#note-frontmatter-error", "frontmatter unreadable")
      # the raw block shows in a fence, line by line, not as Markdown (an <hr>
      # and a setext heading); the rest renders under it
      assert has_element?(view, "#note-body pre#note-raw-frontmatter .l-line", "title: [unclosed")
      assert view |> element("#note-raw-frontmatter") |> render() =~ ~r/\A<pre[^>]*>.*---.*---/s
      refute has_element?(view, "#note-body hr")
      refute has_element?(view, "#note-body h2")
      refute has_element?(view, "#note-raw-frontmatter", "Still readable.")
      assert has_element?(view, "#note-body p", "Still readable.")

      view |> element("#note-pin") |> render_click()
      assert render(view) =~ "frontmatter can&#39;t be read"

      # Save from the editor keeps the text and says the same
      view = open(conn, ~p"/memory?vault=team&note=broken&edit=1")
      view |> form("#note-form", note: %{body: "My edit."}) |> render_submit()
      assert has_element?(view, "#note-form-error", "frontmatter can't be read")
      assert textarea(view) =~ "My edit."
    end

    test "frontmatter with no closing --- line shows whole, in the fence", %{conn: conn} do
      write_note_file!(:team, "unclosed", "---\ntitle: Unclosed\n\n# Heading\nBody.\n")
      Vault.sweep([:team])

      view = open(conn, ~p"/memory?vault=team&note=unclosed")
      assert has_element?(view, ~s(#note-frontmatter-error[title*="no closing ---"]))
      assert has_element?(view, "#note-raw-frontmatter .l-line", "# Heading")
      refute has_element?(view, "#note-body h1")
    end

    test "Obsidian links follow the setting", %{conn: conn} do
      note = note_fixture(%{slug: "x", title: "X"})
      view = open(conn, note_url(note))
      assert has_element?(view, ~s(#open-vault-obsidian[href^="obsidian://open?path="]))
      assert has_element?(view, ~s(#note-obsidian[href^="obsidian://open?path="]))

      {:ok, _} = Settings.update(%{show_obsidian_links: false})
      view = open(conn, note_url(note))
      refute has_element?(view, "#open-vault-obsidian")
      refute has_element?(view, "#note-obsidian")
    end

    test "the back chip shows with a note open", %{conn: conn} do
      note = note_fixture(%{slug: "x", title: "X"})
      view = open(conn, note_url(note))
      assert has_element?(view, ~s(#memory-back[href="/memory"]))
      assert has_element?(view, "#memory-list.max-lg\\:hidden")
      refute has_element?(open(conn, ~p"/memory"), "#memory-back")
    end
  end

  describe "history" do
    setup do
      Application.put_env(:canopy, :vault_git, true)
      Vault.Git.reset_available()

      on_exit(fn ->
        Application.put_env(:canopy, :vault_git, false)
        Vault.Git.reset_available()
      end)
    end

    test "a change opens as a diff, a line per line, + and - marked", %{conn: conn} do
      {:ok, %{note: note}} =
        Vault.write(:team, "x", %{title: "X", body: "One."}, mode: :create, author: :user)

      {:ok, _} =
        Vault.write(:team, "x", %{body: "Two."},
          mode: :replace,
          base_rev: note.rev,
          author: :user
        )

      {:ok, [newest | _]} = Vault.history(:team, "x")
      view = open(conn, note_url(note))
      assert has_element?(view, "#history-#{newest.sha}")

      view = open(conn, note_url(note) <> "&rev=#{newest.sha}")
      # one block span per line (pre.doc-fence .l-line in app.css, outside
      # .doc-markdown too), so the diff doesn't run together on one line
      assert has_element?(view, "#diff-text.doc-fence .l-line", "-One.")
      assert has_element?(view, "#diff-text.doc-fence .l-line", "+Two.")

      lines =
        view |> element("#diff-text") |> render() |> String.split(~s(class="l-line")) |> length()

      assert lines > 4
      assert has_element?(view, ~s(#diff-text [class^="l-diff-plus"]), "+Two.")
      assert has_element?(view, ~s(#diff-text [class^="l-diff-minus"]), "-One.")
    end
  end

  describe "the ⋯ menu" do
    test "Pin and Unpin pass the note's rev; a stale one reloads with a flash", %{conn: conn} do
      note = note_fixture(%{slug: "x", title: "X", body: "Body."})
      view = open(conn, note_url(note))

      view |> element("#note-pin") |> render_click()
      assert render(view) =~ "Pinned."
      assert {:ok, %{note: %{pinned: true}}} = Vault.get(:team, "x")
      assert has_element?(view, "#note-unpin")

      # changed behind the page's back
      write_note_file!(:team, "x", "---\ntitle: X\npinned: true\n---\nTheirs.\n")
      view |> element("#note-unpin") |> render_click()
      assert render(view) =~ "This note changed (outside Canopy"
      assert has_element?(view, "#note-body", "Theirs.")
      assert {:ok, %{note: %{pinned: true}}} = Vault.get(:team, "x")
    end

    test "Delete moves the file to the vault's trash", %{conn: conn} do
      note = note_fixture(%{slug: "gone", title: "Gone"})
      path = file(note)
      view = open(conn, note_url(note))

      assert has_element?(
               view,
               ~s(#note-delete[data-confirm="Move this note to the vault's trash?"])
             )

      view |> element("#note-delete") |> render_click()

      assert_patch(view, ~p"/memory")
      assert render(view) =~ "Moved to the vault&#39;s trash."
      refute File.exists?(path)
      assert File.exists?(Path.join([Vault.dir(), ".trash", note.relpath]))
    end
  end

  describe "the editor" do
    test "a new note: slug preview, where, and Saved", %{conn: conn} do
      repo = Fixtures.repository_fixture(%{name: "canopy"})
      view = open(conn, ~p"/memory?new=1&title=E2E Gotchas")
      assert has_element?(view, "#note-slug-preview", "[[e2e-gotchas]]")
      assert has_element?(view, "#note-slug-preview", "in team")

      view
      |> form("#note-form", note: %{title: "!!!", where: "repo:" <> repo.id})
      |> render_change()

      assert has_element?(view, "#note-slug-preview", "Add letters or digits to the title")

      view
      |> form("#note-form",
        note: %{
          title: "E2E gotchas",
          where: "repo:" <> repo.id,
          description: "One run at a time",
          tags: "e2e, #tests",
          body: "Only one e2e run."
        }
      )
      |> render_submit()

      assert_patch(view, MemoryLive.note_path({:repo, repo.id}, "e2e-gotchas"))
      assert render(view) =~ "Saved."
      assert has_element?(view, "#note-meta", "canopy")

      assert {:ok, %{note: note}} = Vault.get({:repo, repo.id}, "e2e-gotchas")
      assert note.tags == ["e2e", "tests"]
      assert note.description == "One run at a time"
      assert note.updated_by == :user

      # the same name again
      view = open(conn, ~p"/memory?new=1")

      view
      |> form("#note-form", note: %{title: "E2E gotchas", where: "repo:" <> repo.id})
      |> render_submit()

      assert render(view) =~ "A note with this name already exists: [[e2e-gotchas]]"
    end

    test "edit and save; Cancel confirms once the text changed", %{conn: conn} do
      note = note_fixture(%{slug: "x", title: "X", body: "Before."})
      view = open(conn, note_url(note))
      view |> element("#edit-note") |> render_click()
      assert_patch(view, note_url(note) <> "&edit=1")
      refute has_element?(view, "#cancel-note[data-confirm]")

      view |> form("#note-form", note: %{body: "After."}) |> render_change()
      assert has_element?(view, ~s(#cancel-note[data-confirm="Discard your changes?"]))

      view |> form("#note-form", note: %{body: "After."}) |> render_submit()
      assert_patch(view, note_url(note))
      assert has_element?(view, "#note-body", "After.")
    end

    test "a body edit leaves a title and description the file doesn't set alone", %{conn: conn} do
      write_note_file!(:team, "plain", "First line.\n\nMore.\n")
      Vault.sweep([:team])
      view = open(conn, ~p"/memory?vault=team&note=plain&edit=1")

      view |> form("#note-form", note: %{body: "New first line.\n"}) |> render_submit()
      text = File.read!(Path.join([Vault.dir(), "team", "plain.md"]))
      assert text =~ "New first line."
      refute text =~ "description:"
      refute text =~ "title:"

      # one the user changes is written
      view = open(conn, ~p"/memory?vault=team&note=plain&edit=1")
      view |> form("#note-form", note: %{description: "Mine."}) |> render_submit()
      assert File.read!(Path.join([Vault.dir(), "team", "plain.md"])) =~ "description: Mine."
    end

    test "read-only: Save, Pin and Delete keep the text and say another Canopy has it", %{
      conn: conn,
      vault_dir: dir
    } do
      note = note_fixture(%{slug: "x", title: "X", body: "Before."})
      view = open(conn, note_url(note) <> "&edit=1")

      port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["30"]])
      {:os_pid, pid} = Port.info(port, :os_pid)
      on_exit(fn -> System.cmd("kill", ["-9", to_string(pid)]) end)
      lock = Canopy.Vault.Lock
      File.write!(lock.path(dir), "#{pid} 4001 #{lock.started_at(to_string(pid))}\n")
      start_supervised!({lock, dir: dir, retry_ms: 60_000})
      assert Vault.read_only?(dir)
      sentence = MemoryLive.read_only_text()
      assert sentence =~ "Another Canopy (pid #{pid}, port 4001)"

      view |> form("#note-form", note: %{body: "Mine."}) |> render_submit()
      assert render(view) =~ sentence
      assert textarea(view) =~ "Mine."
      assert {:ok, %{note: %{body: "Before." <> _}}} = Vault.get(:team, "x")
      assert has_element?(view, "#save-note[disabled]")
      assert has_element?(view, "#note-form-read-only", "Another Canopy (pid #{pid}")
      # a left-aligned warning above the buttons, the env var as code
      assert has_element?(view, "#note-form-read-only.text-warning:not(.text-right)")
      assert has_element?(view, "#note-form-read-only + div #save-note")
      assert has_element?(view, "#note-form-read-only code", "CANOPY_VAULT_DIR")

      # an editor opened while read-only starts with Save off
      view = open(conn, note_url(note) <> "&edit=1")
      assert has_element?(view, "#save-note[disabled]")

      view = open(conn, note_url(note))
      view |> element("#note-pin") |> render_click()
      assert render(view) =~ sentence
      view |> element("#note-delete") |> render_click()
      assert render(view) =~ sentence
      assert File.exists?(file(note))
    end

    test "too large and the pin budget say so in the form", %{conn: conn} do
      note = note_fixture(%{slug: "x", title: "X", body: "Small."})
      view = open(conn, note_url(note) <> "&edit=1")
      assert has_element?(view, ~s(#note-body-input[data-max="16384"]))

      view
      |> form("#note-form", note: %{body: String.duplicate("a", 17_700)})
      |> render_submit()

      assert has_element?(
               view,
               "#note-body-error",
               "This note would be 17.3 KB; a note holds 16 KB."
             )

      assert textarea(view) =~ String.duplicate("a", 100)

      view
      |> form("#note-form", note: %{body: String.duplicate("b", 1_700), pinned: "true"})
      |> render_submit()

      assert render(view) =~ "Pinned notes in this vault would use"
      assert render(view) =~ "of 1,500 characters. Unpin one first."
    end

    test "a conflict keeps my text; Save mine anyway wins", %{conn: conn} do
      note = note_fixture(%{slug: "x", title: "X", body: "Before."})
      view = open(conn, note_url(note) <> "&edit=1")

      write_note_file!(:team, "x", "---\ntitle: X\n---\nTheirs.\n")

      view |> form("#note-form", note: %{body: "Mine."}) |> render_submit()

      assert has_element?(
               view,
               "#note-conflict",
               "This note changed while you were editing (outside Canopy"
             )

      assert has_element?(view, "#note-conflict-theirs", "Theirs.")
      assert textarea(view) =~ "Mine."

      view |> element("#save-anyway") |> render_click()
      assert_patch(view, note_url(note))
      assert {:ok, %{note: %{body: body}}} = Vault.get(:team, "x")
      assert body =~ "Mine."
    end

    test "a change while editing shows the alert and keeps the typed body", %{conn: conn} do
      note = note_fixture(%{slug: "x", title: "X", body: "Before."})
      view = open(conn, note_url(note) <> "&edit=1")
      view |> form("#note-form", note: %{body: "Typing…"}) |> render_change()

      write_note_file!(:team, "x", "---\ntitle: X\n---\nTheirs.\n")
      Vault.sweep([:team])

      assert has_element?(view, "#note-conflict", "This note changed since you opened it")
      assert textarea(view) =~ "Typing…"
    end

    test "a note deleted while editing offers to restore it", %{conn: conn} do
      note = note_fixture(%{slug: "x", title: "X", body: "Before."})
      view = open(conn, note_url(note) <> "&edit=1")
      view |> form("#note-form", note: %{body: "Keep this."}) |> render_change()

      {:ok, _} = Vault.write(:team, "x", %{}, mode: :delete, base_rev: note.rev, author: :user)
      assert has_element?(view, "#note-deleted", "This note was deleted.")

      view |> element("#restore-note") |> render_click()
      assert_patch(view, note_url(note))
      assert {:ok, %{note: %{body: body}}} = Vault.get(:team, "x")
      assert body =~ "Keep this."
    end

    test "[[ completion inserts complete's link for the note's scope", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "keeper"})
      _ = note_fixture(%{slug: "e2e-gotchas", title: "E2E gotchas", description: "One run"})
      mine = note_fixture(%{scope: {:agent, agent.id}, slug: "mine", title: "Mine"})

      view = open(conn, note_url(mine) <> "&edit=1")
      render_hook(view, "note_complete", %{"q" => "e2e", "seq" => 7})

      assert_reply(view, %{
        seq: 7,
        notes: [
          %{
            insert: "e2e-gotchas",
            title: "E2E gotchas",
            description: "One run",
            scope_label: "team"
          }
        ]
      })
    end
  end
end
