defmodule CanopyWeb.ChannelCheckInCadenceLiveTest do
  # Check in's cadence caret, its Details twins and its timeline lines, driven
  # through the real runtime with the OpenCode client mocked, as
  # channel_check_in_live_test.exs does. The menu itself is built in the
  # browser (CheckInCadence), so a pick is the event it pushes.
  use CanopyWeb.ConnCase, async: false

  import Ecto.Query
  import Mox
  import Phoenix.LiveViewTest

  alias Canopy.{Agents, Channels, Fixtures, Messages, Repo, Runtime, Tasks, Timeline}
  alias Canopy.CheckIn.Cadence
  alias Canopy.OpenCode.ClientMock, as: OC

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    scenario = Fixtures.scenario()

    stub(OC, :mcp_status, fn _dir, _opts -> {:ok, %{"canopy" => %{"status" => "connected"}}} end)

    stub(OC, :add_mcp, fn _dir, _name, _config, _opts ->
      {:ok, %{"canopy" => %{"status" => "connected"}}}
    end)

    stub(OC, :dispose_instance, fn _dir, _opts -> {:ok, true} end)
    stub(OC, :prompt_async, fn _dir, _sid, _body, _opts -> {:ok, ""} end)
    stub(OC, :messages, fn _dir, _sid, _query, _opts -> {:ok, []} end)
    stub(OC, :abort, fn _dir, _sid, _opts -> {:ok, true} end)

    stub(OC, :create_session, fn _dir, _body, _opts ->
      {:ok, %{"id" => "ses_" <> Fixtures.unique_suffix()}}
    end)

    on_exit(fn -> Runtime.stop_channel(scenario.channel.id) end)
    scenario
  end

  defp open(%{conn: conn}, channel), do: live(conn, ~p"/channels/#{channel.id}")

  defp settle(channel) do
    if pid = Runtime.Supervisor.whereis(channel.id), do: :sys.get_state(pid)
    :ok
  end

  # what the menu (or ⌘K, or Details' Off) pushes; the render after it has
  # the line, whose broadcast reached the view before this call did
  defp pick(view, every) do
    view
    |> element("#check-in-cadence")
    |> render_hook("set_check_in_cadence", %{"every" => every})

    render(view)
  end

  defp details(view), do: view |> element("#toggle-details") |> render_click()

  defp count(html, text), do: length(String.split(html, text)) - 1

  defp over_limit(channel, agent) do
    {:ok, _} = Channels.set_spend_limit(channel, 1.0)

    {:ok, _} =
      Timeline.record(%{
        channel_id: channel.id,
        agent_id: agent.id,
        event_type: "agent_turn_completed",
        payload: %{"outcome" => "ok", "cost" => 2.0, "tools" => 1, "duration_ms" => 10}
      })
  end

  defp drain do
    Oban.drain_queue(queue: :schedules, with_scheduled: true)
  end

  defp cadence_requests(channel_id) do
    Repo.all(
      from e in Canopy.Timeline.Event,
        where:
          e.channel_id == ^channel_id and e.event_type == "check_in_requested" and
            fragment("json_extract(?, '$.by')", e.payload) == "cadence"
    )
  end

  test "the caret renders as a menu button beside Check in, off, with its menu and status", ctx do
    {:ok, view, _html} = open(ctx, ctx.channel)

    assert has_element?(
             view,
             ~s(#check-in-group #check-in-cadence[phx-hook=CheckInCadence][aria-haspopup=menu][aria-expanded=false][aria-controls=check-in-menu][data-every=off])
           )

    assert has_element?(view, ~s(#check-in-cadence[aria-label="Check in automatically: off"]))
    caret = view |> element("#check-in-cadence") |> render()
    assert caret =~ "data-intervals"

    for label <- ["Off", "Every 5 minutes", "Every 15 minutes", "Every hour"],
        do: assert(caret =~ label)

    refute has_element?(view, "#check-in-cadence[aria-disabled=true]")
    refute has_element?(view, "#check-in-every")
    assert has_element?(view, "#check-in-menu[role=menu][popover][phx-update=ignore]")
    assert has_element?(view, "#check-in-cadence-status[role=status]", "Scheduled check-ins off")
  end

  test "a DM has the caret and the Automation row; an archived channel has neither", ctx do
    {:ok, dm} = Channels.ensure_dm(ctx.repository.id, ctx.agent)
    {:ok, view, _html} = open(ctx, dm)
    assert has_element?(view, "#check-in-cadence")
    details(view)
    assert has_element?(view, "#details-check-in-cadence", "Check in automatically")

    {:ok, _} = Channels.archive(ctx.channel)
    {:ok, view, _html} = open(ctx, ctx.channel)
    refute has_element?(view, "#check-in-group")
    refute has_element?(view, "#check-in-menu")
    details(view)
    refute has_element?(view, "#details-check-in-cadence")
  end

  # An assistant chat's address redirects to the bubble, so ChannelLive never
  # mounts on one. The view is opened on an ordinary channel, which is then
  # made a `pa` channel; a rename event makes the view reload it, as a rename
  # in another tab would.
  test "the assistant's channel has no caret, menu, status or Automation row, and a pick says why",
       ctx do
    %{channel: channel} = ctx
    {:ok, view, _html} = open(ctx, channel)
    assert has_element?(view, "#check-in-cadence")

    {1, _} =
      Repo.update_all(from(c in Canopy.Channels.Channel, where: c.id == ^channel.id),
        set: [kind: "pa"]
      )

    assert {:error, {:redirect, %{to: "/?pa=" <> _}}} = open(ctx, channel)

    {:ok, _} =
      Timeline.record(%{
        channel_id: channel.id,
        event_type: "channel_renamed",
        ref_id: channel.id,
        payload: %{"from" => channel.name, "to" => channel.name, "by" => "user"}
      })

    render(view)
    assert has_element?(view, "#check-in")
    refute has_element?(view, "#check-in.rounded-r-none")
    refute has_element?(view, "#check-in-cadence")
    refute has_element?(view, "#check-in-menu")
    refute has_element?(view, "#check-in-cadence-status")
    details(view)
    refute has_element?(view, "#details-check-in-cadence")

    # what ⌘K's "check in every 15 minutes" pushes
    render_hook(view, "set_check_in_cadence", %{"every" => "15m"})

    assert has_element?(
             view,
             "#flash-error",
             "The assistant's channel has no scheduled check-ins."
           )

    assert Cadence.get(channel.id) == nil
  end

  test "every 15 minutes: the label, the line, both Details twins and the status", ctx do
    %{channel: channel, agent: agent} = ctx
    {:ok, view, _html} = open(ctx, channel)

    html = pick(view, "15m")

    assert has_element?(view, "#check-in #check-in-every", "15m")
    assert has_element?(view, "#check-in-every [data-hdr-label]", "·")
    assert has_element?(view, ~s(#check-in-cadence[data-every="15m"]))

    assert has_element?(
             view,
             ~s(#check-in-cadence[aria-label="Check in automatically: every 15 minutes"])
           )

    assert has_element?(view, ~s(#check-in-cadence[data-next^="Next at "]))
    refute has_element?(view, "#check-in-cadence[data-paused]")
    assert count(html, "You set @#{agent.name} to check in every 15 minutes") == 1
    assert has_element?(view, "#check-in-cadence-status", "Checking in every 15 minutes")
    assert has_element?(view, ~s(#check-in[title*="· Checks in every 15 minutes · next "]))

    details(view)
    assert has_element?(view, "#details-check-in-every", "every 15m")
    assert has_element?(view, "#details-check-in-cadence-title", "Check in every 15 minutes")

    assert has_element?(
             view,
             "#details-check-in-cadence-sub",
             ~r/next \d\d:\d\d · #{agent.name} · stops when the task is done/
           )

    assert has_element?(view, "#details-check-in-cadence-change[data-cadence-trigger]", "Change")
    assert %{every: "15m"} = Cadence.get(channel.id)
  end

  test "changing it says what it was", ctx do
    %{channel: channel, agent: agent} = ctx
    {:ok, view, _html} = open(ctx, channel)
    pick(view, "15m")

    html = pick(view, "1h")

    assert has_element?(view, "#check-in-every", "1h")

    assert count(
             html,
             "You changed @#{agent.name}&#39;s check-ins to every hour (was every 15 minutes)"
           ) == 1
  end

  test "Off takes the label away, says so, and Details offers Set", ctx do
    %{channel: channel, agent: agent} = ctx
    {:ok, view, _html} = open(ctx, channel)
    pick(view, "5m")

    html = pick(view, "off")

    refute has_element?(view, "#check-in-every")
    assert has_element?(view, ~s(#check-in-cadence[data-every=off]))
    assert count(html, "You turned off @#{agent.name}&#39;s scheduled check-ins") == 1
    assert has_element?(view, "#check-in-cadence-status", "Scheduled check-ins off")
    assert Cadence.get(channel.id) == nil

    details(view)
    refute has_element?(view, "#details-check-in-every")
    assert has_element?(view, "#details-check-in-cadence-sub", "Off")
    assert has_element?(view, "#details-check-in-cadence-change", "Set")
  end

  test "a pick that changes nothing flashes and records no line", ctx do
    %{channel: channel, agent: agent} = ctx
    {:ok, view, _html} = open(ctx, channel)

    html = pick(view, "off")
    assert has_element?(view, "#flash-info", "Scheduled check-ins are already off.")
    refute html =~ "turned off"

    pick(view, "15m")
    html = pick(view, "15m")
    assert has_element?(view, "#flash-info", "Already checking in every 15 minutes.")
    assert count(html, "You set @#{agent.name} to check in") == 1
  end

  test "a value outside the intervals makes no call", ctx do
    %{channel: channel} = ctx
    {:ok, view, _html} = open(ctx, channel)

    for every <- ["7", "abc", "60"] do
      html = pick(view, every)
      refute html =~ "check in every"
    end

    render_hook(view, "set_check_in_cadence", %{})
    refute has_element?(view, "#flash-info")
    refute has_element?(view, "#flash-error")
    assert Cadence.get(channel.id) == nil
  end

  describe "no usable owner" do
    test "with no cadence the caret is disabled with Check in's tooltip", ctx do
      {:ok, _} = Channels.set_owner(ctx.channel, nil)
      {:ok, view, _html} = open(ctx, ctx.channel)

      assert has_element?(
               view,
               ~s(#check-in-cadence[aria-disabled=true][title="This channel has no owner to check in."])
             )

      details(view)
      assert has_element?(view, "#details-check-in-cadence-sub", "No owner to check in")
      refute has_element?(view, "#details-check-in-cadence-change")
    end

    test "with a cadence on, an inactive owner pauses it but Off still works", ctx do
      %{channel: channel, agent: agent} = ctx
      {:ok, view, _html} = open(ctx, channel)
      pick(view, "15m")

      {:ok, _} = Agents.update(agent, %{active: false})
      {:ok, view, _html} = open(ctx, channel)

      assert has_element?(view, "#check-in[disabled]")
      refute has_element?(view, "#check-in-cadence[aria-disabled=true]")

      assert has_element?(
               view,
               ~s(#check-in-cadence[data-paused="Paused: @#{agent.name} is inactive"])
             )

      details(view)

      assert has_element?(
               view,
               "#details-check-in-cadence-sub .text-warning",
               "Paused: @#{agent.name} is inactive"
             )

      # the row is never paused, so no generic schedule line
      refute render(view) =~ "paused a schedule"

      html = pick(view, "off")
      assert html =~ "You turned off @#{agent.name}&#39;s scheduled check-ins"
      # nothing left to turn off, and no owner to set one for
      assert has_element?(view, "#check-in-cadence[aria-disabled=true]")

      render_hook(view, "set_check_in_cadence", %{"every" => "off"})
      assert has_element?(view, "#flash-info", "Scheduled check-ins are already off.")
    end

    test "reactivating the owner clears the pause", ctx do
      %{channel: channel, agent: agent} = ctx
      {:ok, view, _html} = open(ctx, channel)
      pick(view, "15m")
      {:ok, agent} = Agents.update(agent, %{active: false})
      {:ok, _} = Agents.update(agent, %{active: true})

      {:ok, view, _html} = open(ctx, channel)
      refute has_element?(view, "#check-in-cadence[data-paused]")
      assert has_element?(view, ~s(#check-in[title*="· next "]))
    end

    test "with no owner at all, the text says so", ctx do
      {:ok, view, _html} = open(ctx, ctx.channel)
      pick(view, "1h")
      {:ok, _} = Channels.set_owner(ctx.channel, nil)

      {:ok, view, _html} = open(ctx, ctx.channel)
      refute has_element?(view, "#check-in-cadence[aria-disabled=true]")

      assert has_element?(
               view,
               ~s(#check-in-cadence[data-paused="Paused: the channel has no owner"])
             )
    end
  end

  test "at the spend limit Check in is disabled, the caret isn't, and Details says paused", ctx do
    %{channel: channel, agent: agent} = ctx
    over_limit(channel, agent)
    {:ok, view, _html} = open(ctx, channel)

    assert has_element?(view, "#check-in[disabled]")
    refute has_element?(view, "#check-in-cadence[aria-disabled=true]")

    pick(view, "15m")
    assert has_element?(view, "#check-in-every", "15m")
    assert has_element?(view, ~s(#check-in[title$="· paused: at the spend limit"]))
    details(view)

    assert has_element?(
             view,
             "#details-check-in-cadence-sub .text-warning",
             "Paused: at the spend limit"
           )

    {:ok, _} = Channels.set_spend_limit(Channels.get!(channel.id), 100.0)
    {:ok, view, _html} = open(ctx, channel)
    refute has_element?(view, "#check-in-cadence[data-paused]")
  end

  test "after Stop all it reads paused until you reply, and a press lifts it", ctx do
    %{channel: channel, user: user} = ctx
    Timeline.subscribe(channel.id)
    {:ok, view, _html} = open(ctx, channel)
    pick(view, "15m")

    {:ok, _} = Messages.post_user_message(channel.id, user.id, "please look at retries")
    assert_receive {:agent_status, _, :busy}, 2_000
    view |> element("#stop-all") |> render_click()

    assert has_element?(view, ~s(#check-in-cadence[data-paused="Paused until you reply"]))
    details(view)
    assert has_element?(view, "#details-check-in-cadence-sub", "Paused until you reply")

    view |> element("#check-in") |> render_click()
    settle(channel)
    render(view)
    refute has_element?(view, "#check-in-cadence[data-paused]")
  end

  test "completing the task stops it by itself", ctx do
    %{channel: channel, task: task} = ctx
    {:ok, view, _html} = open(ctx, channel)
    pick(view, "15m")

    {:ok, _} = Tasks.update(task, %{status: "completed"})
    html = render(view)

    assert html =~ "Scheduled check-ins stopped: the task is done"
    refute has_element?(view, "#check-in-every")
    assert Cadence.get(channel.id) == nil
  end

  test "archiving stops it, and Reopen brings back Off", ctx do
    %{channel: channel} = ctx
    {:ok, view, _html} = open(ctx, channel)
    pick(view, "15m")

    {:ok, _} = Channels.archive(channel)
    {:ok, view, html} = open(ctx, channel)
    assert html =~ "Scheduled check-ins stopped: the channel was archived"
    refute has_element?(view, "#check-in-group")

    {:ok, _} = Channels.reopen(Channels.get!(channel.id))
    {:ok, view, _html} = open(ctx, channel)
    assert has_element?(view, "#check-in-cadence[data-every=off]")
    refute has_element?(view, "#check-in-every")
  end

  describe "ticks" do
    test "a tick that runs leaves a routine line and spins the header", ctx do
      %{channel: channel, agent: agent} = ctx
      {:ok, view, _html} = open(ctx, channel)
      pick(view, "15m")

      drain()
      settle(channel)
      render(view)

      assert [event] = cadence_requests(channel.id)
      assert has_element?(view, "#timeline.timeline-compact")
      assert has_element?(view, "#evt-#{event.id}[data-activity=routine]")

      assert has_element?(
               view,
               "#evt-#{event.id}",
               "Scheduled check-in · @#{agent.name} · every 15m"
             )

      assert has_element?(view, "#evt-#{event.id} .hero-clock-mini")
      assert has_element?(view, "#check-in[aria-busy=true]")
    end

    test "a skipped tick leaves nothing", ctx do
      %{channel: channel} = ctx
      {:ok, view, _html} = open(ctx, channel)
      pick(view, "15m")

      # a press is pending, so the tick skips
      view |> element("#check-in") |> render_click()
      settle(channel)
      drain()
      settle(channel)
      html = render(view)

      assert cadence_requests(channel.id) == []
      refute html =~ "Scheduled check-in ·"
    end

    test "a press while a tick waits in line takes it over and says so", ctx do
      %{channel: channel, agent: agent, user: user} = ctx
      Timeline.subscribe(channel.id)
      {:ok, view, _html} = open(ctx, channel)
      pick(view, "15m")

      {:ok, _} = Messages.post_user_message(channel.id, user.id, "please look at retries")
      assert_receive {:agent_status, _, :busy}, 2_000
      drain()
      settle(channel)
      assert [_tick] = cadence_requests(channel.id)

      view |> element("#check-in") |> render_click()
      settle(channel)
      html = render(view)

      assert html =~ "You asked @#{agent.name} to check in"
      refute has_element?(view, "#flash-info", "already on its way")
      assert has_element?(view, "#flash-info", "Check-in queued")
    end
  end

  test "a second tab follows the broadcast", ctx do
    %{channel: channel} = ctx
    {:ok, one, _html} = open(ctx, channel)
    {:ok, two, _html} = open(ctx, channel)

    pick(one, "5m")
    render(two)
    assert has_element?(two, "#check-in-every", "5m")

    pick(one, "off")
    render(two)
    refute has_element?(two, "#check-in-every")
  end

  test "Details › Scheduled leaves the cadence out of its list and count", ctx do
    %{channel: channel} = ctx
    {:ok, view, _html} = open(ctx, channel)
    pick(view, "15m")

    refute has_element?(view, "#details-dot")
    details(view)
    refute has_element?(view, "#schedule-count")
    assert has_element?(view, "#edit-schedules", "none")
    view |> element("#edit-schedules") |> render_click()
    refute has_element?(view, "#channel-schedules", "Scheduled check-in")
  end
end
