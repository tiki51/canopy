defmodule CanopyWeb.MemoryVaultSwitchLiveTest do
  # The memory vault is experimental and off by default (Settings → Memory).
  # Off, the UI is as it was before the vault; the switch brings it in, and
  # open pages follow. async: false: set_enabled/1 broadcasts to every page.
  use CanopyWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest

  alias Canopy.{Fixtures, Messages, Repo, Runtime, Settings, Vault}
  alias Canopy.Vault.Lock
  alias Canopy.Memory.AgentMemory
  alias Canopy.OpenCode.ClientMock, as: OC

  setup :set_mox_global
  setup :verify_on_exit!
  setup [:vault, :vault_off]

  setup do
    stub(OC, :providers, fn _opts -> {:error, {:transport, %{reason: :econnrefused}}} end)
    on_exit(fn -> Canopy.Vault.Runtime.stop() end)
    :ok
  end

  defp force_on do
    Application.put_env(:canopy, :memory_vault_forced, true)
    on_exit(fn -> Application.delete_env(:canopy, :memory_vault_forced) end)
  end

  defp context(view) do
    view
    |> element("#cmdk")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.attribute("data-context")
    |> hd()
    |> Jason.decode!()
  end

  describe "off (the default)" do
    test "Settings → Memory shows only the switch", %{conn: conn} do
      refute Vault.enabled?()
      {:ok, view, _html} = live(conn, ~p"/settings")

      assert has_element?(view, "#memory-vault")
      refute has_element?(view, "#memory-vault[checked]")
      assert has_element?(view, "label[for=memory-vault]", "Memory vault (experimental)")

      assert has_element?(
               view,
               "#memory-vault-form",
               "Notes become Markdown files you can open in Obsidian, with search and no total size limit. Turning it on imports your current memory and notes; turning it off goes back to them as they were."
             )

      # labelled like the other experimental switches (text-sm, with help)
      assert has_element?(view, ~s(label[for="memory-vault"] span.label.text-sm))

      for id <- ~w(vault-settings vault-dir reveal-vault memory-recall memory-obsidian-links
                   import-memories vault-warnings) do
        refute has_element?(view, "##{id}"), "##{id} shows while the vault is off"
      end
    end

    test "no Memory in the rail or the palette, and cmdk:notes finds nothing", %{conn: conn} do
      _ = note_fixture(%{slug: "release-flow", title: "Release flow"})
      {:ok, view, _html} = live(conn, ~p"/threads")

      refute has_element?(view, "#rail-memory")
      assert context(view)["memory_vault"] == false

      render_hook(view, "cmdk:notes", %{"q" => "release", "seq" => 1})
      assert_reply(view, %{notes: [], seq: 1})
    end

    test "/memory goes to Settings → Memory with a flash", %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/settings#memory-panel", flash: flash}}} =
               live(conn, ~p"/memory?vault=team&note=x")

      assert flash["info"] =~ "The memory vault is off"
    end

    test "Search has no Memory tab, and All leaves notes out", %{conn: conn} do
      _ = note_fixture(%{slug: "zebra", title: "Zebrafish note", body: "The zebrafish worker."})
      {:ok, view, _html} = live(conn, ~p"/search?q=zebrafish")

      refute has_element?(view, "#search-tab-memory")
      assert has_element?(view, "#search-count-all", "0")
      refute has_element?(view, ".search-result", "Zebrafish note")
      assert has_element?(view, ~s(#search-input[placeholder="Search messages, turns and files"]))

      # ?kind=memory is dropped, as any unknown kind is
      {:ok, view, _html} = live(conn, ~p"/search?q=zebrafish&kind=memory")
      assert has_element?(view, ~s(#search-tab-all[aria-current="page"]))
      refute has_element?(view, ".search-result", "Zebrafish note")
    end

    test "[[note]] in a message stays text", %{conn: conn} do
      %{channel: channel, agent: agent} = Fixtures.scenario()

      stub(OC, :mcp_status, fn _dir, _opts -> {:ok, %{"canopy" => %{"status" => "connected"}}} end)

      stub(OC, :messages, fn _dir, _sid, _query, _opts -> {:ok, []} end)
      on_exit(fn -> Runtime.stop_channel(channel.id) end)
      _ = note_fixture(%{scope: {:agent, agent.id}, slug: "gotchas", title: "My gotchas"})

      {:ok, _} = Messages.post_agent_message(channel.id, agent.id, "See [[gotchas]] first.")
      {:ok, view, _html} = live(conn, ~p"/channels/#{channel.id}")

      assert has_element?(view, "#timeline", "See [[gotchas]] first.")
      refute has_element?(view, "#timeline a.note-chip")
      refute has_element?(view, "#timeline span[title^='No note']")
    end
  end

  describe "the switch" do
    test "on imports the old memory and shows the vault; off hides it again", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "keeper"})
      now = DateTime.utc_now()

      Repo.insert!(%AgentMemory{
        agent_id: agent.id,
        body: "## 2026-10-13\n- The seed strings are asserted by smoke-release.sh.\n",
        inserted_at: now,
        updated_at: now
      })

      {:ok, view, _html} = live(conn, ~p"/settings")
      refute has_element?(view, "#rail-memory")

      view |> form("#memory-vault-form", setting: %{memory_vault: "true"}) |> render_change()

      assert Settings.get().memory_vault
      assert has_element?(view, "#memory-vault[checked]")
      assert has_element?(view, "#vault-settings #vault-dir")
      assert has_element?(view, "#memory-recall")
      assert has_element?(view, "#rail-memory")
      assert context(view)["memory_vault"] == true
      refute has_element?(view, "#memory-vault-error")
      # the first turn-on imported the old memory
      assert Vault.list([{:agent, agent.id}]).total > 0

      view |> form("#memory-vault-form", setting: %{memory_vault: "false"}) |> render_change()

      refute Settings.get().memory_vault
      refute has_element?(view, "#memory-vault[checked]")
      refute has_element?(view, "#vault-settings")
      refute has_element?(view, "#rail-memory")
      # the old memory is as it was
      assert Canopy.Memory.get(agent.id) =~ "smoke-release.sh"
    end

    test "it shows the vault's real state: forced on is checked and can't be flipped",
         %{conn: conn} do
      force_on()
      refute Settings.get().memory_vault

      {:ok, view, _html} = live(conn, ~p"/settings")
      assert has_element?(view, "#memory-vault[checked][disabled]")
      assert has_element?(view, "#memory-vault-forced code", "CANOPY_MEMORY_VAULT=1")
      assert has_element?(view, "#vault-settings")
      refute has_element?(view, "#memory-vault-turning-on")
    end

    test "a refused flip puts the box back, and the forced line says why (once)",
         %{conn: conn} do
      vault_on()
      {:ok, view, _html} = live(conn, ~p"/settings")
      assert has_element?(view, ~s(#memory-vault[checked][data-attempt="0"]))

      # forced after the page drew an enabled box: unchecking it is refused
      force_on()
      view |> form("#memory-vault-form", setting: %{memory_vault: "false"}) |> render_change()

      assert has_element?(view, "#memory-vault-forced .hero-lock-closed")
      assert has_element?(view, "#memory-vault-forced code", "CANOPY_MEMORY_VAULT=1")
      refute has_element?(view, "#memory-vault-error")
      # still checked, and patched (data-attempt moved), so the browser's
      # unchecked box is put back rather than left as clicked
      assert has_element?(view, ~s(#memory-vault[checked][disabled][data-attempt="1"]))
      assert has_element?(view, "#vault-settings")
    end

    test "an import that fails while turning on is said beside the switch", %{
      conn: conn,
      vault_dir: dir
    } do
      agent = Fixtures.agent_fixture(%{name: "stranded"})
      {:ok, _} = Canopy.Memory.put(agent.id, "## 2026-10-13\n- Kept.")

      # another live Canopy holds the vault folder, so the import is refused
      port = Port.open({:spawn_executable, "/bin/sleep"}, [:binary, args: ["30"]])
      {:os_pid, pid} = Port.info(port, :os_pid)
      on_exit(fn -> System.cmd("kill", ["-9", to_string(pid)]) end)
      File.write!(Lock.path(dir), "#{pid} 4001 #{Lock.started_at(to_string(pid))}\n")
      # the lock is off in tests; this one finds the foreign lock and goes read-only
      start_supervised!({Lock, dir: dir, retry_ms: 60_000})

      {:ok, view, _html} = live(conn, ~p"/settings")
      view |> form("#memory-vault-form", setting: %{memory_vault: "true"}) |> render_change()

      assert Vault.enabled?()
      assert has_element?(view, "#memory-vault[checked]")
      assert has_element?(view, "#memory-vault-error[role=alert]")
      error = render(element(view, "#memory-vault-error"))
      assert error =~ "wasn&#39;t imported: another Canopy is using the vault folder"
      assert error =~ "retries the import"
      assert Vault.list([{:agent, agent.id}]).total == 0

      # the Import button can only fail while the other Canopy holds the vault
      assert has_element?(
               view,
               ~s(#import-memories[disabled][title="Another Canopy is using this vault"])
             )
    end

    test "turning on says so while the first import runs", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/settings")

      assert has_element?(
               view,
               ~s(#memory-vault-form[class*="phx-change-loading:pointer-events-none"])
             )

      assert has_element?(view, "#memory-vault-turning-on.hidden", "Turning on…")
      assert has_element?(view, ~s(#memory-vault-turning-on[class*="phx-change-loading:block"]))

      view |> form("#memory-vault-form", setting: %{memory_vault: "true"}) |> render_change()
      refute has_element?(view, "#memory-vault-turning-on")
    end

    test "open pages follow it: the rail, Search's tab, and /memory itself", %{conn: conn} do
      _ = note_fixture(%{slug: "zebra", title: "Zebrafish note", body: "The zebrafish worker."})
      {:ok, search, _html} = live(conn, ~p"/search?q=zebrafish")
      refute has_element?(search, "#search-tab-memory")

      {:ok, _} = Vault.set_enabled(true)
      assert has_element?(search, "#search-tab-memory")
      assert has_element?(search, "#rail-memory")
      assert has_element?(search, ".search-result", "Zebrafish note")

      {:ok, memory, _html} = live(conn, ~p"/memory")
      assert has_element?(memory, "#memory-page")

      search |> element("#search-tab-memory") |> render_click()
      assert_patch(search, "/search?kind=memory&q=zebrafish")

      {:ok, _} = Vault.set_enabled(false)

      # an open Memory tab falls back to All; the Memory page leaves
      assert_patch(search, ~p"/search?q=zebrafish")
      refute has_element?(search, "#search-tab-memory")
      refute has_element?(search, "#rail-memory")
      assert {"/settings#memory-panel", flash} = assert_redirect(memory)
      assert flash["info"] =~ "The memory vault is off"
    end
  end

  describe "a flip with something open" do
    test "Search reads ?kind=memory again when it comes on", %{conn: conn} do
      _ = note_fixture(%{slug: "zebra", title: "Zebrafish note", body: "The zebrafish worker."})
      {:ok, search, _html} = live(conn, ~p"/search?q=zebrafish&kind=memory")
      assert has_element?(search, ~s(#search-tab-all[aria-current="page"]))

      {:ok, _} = Vault.set_enabled(true)
      assert has_element?(search, ~s(#search-tab-memory[aria-current="page"]))
      assert has_element?(search, ".search-result", "Zebrafish note")
    end

    test "an unsaved note stays open with Save off when it goes off; Cancel leaves",
         %{conn: conn} do
      vault_on()
      {:ok, memory, _html} = live(conn, ~p"/memory?new=1")

      memory
      |> form("#note-form", note: %{title: "Draft", body: "Unsaved words."})
      |> render_change()

      {:ok, _} = Vault.set_enabled(false)

      assert has_element?(memory, "#note-form-read-only", "turned off")
      assert has_element?(memory, "#save-note[disabled]")
      assert has_element?(memory, "#note-form textarea", "Unsaved words.")

      # typing keeps Save off; saving does nothing
      memory |> form("#note-form", note: %{body: "Unsaved words, more."}) |> render_change()
      assert has_element?(memory, "#save-note[disabled]")
      memory |> form("#note-form", note: %{body: "Unsaved words, more."}) |> render_submit()
      assert Vault.list([:team]).total == 0

      memory |> element("#cancel-note") |> render_click()
      assert {"/settings#memory-panel", flash} = assert_redirect(memory)
      assert flash["info"] =~ "The memory vault is off"
    end

    test "an open old-memory editor stays when it comes on, with Save off", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "typist"})
      {:ok, _} = Canopy.Memory.put(agent.id, "Old memory.")
      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      view |> element("#edit-memory") |> render_click()

      {:ok, _} = Vault.set_enabled(true)

      assert has_element?(view, "#memory-form #memory-input")
      assert has_element?(view, "#memory-form-stranded", "turned on")
      assert has_element?(view, "#save-memory[disabled]")

      view |> form("#memory-form", memory: "Typed while it flipped.") |> render_submit()
      assert Canopy.Memory.get(agent.id) == "Old memory."

      view |> element("#memory-form button", "Cancel") |> render_click()
      refute has_element?(view, "#memory-form")
      assert has_element?(view, "#agent-memory-open")
    end
  end
end
