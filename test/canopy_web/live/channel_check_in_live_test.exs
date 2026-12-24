defmodule CanopyWeb.ChannelCheckInLiveTest do
  # The header's Check in button, driven through the real runtime with the
  # OpenCode client mocked, as channel_live_test.exs does.
  use CanopyWeb.ConnCase, async: false

  import Ecto.Query
  import Mox
  import Phoenix.LiveViewTest

  alias Canopy.{Agents, Channels, EnginePauses, Fixtures, Messages, Repo, Runtime, Settings}
  alias Canopy.Timeline
  alias Canopy.Channels.ChannelAgent
  alias Canopy.OpenCode.ClientMock, as: OC
  alias CanopyWeb.ChannelLive

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    reviewer = Fixtures.agent_fixture(%{name: "database#{Fixtures.unique_suffix()}"})
    scenario = Fixtures.scenario(members: [reviewer])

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
    Map.merge(scenario, %{reviewer: reviewer})
  end

  defp conn_of(%{conn: conn}), do: conn
  defp open(conn, channel), do: live(conn, ~p"/channels/#{channel.id}")

  # {:check_in, true} is sent from the server's handle_continue, after the
  # press returns: once the server has handled its mailbox, the broadcast is
  # on its way to the view and the next render sees it.
  defp settle(channel) do
    if pid = Runtime.Supervisor.whereis(channel.id), do: :sys.get_state(pid)
    :ok
  end

  defp press(view, channel) do
    view |> element("#check-in") |> render_click()
    settle(channel)
    render(view)
  end

  defp details(view), do: view |> element("#toggle-details") |> render_click()

  # Stands in for a channel's server whose call times out: it takes the
  # channel's name and exits on the first call, as a timed-out call does.
  defp unanswering_server(channel_id) do
    test = self()

    spawn(fn ->
      take_name(channel_id)
      send(test, :named)

      receive do
        {:"$gen_call", _from, _request} -> exit(:timeout)
      end
    end)

    assert_receive :named
  end

  # the stopped server's name is freed just after it exits
  defp take_name(channel_id) do
    case Registry.register(Canopy.Runtime.ChannelRegistry, channel_id, nil) do
      {:ok, _} ->
        :ok

      {:error, {:already_registered, _}} ->
        Process.sleep(5)
        take_name(channel_id)
    end
  end

  defp lines(html, name), do: length(Regex.scan(~r/You asked @#{name} to check in/, html))

  describe "the button" do
    test "idle: named, labelled and pressable, with the owner in its title", ctx do
      {:ok, view, _html} = open(conn_of(ctx), ctx.channel)

      assert has_element?(view, ~s(#check-in[aria-label="Check in"][aria-busy=false]))
      assert has_element?(view, "#check-in .hero-signal-mini")
      assert has_element?(view, "#check-in [data-hdr-label]", "Check in")
      refute has_element?(view, "#check-in[disabled]")

      assert has_element?(
               view,
               ~s(#check-in[title="Ask #{ctx.agent.name} where things stand and to unstick what's stuck"])
             )
    end

    test "a press records the line and the spinner follows the runtime", ctx do
      %{channel: channel, agent: agent} = ctx
      {:ok, view, _html} = open(conn_of(ctx), channel)

      html = press(view, channel)
      assert lines(html, agent.name) == 1
      refute html =~ "Check-in queued"
      assert has_element?(view, "#check-in[aria-busy=true] .hero-arrow-path-mini.animate-spin")
      assert has_element?(view, ~s(#check-in[title="#{agent.name} is checking in…"]))
      # still pressable while it spins
      refute has_element?(view, "#check-in[disabled]")
      assert Runtime.check_in_pending?(channel.id)
    end

    test "a second press while pending flashes and records no second line", ctx do
      %{channel: channel, agent: agent} = ctx
      {:ok, view, _html} = open(conn_of(ctx), channel)

      press(view, channel)
      html = press(view, channel)

      assert has_element?(view, "#flash-info", "A check-in is already on its way.")
      assert lines(html, agent.name) == 1
    end

    test "the broadcast alone sets and clears the spinner", ctx do
      {:ok, view, _html} = open(conn_of(ctx), ctx.channel)

      send(view.pid, {:check_in, true})
      assert has_element?(view, "#check-in[aria-busy=true]")

      send(view.pid, {:check_in, false})
      assert has_element?(view, "#check-in[aria-busy=false] .hero-signal-mini")
    end

    test "the spinner waits for the runtime: none while the prompt is still going out", ctx do
      %{channel: channel} = ctx
      test = self()

      stub(OC, :prompt_async, fn _dir, _sid, _body, _opts ->
        send(test, :prompting)

        receive do
          :go -> {:ok, ""}
        after
          5_000 -> {:ok, ""}
        end
      end)

      {:ok, view, _html} = open(conn_of(ctx), channel)
      view |> element("#check-in") |> render_click()

      assert_receive :prompting, 2_000
      assert has_element?(view, "#check-in[aria-busy=false]")

      send(Runtime.Supervisor.whereis(channel.id), :go)
      settle(channel)
      assert has_element?(view, "#check-in[aria-busy=true]")
    end

    test "a prompt that fails after the press leaves the button idle, with the error line",
         ctx do
      %{channel: channel, agent: agent} = ctx
      stub(OC, :prompt_async, fn _dir, _sid, _body, _opts -> {:error, :boom} end)
      {:ok, view, _html} = open(conn_of(ctx), channel)

      html = press(view, channel)

      assert lines(html, agent.name) == 1
      refute has_element?(view, "#flash-info")
      refute has_element?(view, "#flash-error")
      assert has_element?(view, "#check-in[aria-busy=false]")
      assert html =~ "@#{agent.name} hit an error"
      refute Runtime.check_in_pending?(channel.id)
    end
  end

  describe "queued" do
    test "behind the owner's own turn: the flash and the line say its", ctx do
      %{channel: channel, agent: agent, user: user} = ctx
      Timeline.subscribe(channel.id)
      {:ok, view, _html} = open(conn_of(ctx), channel)

      {:ok, _} = Messages.post_user_message(channel.id, user.id, "please look at retries")
      assert_receive {:agent_status, _, :busy}, 2_000

      html = press(view, channel)

      assert has_element?(
               view,
               "#flash-info",
               "Check-in queued: #{agent.name} will check in after its current turn."
             )

      assert html =~ "You asked @#{agent.name} to check in · queued behind its current turn"
      assert has_element?(view, "#check-in[aria-busy=true]")
    end

    test "behind another agent's turn: the flash and the line say the", ctx do
      %{channel: channel, agent: agent, reviewer: reviewer, user: user} = ctx
      {:ok, _} = Settings.update(%{serialize_turns: true})
      Timeline.subscribe(channel.id)
      {:ok, view, _html} = open(conn_of(ctx), channel)

      {:ok, _} =
        Messages.post_user_message(channel.id, user.id, "@#{reviewer.name} check the schema")

      assert_receive {:agent_status, _, :busy}, 2_000

      html = press(view, channel)

      assert has_element?(
               view,
               "#flash-info",
               "Check-in queued: #{agent.name} will check in after the current turn."
             )

      assert html =~ "You asked @#{agent.name} to check in · queued behind the current turn"
    end
  end

  describe "holds" do
    test "after Stop all the title says it lifts the hold, and a press lifts it", ctx do
      %{channel: channel, agent: agent, session: session, user: user} = ctx
      Timeline.subscribe(channel.id)
      {:ok, view, _html} = open(conn_of(ctx), channel)

      {:ok, _} = Messages.post_user_message(channel.id, user.id, "please look at retries")
      assert_receive {:agent_status, _, :busy}, 2_000

      sid = session.engine_session_id
      expect(OC, :abort, fn _dir, ^sid, _opts -> {:ok, true} end)
      view |> element("#stop-all") |> render_click()
      assert has_element?(view, "#paused-bar", "Stopped.")
      assert has_element?(view, ~s{#check-in[title$="(lifts the hold)"]})

      html = press(view, channel)

      refute has_element?(view, "#paused-bar")
      refute has_element?(view, "#flash-info", "queued")
      assert html =~ "You asked @#{agent.name} to check in · lifted the hold"
      refute has_element?(view, ~s{#check-in[title$="(lifts the hold)"]})
    end

    test "a chatter pause also says it lifts the hold, and a press lifts it", ctx do
      %{channel: channel, agent: agent, reviewer: reviewer} = ctx
      {:ok, _} = Settings.update(%{chatter_pause: true, chatter_limit: 1})
      {:ok, view, _html} = open(conn_of(ctx), channel)

      # two counted wakes against a budget of one: the second is held
      Runtime.wake_playbook(channel.id, reviewer.id, "counted", reset: false)
      Runtime.wake_playbook(channel.id, agent.id, "counted", reset: false)
      settle(channel)

      assert Runtime.paused?(channel.id)
      refute Runtime.stopped?(channel.id)
      assert has_element?(view, "#paused-bar", "Paused after")
      assert has_element?(view, ~s{#check-in[title$="(lifts the hold)"]})

      html = press(view, channel)

      refute has_element?(view, "#paused-bar")
      assert html =~ "You asked @#{agent.name} to check in · lifted the hold"
    end
  end

  describe "when it can't check in" do
    test "at the spend limit it is disabled, with the reason in its title", ctx do
      %{channel: channel, agent: agent} = ctx
      {:ok, _} = Channels.set_spend_limit(channel, 1.0)

      {:ok, _} =
        Timeline.record(%{
          channel_id: channel.id,
          agent_id: agent.id,
          event_type: "agent_turn_completed",
          payload: %{"outcome" => "ok", "cost" => 2.0, "tools" => 1, "duration_ms" => 10}
        })

      {:ok, view, _html} = open(conn_of(ctx), channel)

      assert has_element?(
               view,
               ~s(#check-in[disabled][title="At its spend limit. Raise the limit to check in."])
             )
    end

    test "an inactive owner disables it", ctx do
      %{channel: channel, agent: agent} = ctx
      {:ok, _} = Agents.update(agent, %{active: false})
      {:ok, view, _html} = open(conn_of(ctx), channel)

      assert has_element?(
               view,
               ~s(#check-in[disabled][title="#{agent.name} is inactive, so it can't check in."])
             )
    end

    test "a channel with no owner disables it, and Details has no twin", ctx do
      {:ok, _} = Channels.set_owner(ctx.channel, nil)
      {:ok, view, _html} = open(conn_of(ctx), ctx.channel)

      assert has_element?(
               view,
               ~s(#check-in[disabled][title="This channel has no owner to check in."])
             )

      details(view)
      assert has_element?(view, "#owner-badge", "no owner")
      refute has_element?(view, "#details-check-in")
    end

    test "an owner missing from the members leaves it enabled; the server says no owner",
         ctx do
      %{channel: channel, agent: agent} = ctx

      Repo.delete_all(
        from ca in ChannelAgent, where: ca.channel_id == ^channel.id and ca.agent_id == ^agent.id
      )

      {:ok, view, _html} = open(conn_of(ctx), channel)
      refute has_element?(view, "#check-in[disabled]")

      html = press(view, channel)
      assert has_element?(view, "#flash-error", "This channel has no owner to check in.")
      assert lines(html, agent.name) == 0
    end

    test "a stale tab still gets an answer from the server", ctx do
      %{channel: channel, agent: agent} = ctx
      {:ok, view, _html} = open(conn_of(ctx), channel)
      {:ok, _} = Agents.update(agent, %{active: false})

      # the button was rendered enabled before the owner went inactive
      render_click(view, "check_in", %{})
      assert has_element?(view, "#flash-error", "This channel has no owner to check in.")
    end

    test "a channel that doesn't answer in time asks for another press", ctx do
      %{channel: channel, agent: agent} = ctx
      {:ok, view, _html} = open(conn_of(ctx), channel)
      :ok = Runtime.Supervisor.stop_channel(channel.id)
      unanswering_server(channel.id)

      html = view |> element("#check-in") |> render_click()

      assert has_element?(
               view,
               "#flash-error",
               "Couldn't confirm the check-in. Press Check in again; it won't start a second one."
             )

      assert lines(html, agent.name) == 0
    end

    test "the owner's engine paused at its usage limit flashes and records no line", ctx do
      %{channel: channel, agent: agent} = ctx

      {:ok, _} =
        EnginePauses.engage("opencode", %{
          kind: "usage",
          reason: "usage limit",
          detail: "You've hit your limit",
          resets_at: DateTime.add(DateTime.utc_now(), 3600)
        })

      {:ok, view, _html} = open(conn_of(ctx), channel)
      html = press(view, channel)

      assert has_element?(
               view,
               "#flash-error",
               "#{agent.name} is paused at its usage limit. Check in again when it resumes."
             )

      assert lines(html, agent.name) == 0
    end

    test "an archived channel has no button", ctx do
      {:ok, _} = Channels.archive(ctx.channel)
      {:ok, view, _html} = open(conn_of(ctx), ctx.channel)

      assert has_element?(view, "#archived-badge")
      refute has_element?(view, "#check-in")
    end

    test "a press during an environment reset is guarded" do
      assert "check_in" in ChannelLive.runtime_events()
    end
  end

  describe "the twin in Details" do
    test "sits in the Owner row, mirrors the header and checks in", ctx do
      %{channel: channel, agent: agent} = ctx
      {:ok, view, _html} = open(conn_of(ctx), channel)
      details(view)

      assert has_element?(view, "#owner-badge #details-check-in", "· Check in")

      assert has_element?(
               view,
               ~s(#details-check-in[title="Ask #{agent.name} where things stand and to unstick what's stuck"])
             )

      view |> element("#details-check-in") |> render_click()
      settle(channel)
      html = render(view)

      assert lines(html, agent.name) == 1
      assert has_element?(view, "#details-check-in", "· Checking in…")
      refute has_element?(view, "#details-check-in[disabled]")

      view |> element("#details-check-in") |> render_click()
      assert has_element?(view, "#flash-info", "A check-in is already on its way.")
    end

    test "at the spend limit it is disabled, with the header's title", ctx do
      %{channel: channel, agent: agent} = ctx
      {:ok, _} = Channels.set_spend_limit(channel, 1.0)

      {:ok, _} =
        Timeline.record(%{
          channel_id: channel.id,
          agent_id: agent.id,
          event_type: "agent_turn_completed",
          payload: %{"outcome" => "ok", "cost" => 2.0, "tools" => 1, "duration_ms" => 10}
        })

      {:ok, view, _html} = open(conn_of(ctx), channel)
      details(view)

      assert has_element?(
               view,
               ~s(#details-check-in[disabled][title="At its spend limit. Raise the limit to check in."])
             )
    end

    test "an archived channel has none", ctx do
      {:ok, _} = Channels.archive(ctx.channel)
      {:ok, view, _html} = open(conn_of(ctx), ctx.channel)
      details(view)

      assert has_element?(view, "#owner-badge")
      refute has_element?(view, "#details-check-in")
    end
  end

  test "a DM has the button, and the line names its agent", ctx do
    %{agent: agent, repository: repository} = ctx
    {:ok, dm} = Channels.ensure_dm(repository.id, agent)
    on_exit(fn -> Runtime.stop_channel(dm.id) end)
    {:ok, view, _html} = open(conn_of(ctx), dm)

    assert has_element?(view, "#check-in")
    html = press(view, dm)
    assert lines(html, agent.name) == 1
  end
end
