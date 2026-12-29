defmodule CanopyWeb.SettingsMemoryLiveTest do
  use CanopyWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest

  alias Canopy.OpenCode.ClientMock, as: OC
  alias Canopy.{Fixtures, Repo, Settings, Vault}
  alias Canopy.Memory.AgentMemory
  alias Canopy.Vault.Lock

  setup :set_mox_global
  setup :verify_on_exit!
  setup [:vault, :vault_on]

  setup do
    stub(OC, :providers, fn _opts -> {:error, {:transport, %{reason: :econnrefused}}} end)
    :ok
  end

  test "the Memory panel shows the vault, its counts and its warnings", %{conn: conn} do
    agent = Fixtures.agent_fixture(%{name: "keeper"})
    note_fixture(%{scope: {:agent, agent.id}, slug: "a", title: "A", body: "Body."})
    note_fixture(%{slug: "b", title: "B", body: "Body."})

    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#memory-panel")
    assert has_element?(view, ~s(#vault-dir[title="#{Vault.dir()}"]), Vault.dir())
    assert has_element?(view, "#vault-stored", "2 notes")
    assert has_element?(view, "#vault-stored", "agents 1 · team 1")
    assert has_element?(view, ~s(#vault-stored a[href="/memory"]))
    # git is off in tests
    assert has_element?(view, "#vault-no-git", "History is off")

    # the counts follow the vault
    note_fixture(%{slug: "c", title: "C"})
    assert has_element?(view, "#vault-stored", "3 notes")

    for {warning, i} <- Enum.with_index(Vault.stats().warnings) do
      assert has_element?(view, "#vault-warning-#{i}", String.replace(warning, "`", ""))
    end
  end

  test "Reveal in Finder opens the vault folder", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")
    view |> element("#reveal-vault") |> render_click()
    dir = Vault.dir()
    assert_received {:revealed, ^dir}
  end

  test "the two switches save at once", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#memory-recall[checked]")
    assert has_element?(view, "#memory-obsidian-links[checked]")

    # both labels are the same size, and recall says what it does
    for id <- ["memory-recall", "memory-obsidian-links"] do
      assert has_element?(view, ~s(label[for="#{id}"] span.label.text-sm))
    end

    assert has_element?(
             view,
             "#memory-settings-form",
             "Up to 3 matching notes go into the wake prompt; pinned notes are always there."
           )

    view
    |> form("#memory-settings-form", setting: %{memory_recall: "false"})
    |> render_change()

    assert render(view) =~ "Saved."
    refute Settings.get().memory_recall
    assert Settings.get().show_obsidian_links

    view
    |> form("#memory-settings-form", setting: %{show_obsidian_links: "false"})
    |> render_change()

    refute Settings.get().show_obsidian_links

    # with Obsidian links off, the Memory page has none
    note = note_fixture(%{slug: "x", title: "X"})
    {:ok, memory, _html} = live(conn, CanopyWeb.MemoryLive.note_path(note.scope, note.slug))
    refute has_element?(memory, "#open-vault-obsidian")
    refute has_element?(memory, "#note-obsidian")
  end

  test "no Import button while nothing waits to be imported", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/settings")
    refute has_element?(view, "#import-memories")
  end

  test "Import brings old memory into the vault, then the button goes", %{conn: conn} do
    agent = Fixtures.agent_fixture(%{name: "migrant"})
    now = DateTime.utc_now()

    Repo.insert!(%AgentMemory{
      agent_id: agent.id,
      body: "## 2026-10-13\n- The seed strings are asserted by smoke-release.sh.\n",
      inserted_at: now,
      updated_at: now
    })

    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#vault-warnings", "hasn't been imported")
    assert has_element?(view, "#vault-warnings", "use the button below")
    refute has_element?(view, "#vault-warnings", "Settings → Memory")
    # the command and the env var show as code, nothing else does
    assert has_element?(view, "#vault-warnings code", "mix canopy.vault.migrate --apply")
    assert has_element?(view, "#vault-warnings code", "CANOPY_VAULT_MIGRATE=1")
    refute view |> element("#vault-warnings") |> render() =~ "`"
    assert has_element?(view, "#import-memories.btn-primary")

    view |> element("#import-memories") |> render_click()

    assert render(view) =~ ~r/Imported \d+ notes?\./
    refute has_element?(view, "#import-memories")
    assert %{total: total} = Vault.list([{:agent, agent.id}])
    assert total > 0
  end

  test "Import while another Canopy holds the vault says so and imports nothing", %{
    conn: conn,
    vault_dir: dir
  } do
    agent = Fixtures.agent_fixture(%{name: "migrant"})
    now = DateTime.utc_now()

    Repo.insert!(%AgentMemory{
      agent_id: agent.id,
      body: "- Kept.\n",
      inserted_at: now,
      updated_at: now
    })

    port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["30"]])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-9", to_string(pid)]) end)
    File.write!(Lock.path(dir), "#{pid} 4001 #{Lock.started_at(to_string(pid))}\n")
    start_supervised!({Lock, dir: dir, retry_ms: 60_000})

    {:ok, view, _html} = live(conn, ~p"/settings")
    assert render(view) =~ "Another Canopy (pid #{pid}, port 4001)"
    assert has_element?(view, "#import-memories[disabled]")
    # a page drawn before the other Canopy started can still send it
    render_click(view, "import_memories", %{})
    assert has_element?(view, "#flash-error", "read-only")
    assert %{total: 0} = Vault.list([{:agent, agent.id}])
  end

  test "a NOTES.md that grew since its import brings the button back", %{conn: conn} do
    repo = Fixtures.repository_fixture()
    notes_md = Path.join([repo.path, ".canopy", "NOTES.md"])
    File.mkdir_p!(Path.dirname(notes_md))
    File.write!(notes_md, "# Shared notes\n\n## 2026-09-29\n- Only one e2e run at a time.\n")
    assert {:ok, _} = Vault.import_legacy()

    {:ok, view, _html} = live(conn, ~p"/settings")
    refute has_element?(view, "#import-memories")

    File.write!(notes_md, File.read!(notes_md) <> "- Appended later by an agent.\n")
    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#vault-warnings", "has new text since it was imported")
    assert has_element?(view, "#vault-warnings", "use the button below")
    assert has_element?(view, "#vault-warnings code", "mix canopy.vault.migrate --apply")
    view |> element("#import-memories") |> render_click()
    assert render(view) =~ "Imported 1 note."
    refute has_element?(view, "#import-memories")
  end
end
