defmodule Canopy.Vault.Mutex do
  @moduledoc """
  One writer per vault dir at a time, in the caller's own process.

  Every write, folder move, migration, reset step and git commit runs inside
  `run/2`, so nothing races inside Canopy and nothing collides on
  `.git/index.lock`. It runs in the caller, so the Ecto sandbox and
  `$callers` need nothing extra, and two tests with different dirs never wait
  on each other. The lock is released when the holder exits.

  A `:global` lock is not re-entrant: an inner `del_lock` on the same id
  releases the outer one. So the depth is counted per process
  (`{:vault_lock, dir}` in the process dictionary) and only the outermost
  call takes and releases the lock.

  Waiting polls `:global.set_lock/3` with no retries every few
  milliseconds: `:global`'s own retries back off up to 8 s, which a waiter
  would sit out long after the lock was free.
  """

  @poll_ms 5..20

  @doc "Runs `fun` holding the lock for `dir`; returns what `fun` returns."
  def run(dir, fun) when is_binary(dir) and is_function(fun, 0) do
    key = {:vault_lock, dir}

    case Process.get(key, 0) do
      0 ->
        id = {{Canopy.Vault, dir}, self()}
        acquire(id)
        Process.put(key, 1)

        try do
          fun.()
        after
          Process.delete(key)
          :global.del_lock(id, [node()])
        end

      depth ->
        Process.put(key, depth + 1)

        try do
          fun.()
        after
          Process.put(key, depth)
        end
    end
  end

  defp acquire(id) do
    unless :global.set_lock(id, [node()], 0) do
      Process.sleep(Enum.random(@poll_ms))
      acquire(id)
    end
  end

  @doc "True when the calling process holds the lock for `dir`."
  def held?(dir), do: Process.get({:vault_lock, dir}, 0) > 0
end
