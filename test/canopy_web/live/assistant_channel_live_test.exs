defmodule CanopyWeb.AssistantChannelLiveTest do
  @moduledoc """
  The personal assistant outside its window: channel Details › Assistant
  (the mode and the decision log), the answered-for-you footer in the feed
  and the thread panel, member lists and pickers, Search, ⌘K, and the
  addresses that open the window (`/dm/<pa>`, a session's `/channels/:id`).
  """
  use CanopyWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest

  alias Canopy.{Agents, Assistant, Channels, Fixtures, Messages, Repo, Runtime, Timeline}
  alias Canopy.Assistant.Decision
  alias Canopy.OpenCode.ClientMock, as: OC

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    scenario = Fixtures.scenario()
    pa = Assistant.agent()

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

    on_exit(fn -> Runtime.stop_channel(scenario.channel.id) end)
    Map.put(scenario, :pa, pa)
  end

  defp open(conn, channel), do: live(conn, ~p"/channels/#{channel.id}")
  defp details(view), do: view |> element("#toggle-details") |> render_click()

  defp decision(channel, attrs) do
    %Decision{}
    |> Decision.changeset(
      Map.merge(
        %{
          channel_id: channel.id,
          kind: "question",
          ref_id: "qr_" <> Fixtures.unique_suffix(),
          ask: "CSV delimiter: comma or semicolon?",
          outcome: "answered",
          answer: "Comma",
          reason: "the brief says the file opens in Excel for US customers",
          mode: "safe"
        },
        attrs
      )
    )
    |> Repo.insert!()
  end

  describe "Details › Automation › Assistant" do
    test "reads Off by default; Safe adds @pa, added by you, and records the line",
         %{conn: conn, channel: channel, pa: pa} do
      {:ok, view, _html} = open(conn, channel)
      details(view)

      assert has_element?(view, "#edit-assistant", "Assistant")
      assert has_element?(view, "#pa-mode-value", "Off")

      view |> element("#edit-assistant") |> render_click()
      assert has_element?(view, "#pa-mode-off[checked]")
      assert has_element?(view, "#pa-mode-help", "wait for you")

      view |> form("#pa-mode-form", %{"mode" => "safe"}) |> render_change()

      assert Channels.get!(channel.id).pa_mode == "safe"
      assert has_element?(view, "#pa-mode-value", "Safe · 0 decisions")
      assert has_element?(view, "#pa-mode-safe[checked]")
      assert has_element?(view, "#pa-mode-help", "Never rejects work")
      assert has_element?(view, "#member-#{pa.id}-assistant", "ASSISTANT")
      assert has_element?(view, "#member-#{pa.id}-added-by", "added by you")
      assert render(view) =~ "set the assistant to Safe"
    end

    test "All is amber, with a header chip that opens the row", %{conn: conn, channel: channel} do
      {:ok, _} = Channels.set_pa_mode(channel, "all")
      {:ok, view, _html} = open(conn, channel)

      assert has_element?(view, "#pa-all-chip.rounded-full.bg-warning\\/15", "PA: All")
      refute has_element?(view, "[data-section=assistant].bg-base-200")
      view |> element("#pa-all-chip") |> render_click()
      assert has_element?(view, "#edit-assistant[aria-expanded=true]")
      assert has_element?(view, "#edit-assistant .text-warning", "All")
      # open, the row, its control and its log are one tinted block
      assert has_element?(view, "[data-section=assistant].bg-base-200 #pa-mode-form")
    end

    test "isn't offered in a DM", %{conn: conn, repository: repository} do
      agent = Fixtures.agent_fixture()
      {:ok, dm} = Channels.ensure_dm(repository.id, agent)
      on_exit(fn -> Runtime.stop_channel(dm.id) end)

      {:ok, view, _html} = open(conn, dm)
      details(view)
      refute has_element?(view, "#edit-assistant")
    end

    test "the log lists decisions newest first; Show all loads the rest",
         %{conn: conn, channel: channel, agent: agent} do
      {:ok, _} = Channels.set_pa_mode(channel, "safe")

      for i <- 1..5 do
        decision(channel, %{
          ask: "Ask #{i}",
          asker_agent_id: agent.id,
          inserted_at: DateTime.add(DateTime.utc_now(), i - 10, :minute)
        })
      end

      held =
        decision(channel, %{
          kind: "signoff",
          ask: "Ship with 2 flaky tests skipped?",
          outcome: "held",
          answer: nil,
          reason: "skipping tests isn't a safe call"
        })

      {:ok, view, _html} = open(conn, channel)
      details(view)
      assert has_element?(view, "#pa-mode-value", "Safe · 6 decisions")
      view |> element("#edit-assistant") |> render_click()

      assert has_element?(view, "#pa-decisions li", "Ship with 2 flaky tests skipped?")
      assert has_element?(view, "#pa-decision-#{held.id}[data-outcome=held]", "Left for you")
      assert has_element?(view, "#pa-decision-#{held.id}", "skipping tests isn't a safe call")
      assert view |> element("#pa-decisions") |> render() =~ "@#{agent.name}"
      refute has_element?(view, "#pa-decisions li", "Ask 1")

      view |> element("#pa-decisions-all") |> render_click()
      assert has_element?(view, "#pa-decisions li", "Ask 1")
      refute has_element?(view, "#pa-decisions-all")
    end

    test "a new decision refreshes the count", %{conn: conn, channel: channel} do
      {:ok, _} = Channels.set_pa_mode(channel, "safe")
      {:ok, view, _html} = open(conn, channel)
      details(view)
      assert has_element?(view, "#pa-mode-value", "Safe · 0 decisions")

      d = decision(channel, %{})

      {:ok, _} =
        Timeline.record(%{
          channel_id: channel.id,
          event_type: "assistant_decided",
          ref_id: d.id,
          payload: %{"decision_id" => d.id, "kind" => "question", "outcome" => "answered"}
        })

      assert has_element?(view, "#pa-mode-value", "Safe · 1 decision")
      # the event itself draws nothing in the feed
      refute has_element?(view, "#timeline [id$='#{d.id}']:not([hidden])")
    end

    test "the line names whoever removed the assistant", %{
      conn: conn,
      channel: channel,
      agent: agent
    } do
      {:ok, _} =
        Timeline.record(%{
          channel_id: channel.id,
          event_type: "pa_mode_changed",
          payload: %{"mode" => "off", "by" => agent.id}
        })

      {:ok, view, _html} = open(conn, channel)
      assert render(view) =~ "@#{agent.name} turned the assistant off"
    end
  end

  describe "answered for you" do
    test "under a question the assistant answered, with its reason and the log",
         %{conn: conn, channel: channel, agent: agent, pa: pa} do
      {:ok, _} = Channels.set_pa_mode(channel, "safe")
      d = decision(channel, %{})

      {:ok, event} =
        Timeline.record(%{
          channel_id: channel.id,
          agent_id: agent.id,
          event_type: "question_resolved",
          ref_id: d.ref_id,
          payload: %{
            "status" => "answered",
            "by" => "assistant",
            "answered_by" => pa.id,
            "pa_decision_id" => d.id,
            "pa_reason" => d.reason
          }
        })

      {:ok, view, _html} = open(conn, channel)

      assert render(view) =~ "@#{pa.name} answered @#{agent.name}&#39;s question for you"
      assert has_element?(view, "#answered-#{event.id}", "answered for you")
      assert has_element?(view, "#answered-#{event.id}-reason", d.reason)

      view |> element("#answered-#{event.id}-log") |> render_click()
      assert has_element?(view, "#edit-assistant[aria-expanded=true]")
      assert has_element?(view, "#pa-decision-#{d.id}")
    end

    test "a plain question line has no footer", %{conn: conn, channel: channel, agent: agent} do
      {:ok, event} =
        Timeline.record(%{
          channel_id: channel.id,
          agent_id: agent.id,
          event_type: "question_resolved",
          ref_id: "qr_x",
          payload: %{"status" => "answered", "by" => "user"}
        })

      {:ok, view, _html} = open(conn, channel)
      refute has_element?(view, "#answered-#{event.id}")
    end

    test "under @pa's escalation reply, in the thread panel",
         %{conn: conn, channel: channel, agent: agent, pa: pa} do
      {:ok, _} = Channels.set_pa_mode(channel, "safe")
      {:ok, post} = Messages.post_agent_message(channel.id, agent.id, "Which port, 4100 or 4200?")
      d = decision(channel, %{kind: "escalation", ref_id: post.id})

      {:ok, reply} =
        Messages.thread_reply(post.id, {:agent, pa.id}, "@#{agent.name} 4100, as the brief says.",
          extra_payload: %{
            "by" => "assistant",
            "answered_by" => pa.id,
            "pa_decision_id" => d.id,
            "pa_reason" => "the brief names port 4100",
            "answered_for" => post.id
          }
        )

      {:ok, view, _html} = live(conn, ~p"/channels/#{channel.id}?thread=#{post.id}")

      assert has_element?(view, "#thread-panel [data-answered-footer]", "answered for you")

      assert has_element?(
               view,
               "#thread-panel [data-answered-footer]",
               "the brief names port 4100"
             )

      assert render(view) =~ "?msg=#{post.id}"
      assert reply.thread_id == post.id
    end

    test "on a sign-off line, naming the assistant", %{conn: conn, channel: channel, pa: pa} do
      d = decision(channel, %{kind: "signoff", answer: "Accepted"})

      {:ok, _} =
        Timeline.record(%{
          channel_id: channel.id,
          event_type: "signoff_resolved",
          ref_id: "so_1",
          payload: %{
            "status" => "accepted",
            "title" => "Tech design",
            "by" => "assistant",
            "answered_by" => pa.id,
            "pa_decision_id" => d.id,
            "pa_reason" => "reviewer and test both agreed"
          }
        })

      {:ok, view, _html} = open(conn, channel)
      assert has_element?(view, "#signoff-resolved-so_1", "@#{pa.name} accepted")
      assert has_element?(view, "#signoff-answered-so_1", "answered for you")
    end
  end

  describe "the screen and the feed" do
    test "the PA's messages carry the parrot, not an initial",
         %{conn: conn, channel: channel, pa: pa} do
      {:ok, _} = Channels.add_agent(channel, pa.id, by: "user")
      {:ok, message} = Messages.post_agent_message(channel.id, pa.id, "On it.")
      event = Enum.find(Timeline.list(channel.id, types: ["message"]), &(&1.ref_id == message.id))

      {:ok, view, _html} = open(conn, channel)
      html = view |> element("#evt-#{event.id}") |> render()
      assert html =~ ~s(href="#pa-mark-2")
      refute html =~ ~r{>\s*P\s*</div>}
    end

    test "an open thread adds its root to the channel's screen", %{
      conn: conn,
      channel: channel,
      agent: agent
    } do
      {:ok, post} = Messages.post_agent_message(channel.id, agent.id, "Thread root")

      {:ok, view, _html} = live(conn, ~p"/channels/#{channel.id}?thread=#{post.id}")
      assert_push_event(view, "canopy:screen", %{"extra" => %{"thread_id" => thread_id}})
      assert thread_id == post.id

      # closing it takes the thread off
      render_patch(view, ~p"/channels/#{channel.id}")
      assert_push_event(view, "canopy:screen", %{"screen" => "channel", "extra" => extra})
      refute Map.has_key?(extra, "thread_id")
    end

    test "a ?pa= in the URL isn't carried into later patches", %{conn: conn, channel: channel} do
      {:ok, view, _html} = live(conn, ~p"/channels/#{channel.id}?pa=open")
      refute :sys.get_state(view.pid).socket.assigns.base_params |> Map.has_key?("pa")
    end

    test "Settings tells the assistant which section is on screen", %{conn: conn} do
      stub(OC, :agents, fn _dir, _opts -> {:ok, []} end)
      stub(OC, :providers, fn _opts -> {:ok, %{"providers" => [], "default" => %{}}} end)

      {:ok, view, _html} = live(conn, ~p"/settings")
      assert has_element?(view, "#settings-section-watch")

      render_hook(view, "pa_section", %{"section" => "Codex"})

      assert_push_event(view, "canopy:screen", %{
        "screen" => "settings",
        "title" => "Settings › Codex",
        "extra" => %{"section" => "Codex"}
      })
    end

    test "a mode that can't be saved puts the radio back", %{
      conn: conn,
      repository: repository,
      agent: agent
    } do
      # a DM has no setting: the save fails, as any refused change would
      {:ok, dm} = Channels.ensure_dm(repository.id, agent)
      {:ok, view, _html} = open(conn, dm)

      render_hook(view, "set_pa_mode", %{"mode" => "safe"})
      assert_push_event(view, "canopy:check", %{id: "pa-mode-off"})
      Runtime.stop_channel(dm.id)
    end
  end

  describe "members and pickers" do
    test "the PA is out of the sidebar's agents and the DM picker", %{conn: conn, pa: pa} do
      {:ok, view, _html} = live(conn, ~p"/threads")
      refute has_element?(view, "#sidebar-agent-#{pa.id}")

      view |> element("#sidebar-new-dm") |> render_click()
      refute has_element?(view, "#dm-agent-#{pa.id}")
    end

    test "adding it by hand reads \"@pa (assistant)\" and works", %{
      conn: conn,
      channel: channel,
      pa: pa
    } do
      {:ok, view, _html} = open(conn, channel)
      details(view)
      view |> element("#edit-members") |> render_click()

      assert has_element?(view, "#add-member-select option[value='#{pa.id}']", "(assistant)")
      view |> form("#add-member-form", %{"agent_id" => pa.id}) |> render_submit()

      assert Channels.member?(Channels.get!(channel.id), pa.id)
      assert has_element?(view, "#member-#{pa.id}-added-by", "added by you")
    end

    test "the agents list tags it, and its page has no Deactivate", %{conn: conn, pa: pa} do
      stub(OC, :agents, fn _dir, _opts -> {:ok, []} end)
      stub(OC, :providers, fn _opts -> {:ok, %{"providers" => [], "default" => %{}}} end)

      {:ok, view, _html} = live(conn, ~p"/agents")
      assert has_element?(view, "#agent-#{pa.id}-assistant", "ASSISTANT")

      {:ok, view, _html} = live(conn, ~p"/agents/#{pa.id}")
      refute has_element?(view, "#deactivate-agent-#{pa.id}")
      assert has_element?(view, "button#message-agent-#{pa.id}")
    end

    test "New channel never makes it the owner, even when it sorts first", %{
      conn: conn,
      repository: repository,
      pa: pa
    } do
      zed = Fixtures.agent_fixture(%{name: "zed"})
      owner_select = "#channel-form select[name='channel[owner_agent_id]']"

      # only @pa and @zed are active, so @pa is the first preselected member
      for agent <- Agents.list_active(),
          agent.id not in [pa.id, zed.id],
          do: {:ok, _} = Agents.deactivate(agent)

      {:ok, view, _html} = live(conn, ~p"/channels/new")
      assert has_element?(view, "#member-#{pa.id}[checked]")
      assert has_element?(view, "#{owner_select} option[selected][value='#{zed.id}']")
      refute has_element?(view, "#{owner_select} option[value='#{pa.id}']")

      # @pa ticked first, no owner chosen: the default skips it
      view
      |> form("#channel-form", channel: %{agent_ids: [pa.id, zed.id]})
      |> render_change()

      assert has_element?(view, "#{owner_select} option[selected][value='#{zed.id}']")
      refute has_element?(view, "#{owner_select} option[value='#{pa.id}']")

      view
      |> form("#channel-form",
        channel: %{repository_id: repository.id, name: "with-pa", agent_ids: [pa.id, zed.id]}
      )
      |> render_submit()

      channel = Channels.get_by_name(repository.id, "with-pa")
      assert channel.owner_agent_id == zed.id
      assert Channels.member?(channel, pa.id)

      # @pa alone: no owner to pick, so the form asks for one and makes nothing
      {:ok, view, _html} = live(conn, ~p"/channels/new")

      view
      |> form("#channel-form",
        channel: %{repository_id: repository.id, name: "only-pa", agent_ids: [pa.id]}
      )
      |> render_submit()

      assert has_element?(view, "#channel-form", "pick an owner")
      refute Channels.get_by_name(repository.id, "only-pa")
    end

    test "the team picker leaves it out", %{conn: conn, pa: pa} do
      {:ok, view, _html} = live(conn, ~p"/teams/new")
      refute has_element?(view, "#team-member-#{pa.id}")
    end
  end

  describe "addresses that open the window" do
    test "/dm/<pa> goes back to the page it was on, with ?pa=open", %{conn: conn, pa: pa} do
      conn =
        conn
        |> put_req_header("referer", "http://www.example.com/costs?range=7d")
        |> get(~p"/dm/#{pa.id}")

      assert redirected_to(conn) =~ ~r{^/costs\?}
      assert redirected_to(conn) =~ "pa=open"
      assert redirected_to(conn) =~ "range=7d"
      assert Channels.list_dms() == []
    end

    test "/dm/<pa> never follows another site's referer", %{pa: pa} do
      conn =
        build_conn()
        |> put_req_header("referer", "https://evil.example/steal")
        |> get(~p"/dm/#{pa.id}")

      assert redirected_to(conn) == "/?pa=open"

      conn =
        build_conn()
        |> put_req_header("referer", "http://www.example.com//evil.example/x")
        |> get(~p"/dm/#{pa.id}")

      assert redirected_to(conn) == "/?pa=open"
    end

    test "home passes ?pa= on, and never lands on a session", %{conn: conn, repository: repo} do
      {:ok, session} = Assistant.create_session(repository_id: repo.id)

      conn = get(conn, ~p"/?pa=#{session.id}")
      path = redirected_to(conn)
      refute path =~ "/channels/#{session.id}"
      assert path =~ "pa=#{session.id}"
    end

    test "a session's own address redirects to the window", %{conn: conn, repository: repo} do
      {:ok, session} = Assistant.create_session(repository_id: repo.id)

      assert {:error, {:redirect, %{to: to}}} = live(conn, ~p"/channels/#{session.id}")
      assert to == "/?pa=#{session.id}"
    end
  end

  describe "Search and ⌘K" do
    setup %{repository: repo, user: user} do
      {:ok, session} = Assistant.create_session(repository_id: repo.id)
      {:ok, _} = Messages.post_user_message(session.id, user.id, "which channels mention stripe")
      %{session: session}
    end

    test "a chat result opens the window instead of a channel", %{conn: conn, session: session} do
      {:ok, view, _html} = live(conn, ~p"/search?q=stripe")

      html = view |> element("button.search-result") |> render()
      assert html =~ "canopy:pa-open"
      assert html =~ session.id
      # untitled: its first message stands in for the title
      assert html =~ "Assistant · which channels mention stripe"
      refute html =~ "Assistant chat"

      {:ok, _} = Channels.update(session, %{topic: "Stripe channels"})
      {:ok, view, _html} = live(conn, ~p"/search?q=stripe")
      assert view |> element("button.search-result") |> render() =~ "Assistant · Stripe channels"
    end

    test "the channel filter lists the chats as one entry", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/search?q=stripe&channel=assistant")

      assert has_element?(view, "option[value=assistant]", "Assistant chats")
      assert has_element?(view, "button.search-result", "stripe")
    end

    test "cmdk:pa replies with matching sessions and echoes seq", %{conn: conn, session: session} do
      {:ok, view, _html} = live(conn, ~p"/threads")
      id = session.id

      render_hook(view, "cmdk:pa", %{"q" => "stripe", "seq" => 7})
      assert_reply(view, %{seq: 7, sessions: [%{id: ^id}]})

      render_hook(view, "cmdk:pa", %{"q" => "s", "seq" => 8})
      assert_reply(view, %{seq: 8, sessions: []})
    end
  end

  test "Agents.assistant?/1 is what the UI keys on", %{pa: pa, agent: agent} do
    assert Agents.assistant?(pa)
    refute Agents.assistant?(agent)
  end
end
