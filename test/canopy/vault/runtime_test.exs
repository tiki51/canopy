defmodule Canopy.Vault.RuntimeTest do
  @moduledoc """
  The experimental toggle (`Canopy.Vault.Runtime`): off by default, on
  imports the old memory, off resumes it, on again imports nothing twice.
  Not async: `set_enabled/1` broadcasts on a topic every test shares.
  """
  use Canopy.DataCase, async: false

  import Canopy.Fixtures
  import Canopy.MCPHelpers

  alias Canopy.{Memory, Notes, Vault}

  alias Canopy.MCP.Tools.{
    MemoryGet,
    MemoryNoteWrite,
    MemoryRead,
    MemorySearch,
    MemoryWrite,
    NotesWrite
  }

  alias Canopy.Runtime.Prompts

  setup do
    # a dir of the test's own for the import, with the vault starting off
    %{vault_dir: dir} = vault()
    vault_off()
    Map.put(scenario(), :vault_dir, dir)
  end

  test "it is off by default" do
    assert %Canopy.Settings.Setting{}.memory_vault == false
    refute Vault.enabled?()
  end

  test "on imports the old memory, off resumes it as it was, on again imports only what's new",
       ctx do
    {:ok, _} = Memory.put(ctx.agent.id, "## 2026-10-13\n- The first fact.")
    :ok = Notes.ensure_workspace(ctx.repository.path)
    {:ok, _} = Notes.put(ctx.repository.path, "## 2026-10-13\n- Run tests one at a time.")
    notes_md = File.read!(Notes.shared_path(ctx.repository.path))
    Vault.subscribe_enabled()

    # on: imported, the sources untouched
    assert {:ok, %{memory_vault: true, memory_vault_imported_at: %DateTime{} = first}} =
             Vault.set_enabled(true)

    assert_receive {:memory_vault, true}
    assert Vault.enabled?()
    mine = Vault.list([{:agent, ctx.agent.id}]).notes
    assert Enum.any?(mine, &(&1.title == "The first fact."))
    assert Vault.list([{:repo, ctx.repository.id}]).total > 0
    assert Memory.get(ctx.agent.id) == "## 2026-10-13\n- The first fact."
    assert File.read!(Notes.shared_path(ctx.repository.path)) == notes_md

    # off: the old tools and prompt are back, with the memory as it was
    assert {:ok, %{memory_vault: false}} = Vault.set_enabled(false)
    assert_receive {:memory_vault, false}
    assert {:ok, "## 2026-10-13\n- The first fact."} = call(MemoryRead, %{}, ctx)
    assert {:ok, "memory appended" <> _} = call(MemoryWrite, %{text: "- Learned while off."}, ctx)
    assert {:ok, "notes appended" <> _} = call(NotesWrite, %{text: "- Also while off."}, ctx)
    system = Prompts.system(ctx.agent, ctx.channel, ctx.repository)
    assert system =~ "Learned while off."
    assert system =~ "Also while off."
    refute system =~ "canopy_memory_search"

    # on again: the additions come in, nothing twice, the first import's time kept
    assert {:ok, %{memory_vault_imported_at: ^first}} = Vault.set_enabled(true)
    titles = Enum.map(Vault.list([{:agent, ctx.agent.id}]).notes, & &1.title)
    assert Enum.count(titles, &(&1 == "The first fact.")) == 1
    assert "Learned while off." in titles
    repo_bodies = Enum.map(Vault.list([{:repo, ctx.repository.id}]).notes, & &1.description)
    assert Enum.any?(repo_bodies, &(&1 =~ "Also while off"))
    assert {:ok, %{notes: 0}} = Vault.Migrate.run(ctx.vault_dir, force: true)
  end

  test "off, the vault's own tools say so and are hidden; on, the old ones are hidden instead",
       ctx do
    assert {:error, off} = call(MemorySearch, %{query: "anything"}, ctx)
    assert off =~ "the memory vault is off"
    assert {:error, ^off} = call(MemoryGet, %{note: "x"}, ctx)
    assert {:error, ^off} = call(MemoryNoteWrite, %{note: "x", text: "y"}, ctx)

    assert Canopy.MCP.Server.hidden_memory_tools() ==
             ~w(memory_search memory_get memory_note_write)

    vault_on()
    assert {:ok, _} = call(MemorySearch, %{query: "anything"}, ctx)
    assert {:ok, "created [[x]]" <> _} = call(MemoryNoteWrite, %{note: "x", text: "y"}, ctx)

    assert Canopy.MCP.Server.hidden_memory_tools() ==
             ~w(memory_read memory_write notes_read notes_write)
  end

  test "memory_write shows agents main's description and schema, whichever way the vault is" do
    assert MemoryWrite.__description__() =~ "replace the whole document to prune what is stale."
    refute MemoryWrite.__description__() =~ "note"
    schema = MemoryWrite.input_schema()
    assert schema["required"] == ["text"]
    assert schema["properties"] |> Map.keys() |> Enum.sort() == ~w(canopy_session_id mode text)
  end

  test "enable/0 says what the import did, a failed one included", ctx do
    {:ok, _} = Memory.put(ctx.agent.id, "## 2026-10-13\n- The first fact.")
    assert {:ok, %{memory_vault: true}, {:ok, %{notes: n}}} = Vault.enable()
    assert n > 0
    vault_off()

    # another Canopy holds the vault: on, but nothing imported, and why
    port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["30"]])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-9", to_string(pid)]) end)
    lock = Canopy.Vault.Lock
    File.write!(lock.path(ctx.vault_dir), "#{pid} 4001 #{lock.started_at(to_string(pid))}\n")
    start_supervised!({lock, dir: ctx.vault_dir, retry_ms: 60_000})

    assert {:ok, %{memory_vault: true}, {:error, :read_only}} = Vault.enable()
    assert Vault.enabled?()
  end

  test "CANOPY_MEMORY_VAULT=1 keeps it on" do
    refute Vault.forced?()
    Application.put_env(:canopy, :memory_vault_forced, true)
    on_exit(fn -> Application.delete_env(:canopy, :memory_vault_forced) end)

    assert Vault.forced?()
    assert Vault.enabled?()
    assert {:error, reason} = Vault.set_enabled(false)
    assert reason =~ "CANOPY_MEMORY_VAULT=1"
  end
end
