defmodule Canopy.Vault.MigrateTest do
  use Canopy.DataCase

  import Canopy.Fixtures

  alias Canopy.Memory.AgentMemory
  alias Canopy.Repo
  alias Canopy.Vault
  alias Canopy.Vault.Migrate

  setup :vault

  @memory """
  ## 2026-10-13
  - Invariant: the seed output strings are asserted by smoke-release.sh. Never change them.
  - The test sandbox wraps everything in a transaction, so `VACUUM INTO` fails.
    - Use `Sandbox.unboxed_run` or a fake.

  ## 2026-09-29 (site video)
  ffmpeg 9.0.2 is installed with libx264.

  ## Release flow
  Tag, then publish the tap.
  """

  defp put_memory(agent, body) do
    now = DateTime.utc_now()
    Repo.insert!(%AgentMemory{agent_id: agent.id, body: body, inserted_at: now, updated_at: now})
  end

  describe "split/1" do
    test "date-only bullet sections become a note per bullet; text headings one note each" do
      notes = Migrate.split(@memory)
      titles = Enum.map(notes, & &1.title)

      assert "Invariant: the seed output strings are asserted by smoke-release.sh." in titles
      assert "site video" in titles
      assert "Release flow" in titles
      sandbox = Enum.find(notes, &(&1.slug == "the-test-sandbox-wraps-everything-in"))
      assert sandbox.body =~ "Sandbox.unboxed_run"
      assert sandbox.updated == "2026-10-13"
      assert length(notes) == 4
    end

    test "a section over 16 KB is cut into linked parts; slugs stay unique" do
      big =
        "## Big\n" <>
          Enum.map_join(1..400, "\n\n", &("Paragraph #{&1} " <> String.duplicate("x", 60)))

      notes = Migrate.split(big <> "\n\n## Big\nAgain.")
      slugs = Enum.map(notes, & &1.slug)
      assert "big" in slugs and "big-part-2" in slugs
      assert Enum.all?(notes, &(byte_size(&1.body) <= 16_384))
      assert length(Enum.uniq(slugs)) == length(slugs)
      assert Enum.find(notes, &(&1.slug == "big")).body =~ "Continued in [[big-part-2]]"
    end

    test "an undated memory keeps its line order" do
      [note] = Migrate.split("- one (a).\n- two (b).\n\n- three (c).")
      assert note.title == "one (a)."
      assert note.body == "- one (a).\n- two (b).\n\n- three (c)."
    end

    test "the last section, a paragraph, keeps its line order" do
      notes =
        Migrate.split(
          "## 2026-10-01\n- first fact.\n\n## 2026-10-04 (LiveView gotcha)\nLine one.\nLine two.\nLine three."
        )

      assert Enum.find(notes, &(&1.title == "LiveView gotcha")).body ==
               "Line one.\nLine two.\nLine three."
    end

    test "a continuation line stays with its bullet in the last dated section" do
      notes = Migrate.split("## 2026-10-04\n- A bullet\n  with a continuation.\n- B bullet.")

      assert Enum.find(notes, &(&1.body =~ "A bullet")).body ==
               "- A bullet\n  with a continuation."

      assert Enum.find(notes, &(&1.body =~ "B bullet")).body == "- B bullet."
    end
  end

  describe "run/2" do
    test "imports an agent's memory once, keeps an archive copy, and is idempotent", %{
      vault_dir: dir
    } do
      agent = agent_fixture(%{name: "migrant"})
      put_memory(agent, @memory)

      assert {:ok, %{notes: n}} = Migrate.run(dir, force: true)
      assert n == 5
      assert File.exists?(Path.join([dir, "agents", "migrant", ".migrated"]))
      %{notes: notes} = Vault.list([{:agent, agent.id}])
      assert Enum.all?(notes, &("migrated" in &1.tags))
      assert Enum.find(notes, &(&1.slug == "memory-before-vault")).tags == ["archive", "migrated"]

      assert {:ok, %{notes: 0}} = Migrate.run(dir, force: true)

      # cut off before the marker: a rerun doesn't write the notes again as -2s
      File.rm!(Path.join([dir, "agents", "migrant", ".migrated"]))
      assert {:ok, %{notes: 0}} = Migrate.run(dir, force: true)
      assert Vault.list([{:agent, agent.id}]).total == 5

      # a hand-edited marker is read, never raised on
      File.write!(Path.join([dir, "agents", "migrant", ".migrated"]), "abc not-a-number\n")
      assert is_list(Vault.stats().warnings)
    end

    test "memory added to while the vault was off imports as a tail; an edit is warned about",
         %{vault_dir: dir} do
      agent = agent_fixture(%{name: "returner"})
      {:ok, _} = Canopy.Memory.put(agent.id, "## 2026-10-13\n- The first fact.")
      assert {:ok, %{notes: 2}} = Migrate.run(dir, force: true)

      {:ok, _} = Canopy.Memory.append(agent.id, "## 2026-12-25\n- Learned while it was off.")
      assert {:ok, %{notes: 1}} = Migrate.run(dir, force: true)
      assert {:ok, %{notes: 0}} = Migrate.run(dir, force: true)
      titles = Enum.map(Vault.list([{:agent, agent.id}]).notes, & &1.title)
      assert "Learned while it was off." in titles
      assert Enum.count(titles, &(&1 == "The first fact.")) == 1

      {:ok, _} = Canopy.Memory.put(agent.id, "## 2026-10-13\n- The first fact, reworded.")
      assert {:ok, %{notes: 0}} = Migrate.run(dir, force: true)

      assert Enum.any?(
               Vault.stats().warnings,
               &(&1 =~ "@returner's old memory was edited (not just added to)")
             )
    end

    test "doesn't run unless asked or configured", %{vault_dir: dir} do
      agent = agent_fixture()
      put_memory(agent, @memory)
      assert {:ok, %{notes: 0}} = Migrate.run(dir)

      assert ("Old memory that hasn't been imported into this vault yet: 1 agent memory. " <>
                "Your agents don't see it until it's imported: use the button below, run " <>
                "`mix canopy.vault.migrate --apply`, or restart with `CANOPY_VAULT_MIGRATE=1`.") in Vault.stats().warnings
    end

    test "never writes through a symlink: a symlinked folder is skipped, a symlinked note file isn't written to",
         %{vault_dir: dir} do
      outside =
        Path.join(System.tmp_dir!(), "vault-outside-#{System.unique_integer([:positive])}")

      File.mkdir_p!(outside)
      on_exit(fn -> File.rm_rf!(outside) end)

      linked = agent_fixture(%{name: "linked"})
      put_memory(linked, @memory)
      File.mkdir_p!(Path.join(dir, "agents"))
      File.ln_s!(outside, Path.join([dir, "agents", "linked"]))

      plain = agent_fixture(%{name: "plain"})
      put_memory(plain, @memory)
      File.mkdir_p!(Path.join([dir, "agents", "plain"]))
      # a dangling symlink where the archive note would go
      File.ln_s!(
        Path.join(outside, "stolen.md"),
        Path.join([dir, "agents", "plain", "memory-before-vault.md"])
      )

      assert {:ok, %{notes: 5}} = Migrate.run(dir, force: true)
      assert File.ls!(outside) == []
      assert Vault.list([{:agent, linked.id}]).total == 0
      assert Enum.any?(Migrate.plan(dir), &(&1.scope == {:agent, linked.id}))
      slugs = Enum.map(Vault.list([{:agent, plain.id}]).notes, & &1.slug)
      assert "memory-before-vault-2" in slugs
    end

    test "NOTES.md is left as it is; a second vault imports it too; appends import as a tail",
         %{vault_dir: dir} do
      repo = repository_fixture()
      notes_md = Path.join([repo.path, ".canopy", "NOTES.md"])
      File.mkdir_p!(Path.dirname(notes_md))
      original = "# Shared notes\n\n## 2026-09-29\n- Only one e2e run at a time.\n"
      File.write!(notes_md, original)

      assert {:ok, %{notes: 2}} = Migrate.run(dir, force: true)
      # with the vault off agents read it again, so it's never rewritten
      assert File.read!(notes_md) == original

      # another install's vault has no marker: it imports the same text
      other = Path.join(dir, "other-vault")
      File.mkdir_p!(other)
      Vault.Location.own(other)
      assert {:ok, %{notes: 2}} = Migrate.run(other, force: true)
      Vault.Location.own(dir)

      File.write!(notes_md, File.read!(notes_md) <> "- Appended later by an agent.\n")
      assert {:ok, %{notes: 1}} = Migrate.run(dir, force: true)
      assert {:ok, %{notes: 0}} = Migrate.run(dir, force: true)

      # an edit in place is not imported, and is warned about
      File.write!(notes_md, String.replace(File.read!(notes_md), "Only one", "Exactly one"))
      assert {:ok, %{notes: 0}} = Migrate.run(dir, force: true)
      assert Enum.any?(Vault.stats().warnings, &(&1 =~ "was edited (not just added to)"))
      refute Vault.stats().pending_import?
    end
  end
end
