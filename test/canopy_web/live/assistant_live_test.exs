defmodule CanopyWeb.AssistantLiveTest do
  use CanopyWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest
  import CanopyWeb.LiveHelpers

  alias Canopy.{Agents, Assistant, Fixtures, Messages, QuestionRequests, Runtime, Timeline}
  alias Canopy.OpenCode.ClientMock, as: OC
  alias CanopyWeb.AssistantLive

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    scenario = Fixtures.scenario()

    # the assistant's turns run on the mocked OpenCode, as the channel tests' agents do
    {:ok, pa} =
      Agents.update(Assistant.agent(), %{engine: "opencode", model_id: nil, effort: nil})

    stub(OC, :mcp_status, fn _dir, _opts -> {:ok, %{"canopy" => %{"status" => "connected"}}} end)

    stub(OC, :add_mcp, fn _dir, _name, _config, _opts ->
      {:ok, %{"canopy" => %{"status" => "connected"}}}
    end)

    stub(OC, :dispose_instance, fn _dir, _opts -> {:ok, true} end)
    stub(OC, :prompt_async, fn _dir, _sid, _body, _opts -> {:ok, ""} end)
    stub(OC, :messages, fn _dir, _sid, _query, _opts -> {:ok, []} end)

    stub(OC, :create_session, fn _dir, _body, _opts ->
      {:ok, %{"id" => "ses_" <> Fixtures.unique_suffix()}}
    end)

    Map.put(scenario, :pa, pa)
  end

  # The window's own LiveView, nested in whichever page is open.
  defp window(view), do: find_live_child(view, "assistant")

  # Threads: a page that asks no engine anything on mount.
  defp open_page(conn, path \\ ~p"/threads") do
    {:ok, view, _html} = live(conn, path)
    {view, window(view)}
  end

  # The window open on `session`, as `open_session` (⌘K, Search) leaves it.
  # (A reload restores it through the socket's connect params, which
  # LiveViewTest doesn't give a nested view; e2e covers that.)
  defp open_on(conn, session) do
    {view, pa} = open_page(conn)
    render_hook(pa, "open_session", %{"id" => session.id})
    {view, pa}
  end

  defp open_window(pa_view) do
    pa_view |> element("#pa-bubble") |> render_click()
    pa_view
  end

  # The channel process has handled what it was sent (the wake after a
  # send), then stops while the test's stubs still answer.
  defp settle(session_id) do
    if pid = Runtime.Supervisor.whereis(session_id), do: :sys.get_state(pid)
    Runtime.stop_channel(session_id)
  end

  defp new_session(ctx) do
    {:ok, session} = Assistant.create_session(repository_id: ctx.repository.id)
    on_exit(fn -> Runtime.stop_channel(session.id) end)
    session
  end

  defp pa_channels do
    import Ecto.Query
    Canopy.Repo.all(from c in Canopy.Channels.Channel, where: c.kind == "pa")
  end

  defp channel_screen(channel) do
    %{
      "screen" => "channel",
      "id" => channel.id,
      "path" => "/channels/#{channel.id}",
      "title" => "#" <> channel.name,
      "extra" => %{"repository_id" => channel.repository_id}
    }
  end

  describe "bubble and window" do
    test "renders closed on every page, and opens and closes", %{conn: conn} do
      {_view, pa} = open_page(conn)

      assert has_element?(pa, "#pa-bubble[aria-expanded=false]")
      refute has_element?(pa, "#pa-window")

      open_window(pa)
      assert has_element?(pa, "#pa-window[role=dialog]")
      assert has_element?(pa, "#pa-title", "New session")
      assert has_element?(pa, "#pa-empty")
      assert has_element?(pa, "#pa-bubble[aria-expanded=true]")

      pa |> element("#pa-close") |> render_click()
      refute has_element?(pa, "#pa-window")
    end

    test "Esc closes the switcher first, then the window", %{conn: conn} do
      {_view, pa} = open_page(conn)
      open_window(pa)
      pa |> element("#pa-title") |> render_click()
      assert has_element?(pa, "#pa-switcher")

      render_hook(pa, "escape", %{})
      refute has_element?(pa, "#pa-switcher")
      assert has_element?(pa, "#pa-window")

      render_hook(pa, "escape", %{})
      refute has_element?(pa, "#pa-window")
    end

    # A click on the title while the switcher is open is a click away from
    # it: the click-away closes it, and the title has nothing to reopen.
    test "the title only opens the switcher; a click away closes it", %{conn: conn} do
      {_view, pa} = open_page(conn)
      open_window(pa)
      pa |> element("#pa-title") |> render_click()
      assert has_element?(pa, "#pa-switcher[phx-click-away=close_switcher]")
      refute has_element?(pa, "#pa-title[phx-click]")

      render_hook(pa, "close_switcher", %{})
      refute has_element?(pa, "#pa-switcher")
      assert has_element?(pa, "#pa-title[phx-click=toggle_switcher]")
    end

    # The window is sticky: a page that rendered `Layouts.app` without it
    # would end its process on navigating there. (Staying alive across a
    # live navigation is an e2e check: LiveViewTest restarts the page.)
    test "every page renders the window", %{conn: conn, channel: channel} do
      stub(OC, :agents, fn _dir, _opts -> {:ok, []} end)
      stub(OC, :providers, fn _opts -> {:ok, %{"providers" => [], "default" => %{}}} end)

      for path <- [
            ~p"/threads",
            ~p"/costs",
            ~p"/files",
            ~p"/search",
            ~p"/repositories",
            ~p"/playbooks",
            ~p"/teams",
            ~p"/agents",
            ~p"/channels/new",
            ~p"/channels/#{channel.id}"
          ] do
        {:ok, view, _html} = live(conn, path)
        assert window(view), "no assistant window on #{path}"
        assert has_element?(window(view), "#pa-bubble"), "no bubble on #{path}"
      end

      Runtime.stop_channel(channel.id)
    end

    test "opening a session shows its history and keeps it for a reload", %{conn: conn} = ctx do
      session = new_session(ctx)
      {:ok, _} = Messages.post_agent_message(session.id, ctx.pa.id, "Here's what I found.")

      {_view, pa} = open_on(conn, session)

      assert has_element?(pa, "#pa-window")
      assert has_element?(pa, "#pa-state[data-open=true]")
      assert has_element?(pa, "#pa-state[data-session='#{session.id}']")
      assert has_element?(pa, "[data-from=pa]", "Here's what I found.")
    end
  end

  describe "screen chip" do
    test "shows what goes with the message, and × drops it", %{conn: conn, channel: channel} do
      {_view, pa} = open_page(conn)
      open_window(pa)

      render_hook(pa, "screen", channel_screen(channel))
      assert has_element?(pa, "#pa-chip", "#" <> channel.name)

      pa |> element("#pa-chip-drop") |> render_click()
      refute has_element?(pa, "#pa-chip")

      # the next screen brings it back
      render_hook(pa, "screen", channel_screen(channel))
      assert has_element?(pa, "#pa-chip")
    end
  end

  describe "sending" do
    test "the first send creates a session, and the reply arrives in it", %{conn: conn} = ctx do
      {_view, pa} = open_page(conn)
      open_window(pa)
      render_hook(pa, "screen", channel_screen(ctx.channel))

      pa |> form("#pa-form", %{"body" => "Summarise this channel"}) |> render_submit()

      assert has_element?(pa, "[data-from=user]", "Summarise this channel")
      [session] = Assistant.list_sessions()
      assert has_element?(pa, "#pa-state[data-session='#{session.id}']")

      # subscribed before the send: the reply renders on the left
      {:ok, _} = Messages.post_agent_message(session.id, ctx.pa.id, "It's quiet today.")
      assert has_element?(pa, "[data-from=pa]", "It's quiet today.")

      # the screen went with the message
      [event] = Timeline.list(session.id, types: ["message"]) |> Enum.take(1)
      assert event.payload["screen"]["id"] == ctx.channel.id
      settle(session.id)
    end

    test "with the chip removed, no screen is sent", %{conn: conn} = ctx do
      {_view, pa} = open_page(conn)
      open_window(pa)
      render_hook(pa, "screen", channel_screen(ctx.channel))
      pa |> element("#pa-chip-drop") |> render_click()

      pa |> form("#pa-form", %{"body" => "hello"}) |> render_submit()

      [session] = Assistant.list_sessions()
      [event | _] = Timeline.list(session.id, types: ["message"])
      refute Map.has_key?(event.payload, "screen")
      # the chip is back for the next message
      assert has_element?(pa, "#pa-chip")
      settle(session.id)
    end

    test "a failed first send keeps its chat, and the retry goes to it", %{conn: conn} = ctx do
      gate = {Canopy.Environment, :resetting}
      :persistent_term.put(gate, true)
      on_exit(fn -> :persistent_term.erase(gate) end)

      {_view, pa} = open_page(conn)
      open_window(pa)
      pa |> form("#pa-form", %{"body" => "hello"}) |> render_submit()
      assert has_element?(pa, "#pa-notice", "Canopy is resetting")

      [%{id: id}] = pa_channels()
      assert has_element?(pa, "#pa-state[data-session='#{id}']")

      :persistent_term.erase(gate)
      pa |> form("#pa-form", %{"body" => "hello again"}) |> render_submit()

      assert [%{id: ^id}] = pa_channels()
      assert has_element?(pa, "[data-from=user]", "hello again")
      # still following it: a reply lands
      {:ok, _} = Messages.post_agent_message(id, ctx.pa.id, "Hi.")
      assert has_element?(pa, "[data-from=pa]", "Hi.")
      settle(id)
    end

    test "with no project at all, says so and sends nothing", %{conn: conn} = ctx do
      Canopy.Repo.delete_all(Canopy.Channels.Channel)
      Canopy.Repo.delete!(ctx.repository)

      {_view, pa} = open_page(conn)
      open_window(pa)
      pa |> form("#pa-form", %{"body" => "hello"}) |> render_submit()

      assert has_element?(pa, "#pa-notice", "Add a project first")
      assert Assistant.list_sessions() == []
    end

    test "a starting prompt sends itself", %{conn: conn} = ctx do
      {_view, pa} = open_page(conn)
      open_window(pa)
      render_hook(pa, "screen", channel_screen(ctx.channel))

      pa |> element("#pa-prompt-0") |> render_click()
      [session] = Assistant.list_sessions()
      assert has_element?(pa, "[data-from=user]", "What's happening in #" <> ctx.channel.name)
      settle(session.id)
    end
  end

  describe "sessions" do
    test "the switcher lists, searches and switches sessions", %{conn: conn} = ctx do
      first = new_session(ctx)
      {:ok, _} = Messages.post_user_message(first.id, ctx.user.id, "rename the reports channels")
      second = new_session(ctx)
      {:ok, _} = Messages.post_user_message(second.id, ctx.user.id, "who is working on billing")

      {_view, pa} = open_page(conn)
      open_window(pa)
      pa |> element("#pa-title") |> render_click()

      assert has_element?(pa, "#pa-session-#{first.id}")
      assert has_element?(pa, "#pa-session-#{second.id}")
      assert has_element?(pa, "#pa-sessions", "Today")

      pa |> form("#pa-switcher-form", %{"q" => "billing"}) |> render_change()
      assert has_element?(pa, "#pa-session-#{second.id}")
      refute has_element?(pa, "#pa-session-#{first.id}")

      pa |> element("#pa-session-#{second.id}") |> render_click()
      refute has_element?(pa, "#pa-switcher")
      assert has_element?(pa, "[data-from=user]", "who is working on billing")

      # only the shown session's timeline renders
      {:ok, _} = Messages.post_agent_message(first.id, ctx.pa.id, "From the other chat")
      refute render(pa) =~ "From the other chat"
    end

    test "the switcher's preview line is plain text, not markdown", %{conn: conn} = ctx do
      session = new_session(ctx)
      {:ok, _} = Messages.post_user_message(session.id, ctx.user.id, "file the csv channel")

      {:ok, _} =
        Messages.post_agent_message(session.id, ctx.pa.id, "Moved #reports-csv to **Reports**.")

      {_view, pa} = open_page(conn)
      open_window(pa)
      pa |> element("#pa-title") |> render_click()

      preview = pa |> element("#pa-session-#{session.id}") |> render()
      assert preview =~ "Moved #reports-csv to Reports."
      refute preview =~ "**"
    end

    test "open_session opens a session, or a new one without an id", %{conn: conn} = ctx do
      session = new_session(ctx)
      {:ok, _} = Messages.post_user_message(session.id, ctx.user.id, "an older question")

      {_view, pa} = open_page(conn)
      render_hook(pa, "open_session", %{"id" => session.id})
      assert has_element?(pa, "[data-from=user]", "an older question")

      render_hook(pa, "open_session", %{})
      assert has_element?(pa, "#pa-empty")
      assert has_element?(pa, "#pa-title", "New session")
    end
  end

  describe "confirm cards and receipts" do
    test "a confirm card answers, and its resolved event replaces the buttons",
         %{conn: conn} = ctx do
      session = new_session(ctx)

      {_view, pa} = open_on(conn, session)

      {:ok, _} =
        Timeline.record(%{
          channel_id: session.id,
          agent_id: ctx.pa.id,
          event_type: "assistant_confirm_requested",
          ref_id: "acf_1",
          payload: %{
            "confirm_id" => "acf_1",
            "action" => "channel_archive",
            "title" => "Archive #reports-pdf?",
            "body" => "Its task is done.",
            "confirm_label" => "Archive",
            "href" => "/channels/#{ctx.channel.id}"
          }
        })

      assert has_element?(pa, "#pa-confirm-acf_1[data-status=pending]", "Archive #reports-pdf?")
      assert has_element?(pa, "#pa-confirm-yes-acf_1", "Archive")
      assert has_element?(pa, "#pa-confirm-no-acf_1", "Cancel")

      {:ok, _} =
        Timeline.record(%{
          channel_id: session.id,
          event_type: "assistant_confirm_resolved",
          ref_id: "acf_1",
          payload: %{
            "confirm_id" => "acf_1",
            "status" => "failed",
            "error" => "It's already archived."
          }
        })

      refute has_element?(pa, "#pa-confirm-yes-acf_1")
      assert has_element?(pa, "#pa-confirm-outcome-acf_1", "It's already archived.")
    end

    test "on reload, a resolved card shows its outcome, not the buttons", ctx do
      {:ok, requested} =
        Timeline.record(%{
          channel_id: new_session(ctx).id,
          event_type: "assistant_confirm_requested",
          ref_id: "acf_2",
          payload: %{"confirm_id" => "acf_2", "title" => "Delete the playbook?"}
        })

      {:ok, resolved} =
        Timeline.record(%{
          channel_id: requested.channel_id,
          event_type: "assistant_confirm_resolved",
          ref_id: "acf_2",
          payload: %{"confirm_id" => "acf_2", "status" => "confirmed", "error" => nil}
        })

      assert [{:confirm, ^requested, %{"status" => "confirmed"}}] =
               AssistantLive.items([requested, resolved])
    end

    test "consecutive changes group into one receipt; a message splits them", ctx do
      session = new_session(ctx)

      change = fn label ->
        {:ok, e} =
          Timeline.record(%{
            channel_id: session.id,
            event_type: "assistant_change",
            payload: %{"label" => label, "href" => "/channels/#{ctx.channel.id}"}
          })

        e
      end

      a = change.("Created section Reports")
      b = change.("Moved #reports-csv to Reports")
      {:ok, message} = Messages.post_agent_message(session.id, ctx.pa.id, "Done.")
      [msg_event] = Timeline.list(session.id, types: ["message"])
      c = change.("Moved #reports-pdf to Reports")

      assert [{:receipt, [^a, ^b]}, {:message, ^msg_event}, {:receipt, [^c]}] =
               AssistantLive.items([a, b, msg_event, c])

      assert msg_event.ref_id == message.id
    end
  end

  describe "keeping up" do
    test "tool phrases: Canopy's and the engines' tools, by any prefix; unknown ones none" do
      assert AssistantLive.tool_phrase("mcp__canopy__message_send") == "writing"
      assert AssistantLive.tool_phrase("canopy_channel_rename") == "renaming a channel"
      assert AssistantLive.tool_phrase("WebSearch") == "searching the web"
      assert AssistantLive.tool_phrase("mcp__other__thing") == nil
    end

    test "a renamed assistant is renamed in the window", %{conn: conn} = ctx do
      {_view, pa} = open_page(conn)
      assert has_element?(pa, "#pa-bubble[aria-label^='Open @#{ctx.pa.name},']")

      {:ok, _} = Agents.update(ctx.pa, %{name: "polly"})
      assert has_element?(pa, "#pa-bubble[aria-label^='Open @polly,']")
    end

    test "a new channel joins the composer's # list while the window is open",
         %{conn: conn} = ctx do
      {_view, pa} = open_page(conn)
      open_window(pa)
      refute render(pa) =~ "fresh-reports"

      Fixtures.channel_fixture(%{repository_id: ctx.repository.id, name: "fresh-reports"})
      assert has_element?(pa, ~s(#pa-form[data-channels*="fresh-reports"]))
    end

    test "\"Allow globally\" is answered, not dropped", %{conn: conn} = ctx do
      session = new_session(ctx)
      agent_session = Fixtures.session_fixture(%{channel: session, agent_id: ctx.pa.id})

      {:ok, request} =
        Canopy.PermissionRequests.record(%{
          channel_id: session.id,
          agent_session_id: agent_session.id,
          opencode_permission_id: "per_" <> Fixtures.unique_suffix(),
          permission: "doom_loop",
          patterns: [],
          status: "pending"
        })

      {_view, pa} = open_on(conn, session)
      assert has_element?(pa, "#permission-#{request.id}")

      # doom_loop can't be allowed globally: before, the press did nothing
      render_hook(pa, "respond_permission", %{"id" => request.id, "reply" => "global"})
      assert has_element?(pa, "#pa-notice", "can't be allowed globally")
      settle(session.id)
    end
  end

  describe "the bubble's badges" do
    test "the activity line follows telemetry and the status", %{conn: conn} = ctx do
      session = new_session(ctx)

      {_view, pa} = open_on(conn, session)

      broadcast_telemetry(session.id, ctx.pa.id, :tool_started, %{
        tool: "canopy_channels_list",
        call_id: "c1",
        input: %{}
      })

      # a plain phrase, never the tool's id
      assert has_element?(pa, "#pa-activity", "@#{ctx.pa.name} is looking through channels")
      refute render(pa) =~ "canopy_channels_list"

      broadcast_status(session.id, ctx.pa.id, :idle)
      refute has_element?(pa, "#pa-activity")

      # anything else on the topic is ignored
      send(pa.pid, {:turn_thread, ctx.pa.id, nil})
      assert has_element?(pa, "#pa-window")
    end

    test "an unread reply while closed shows a count; opening reads it", %{conn: conn} = ctx do
      session = new_session(ctx)
      {_view, pa} = open_page(conn)

      {:ok, _} = Messages.post_agent_message(session.id, ctx.pa.id, "Finished.")
      send(pa.pid, {:assistant, :sessions_changed})
      assert has_element?(pa, "#pa-unread", "1")

      render_hook(pa, "open_session", %{"id" => session.id})
      pa |> element("#pa-close") |> render_click()
      refute has_element?(pa, "#pa-unread")
    end

    test "a held decision lights the amber badge; :held_changed re-reads it",
         %{conn: conn} = ctx do
      {_view, pa} = open_page(conn)
      refute has_element?(pa, "#pa-held")

      {:ok, question} =
        QuestionRequests.record(%{
          channel_id: ctx.channel.id,
          agent_session_id: ctx.session.id,
          opencode_question_id: "que_held",
          questions: [%{"question" => "Comma or semicolon?", "options" => []}],
          status: "pending"
        })

      {:ok, decision} =
        %Canopy.Assistant.Decision{}
        |> Canopy.Assistant.Decision.changeset(%{
          channel_id: ctx.channel.id,
          kind: "question",
          ref_id: question.id,
          ask: "Comma or semicolon?",
          outcome: "held",
          reason: "Not settled by the brief",
          mode: "safe"
        })
        |> Canopy.Repo.insert()

      send(pa.pid, {:assistant, {:decision, decision}})
      assert has_element?(pa, "#pa-held")

      {:ok, _} = QuestionRequests.resolve(question, {:answered, [["Comma"]]}, by: "user")
      # (the resolve also broadcasts :held_changed; sent here so the test
      # doesn't depend on it)
      send(pa.pid, {:assistant, :held_changed})
      refute has_element?(pa, "#pa-held")
    end
  end
end
