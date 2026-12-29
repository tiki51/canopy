defmodule Mix.Tasks.Canopy.Vault.Migrate do
  @shortdoc "Imports old agent memory and NOTES.md files into the memory vault"
  @moduledoc """
  Lists what hasn't been imported into the memory vault yet: each agent's
  old memory and each repository's `.canopy/NOTES.md`, with the notes each
  becomes. Nothing is written unless `--apply` is given.

      mix canopy.vault.migrate           # dry run
      mix canopy.vault.migrate --apply   # import

  `--apply` also turns the vault on (it's experimental and off by default).
  Stop Canopy first: a Canopy running on the same database wouldn't hear of
  it, and would carry on half in each mode, so `--apply` refuses while
  another process has the database open. The same import runs when it's
  turned on in Settings → Memory, and at start-up with
  `CANOPY_VAULT_MIGRATE=1`. It is idempotent: what's imported is marked in
  the vault and skipped next time.
  """

  use Mix.Task

  alias Canopy.Vault.{Location, Migrate}

  @impl true
  def run(args) do
    {opts, _, _} = OptionParser.parse(args, strict: [apply: :boolean])

    # No boot index (its git init, reindex and migration are writes), and for
    # a dry run no lock file either. --apply refuses while another process
    # has the database open, and takes the lock, so another Canopy using this
    # vault makes it refuse too.
    Application.put_env(:canopy, :vault_boot_index, false)
    unless opts[:apply], do: Application.put_env(:canopy, :vault_lock, false)
    # Oban idle (no queues, plugins, stager or leadership): on a shared database
    # (dev, with 4001 up) it would claim due schedule and watch jobs, or run
    # Cron's sweep, then exit mid-job.
    Application.put_env(:canopy, Oban, oban_off(Application.fetch_env!(:canopy, Oban)))
    Mix.Task.run("app.start")

    dir = Location.dir()

    items = Migrate.plan(dir)

    if items == [] do
      Mix.shell().info("Nothing to import into #{dir}.")
    else
      Mix.shell().info("To import into #{dir}:")

      Enum.each(items, fn item ->
        Mix.shell().info(
          "  #{item.label} (#{item.kind}): #{length(Migrate.split(item.source))} notes"
        )
      end)
    end

    cond do
      # turns the vault on (it's experimental, off by default): the lock,
      # then the import
      opts[:apply] ->
        refuse_if_in_use!()

        case Canopy.Vault.Runtime.enable() do
          {:ok, _setting, {:ok, %{notes: n}}} ->
            Mix.shell().info("Imported #{n} notes. The memory vault is on.")

          {:ok, _setting, {:error, :read_only}} ->
            Mix.raise("Another Canopy holds this vault; stop it first.")

          {:ok, _setting, {:error, {:io, reason}}} ->
            Mix.raise("The import failed: #{reason}")

          {:error, reason} ->
            Mix.raise("The memory vault couldn't be turned on: #{inspect(reason)}")
        end

      items != [] ->
        Mix.shell().info("Dry run: nothing written. Run with --apply to import.")

      true ->
        :ok
    end
  end

  # Turning the vault on under a running Canopy would switch its agents to
  # notes with no lock, index or broadcast behind them; it reads the setting
  # from the database on every call, but only its own toggle tells it why.
  defp refuse_if_in_use! do
    database = Canopy.Repo.config()[:database]

    case database_users(database) do
      [] ->
        :ok

      :unknown ->
        Mix.shell().info(
          "Couldn't check whether Canopy is running (no lsof). Stop it before --apply, or turn the vault on in Settings → Memory instead."
        )

      pids ->
        Mix.raise(
          "Canopy is running on #{database} (pid #{Enum.join(pids, ", ")}). Stop it first, or turn the memory vault on in Settings → Memory instead."
        )
    end
  end

  @doc false
  # The other OS processes with the database (or its WAL) open, by lsof:
  # a list of pids, or :unknown without lsof.
  def database_users(database) do
    files = Enum.filter([database, database <> "-wal"], &File.exists?/1)

    case System.find_executable("lsof") do
      nil ->
        :unknown

      _lsof when files == [] ->
        []

      lsof ->
        {out, _status} = System.cmd(lsof, ["-t" | files], stderr_to_stdout: true)
        me = System.pid()

        out
        |> String.split()
        |> Enum.filter(&Regex.match?(~r/\A\d+\z/, &1))
        |> Enum.reject(&(&1 == me))
        |> Enum.uniq()
    end
  rescue
    _ -> :unknown
  end

  @doc false
  # Oban's manual testing mode: jobs can be inserted, none is staged or run.
  def oban_off(config), do: Keyword.put(config, :testing, :manual)
end
