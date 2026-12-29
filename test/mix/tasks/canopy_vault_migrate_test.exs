defmodule Mix.Tasks.Canopy.Vault.MigrateTest do
  use Canopy.DataCase

  import Canopy.Fixtures

  alias Canopy.Memory.AgentMemory
  alias Canopy.Vault

  setup :vault

  setup do
    Mix.shell(Mix.Shell.Process)
    oban = Application.fetch_env!(:canopy, Oban)

    on_exit(fn ->
      Mix.shell(Mix.Shell.IO)
      Application.put_env(:canopy, Oban, oban)
    end)
  end

  test "starts Oban idle: no queues, plugins or stager to touch a shared database's jobs" do
    # what config.exs gives dev and the release
    Application.put_env(:canopy, Oban,
      engine: Oban.Engines.Lite,
      repo: Repo,
      queues: [schedules: 3, watches: 1],
      plugins: [{Oban.Cron, crontab: [{"* * * * *", Canopy.Watches.SweepWorker}]}]
    )

    Mix.Tasks.Canopy.Vault.Migrate.run([])
    config = Oban.Config.new(Application.fetch_env!(:canopy, Oban))
    assert config.queues == []
    assert config.plugins == []
    assert config.stager == false
    assert config.peer == {Oban.Peers.Isolated, [leader?: false]}
  end

  test "a dry run lists what's left and writes nothing; --apply imports it and turns the vault on" do
    {:ok, _} = Vault.set_enabled(false)
    agent = agent_fixture(%{name: "mover"})
    now = DateTime.utc_now()

    Repo.insert!(%AgentMemory{
      agent_id: agent.id,
      body: "## Release flow\nTag, then publish.\n",
      inserted_at: now,
      updated_at: now
    })

    # a repository not yet given a vault folder keeps none through a dry run
    repo = repository_fixture()
    File.mkdir_p!(Path.join(repo.path, ".canopy"))
    File.write!(Path.join([repo.path, ".canopy", "NOTES.md"]), "- Run tests one at a time.\n")

    Repo.update_all(from(r in Canopy.Repositories.Repository, where: r.id == ^repo.id),
      set: [vault_folder: nil]
    )

    Mix.Tasks.Canopy.Vault.Migrate.run([])
    assert_received {:mix_shell, :info, ["  @mover (memory): " <> _]}
    assert_received {:mix_shell, :info, ["Dry run: nothing written. Run with --apply to import."]}
    assert Vault.list([{:agent, agent.id}]).total == 0
    assert Canopy.Repositories.get!(repo.id).vault_folder == nil
    assert Vault.stats().pending_import?

    Mix.Tasks.Canopy.Vault.Migrate.run(["--apply"])
    assert_received {:mix_shell, :info, ["Imported " <> _]}
    assert Vault.enabled?()
    assert Vault.list([{:agent, agent.id}]).total > 0
    assert is_binary(Canopy.Repositories.get!(repo.id).vault_folder)
    assert Vault.list([{:repo, repo.id}]).total > 0

    Mix.Tasks.Canopy.Vault.Migrate.run([])
    assert_received {:mix_shell, :info, ["Nothing to import into " <> _]}
    refute Vault.stats().pending_import?
  end

  test "--apply refuses while another process has the database open, and leaves the vault off" do
    {:ok, _} = Vault.set_enabled(false)
    database = Repo.config()[:database]
    # a stand-in for a running Canopy: tail -f holds the file open
    port = Port.open({:spawn_executable, System.find_executable("tail")}, args: ["-f", database])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-9", to_string(pid)]) end)

    assert_eventually(fn ->
      to_string(pid) in Mix.Tasks.Canopy.Vault.Migrate.database_users(database)
    end)

    assert_raise Mix.Error, ~r/Canopy is running on .* Stop it first/, fn ->
      Mix.Tasks.Canopy.Vault.Migrate.run(["--apply"])
    end

    refute Vault.enabled?()
  end

  defp assert_eventually(fun, tries \\ 50) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("never became true")
      true -> Process.sleep(20) && assert_eventually(fun, tries - 1)
    end
  end
end
