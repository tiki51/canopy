defmodule Canopy.Vault.ResetTest do
  @moduledoc "The vault's part of a Settings reset. Not async: it starts a Lock."
  use Canopy.DataCase, async: false

  import Canopy.Fixtures

  alias Canopy.Vault
  alias Canopy.Vault.{Lock, Reset}

  setup :vault

  test "clear moves agents' and team notes to .trash and keeps the repository's", %{
    vault_dir: dir
  } do
    agent = agent_fixture()
    repo = repository_fixture()
    _ = note_fixture(%{scope: {:agent, agent.id}, slug: "mine"})
    _ = note_fixture(%{scope: {:repo, repo.id}, slug: "kept"})
    _ = note_fixture(%{slug: "shared"})

    assert :ok = Reset.clear()

    refute File.exists?(Path.join(dir, "agents"))
    refute File.exists?(Path.join(dir, "team"))
    assert [reset] = File.ls!(Path.join(dir, ".trash"))
    assert File.exists?(Path.join([dir, ".trash", reset, "team", "shared.md"]))
    assert {:ok, _} = Vault.get({:repo, repo.id}, "kept")
    assert {:error, :not_found, _} = Vault.get(:team, "shared")
  end

  test "a vault another Canopy holds is neither snapshotted nor cleared", %{vault_dir: dir} do
    port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["30"]])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-9", to_string(pid)]) end)
    File.write!(Lock.path(dir), "#{pid} 4001 #{Lock.started_at(to_string(pid))}\n")
    _ = note_fixture(%{slug: "theirs"})
    start_supervised!({Lock, dir: dir, retry_ms: 60_000})

    assert {:error, "another Canopy is using the memory vault" <> _} =
             Reset.snapshot(Path.join(dir, "backup.db"))

    assert {:error, "another Canopy" <> _} = Reset.clear()
    assert File.exists?(Path.join([dir, "team", "theirs.md"]))
  end

  test "with the vault off (no lock of ours), a live holder's lock file still refuses the reset; a stale one doesn't",
       %{vault_dir: dir} do
    port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["30"]])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-9", to_string(pid)]) end)
    File.write!(Lock.path(dir), "#{pid} 4001 #{Lock.started_at(to_string(pid))}\n")
    _ = note_fixture(%{slug: "theirs"})
    refute Vault.read_only?(dir)

    assert {:error, "another Canopy is using the memory vault" <> _} =
             Reset.snapshot(Path.join(dir, "backup.db"))

    assert {:error, "another Canopy" <> _} = Reset.clear()
    assert File.exists?(Path.join([dir, "team", "theirs.md"]))

    # a crashed Canopy's lock (the pid's start time doesn't match) is no holder
    File.write!(Lock.path(dir), "#{pid} 4001 Mon_Jan_1_00:00:00_2001\n")
    assert :ok = Reset.clear()
    refute File.exists?(Path.join([dir, "team", "theirs.md"]))
  end

  test "with the vault off, a lock file that can't be read counts as held, as at boot", %{
    vault_dir: dir
  } do
    File.mkdir_p!(Lock.path(dir))
    _ = note_fixture(%{slug: "unsure"})

    assert Lock.held_elsewhere?(dir)
    assert {:error, "another Canopy" <> _} = Reset.clear()
    assert File.exists?(Path.join([dir, "team", "unsure.md"]))

    File.rmdir!(Lock.path(dir))
    refute Lock.held_elsewhere?(dir)
  end

  test "a symlinked .trash is refused before anything moves", %{vault_dir: dir} do
    outside = Path.join(Path.dirname(dir), "trash-#{System.unique_integer([:positive])}")
    File.mkdir_p!(outside)
    on_exit(fn -> File.rm_rf(outside) end)
    File.ln_s!(outside, Path.join(dir, ".trash"))
    _ = note_fixture(%{slug: "stays"})

    assert {:error, "the memory vault's .trash is a symlink" <> _} =
             Reset.snapshot(Path.join(dir, "backup.db"))

    assert {:error, _} = Reset.clear()
    assert File.exists?(Path.join([dir, "team", "stays.md"]))
    assert File.ls!(outside) == []
  end
end
