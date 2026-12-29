defmodule Canopy.Vault.Lock do
  @moduledoc """
  One Canopy per vault. At boot this takes `<vault>/.canopy.lock` (the OS
  pid, the port, and the pid's start time) and holds it for the node's
  lifetime. When another live Canopy holds it, this node is read-only:
  writes return `{:error, :read_only}`, migration and outside commits are
  skipped, and `warning/1` says why. Reads are unaffected.

  A lock is live only when its pid is running *and* that process started
  when the file says, so a reused pid after a crash never counts. While
  read-only, the lock is tried again every minute, so the other Canopy
  stopping frees this one without a restart. A lock file that can't be
  settled (unreadable, can't be written, still contended after a few tries)
  is treated the same way: read-only, retried.

  Off in tests (`config :canopy, :vault_lock, false`).
  """

  use GenServer

  require Logger

  @file_name ".canopy.lock"
  @key {__MODULE__, :read_only}

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  The read-only warning for `dir`, or nil when writes may go ahead (no lock
  process, another dir, or the lock is ours).
  """
  def warning(dir) do
    case :persistent_term.get(@key, nil) do
      {^dir, text} -> text
      _ -> nil
    end
  end

  @doc "True when another Canopy holds `dir`."
  def read_only?(dir), do: warning(dir) != nil

  @doc """
  True when another live Canopy holds `dir`'s lock file, read now: for when
  this one holds no lock (the vault is off) and is about to change the vault
  anyway (a Settings reset). A lock file that can't be read (a directory,
  no permission) counts as held, as it does at boot (`take/2`).
  """
  def held_elsewhere?(dir) do
    me = System.pid()

    case read(path(dir)) do
      {:ok, %{pid: ^me}, _text} -> false
      {:ok, other, _text} -> live?(other)
      {:error, _reason} -> true
      _none_or_garbage -> false
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)
    dir = Keyword.get_lazy(opts, :dir, &Canopy.Vault.Location.configured/0)
    retry = Keyword.get(opts, :retry_ms, 60_000)
    state = %{dir: dir, retry: retry, held?: false}
    {:ok, acquire(state)}
  end

  @impl true
  def handle_info(:retry, state), do: {:noreply, acquire(state)}

  # `System.cmd` ports exit while exits are trapped
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{held?: true, dir: dir}) do
    File.rm(path(dir))
    :persistent_term.erase(@key)
  end

  def terminate(_reason, _state), do: :persistent_term.erase(@key)

  defp acquire(state) do
    File.mkdir_p(state.dir)

    case take(state.dir) do
      :ok ->
        if :persistent_term.get(@key, nil),
          do: Logger.info("vault #{state.dir} is writable again")

        :persistent_term.erase(@key)
        # Settings and the Memory page re-read stats on any reindex
        Canopy.Vault.broadcast(state.dir, {:vault, :reindexed, %{changed: []}})
        %{state | held?: true}

      {:held, other} ->
        text = held_text(other)
        if :persistent_term.get(@key, nil) == nil, do: Logger.warning(text)
        :persistent_term.put(@key, {state.dir, text})
        Process.send_after(self(), :retry, state.retry)
        %{state | held?: false}
    end
  end

  defp held_text({:unsettled, file, reason}) do
    "Canopy couldn't take the vault's lock file #{file} (#{inspect(reason)}), so notes are read-only here. It tries again every minute; if no other Canopy uses this vault, remove that file."
  end

  defp held_text(other) do
    "Another Canopy (pid #{other.pid}, port #{other.port}) is using this vault, so notes are read-only here. Point CANOPY_VAULT_DIR somewhere else or stop the other one."
  end

  # Takes the lock file, replacing a stale or unreadable one; `{:held, info}`
  # when a live process holds it. Fails closed: a lock that can't be settled
  # in a few tries, or written at all, is `{:held, {:unsettled, file, reason}}`
  # (read-only, retried every minute), never taken as it stands.
  defp take(dir, tries \\ 5)

  defp take(dir, 0), do: unsettled(path(dir), :contended)

  defp take(dir, tries) do
    file = path(dir)
    me = System.pid()

    case read(file) do
      {:ok, %{pid: ^me}, _text} ->
        :ok

      {:ok, other, text} ->
        if live?(other), do: {:held, other}, else: replace(file, text, tries)

      # empty or garbage: the file only ever appears filled in (`create/2`),
      # so this is a crash or a hand edit
      {:garbage, text} ->
        replace(file, text, tries)

      # a directory, no permission: nothing here can safely remove it
      {:error, reason} ->
        unsettled(file, reason)

      :none ->
        create(file, tries)
    end
  end

  # Moves the stale lock aside, and removes it only if it is still the one
  # read: a starter that replaced it in the meantime keeps its lock.
  defp replace(file, stale, tries) do
    aside = temp(file)

    case File.rename(file, aside) do
      :ok ->
        case File.read(aside) do
          {:ok, ^stale} ->
            File.rm(aside)
            create(file, tries)

          _ ->
            File.ln(aside, file)
            File.rm(aside)
            take(Path.dirname(file), tries - 1)
        end

      {:error, :enoent} ->
        take(Path.dirname(file), tries - 1)

      {:error, reason} ->
        unsettled(file, reason)
    end
  end

  # The lock appears with its line already in it: written to a temp file,
  # then hard-linked into place (which fails if the lock exists).
  defp create(file, tries) do
    port = get_in(Application.get_env(:canopy, CanopyWeb.Endpoint, []), [:http, :port]) || ""
    line = "#{System.pid()} #{port} #{started_at(System.pid())}\n"
    tmp = temp(file)

    result =
      with :ok <- File.write(tmp, line, [:write, :exclusive]) do
        case File.ln(tmp, file) do
          # no hard links on this filesystem (exFAT, some network mounts)
          {:error, reason} when reason in [:enotsup, :eperm, :exdev] ->
            File.write(file, line, [:write, :exclusive])

          other ->
            other
        end
      end

    File.rm(tmp)

    case result do
      # a starter that read the old stale lock may still replace ours: the
      # one whose line isn't there afterwards lost, and looks again
      :ok -> if File.read(file) == {:ok, line}, do: :ok, else: take(Path.dirname(file), tries - 1)
      # someone took it between the read and the link
      {:error, :eexist} -> take(Path.dirname(file), tries - 1)
      {:error, reason} -> unsettled(file, reason)
    end
  end

  defp unsettled(file, reason), do: {:held, {:unsettled, file, reason}}

  # matches the vault's .gitignore `.*.tmp-*`
  defp temp(file), do: "#{file}.tmp-#{System.pid()}-#{System.unique_integer([:positive])}"

  defp read(file) do
    case File.read(file) do
      {:ok, text} ->
        case String.split(String.trim(text), " ", parts: 3) do
          [pid, port, started] -> {:ok, %{pid: pid, port: port, started: started}, text}
          _ -> {:garbage, text}
        end

      {:error, :enoent} ->
        :none

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp live?(%{pid: pid, started: started}) do
    Regex.match?(~r/\A\d+\z/, pid) and started != "" and started_at(pid) == started
  end

  @doc false
  # When the OS process started, as `ps` prints it ("" when it isn't running).
  def started_at(pid) do
    case System.cmd("ps", ["-o", "lstart=", "-p", pid], stderr_to_stdout: true) do
      {out, 0} -> out |> String.trim() |> String.replace(~r/\s+/, "_")
      _ -> ""
    end
  rescue
    _ -> ""
  end

  @doc false
  def path(dir), do: Path.join(dir, @file_name)
end
