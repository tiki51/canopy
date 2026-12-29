defmodule Canopy.Vault.LockTest do
  use Canopy.DataCase, async: false

  alias Canopy.Vault
  alias Canopy.Vault.Lock

  setup :vault

  defp sleeper do
    port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["30"]])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-9", to_string(pid)]) end)
    {port, to_string(pid)}
  end

  test "a live foreign holder makes writes read-only with a warning; a retry frees it", %{
    vault_dir: dir
  } do
    {_port, pid} = sleeper()
    File.write!(Lock.path(dir), "#{pid} 4001 #{Lock.started_at(pid)}\n")

    lock = start_supervised!({Lock, dir: dir, retry_ms: 60_000})
    assert Vault.read_only?(dir)
    assert {:error, :read_only} = Vault.write(:team, "x", %{}, mode: :create)
    assert Enum.any?(Vault.stats().warnings, &(&1 =~ "Another Canopy (pid #{pid}, port 4001)"))

    System.cmd("kill", ["-9", pid])
    send(lock, :retry)
    :sys.get_state(lock)
    refute Vault.read_only?(dir)
    assert {:ok, _} = Vault.write(:team, "x", %{}, mode: :create)
  end

  test "a dead pid's lock, or a reused pid with another start time, is taken over", %{
    vault_dir: dir
  } do
    {_port, pid} = sleeper()
    File.write!(Lock.path(dir), "#{pid} 4001 Mon_Jan_1_00:00:00_2001\n")
    _lock = start_supervised!({Lock, dir: dir})
    refute Vault.read_only?(dir)
    assert File.read!(Lock.path(dir)) =~ System.pid()
  end

  test "an empty or garbage lock file is stale and taken, not a hang", %{vault_dir: dir} do
    for content <- ["", "garbage\n"] do
      File.write!(Lock.path(dir), content)
      start_supervised!({Lock, dir: dir})
      refute Vault.read_only?(dir)
      assert File.read!(Lock.path(dir)) =~ ~r/\A#{System.pid()} /
      stop_supervised!(Lock)
    end
  end

  test "a lock file that can't be removed or written fails closed: read-only, then retried", %{
    vault_dir: dir
  } do
    # a directory where the lock goes: unreadable, and no rm clears it
    File.mkdir_p!(Lock.path(dir))
    lock = start_supervised!({Lock, dir: dir, retry_ms: 60_000})
    assert Vault.read_only?(dir)
    assert {:error, :read_only} = Vault.write(:team, "x", %{}, mode: :create)
    assert Enum.any?(Vault.stats().warnings, &(&1 =~ "couldn't take the vault's lock file"))

    File.rmdir!(Lock.path(dir))
    send(lock, :retry)
    :sys.get_state(lock)
    refute Vault.read_only?(dir)
    stop_supervised!(Lock)

    # a vault folder the lock can't be written in
    File.chmod!(dir, 0o500)
    on_exit(fn -> File.chmod(dir, 0o700) end)
    start_supervised!({Lock, dir: dir})
    assert Vault.read_only?(dir)
    File.chmod!(dir, 0o700)
  end

  test "the lock file only ever appears filled in, and leaves no temp files", %{vault_dir: dir} do
    path = Lock.path(dir)
    me = self()

    # anything that reads it mid-create would see "" here, and take it as stale
    watcher =
      spawn_link(fn ->
        seen =
          Stream.repeatedly(fn ->
            receive do
              :stop -> :stop
            after
              0 -> File.read(path)
            end
          end)
          |> Enum.take_while(&(&1 != :stop))

        send(me, {:seen, seen})
      end)

    for _ <- 1..20 do
      start_supervised!({Lock, dir: dir})
      stop_supervised!(Lock)
    end

    send(watcher, :stop)
    assert_receive {:seen, seen}, 5_000
    refute {:ok, ""} in seen
    assert Enum.any?(seen, &match?({:ok, _}, &1))
    assert Path.wildcard(Path.join(dir, ".canopy.lock.tmp-*"), match_dot: true) == []
  end

  test "the file is removed on stop", %{vault_dir: dir} do
    start_supervised!({Lock, dir: dir})
    assert File.exists?(Lock.path(dir))
    stop_supervised!(Lock)
    refute File.exists?(Lock.path(dir))
  end
end
