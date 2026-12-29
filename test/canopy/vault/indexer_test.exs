defmodule Canopy.Vault.IndexerTest do
  use Canopy.DataCase

  import Canopy.Fixtures

  alias Canopy.Vault
  alias Canopy.Vault.{Indexer, Location}

  setup :vault

  test "an edit on disk shows after a sweep, and a deleted file drops its row" do
    note = note_fixture(%{slug: "x", body: "Before."})
    Vault.subscribe()
    write_note_file!(:team, "x", "---\ntitle: X\n---\nAfter, from Obsidian.\n")

    assert %{changed: [{:team, "x"}]} = Vault.sweep([:team])
    assert_receive {:vault, :reindexed, %{changed: [{:team, "x"}]}}
    {:ok, %{note: after_edit}} = Vault.get(:team, "x")
    assert after_edit.body =~ "After, from Obsidian."
    assert after_edit.updated_by == :outside

    File.rm!(note.path)
    assert %{changed: [{:team, "x"}]} = Vault.sweep([:team])
    assert Vault.list([:team]).total == 0
  end

  # Design §3.3: an unchanged sweep costs at most ~30 µs a note (~30 ms here).
  # 90 ms (3×) holds under precommit's parallel partitions, which pushed a best
  # of 3 to 69 ms, and still catches re-reading every file (~10×).
  # `--exclude perf` skips it.
  @tag :perf
  test "an unchanged 1,000-note sweep stays under 90 ms", %{vault_dir: dir} do
    File.mkdir_p!(Path.join(dir, "team"))
    old = System.os_time(:second) - 10

    for i <- 1..1_000 do
      path = Path.join([dir, "team", "n#{i}.md"])
      File.write!(path, "---\ntitle: Note #{i}\n---\nBody #{i}.\n")
      File.touch!(path, old)
    end

    assert length(Indexer.sweep(dir, [:team], force: true)) == 1_000

    best =
      for _ <- 1..5 do
        {us, []} = :timer.tc(fn -> Indexer.sweep(dir, [:team], force: true) end)
        us
      end
      |> Enum.min()

    assert best < 90_000, "unchanged sweep took #{div(best, 1000)} ms"
  end

  test "a same-size edit in the same second is caught by the racy rule", %{vault_dir: dir} do
    note = note_fixture(%{slug: "x", body: "- [ ] task"})
    %{mtime: mtime} = File.stat!(note.path, time: :posix)

    # an Obsidian checkbox toggle: same size, and the mtime put back
    File.write!(note.path, String.replace(File.read!(note.path), "[ ]", "[x]"))
    File.touch!(note.path, mtime)

    assert [{:team, "x"}] = Indexer.sweep(dir, [:team], force: true)
    {:ok, %{note: found}} = Vault.get(:team, "x")
    assert found.body =~ "[x]"
  end

  test "a sweep that finds a note unchanged leaves its updated_at alone", %{vault_dir: dir} do
    note = note_fixture(%{slug: "x", body: "Same."})
    # written this second, so the sweep re-hashes it (racy) and finds it the same
    assert [] = Indexer.sweep(dir, [:team], force: true)
    {:ok, %{note: swept}} = Vault.get(:team, "x")
    assert swept.updated_at == note.updated_at
    assert swept.indexed_at == note.indexed_at
  end

  test "a symlinked top folder is refused for writes and named in the warnings", %{
    vault_dir: dir
  } do
    agent = agent_fixture(%{name: "above"})
    elsewhere = Path.join(dir, "elsewhere")
    File.mkdir_p!(elsewhere)
    File.ln_s!(elsewhere, Path.join(dir, "agents"))

    assert {:error, {:io, :symlink}} =
             Vault.write({:agent, agent.id}, "x", %{body: "x"}, mode: :create)

    assert File.ls!(elsewhere) == []
    assert Enum.any?(Vault.stats().warnings, &(&1 =~ "Skipped symlinks in the vault: agents."))
  end

  test "a file with no row is added; a hand-made name resolves by slug and stem" do
    write_note_file!(:team, "team/My Note.md", "Hand-made.\n")
    assert %{changed: [{:team, "my-note"}]} = Vault.sweep([:team])
    assert {:ok, _} = Vault.resolve("my-note", %{})
    assert {:ok, _} = Vault.resolve("My Note", %{})
  end

  test "symlinked files and folders are skipped and warned about", %{vault_dir: dir} do
    agent = agent_fixture(%{name: "linky"})
    elsewhere = Path.join(dir, "elsewhere")
    File.mkdir_p!(elsewhere)
    File.write!(Path.join(elsewhere, "secret.md"), "secret")
    File.mkdir_p!(Path.join(dir, "agents"))
    File.ln_s!(elsewhere, Path.join([dir, "agents", agent.name]))
    File.mkdir_p!(Path.join(dir, "team"))
    File.ln_s!(Path.join(elsewhere, "secret.md"), Path.join([dir, "team", "s.md"]))

    assert %{changed: []} = Vault.sweep(:all)
    assert Vault.list(:all).total == 0
    assert Enum.any?(Vault.stats().warnings, &(&1 =~ "Skipped symlinks"))
  end

  test "the throttle skips a scope swept a moment ago", %{vault_dir: dir} do
    _ = note_fixture(%{slug: "x", body: "One."})
    assert [] = Indexer.sweep(dir, [:team], interval: 60_000)
    write_note_file!(:team, "x", "---\ntitle: X\n---\nTwo.\n")
    assert [] = Indexer.sweep(dir, [:team], interval: 60_000)
    assert [{:team, "x"}] = Indexer.sweep(dir, [:team], force: true)
  end

  test "a row left stale by a crash after the file write is repaired", %{vault_dir: dir} do
    note = note_fixture(%{slug: "x", body: "One."})
    File.write!(note.path, "---\ntitle: X\n---\nWritten, never indexed.\n")
    File.touch!(note.path, System.os_time(:second) + 5)
    assert [{:team, "x"}] = Indexer.sweep(dir, [:team], force: true)
    assert {:ok, %{note: %{body: "Written, never indexed.\n"}}} = Vault.get(:team, "x")
  end

  test "orphan agent folders and files outside the scopes are ignored, orphans warned", %{
    vault_dir: dir
  } do
    File.mkdir_p!(Path.join([dir, "agents", "gone"]))
    File.write!(Path.join([dir, "agents", "gone", "x.md"]), "left behind")
    File.mkdir_p!(Path.join([dir, "elsewhere"]))
    File.write!(Path.join([dir, "elsewhere", "y.md"]), "not a scope")
    File.mkdir_p!(Path.join([dir, "team", "nested"]))
    File.write!(Path.join([dir, "team", "nested", "z.md"]), "too deep")

    assert Indexer.reindex_all(dir) == []
    assert Enum.any?(Vault.stats().warnings, &(&1 =~ "agents/gone/"))
    assert Location.classify("agents/gone/x.md") == {:orphan, "agents/gone"}
  end
end
