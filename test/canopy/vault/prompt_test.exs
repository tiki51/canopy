defmodule Canopy.Vault.PromptTest do
  use Canopy.DataCase

  import Canopy.Fixtures

  alias Canopy.Vault.Prompt

  setup :vault

  setup do
    agent = agent_fixture()
    %{agent: agent, mine: {:agent, agent.id}}
  end

  test "an empty scope is one line", %{mine: mine} do
    assert Prompt.block(mine, "mine", "Your memory") == "Your memory (mine) is empty so far."
  end

  test "pinned bodies in full, then the index; archive and superseded left out; deterministic", %{
    mine: mine
  } do
    _ = note_fixture(%{scope: mine, slug: "b-note", description: "Second"})
    _ = note_fixture(%{scope: mine, slug: "a-note", description: "First"})
    _ = note_fixture(%{scope: mine, slug: "prefs", body: "Short questions.", pinned: true})
    _ = note_fixture(%{scope: mine, slug: "old", superseded_by: "a-note"})
    _ = note_fixture(%{scope: mine, slug: "archived", tags: ["archive"]})

    block = Prompt.block(mine, "mine", "Your memory")

    assert block =~ "Your memory (mine), as of this session's start: 3 notes."
    assert block =~ "Pinned\n- [[prefs]] prefs\n  Short questions."
    assert block =~ "Index\n- [[a-note]] First\n- [[b-note]] Second"
    refute block =~ "[[old]]"
    refute block =~ "[[archived]]"
    assert Prompt.block(mine, "mine", "Your memory") == block
  end

  test "pins set by hand past the budget: the prompt cuts at 1,500 characters; writes may shrink, not grow",
       %{mine: mine} do
    for slug <- ~w(a-pin b-pin) do
      write_note_file!(mine, slug, "---\npinned: true\n---\n#{String.duplicate("x", 1_000)}\n")
    end

    Canopy.Vault.sweep([mine])
    block = Prompt.block(mine, "mine", "Your memory")

    assert block =~ "- [[a-pin]] a-pin\n  #{String.duplicate("x", 1_000)}\n"
    assert block =~ "- [[b-pin]] b-pin\n  #{String.duplicate("x", 500)}…"

    {:ok, %{note: b}} = Canopy.Vault.get(mine, "b-pin")

    assert {:ok, %{note: b}} =
             Canopy.Vault.write(mine, "b-pin", %{body: String.duplicate("y", 900)},
               mode: :replace,
               base_rev: b.rev
             )

    assert {:error, :pin_budget, %{used: 2_000, max: 1_500}} =
             Canopy.Vault.write(mine, "b-pin", %{body: String.duplicate("y", 1_000)},
               mode: :replace,
               base_rev: b.rev
             )

    assert {:error, :pin_budget, _} =
             Canopy.Vault.write(mine, "c-pin", %{body: "z", pinned: true}, mode: :create)
  end

  test "over budget the index keeps the most linked notes, then tags, then a count", %{mine: mine} do
    for i <- 1..60 do
      note_fixture(%{
        scope: mine,
        slug: "note-#{String.pad_leading("#{i}", 2, "0")}",
        description: String.duplicate("d", 40),
        tags: ["t#{rem(i, 3)}"]
      })
    end

    _ = note_fixture(%{scope: mine, slug: "zz-hub", description: "linked", body: ""})
    _ = note_fixture(%{scope: mine, slug: "linker", body: "[[zz-hub]]"})

    block = Prompt.block(mine, "mine", "Your memory")
    assert block =~ "Index (the most linked; search for the rest)\n- [[zz-hub]] linked"
    assert block =~ "Tags of the rest: #"
    assert block =~ ~r/…and \d+ more: canopy_memory_search/
    assert String.length(block) < 2_600
  end

  test "the delta lists others' changes only, newest first, once per call's window", %{
    agent: agent,
    mine: mine
  } do
    since = DateTime.utc_now() |> DateTime.add(-1, :second)
    _ = note_fixture(%{scope: mine, slug: "own", author: {:agent, agent.id}})
    _ = note_fixture(%{scope: mine, slug: "pinned-one", pinned: true, body: "x"})
    _ = note_fixture(%{slug: "team-one", description: "For everyone"})

    {text, ids} = Prompt.changed(agent, nil, since)
    assert text =~ "Notes new or changed since your last turn"
    assert text =~ "[[team-one]] (team) For everyone · by the user"
    assert text =~ "[[pinned-one]] (mine, pinned, changed)"
    refute text =~ "[[own]]"
    assert length(ids) == 2

    assert {"", []} = Prompt.changed(agent, nil, DateTime.utc_now() |> DateTime.add(5, :second))
  end

  test "an outside edit with an old mtime still reaches the delta", %{agent: agent} do
    _ = note_fixture(%{slug: "edited", body: "Before."})
    since = DateTime.utc_now()
    path = write_note_file!(:team, "edited", "After, in Obsidian.\n")
    # the file says it changed an hour ago (a sync, a restored copy)
    File.touch!(path, System.os_time(:second) - 3600)

    {text, _} = Prompt.changed(agent, nil, since)
    assert text =~ "[[edited]] (team)"
    assert text =~ "outside Canopy"
  end

  test "the delta is capped at 600 characters", %{agent: agent} do
    since = DateTime.utc_now() |> DateTime.add(-1, :second)
    for i <- 1..30, do: note_fixture(%{slug: "n#{i}", description: String.duplicate("x", 60)})
    {text, _} = Prompt.changed(agent, nil, since)
    assert String.length(text) <= 600
    assert text =~ ~r/…and \d+ more/
  end

  test "recall finds the relevant note, skips pinned, excluded and recent ones", %{
    agent: agent,
    mine: mine
  } do
    hit =
      note_fixture(%{
        scope: mine,
        slug: "busy-timeout",
        title: "SQLite busy timeout",
        body: "busy_timeout in config/test.exs"
      })

    _ =
      note_fixture(%{
        scope: mine,
        slug: "pinned-sqlite",
        title: "SQLite pinned",
        body: "sqlite busy",
        pinned: true
      })

    _ = note_fixture(%{slug: "unrelated", body: "Obsidian sync"})

    text =
      Prompt.recall(agent, nil, "why is sqlite busy in tests?", session_id: "s1", threshold: 0.0)

    assert text =~ "Possibly relevant notes"
    assert text =~ "[[busy-timeout]]"
    refute text =~ "pinned-sqlite"
    refute text =~ "unrelated"

    # recalled in the last wakes: not again
    assert Prompt.recall(agent, nil, "sqlite busy again", session_id: "s1", threshold: 0.0) == ""

    assert Prompt.recall(agent, nil, "sqlite busy",
             session_id: "s2",
             exclude: [hit.id],
             threshold: 0.0
           ) == ""
  end

  test "recall is off in Settings", %{agent: agent, mine: mine} do
    _ = note_fixture(%{scope: mine, slug: "busy-timeout", body: "sqlite busy"})
    {:ok, _} = Canopy.Settings.update(%{memory_recall: false})
    assert Prompt.recall(agent, nil, "sqlite busy", session_id: "s3") == ""
  end
end
