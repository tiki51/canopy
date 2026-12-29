defmodule Canopy.MCP.Tools.MemoryVaultTest do
  use Canopy.DataCase, async: false

  import Canopy.Fixtures
  import Canopy.MCPHelpers

  alias Canopy.MCP.Tools.{
    MemoryGet,
    MemoryNoteWrite,
    MemoryRead,
    MemorySearch,
    MemoryWrite,
    NotesRead,
    NotesWrite
  }

  alias Canopy.Vault

  setup :vault

  setup do
    scenario()
  end

  test "write creates a note in your own scope, get opens it with its rev, search finds it",
       ctx do
    assert {:ok, text} =
             call(
               MemoryNoteWrite,
               %{
                 note: "sqlite-locks",
                 text: "busy_timeout waits in tests.",
                 title: "SQLite locks",
                 tags: "sqlite, tests"
               },
               ctx
             )

    assert text =~ "created [[sqlite-locks]] (mine"

    assert {:ok, got} = call(MemoryGet, %{note: "[[sqlite-locks]]"}, ctx)

    assert got =~
             ~s([[sqlite-locks]] "SQLite locks" · mine · #sqlite #tests · updated just now by @#{ctx.agent.name})

    assert got =~ "File: #{Vault.dir()}/agents/#{ctx.agent.name}/sqlite-locks.md"
    assert got =~ "busy_timeout waits in tests."

    assert {:ok, found} = call(MemorySearch, %{query: "busy_timeout"}, ctx)
    assert found =~ "1 of 1 notes for \"busy_timeout\""
    assert found =~ "- [[sqlite-locks]] (mine)"
  end

  test "replace and delete use the rev you last read; without one, get it first", ctx do
    {:ok, _} = call(MemoryNoteWrite, %{note: "x", text: "One.", mode: "create"}, ctx)
    other = agent_fixture()
    other_session = session_fixture(%{channel: ctx.channel, agent_id: other.id})
    {:ok, _} = call(MemoryNoteWrite, %{note: "team/shared", text: "Ours."}, other_session)

    assert {:error, "get [[shared]] first (canopy_memory_get), then write"} =
             call(MemoryNoteWrite, %{note: "team/shared", text: "Mine.", mode: "replace"}, ctx)

    {:ok, _} = call(MemoryGet, %{note: "team/shared"}, ctx)

    assert {:ok, text} =
             call(MemoryNoteWrite, %{note: "team/shared", text: "Mine.", mode: "replace"}, ctx)

    assert text =~ "replaced [[shared]]"

    # someone else changed it since this session read it
    {:ok, _} = call(MemoryGet, %{note: "team/shared"}, other_session)

    {:ok, _} =
      call(
        MemoryNoteWrite,
        %{note: "team/shared", text: "Theirs.", mode: "replace"},
        other_session
      )

    assert {:error, conflict} =
             call(MemoryNoteWrite, %{note: "team/shared", text: "Again.", mode: "replace"}, ctx)

    assert conflict =~ "changed since you read it (by @#{other.name}"

    {:ok, _} = call(MemoryGet, %{note: "x"}, ctx)
    assert {:ok, text} = call(MemoryNoteWrite, %{note: "x", mode: "delete"}, ctx)
    assert text =~ "moved to .trash/"
  end

  test "another agent's notes are not yours", ctx do
    other = agent_fixture(%{name: "private#{unique_suffix()}"})
    _ = note_fixture(%{scope: {:agent, other.id}, slug: "secret"})

    assert {:error, reason} = call(MemoryGet, %{note: "agents/#{other.name}/secret"}, ctx)
    assert reason =~ "not your note"

    assert {:error, reason} =
             call(MemoryNoteWrite, %{note: "agents/#{other.name}/secret", text: "x"}, ctx)

    assert reason =~ "not your note"
    assert {:ok, text} = call(MemorySearch, %{query: "secret"}, ctx)
    assert text =~ "No notes match"
  end

  test "an unknown note suggests close names; a heading returns that section", ctx do
    {:ok, _} =
      call(
        MemoryNoteWrite,
        %{note: "e2e-gotchas", text: "# Ports\n4100 is shared.\n\n# Locks\nOne run."},
        ctx
      )

    assert {:error, reason} = call(MemoryGet, %{note: "e2e-gotcha"}, ctx)
    assert reason =~ "no note [[e2e-gotcha]]. Did you mean [[e2e-gotchas]]?"

    assert {:ok, text} = call(MemoryGet, %{note: "e2e-gotchas#Locks"}, ctx)
    assert text =~ "# Locks\nOne run."
    refute text =~ "4100"
  end

  test "creating next to a similar note says so; links to missing notes are listed", ctx do
    {:ok, _} =
      call(
        MemoryNoteWrite,
        %{
          note: "busy-timeout",
          text: "SQLite busy_timeout waits for the write lock in tests",
          title: "SQLite busy timeout"
        },
        ctx
      )

    Application.put_env(:canopy, :vault_recall_threshold, 0.0)
    on_exit(fn -> Application.delete_env(:canopy, :vault_recall_threshold) end)

    assert {:ok, text} =
             call(
               MemoryNoteWrite,
               %{
                 note: "sqlite-waits",
                 text: "SQLite busy_timeout and the write lock. See [[nowhere]].",
                 title: "SQLite waits"
               },
               ctx
             )

    assert text =~ "Similar notes exist: [[busy-timeout]]"
    assert text =~ "Links to notes that don't exist yet: [[nowhere]]"
  end

  test "canopy_memory_write, an alias while the vault is on: a note is made and the new tool taught; replace is refused",
       ctx do
    assert {:ok, text} =
             call(MemoryWrite, %{text: "## 2026-12-24\n- Steven prefers small PRs."}, ctx)

    assert text =~ "created [[steven-prefers-small-prs]]"
    assert text =~ "next time write with canopy_memory_note_write and name the note"

    # the same text again doesn't pile up copies
    assert {:ok, again} =
             call(MemoryWrite, %{text: "## 2026-12-24\n- Steven prefers small PRs."}, ctx)

    assert again =~ "Already noted in [[steven-prefers-small-prs]]"
    refute Canopy.Vault.find({:agent, ctx.agent.id}, "steven-prefers-small-prs-2")

    assert {:error, reason} = call(MemoryWrite, %{text: "# all", mode: "replace"}, ctx)
    assert reason =~ "memory is notes now"
    assert reason =~ "canopy_memory_note_write"
    # the old document is left as it was
    assert Canopy.Memory.get(ctx.agent.id) == ""
  end

  test "errors: too large, bad mode, unreadable frontmatter", ctx do
    assert {:error, reason} =
             call(MemoryNoteWrite, %{note: "big", text: String.duplicate("x", 17_000)}, ctx)

    assert reason =~ "a note holds 16 KB"
    assert {:error, reason} = call(MemoryNoteWrite, %{note: "x", text: "x", mode: "prepend"}, ctx)
    assert reason =~ "mode must be"

    write_note_file!(:team, "broken", "---\ntitle: [x\n---\nBody.\n")
    {:ok, _} = call(MemoryGet, %{note: "team/broken"}, ctx)

    assert {:error, reason} =
             call(MemoryNoteWrite, %{note: "team/broken", text: "x", mode: "replace"}, ctx)

    assert reason =~ "frontmatter can't be read"
  end

  test "the old tools are aliases that read and write the new notes", ctx do
    {:ok, _} =
      call(MemoryNoteWrite, %{note: "mine-1", text: "x", description: "Mine, indexed"}, ctx)

    assert {:ok, text} = call(MemoryRead, %{}, ctx)
    assert text =~ "[[mine-1]] Mine, indexed"
    assert text =~ "deprecated"

    assert {:ok, text} = call(NotesWrite, %{text: "- run `mix precommit` first"}, ctx)
    assert text =~ "created [[repos/"
    assert {:ok, text} = call(NotesRead, %{}, ctx)
    assert text =~ "run-mix-precommit-first"
  end
end
