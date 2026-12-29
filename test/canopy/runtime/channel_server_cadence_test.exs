defmodule Canopy.Runtime.ChannelServerCadenceTest do
  @moduledoc """
  A scheduled check-in's tick in the channel's server
  (`Canopy.Runtime.check_in/2` with `by: :cadence`): when it runs and when it
  skips, that it is never held (B1), that a press takes over one waiting to
  start (B2), and what each check-in leaves on the cadence for the next.
  OpenCode is a Mox double.
  """
  use Canopy.DataCase, async: false
  use Oban.Testing, repo: Canopy.Repo, engine: Oban.Engines.Lite, notifier: Oban.Notifiers.PG

  import Mox
  import Canopy.PlaybookHelpers
  import Canopy.RuntimeHelpers, only: [settle: 0]

  alias Canopy.{Agents, Channels, Fixtures, Repo, Runtime, Settings, Timeline}
  alias Canopy.CheckIn.Cadence
  alias Canopy.Engine.Event
  alias Canopy.OpenCode.EventStream

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    reviewer = Fixtures.agent_fixture(%{name: "reviewer#{Fixtures.unique_suffix()}"})
    ctx = Fixtures.scenario(members: [reviewer])
    reviewer_session = Fixtures.session_fixture(%{channel: ctx.channel, agent_id: reviewer.id})
    Timeline.subscribe(ctx.channel.id)
    stub_engine(self(), ctx.repository)
    {:ok, pid} = Runtime.ensure_channel(ctx.channel.id, start_stream: false)
    on_exit(fn -> Runtime.stop_channel(ctx.channel.id) end)
    {:ok, _} = Cadence.set(ctx.channel.id, "15m")

    Map.merge(ctx, %{
      reviewer: reviewer,
      pid: pid,
      sid: ctx.session.engine_session_id,
      reviewer_sid: reviewer_session.engine_session_id
    })
  end

  defp emit(sid, type, data \\ %{}) do
    Phoenix.PubSub.broadcast(
      Canopy.PubSub,
      EventStream.session_topic(sid),
      {:engine_event, %Event{type: type, session_id: sid, data: data, raw_type: "test"}}
    )
  end

  defp tick(ctx), do: Runtime.check_in(ctx.channel.id, by: :cadence, every: "15m")
  defp press(ctx), do: Runtime.check_in(ctx.channel.id)
  defp sync(ctx), do: :sys.get_state(ctx.pid)

  defp check_ins(channel_id, by) do
    Repo.all(
      from e in Timeline.Event,
        where: e.channel_id == ^channel_id and e.event_type == "check_in_requested",
        select: e.payload
    )
    |> Enum.count(&(&1["by"] == by))
  end

  defp busy_reviewer(ctx) do
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.reviewer.name} look at #42")
    sid = ctx.reviewer_sid
    assert_receive {:prompted, ^sid, _}, 2_000
  end

  defp prompt(sid) do
    assert_receive {:prompted, ^sid, body}, 2_000
    prompt_text(body)
  end

  # one tick that runs, and its turn ended
  defp run_tick(ctx) do
    assert {:ok, :started} = tick(ctx)
    text = prompt(ctx.sid)
    emit(ctx.sid, :agent_completed)
    assert_receive {:timeline, %{event_type: "agent_turn_completed"}}, 2_000
    assert_receive {:check_in, false}, 2_000
    sync(ctx)
    text
  end

  test "a tick that runs: the line, the prompt with the pass rule, uncounted, the turn flagged",
       ctx do
    owner_id = ctx.agent.id
    chatter = sync(ctx).chatter
    assert {:ok, :started} = tick(ctx)

    assert_receive {:timeline,
                    %{
                      event_type: "check_in_requested",
                      agent_id: ^owner_id,
                      payload: %{"by" => "cadence", "every" => "15m", "outcome" => "started"}
                    }},
                   2_000

    assert_receive {:check_in, true}, 2_000
    text = prompt(ctx.sid)
    assert text =~ "Canopy's scheduled check-in (every 15m) fired."
    refute text =~ "The user pressed Check in."
    assert text =~ "Roll call (who owes what)"
    assert text =~ "post nothing: end with canopy_pass"
    assert sync(ctx).chatter == chatter

    emit(ctx.sid, :agent_completed)

    assert_receive {:timeline,
                    %{
                      event_type: "agent_turn_completed",
                      payload: %{"trigger" => "check_in_scheduled", "check_in" => true}
                    }},
                   2_000

    assert_receive {:check_in, false}, 2_000

    assert %{"seen_event_id" => "evt_" <> _, "roll_call" => []} =
             Cadence.check_state(ctx.channel.id)
  end

  test "a press's prompt has no pass rule", ctx do
    assert {:ok, :started} = press(ctx)
    text = prompt(ctx.sid)
    assert text =~ "The user pressed Check in."
    refute text =~ "canopy_pass"
  end

  describe "skips, with no line and no prompt" do
    test "no owner, or an inactive one", ctx do
      {:ok, _} = Agents.update(ctx.agent, %{active: false})
      assert {:skipped, :no_owner} = tick(ctx)
      assert check_ins(ctx.channel.id, "cadence") == 0
    end

    test "one already pending", ctx do
      assert {:ok, :started} = press(ctx)
      assert {:skipped, :already_pending} = tick(ctx)
      assert check_ins(ctx.channel.id, "cadence") == 0
    end

    test "after Stop all: held, and the hold isn't lifted", ctx do
      {:ok, _} = Runtime.stop_all(ctx.channel.id)
      assert {:skipped, :held} = tick(ctx)
      assert Runtime.stopped?(ctx.channel.id)
      settle()
      refute_received {:prompted, _, _}
    end

    test "a chatter pause", ctx do
      :sys.replace_state(ctx.pid, &%{&1 | paused: []})
      assert {:skipped, :held} = tick(ctx)
    end

    test "at the spend limit", ctx do
      {:ok, _} =
        Timeline.record(%{
          channel_id: ctx.channel.id,
          agent_id: ctx.agent.id,
          event_type: "agent_turn_completed",
          payload: %{"cost" => 2.0}
        })

      {:ok, _} = Channels.set_spend_limit(ctx.channel, 1.0)
      assert {:skipped, :limit_reached} = tick(ctx)
    end

    test "nothing changed since the last check-in; a reply makes the next one run", ctx do
      run_tick(ctx)
      assert {:skipped, :unchanged} = tick(ctx)

      # a poked agent's silent turn is not a change
      {:ok, _} =
        Timeline.record(%{
          channel_id: ctx.channel.id,
          agent_id: ctx.reviewer.id,
          event_type: "agent_turn_completed",
          payload: %{}
        })

      assert {:skipped, :unchanged} = tick(ctx)

      # the owner's own post is not a change either
      {:ok, _} = Canopy.Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "status")
      assert {:skipped, :unchanged} = tick(ctx)

      {:ok, _} =
        Canopy.Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "done")

      # it runs (behind the owner's turn the post woke)
      assert {:ok, {:queued, :owner}} = tick(ctx)
    end

    test "a press updates what was seen, so the next tick skips", ctx do
      assert {:ok, :started} = press(ctx)
      prompt(ctx.sid)
      emit(ctx.sid, :agent_completed)
      assert_receive {:check_in, false}, 2_000
      sync(ctx)
      assert {:skipped, :unchanged} = tick(ctx)
    end
  end

  test "B1: a tick in line when a chatter pause starts is dropped, never held; a press lifts the hold",
       ctx do
    {:ok, _} = Settings.update(%{serialize_turns: true})
    busy_reviewer(ctx)
    assert {:ok, {:queued, :channel}} = tick(ctx)
    assert_receive {:check_in, true}, 2_000

    :sys.replace_state(ctx.pid, &%{&1 | paused: []})
    emit(ctx.reviewer_sid, :agent_completed)
    assert_receive {:check_in, false}, 2_000

    state = sync(ctx)
    assert state.paused == []
    refute Runtime.check_in_pending?(ctx.channel.id)
    # its routine line stays, with no turn after it
    assert check_ins(ctx.channel.id, "cadence") == 1
    sid = ctx.sid
    refute_received {:prompted, ^sid, _}

    assert {:ok, :lifted_hold} = press(ctx)
    assert prompt(ctx.sid) =~ "The user pressed Check in."
  end

  test "B1, merged: a tick merged into another wake leaves it when that wake is held", ctx do
    {:ok, _} = Settings.update(%{serialize_turns: true})
    busy_reviewer(ctx)
    assert {:ok, {:queued, :channel}} = tick(ctx)
    target = {:root, ctx.agent.id}

    # a delegation report for the owner joins the tick in line
    :sys.replace_state(ctx.pid, fn state ->
      waiting =
        Enum.map(state.waiting, fn
          {^target, wake} ->
            {target,
             Map.merge(wake, %{trigger: "delegation", delegation_ids: ["dl_x"], text: "report"})
             |> Map.delete(:counted?)}

          other ->
            other
        end)

      %{state | waiting: waiting, paused: []}
    end)

    emit(ctx.reviewer_sid, :agent_completed)
    assert_receive {:check_in, false}, 2_000
    assert [{^target, held}] = sync(ctx).paused
    assert held.trigger == "delegation"
    refute Map.has_key?(held, :check_in)
  end

  test "B2: a press while a tick waits in line takes it over: one turn, as a press", ctx do
    {:ok, _} = Settings.update(%{serialize_turns: true})
    busy_reviewer(ctx)
    assert {:ok, {:queued, :channel}} = tick(ctx)
    assert {:ok, {:queued, :channel}} = press(ctx)

    assert_receive {:timeline,
                    %{
                      event_type: "check_in_requested",
                      payload: %{"by" => "user", "outcome" => "queued"}
                    }},
                   2_000

    assert [{_, wake}] = sync(ctx).waiting
    assert wake.user_requested?
    assert wake.trigger == "check_in"
    assert wake.check_in.by == :user

    emit(ctx.reviewer_sid, :agent_completed)
    text = prompt(ctx.sid)
    assert text =~ "The user pressed Check in."
    refute text =~ "canopy_pass"

    # while that turn runs, a press changes nothing
    assert {:ok, :already_pending} = press(ctx)
    emit(ctx.sid, :agent_completed)
    assert_receive {:check_in, false}, 2_000
    sid = ctx.sid
    refute_received {:prompted, ^sid, _}
  end

  test "B2, merged: the press keeps the other wake's trigger and its delegations", ctx do
    {:ok, _} = Settings.update(%{serialize_turns: true})
    busy_reviewer(ctx)
    assert {:ok, {:queued, :channel}} = tick(ctx)
    target = {:root, ctx.agent.id}

    :sys.replace_state(ctx.pid, fn state ->
      waiting =
        Enum.map(state.waiting, fn
          {^target, wake} ->
            {target, Map.merge(wake, %{trigger: "delegation", delegation_ids: ["dl_x"]})}

          other ->
            other
        end)

      %{state | waiting: waiting}
    end)

    assert {:ok, {:queued, :channel}} = press(ctx)
    assert [{_, wake}] = sync(ctx).waiting
    assert wake.trigger == "delegation"
    assert wake.delegation_ids == ["dl_x"]
    assert wake.check_in.by == :user
  end

  # rows written straight to the database, so the server routes nothing (a
  # routed delegation or mention would wake the reviewer, and a post the owner)
  defp quietly(changeset, at \\ DateTime.utc_now()),
    do: changeset |> Ecto.Changeset.put_change(:inserted_at, at) |> Repo.insert!()

  defp quiet_event(ctx, attrs, at \\ DateTime.utc_now()) do
    quietly(
      Timeline.Event.changeset(%Timeline.Event{}, Map.put(attrs, :channel_id, ctx.channel.id)),
      at
    )
  end

  # the reviewer owes a delegation
  defp owes_reviewer(ctx) do
    quietly(
      Canopy.Delegations.Delegation.changeset(%Canopy.Delegations.Delegation{}, %{
        channel_id: ctx.channel.id,
        from_agent_id: ctx.agent.id,
        to_agent_id: ctx.reviewer.id,
        description: "Review the parser"
      })
    )
  end

  # a poke: the owner's message to the reviewer, posted by a check-in turn
  defp poke(ctx, minutes_ago) do
    at = DateTime.add(DateTime.utc_now(), -minutes_ago * 60, :second)

    message =
      quietly(
        Canopy.Messages.Message.changeset(%Canopy.Messages.Message{}, %{
          channel_id: ctx.channel.id,
          agent_id: ctx.agent.id,
          body: "@#{ctx.reviewer.name} where is it?",
          kind: "post",
          mentions: [ctx.reviewer.id]
        }),
        at
      )

    quiet_event(
      ctx,
      %{
        agent_id: ctx.agent.id,
        event_type: "agent_turn_completed",
        payload: %{"message_ids" => [message.id], "check_in" => true}
      },
      at
    )
  end

  # the reviewer owes a delegation and has two unanswered check-in pokes: stuck
  defp stuck_reviewer(ctx) do
    owes_reviewer(ctx)
    poke(ctx, 40)
    poke(ctx, 20)
  end

  test "stuck: the reporting tick runs; the next, with nothing else changed, skips", ctx do
    stuck_reviewer(ctx)
    text = run_tick(ctx)
    assert text =~ ~r/2 pokes unanswered → stuck$/m
    reviewer_id = ctx.reviewer.id
    assert %{"stuck_reported" => %{^reviewer_id => _}} = Cadence.check_state(ctx.channel.id)

    assert {:skipped, :unchanged} = tick(ctx)
  end

  test "only reported-stuck agents left and something else changed: it runs, under the pass rule",
       ctx do
    stuck_reviewer(ctx)
    run_tick(ctx)

    other = Fixtures.agent_fixture(%{name: "designer#{Fixtures.unique_suffix()}"})
    quiet_event(ctx, %{agent_id: other.id, event_type: "message", payload: %{}})

    text = run_tick(ctx)
    assert text =~ ~r/→ stuck \(reported \d\d:\d\d\)$/m
    assert text =~ "post nothing: end with canopy_pass"
  end

  test "a tick's turn sends the second poke: the next tick runs and reports it; the one after skips",
       ctx do
    reviewer_id = ctx.reviewer.id
    owes_reviewer(ctx)
    poke(ctx, 20)

    assert {:ok, :started} = tick(ctx)
    assert prompt(ctx.sid) =~ ~r/poked once, \d+ min ago → poke$/m
    # the turn pokes again
    poke(ctx, 0)
    emit(ctx.sid, :agent_completed)
    assert_receive {:check_in, false}, 2_000
    sync(ctx)

    # stuck now, but not in the prompt the turn worked from: not reported
    assert %{"roll_call" => [[^reviewer_id, "stuck"]], "stuck_reported" => reported} =
             Cadence.check_state(ctx.channel.id)

    assert reported == %{}

    text = run_tick(ctx)
    assert text =~ ~r/2 pokes unanswered → stuck$/m
    assert %{"stuck_reported" => %{^reviewer_id => _}} = Cadence.check_state(ctx.channel.id)
    assert {:skipped, :unchanged} = tick(ctx)
  end

  # The stored roll call lists the reviewer stuck (a turn's end saw it), but
  # the tick's snapshot fails: its prompt reported nobody, so its turn end
  # marks nobody reported.
  test "a tick whose snapshot fails reports nobody stuck at its turn end", ctx do
    reviewer_id = ctx.reviewer.id
    stuck_reviewer(ctx)

    :ok =
      Cadence.note_checked(ctx.channel.id, %{
        "roll_call" => [[reviewer_id, "stuck"]],
        "stuck_reported" => %{}
      })

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.agent.name} look at #42")
    prompt(ctx.sid)
    assert {:ok, {:queued, :owner}} = tick(ctx)

    # a `since` the snapshot can't read makes Snapshot.build/2 raise
    unreadable = fn
      %{check_in: _} = wake -> put_in(wake, [:check_in, :since], :not_a_time)
      wake -> wake
    end

    :sys.replace_state(ctx.pid, fn state ->
      %{
        state
        | queues: Map.new(state.queues, fn {sid, q} -> {sid, Enum.map(q, unreadable)} end),
          waiting: Enum.map(state.waiting, fn {target, w} -> {target, unreadable.(w)} end)
      }
    end)

    assert inspect(sync(ctx).waiting) =~ ":not_a_time" or
             inspect(sync(ctx).queues) =~ ":not_a_time"

    emit(ctx.sid, :agent_completed)
    assert prompt(ctx.sid) =~ "(snapshot unavailable"
    assert %{"roll_call" => []} = Cadence.check_state(ctx.channel.id)

    emit(ctx.sid, :agent_completed)
    assert_receive {:check_in, false}, 2_000
    sync(ctx)

    assert %{"roll_call" => [[^reviewer_id, "stuck"]], "stuck_reported" => reported} =
             Cadence.check_state(ctx.channel.id)

    assert reported == %{}
  end

  test "the owner's engine paused with no fallback: skipped, no line", ctx do
    {:ok, _} = Agents.update(ctx.agent, %{fallback: "none"})

    {:ok, _} =
      Canopy.EnginePauses.engage("opencode", %{
        kind: "usage",
        reason: "usage limit",
        resets_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      })

    assert {:skipped, :engine_paused} = tick(ctx)
    assert check_ins(ctx.channel.id, "cadence") == 0
  end

  # the tick waits in line, but behind the owner's own turn: the press says
  # what the tick said
  test "B2 behind the owner's own turn: the press takes the tick over, behind: owner", ctx do
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.agent.name} look at #42")
    prompt(ctx.sid)

    assert {:ok, {:queued, :owner}} = tick(ctx)
    assert {:ok, {:queued, :owner}} = press(ctx)
    target = {:root, ctx.agent.id}
    assert [{^target, wake}] = sync(ctx).waiting
    assert wake.user_requested?
    assert wake.check_in.by == :user

    emit(ctx.sid, :agent_completed)
    text = prompt(ctx.sid)
    assert text =~ "The user pressed Check in."
    refute text =~ "canopy_pass"
  end

  # a tick waiting in line for the owner (behind the reviewer's turn), and a
  # report for the owner merged into it: the merged wake is not counted. The
  # report comes from an agent not at work here, so it is routed at once (one
  # posted mid-turn waits for that turn's end).
  defp tick_merged_with_report(ctx) do
    {:ok, _} = Settings.update(%{serialize_turns: true, chatter_pause: true, chatter_limit: 3})
    busy_reviewer(ctx)
    assert {:ok, {:queued, :channel}} = tick(ctx)

    designer = Fixtures.agent_fixture(%{name: "designer#{Fixtures.unique_suffix()}"})
    {:ok, _} = Channels.add_agent(ctx.channel, designer)

    {:ok, _} =
      Canopy.Messages.post_agent_message(ctx.channel.id, designer.id, "@#{ctx.agent.name} done")

    target = {:root, ctx.agent.id}
    assert [{^target, wake}] = sync(ctx).waiting
    assert wake.check_in
    refute Map.has_key?(wake, :counted?)
    target
  end

  test "a tick merged into an uncounted wake is charged", ctx do
    tick_merged_with_report(ctx)
    chatter = sync(ctx).chatter
    emit(ctx.reviewer_sid, :agent_completed)
    assert prompt(ctx.sid) =~ "Canopy's scheduled check-in"
    assert sync(ctx).chatter == chatter + 1
  end

  test "a tick merged into an uncounted wake pauses at the limit, and the tick is dropped",
       ctx do
    target = tick_merged_with_report(ctx)
    :sys.replace_state(ctx.pid, &%{&1 | chatter: 3})
    emit(ctx.reviewer_sid, :agent_completed)
    assert_receive {:check_in, false}, 2_000

    assert [{^target, held}] = sync(ctx).paused
    refute Map.has_key?(held, :check_in)
    sid = ctx.sid
    refute_received {:prompted, ^sid, _}
  end

  test "a tick through the schedule's job, end to end", ctx do
    assert %{success: 1} = Oban.drain_queue(queue: :schedules, with_scheduled: true)
    assert prompt(ctx.sid) =~ "Canopy's scheduled check-in (every 15m) fired."
    c = Cadence.get(ctx.channel.id)
    assert DateTime.compare(c.next_run_at, DateTime.utc_now()) == :gt
    assert_enqueued(worker: Canopy.Schedules.Worker, args: %{schedule_id: c.id})
  end

  test "a new owner takes the cadence over at its tick", ctx do
    Repo.update_all(from(ch in Channels.Channel, where: ch.id == ^ctx.channel.id),
      set: [owner_agent_id: ctx.reviewer.id]
    )

    schedule = Canopy.Schedules.get!(Cadence.get(ctx.channel.id).id)
    Cadence.tick(schedule, DateTime.utc_now())
    assert Cadence.get(ctx.channel.id).agent_id == ctx.reviewer.id
    # the tick's turn goes to the new owner
    assert prompt(ctx.reviewer_sid) =~ "Canopy's scheduled check-in"
  end
end
