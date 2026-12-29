defmodule Canopy.Vault.Runtime do
  @moduledoc """
  The memory vault is experimental and off by default (`memory_vault` on the
  settings row). Off, Canopy works as it did before the vault: each agent's
  memory is one document (`Canopy.Memory`), each repository's notes are
  `.canopy/NOTES.md` (`Canopy.Notes`), and the vault does no work at all.

  On, this supervisor runs the vault's background work: the lock that keeps
  one Canopy per vault folder (`Canopy.Vault.Lock`) and the boot index (git,
  a reindex). The first time it's turned on, the old memory and NOTES.md
  files are imported (`Canopy.Vault.Migrate`); they're copied, not moved, so
  turning it off again resumes them as they were.

  `CANOPY_MEMORY_VAULT=1` (`config :canopy, :memory_vault_forced`) keeps it on
  whatever the setting says, for e2e runs. `CANOPY_VAULT_MIGRATE=1` turns it
  on at boot and imports whatever hasn't been imported yet.
  """

  use DynamicSupervisor

  require Logger

  alias Canopy.Repo
  alias Canopy.Settings
  alias Canopy.Vault.{Indexer, Location, Lock, Migrate}

  @topic "vault:enabled"

  def start_link(opts \\ []), do: DynamicSupervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts), do: DynamicSupervisor.init(strategy: :one_for_one)

  @doc "Whether the vault is on."
  def enabled?, do: forced?() or Settings.get().memory_vault == true

  @doc "Whether `CANOPY_MEMORY_VAULT=1` keeps the vault on, whatever the setting says."
  def forced?, do: Application.get_env(:canopy, :memory_vault_forced, false) == true

  @doc """
  Subscribes to `{:memory_vault, enabled?}`, sent when the vault is turned on
  or off (after every session's stored memory blocks are dropped).
  """
  def subscribe, do: Phoenix.PubSub.subscribe(Canopy.PubSub, @topic)

  @doc """
  Turns the vault on or off. On: the lock and the boot index start, and the
  old memory is imported: all of it the first time, then only what was
  added to it while the vault was off (the markers in the vault keep
  anything from being imported twice). Off: they stop; the old memory and
  NOTES.md, untouched while it was on, take over again.
  """
  def set_enabled(true) do
    case enable() do
      {:ok, setting, _imported} -> {:ok, setting}
      error -> error
    end
  end

  def set_enabled(false), do: :global.trans({__MODULE__, :toggle}, fn -> toggle(false) end)

  @doc """
  `set_enabled(true)`, with what the import did: `{:ok, setting, {:ok,
  %{notes: n}} | {:error, reason}}` (`mix canopy.vault.migrate --apply`).
  """
  def enable, do: :global.trans({__MODULE__, :toggle}, fn -> toggle(true) end)

  defp toggle(false) do
    if forced?() do
      {:error, "CANOPY_MEMORY_VAULT=1 keeps the memory vault on; unset it to turn it off."}
    else
      with {:ok, setting} <- put(memory_vault: false) do
        stop()
        Canopy.AgentSessions.forget_memory_prompts()
        broadcast(false)
        {:ok, setting}
      end
    end
  end

  defp toggle(true) do
    with {:ok, setting} <- put(memory_vault: true) do
      # the lock first: an import into a vault another Canopy holds is refused
      start_lock()
      {setting, imported} = import_now(setting)
      start_index()
      Canopy.AgentSessions.forget_memory_prompts()
      broadcast(true)
      {:ok, setting, imported}
    end
  end

  @doc """
  At boot: with the vault on, starts its work, importing first if it never
  has. `CANOPY_VAULT_MIGRATE=1` turns it on, importing what's pending. Under
  the toggle's lock, so a turn-on from Settings at boot can't run beside it.
  """
  def boot do
    if lock?() or index?(), do: :global.trans({__MODULE__, :toggle}, &boot_locked/0)
    :ok
  rescue
    e -> Logger.error("memory vault boot failed: #{Exception.message(e)}")
  end

  defp boot_locked do
    cond do
      Application.get_env(:canopy, :vault_migrate, false) ->
        toggle(true)

      enabled?() ->
        start_lock()
        setting = Settings.get()
        if is_nil(setting.memory_vault_imported_at), do: import_now(setting)
        start_index()

      true ->
        :ok
    end
  end

  @doc "Stops the vault's work: the lock is released, a running index stops."
  def stop do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(__MODULE__), is_pid(pid) do
      DynamicSupervisor.terminate_child(__MODULE__, pid)
    end

    :ok
  end

  # Every turn-on imports, and a boot with the vault on does only when it
  # has never imported (CANOPY_MEMORY_VAULT=1). A failed import (another
  # Canopy holds the vault) is tried again at the next turn-on or boot.
  defp import_now(setting) do
    case migrate() do
      {:ok, %{notes: n}} = imported ->
        Logger.info("memory vault: imported #{n} notes from the old memory")

        case put(memory_vault_imported_at: setting.memory_vault_imported_at || now()) do
          {:ok, setting} -> {setting, imported}
          _ -> {setting, imported}
        end

      {:error, reason} = error ->
        Logger.warning("memory vault: the old memory wasn't imported: #{inspect(reason)}")
        {setting, error}
    end
  end

  # a test that owns no vault dir has nowhere to import to
  defp migrate do
    Migrate.run(Location.writable_dir!(), force: true)
  rescue
    e -> {:error, {:io, Exception.message(e)}}
  end

  defp start_lock do
    if lock?() and not running?(Lock), do: start_child(Lock)
  end

  # git, the reindex and the index's clock, off the caller; once (a second
  # turn-on while the first's is still running starts none)
  defp start_index do
    if index?() and not index_running?() do
      start_child(%{
        id: :vault_boot,
        start: {Task, :start_link, [&Indexer.boot/0]},
        restart: :temporary
      })
    end
  end

  defp start_child(spec) do
    case DynamicSupervisor.start_child(__MODULE__, spec) do
      {:ok, _} -> :ok
      {:error, {:already_started, _}} -> :ok
      error -> Logger.error("memory vault: #{inspect(spec)} didn't start: #{inspect(error)}")
    end
  end

  defp running?(module), do: is_pid(Process.whereis(module))

  defp index_running? do
    DynamicSupervisor.which_children(__MODULE__)
    |> Enum.any?(fn {_, pid, _, modules} -> is_pid(pid) and modules == [Task] end)
  end

  # Off in tests, which give each test its own vault (Canopy.VaultHelpers).
  defp lock?, do: Application.get_env(:canopy, :vault_lock, true)
  defp index?, do: Application.get_env(:canopy, :vault_boot_index, true)

  defp put(changes) do
    Settings.get()
    |> Ecto.Changeset.change(changes)
    |> Repo.update()
  end

  defp broadcast(on?), do: Phoenix.PubSub.broadcast(Canopy.PubSub, @topic, {:memory_vault, on?})

  defp now, do: DateTime.utc_now()
end
