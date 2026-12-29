defmodule Canopy.Vault.Reset do
  @moduledoc """
  The vault's part of a Settings reset (`Canopy.Environment.Worker`). Agents
  and teams are cleared tables, so their notes go too; repositories are
  kept, so `repos/` stays.

    1. `snapshot/1`, beside the database backup: a copy of the whole vault,
       `.git` included (`cp -c` clones on APFS, plain `cp -R` elsewhere). A
       failed snapshot aborts the reset, as a failed backup does.
    2. `clear/0`, after the tables are cleared: `agents/` and `team/` move to
       `.trash/reset-<time>/`, git records it, and the index is rebuilt.
  """

  require Logger

  alias Canopy.Vault
  alias Canopy.Vault.{Git, Indexer, Location, Mutex}

  @doc """
  Copies the vault next to the database backup: `:ok` or `{:error, reason}`.
  Also refuses, before anything is cleared, a vault `clear/0` couldn't
  clear: one another Canopy holds, or one whose `.trash` is a symlink.
  """
  def snapshot(backup_path) do
    dir = Location.dir()

    with true <- File.dir?(dir),
         :ok <- clearable(dir) do
      target = Path.rootname(backup_path, ".db") <> ".vault"

      Mutex.run(dir, fn ->
        case cp(["-c", "-R", dir, target]) do
          :ok ->
            :ok

          _clone_failed ->
            File.rm_rf(target)

            case cp(["-R", dir, target]) do
              :ok -> :ok
              {:error, reason} -> {:error, "the vault couldn't be copied (#{reason})"}
            end
        end
      end)
    else
      false -> :ok
      {:error, _} = error -> error
    end
  end

  defp clearable(dir) do
    cond do
      # with the vault off this Canopy holds no lock, so the file is read
      Vault.read_only?(dir) or Canopy.Vault.Lock.held_elsewhere?(dir) ->
        {:error, "another Canopy is using the memory vault, so its notes can't be reset here"}

      Canopy.Vault.Write.trash_dir(dir) != :ok ->
        {:error, "the memory vault's .trash is a symlink; make it a plain folder first"}

      true ->
        :ok
    end
  end

  defp cp(args) do
    bin = Application.get_env(:canopy, :vault_cp_bin, "cp")

    case System.cmd(bin, args, stderr_to_stdout: true) do
      {_, 0} -> :ok
      {out, _} -> {:error, String.trim(out)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc """
  Moves agents' and the team's notes to the vault's trash, then reindexes:
  `:ok` or `{:error, reason}`, for the reset to report.
  """
  def clear do
    dir = Location.dir()

    with true <- File.dir?(dir),
         :ok <- clearable(dir) do
      Mutex.run(dir, fn ->
        stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d-%H%M%S")
        trash = Path.join([dir, ".trash", "reset-#{stamp}"])

        for folder <- ~w(agents team), File.dir?(Path.join(dir, folder)) do
          File.mkdir_p!(trash)
          File.rename!(Path.join(dir, folder), Path.join(trash, folder))
        end

        Git.commit_all(dir, "reset: agents' and team notes moved to .trash/reset-#{stamp}/")
        Indexer.reindex_all(dir)
        Vault.broadcast(dir, {:vault, :reindexed, %{changed: []}})
      end)

      :ok
    else
      false -> :ok
      {:error, _} = error -> error
    end
  rescue
    e ->
      Logger.error("vault reset failed: #{Exception.message(e)}")
      {:error, "the memory vault's notes couldn't be moved aside (#{Exception.message(e)})"}
  end
end
