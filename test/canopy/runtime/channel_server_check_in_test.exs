defmodule Canopy.Runtime.ChannelServerCheckInTest do
  @moduledoc """
  The Check in button in the runtime (`Canopy.Runtime.check_in/1`): what the
  press replies, the line it records, the wake that goes out after the reply,
  and `{:check_in, boolean}`, which every path that starts, queues, ends, or
  drops a check-in keeps right. OpenCode is a Mox double.
  """
  use Canopy.DataCase, async: false

  import Mox
  import Canopy.PlaybookHelpers
  import Canopy.RuntimeHelpers, only: [settle: 0]

  alias Canopy.{
    Agents,
    Channels,
    Delegations,
    EnginePauses,
    Fixtures,
    Locks,
    Repo,
    Runtime,
    Settings,
    Timeline
  }

  alias Canopy.Engine.Event
  alias Canopy.MCP.Tools.LockAcquire
  alias Canopy.MCPHelpers
  alias Canopy.OpenCode.ClientMock, as: OC
  alias Canopy.OpenCode.EventStream
  alias Canopy.Playbooks.{Run, Runs}
  alias Canopy.Runtime.ChannelServer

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

    Map.merge(ctx, %{
      reviewer: reviewer,
      reviewer_session: reviewer_session,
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

  defp press(ctx), do: Runtime.check_in(ctx.channel.id)
  defp sync(ctx), do: :sys.get_state(ctx.pid)

  defp check_ins(channel_id) do
    Repo.aggregate(
      from(e in Timeline.Event,
        where: e.channel_id == ^channel_id and e.event_type == "check_in_requested"
      ),
      :count
    )
  end

  # the owner at work on the user's message
  defp busy_owner(ctx, text \\ "how is it going?") do
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, text)
    sid = ctx.sid
    assert_receive {:prompted, ^sid, _}, 2_000
  end

  defp busy_reviewer(ctx) do
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.reviewer.name} look at #42")
    sid = ctx.reviewer_sid
    assert_receive {:prompted, ^sid, _}, 2_000
  end

  defp assert_check_in_prompt(sid) do
    assert_receive {:prompted, ^sid, body}, 2_000
    text = prompt_text(body)
    assert text =~ "The user pressed Check in."
    text
  end

  defp flush_list(acc \\ []) do
    receive do
      {:check_in, _} = m -> flush_list([m | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp flush_check_in do
    receive do
      {:check_in, _} -> flush_check_in()
    after
      0 -> :ok
    end
  end

  # -- Starting, queueing, the line ----------------------------------------------

  test "an idle owner: started, the line, true, the snapshot prompt, then false", ctx do
    cid = ctx.channel.id
    owner_id = ctx.agent.id
    assert {:ok, :started} = press(ctx)

    assert_receive {:timeline,
                    %{
                      event_type: "check_in_requested",
                      agent_id: ^owner_id,
                      ref_id: ^cid,
                      payload: %{"by" => "user", "outcome" => "started", "behind" => nil}
                    }},
                   2_000

    assert_receive {:check_in, true}, 2_000
    text = assert_check_in_prompt(ctx.sid)
    assert text =~ "Goal: task #{ctx.task.id} \"#{ctx.task.title}\""
    assert text =~ "**Check-in: <the goal in a few words>**"
    assert text =~ "write agent names in `code`"
    assert Runtime.check_in_pending?(cid)

    emit(ctx.sid, :agent_completed)

    assert_receive {:timeline,
                    %{event_type: "agent_turn_completed", payload: %{"trigger" => "check_in"}}},
                   2_000

    assert_receive {:check_in, false}, 2_000
    refute Runtime.check_in_pending?(cid)
    # the line itself wakes nobody
    settle()
    refute_received {:prompted, _, _}
  end

  test "a busy owner: queued behind its turn, and the snapshot is built when it goes out", ctx do
    busy_owner(ctx)
    assert {:ok, {:queued, :owner}} = press(ctx)

    assert_receive {:timeline,
                    %{
                      event_type: "check_in_requested",
                      payload: %{"outcome" => "queued", "behind" => "owner"}
                    }},
                   2_000

    assert_receive {:check_in, true}, 2_000

    {:ok, delegation} =
      Delegations.create(%{
        channel_id: ctx.channel.id,
        from_agent_id: ctx.agent.id,
        to_agent_id: ctx.reviewer.id,
        description: "Write the parser"
      })

    emit(ctx.sid, :agent_completed)
    text = assert_check_in_prompt(ctx.sid)
    assert text =~ delegation.id
    assert text =~ "Write the parser"
  end

  test "another agent's turn (one at a time): queued behind the current turn", ctx do
    {:ok, _} = Settings.update(%{serialize_turns: true})
    busy_reviewer(ctx)
    assert {:ok, {:queued, :channel}} = press(ctx)

    assert_receive {:timeline,
                    %{
                      event_type: "check_in_requested",
                      payload: %{"outcome" => "queued", "behind" => "channel"}
                    }},
                   2_000

    assert_receive {:check_in, true}, 2_000
    sid = ctx.sid
    refute_received {:prompted, ^sid, _}

    emit(ctx.reviewer_sid, :agent_completed)
    assert_check_in_prompt(ctx.sid)
  end

  test "a second press while one is queued or running changes nothing", ctx do
    busy_owner(ctx)
    assert {:ok, {:queued, :owner}} = press(ctx)
    assert {:ok, :already_pending} = press(ctx)

    emit(ctx.sid, :agent_completed)
    assert_check_in_prompt(ctx.sid)
    assert {:ok, :already_pending} = press(ctx)
    assert check_ins(ctx.channel.id) == 1
  end

  test "a press in a DM asks the DM's agent", ctx do
    {:ok, dm} = Channels.ensure_dm(ctx.repository.id, ctx.agent)
    dm_session = Fixtures.session_fixture(%{channel: dm, agent_id: ctx.agent.id})
    Timeline.subscribe(dm.id)
    {:ok, _} = Runtime.ensure_channel(dm.id, start_stream: false)
    on_exit(fn -> Runtime.stop_channel(dm.id) end)
    owner_id = ctx.agent.id

    assert {:ok, :started} = Runtime.check_in(dm.id)

    assert_receive {:timeline,
                    %{event_type: "check_in_requested", agent_id: ^owner_id, channel_id: dm_id}},
                   2_000

    assert dm_id == dm.id
    assert_check_in_prompt(dm_session.engine_session_id)
  end

  # -- Errors ---------------------------------------------------------------------

  test "at the spend limit: an error, no line, no wake", ctx do
    {:ok, _} =
      Timeline.record(%{
        channel_id: ctx.channel.id,
        agent_id: ctx.agent.id,
        event_type: "agent_turn_completed",
        payload: %{"cost" => 2.0}
      })

    {:ok, _} = Channels.set_spend_limit(ctx.channel, 1.0)
    assert {:error, :limit_reached} = press(ctx)
    settle()
    assert check_ins(ctx.channel.id) == 0
    refute_received {:prompted, _, _}
    refute_received {:check_in, _}
  end

  test "an archived channel", ctx do
    {:ok, _} = Channels.archive(ctx.channel)
    assert {:error, :archived} = press(ctx)
  end

  test "no owner, or an inactive one", ctx do
    {:ok, _} = Agents.update(ctx.agent, %{active: false})
    assert {:error, :no_owner} = press(ctx)

    Repo.update_all(from(c in Channels.Channel, where: c.id == ^ctx.channel.id),
      set: [owner_agent_id: nil]
    )

    assert {:error, :no_owner} = press(ctx)
    assert check_ins(ctx.channel.id) == 0
  end

  test "the owner's engine paused with no fallback: an error, no line", ctx do
    {:ok, _} = Agents.update(ctx.agent, %{fallback: "none"})

    {:ok, _} =
      EnginePauses.engage("opencode", %{
        kind: "usage",
        reason: "usage limit",
        resets_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      })

    assert {:error, :engine_paused} = press(ctx)
    settle()
    assert check_ins(ctx.channel.id) == 0
    refute_received {:prompted, _, _}
  end

  # -- Lifting the hold -------------------------------------------------------------

  test "after Stop all: the hold is lifted and the check-in goes out", ctx do
    {:ok, _} = Runtime.stop_all(ctx.channel.id)
    assert_receive {:chatter, :stopped}, 2_000
    assert {:ok, :lifted_hold} = press(ctx)
    assert_receive {:chatter, :resumed}, 2_000
    refute Runtime.stopped?(ctx.channel.id)

    assert_receive {:timeline,
                    %{event_type: "check_in_requested", payload: %{"outcome" => "lifted_hold"}}},
                   2_000

    assert_receive {:check_in, true}, 2_000
    text = assert_check_in_prompt(ctx.sid)
    refute text =~ "Held and dropped"
  end

  test "a chatter pause holding a delegation: lifted, and the snapshot lists what was dropped",
       ctx do
    {:ok, _} = Settings.update(%{serialize_turns: false, chatter_pause: true, chatter_limit: 1})
    busy_owner(ctx)
    emit(ctx.sid, :agent_completed)
    assert_receive {:timeline, %{event_type: "agent_turn_completed"}}, 2_000

    # the owner's own delegation is the turn past the budget: held
    {:ok, delegation} =
      Delegations.create(%{
        channel_id: ctx.channel.id,
        from_agent_id: ctx.agent.id,
        to_agent_id: ctx.reviewer.id,
        description: "Review the parser"
      })

    assert_receive {:chatter, :paused}, 2_000
    assert [{_, %{trigger: "delegation"}}] = sync(ctx).paused

    assert {:ok, :lifted_hold} = press(ctx)
    assert_receive {:chatter, :resumed}, 2_000
    text = assert_check_in_prompt(ctx.sid)
    assert text =~ "Held and dropped when the user's check-in lifted the hold"
    assert text =~ "- `#{ctx.reviewer.name}`: a delegation, #{delegation.id}"
    assert text =~ "re-send a held item that still matters"

    # the check-in is the user's: it does not count against the budget
    state = sync(ctx)
    assert state.paused == nil
    assert state.chatter == 0
    reviewer_sid = ctx.reviewer_sid
    refute_received {:prompted, ^reviewer_sid, _}
  end

  # -- Every end or drop clears pending -------------------------------------------------

  test "Stop all while one is pending sends false", ctx do
    busy_owner(ctx)
    assert {:ok, {:queued, :owner}} = press(ctx)
    assert_receive {:check_in, true}, 2_000
    sid = ctx.sid
    expect(OC, :abort, fn _dir, ^sid, _opts -> {:ok, true} end)
    {:ok, _} = Runtime.stop_all(ctx.channel.id)
    assert_receive {:check_in, false}, 2_000
    refute Runtime.check_in_pending?(ctx.channel.id)
  end

  test "a check-in turn that errors clears pending", ctx do
    assert {:ok, :started} = press(ctx)
    assert_check_in_prompt(ctx.sid)
    assert_receive {:check_in, true}, 2_000

    emit(ctx.sid, :agent_error, %{
      error: %{"name" => "APIError", "data" => %{"message" => "boom"}}
    })

    assert_receive {:check_in, false}, 2_000
  end

  test "R1: the session won't start: started, no broadcast, the error line", ctx do
    :ok = Runtime.reset_session(ctx.channel.id, ctx.agent.id)
    stub(OC, :create_session, fn _dir, _attrs, _opts -> {:error, %{"name" => "Down"}} end)

    assert {:ok, :started} = press(ctx)

    assert_receive {:timeline,
                    %{
                      event_type: "agent_error",
                      payload: %{"reason" => "could not start session" <> _}
                    }},
                   2_000

    sync(ctx)
    refute_received {:check_in, _}
    refute Runtime.check_in_pending?(ctx.channel.id)
  end

  test "R2: the prompt fails: started, no broadcast, the error line", ctx do
    stub(OC, :prompt_async, fn _dir, _sid, _body, _opts -> {:error, %{"name" => "Down"}} end)

    assert {:ok, :started} = press(ctx)

    assert_receive {:timeline,
                    %{event_type: "agent_error", payload: %{"reason" => "prompt failed" <> _}}},
                   2_000

    sync(ctx)
    refute_received {:check_in, _}
    refute Runtime.check_in_pending?(ctx.channel.id)
  end

  test "R3: a reconnect that closes the check-in's turn sends false", ctx do
    stub(OC, :session_status, fn _dir, _opts -> {:ok, %{}} end)
    stub(OC, :pending_permissions, fn _dir, _opts -> {:ok, []} end)
    stub(OC, :pending_questions, fn _dir, _opts -> {:ok, []} end)

    assert {:ok, :started} = press(ctx)
    assert_check_in_prompt(ctx.sid)
    assert_receive {:check_in, true}, 2_000

    # past the reconcile grace: OpenCode reports the session idle
    :sys.replace_state(ctx.pid, fn st ->
      %{
        st
        | turns: Map.new(st.turns, fn {k, t} -> {k, %{t | started_at: t.started_at - 60_000}} end)
      }
    end)

    for _ <- 1..2 do
      Phoenix.PubSub.broadcast(
        Canopy.PubSub,
        EventStream.repository_topic(ctx.repository.id),
        {:engine_stream, :connected, ctx.repository.id}
      )
    end

    assert_receive {:timeline, %{event_type: "agent_turn_completed"}}, 2_000
    assert_receive {:check_in, false}, 2_000
  end

  test "R4: a DM moved to another repository drops the check-in queued on its session", ctx do
    # turns run side by side, so the check-in queues on the owner's DM session
    {:ok, _} = Settings.update(%{serialize_turns: false})
    other = Fixtures.repository_fixture()
    {:ok, dm} = Channels.ensure_dm(ctx.repository.id, ctx.agent)
    dm_session = Fixtures.session_fixture(%{channel: dm, agent_id: ctx.agent.id})
    Timeline.subscribe(dm.id)
    {:ok, _} = Runtime.ensure_channel(dm.id, start_stream: false)
    on_exit(fn -> Runtime.stop_channel(dm.id) end)
    dm_sid = dm_session.engine_session_id

    {:ok, _} = Runtime.post_user_message(dm.id, "hello")
    assert_receive {:prompted, ^dm_sid, _}, 2_000
    assert {:ok, {:queued, :owner}} = Runtime.check_in(dm.id)
    assert_receive {:check_in, true}, 2_000

    {:ok, _} = Runtime.switch_dm_repository(dm.id, other.id)
    assert_receive {:timeline, %{event_type: "repository_switched"}}, 2_000

    # the switch applies once the turn ends, and the queue goes with the session
    emit(dm_sid, :agent_completed)
    assert_receive {:check_in, false}, 2_000
    settle()
    refute_received {:prompted, _, _}
    refute Runtime.check_in_pending?(dm.id)
  end

  test "R5: a lock granted to the owner joins its queued check-in, which stays pending", ctx do
    {:ok, _} = Settings.update(%{serialize_turns: false})
    stub(OC, :pending_permissions, fn _dir, _opts -> {:ok, []} end)
    stub(OC, :pending_questions, fn _dir, _opts -> {:ok, []} end)
    Locks.subscribe(ctx.repository.id)

    busy_reviewer(ctx)
    {:ok, _} = MCPHelpers.call(LockAcquire, %{name: "tests"}, ctx.reviewer_session)
    {:ok, queued} = MCPHelpers.call(LockAcquire, %{name: "tests"}, ctx.session)
    assert queued =~ "in line"

    busy_owner(ctx)
    assert {:ok, {:queued, :owner}} = press(ctx)
    assert_receive {:check_in, true}, 2_000

    # the lock passes to the owner mid-turn: its grant rides on the check-in
    emit(ctx.reviewer_sid, :agent_completed)
    assert_receive {:lock_granted, _}, 2_000
    sync(ctx)
    refute_received {:check_in, false}
    assert ChannelServer.check_in_pending?(ctx.pid)

    emit(ctx.sid, :agent_completed)
    text = assert_check_in_prompt(ctx.sid)
    assert text =~ "You now hold the `tests` lock"
    refute_received {:check_in, false}

    emit(ctx.sid, :agent_completed)
    assert_receive {:check_in, false}, 2_000
  end

  test "R6: synced/1 keeps every return shape and syncs the state in it", ctx do
    flush_check_in()

    state = %ChannelServer{
      channel: ctx.channel,
      turns: %{"ses_x" => %{agent_id: ctx.agent.id, check_in?: true}}
    }

    assert {:reply, :ok, %{check_in_pending?: true} = s, {:continue, :next}} =
             ChannelServer.synced({:reply, :ok, state, {:continue, :next}})

    assert_received {:check_in, true}

    assert {:noreply, %{check_in_pending?: false}, :hibernate} =
             ChannelServer.synced({:noreply, %{s | turns: %{}}, :hibernate})

    assert_received {:check_in, false}
    assert {:noreply, ^s} = ChannelServer.synced({:noreply, s})
    refute_received {:check_in, _}
    assert {:stop, :normal, ^state} = ChannelServer.synced({:stop, :normal, state})
  end

  # -- Never held, never counted ---------------------------------------------------------

  test "R7: a check-in in line runs through a pause that came after it, uncounted", ctx do
    {:ok, _} = Settings.update(%{serialize_turns: true, chatter_pause: true, chatter_limit: 2})
    busy_reviewer(ctx)
    assert {:ok, {:queued, :channel}} = press(ctx)

    # the user's next message resets what was charged; the budget is then
    # spent and the channel pauses, all while the check-in waits
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.reviewer.name} and this")
    sync(ctx)
    :sys.replace_state(ctx.pid, &%{&1 | chatter: 2, paused: []})

    emit(ctx.reviewer_sid, :agent_completed)
    assert_check_in_prompt(ctx.sid)
    state = sync(ctx)
    assert state.chatter == 2
    assert state.paused == []
    # the reviewer's wake waits behind the check-in, then is held; the check-in never was
    assert List.keymember?(state.waiting, {:root, ctx.reviewer.id}, 0)
    assert {:check_in, true} in flush_list()

    emit(ctx.sid, :agent_completed)
    assert_receive {:check_in, false}, 2_000
    state = sync(ctx)
    assert [{{:root, reviewer_id}, _}] = state.paused
    assert reviewer_id == ctx.reviewer.id
    assert state.chatter == 2
  end

  test "R8: merged into a team mention's wake, it keeps the flag and runs through a pause",
       ctx do
    {:ok, _} = Settings.update(%{serialize_turns: true, chatter_pause: true, chatter_limit: 9})

    team =
      Fixtures.team_fixture([ctx.agent, ctx.reviewer], name: "crew-#{Fixtures.unique_suffix()}")

    target = {:root, ctx.agent.id}

    # the reviewer at work: both of the team mention's wakes wait in line
    busy_reviewer(ctx)
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{team.name} look")
    assert {_, %{charge: _}} = List.keyfind(sync(ctx).waiting, target, 0)

    assert {:ok, {:queued, :channel}} = press(ctx)
    assert {_, wake} = List.keyfind(sync(ctx).waiting, target, 0)
    assert wake.user_requested?
    assert %{event_id: _} = wake.check_in
    assert wake.charge

    :sys.replace_state(ctx.pid, &%{&1 | chatter: 9, paused: []})
    emit(ctx.reviewer_sid, :agent_completed)
    assert_check_in_prompt(ctx.sid)
    refute_received {:check_in, false}

    emit(ctx.sid, :agent_completed)
    assert_receive {:check_in, false}, 2_000
  end

  test "R9: a reset wake and Continue while it waits leave the flag; it runs once", ctx do
    {:ok, _} = Settings.update(%{serialize_turns: true, chatter_pause: true, chatter_limit: 2})
    busy_reviewer(ctx)
    assert {:ok, {:queued, :channel}} = press(ctx)

    ChannelServer.wake(ctx.pid, ctx.reviewer.id, "scheduled thing")
    :ok = Runtime.continue(ctx.channel.id)

    assert {_, %{user_requested?: true, check_in: _}} =
             List.keyfind(sync(ctx).waiting, {:root, ctx.agent.id}, 0)

    :sys.replace_state(ctx.pid, &%{&1 | chatter: 2, paused: []})
    emit(ctx.reviewer_sid, :agent_completed)
    assert_check_in_prompt(ctx.sid)
    emit(ctx.sid, :agent_completed)
    assert_receive {:check_in, false}, 2_000
    settle()
    sid = ctx.sid
    refute_received {:prompted, ^sid, _}
    assert check_ins(ctx.channel.id) == 1
  end

  test "R10: the reply comes before the session is created; true follows it", ctx do
    test_pid = self()
    :ok = Runtime.reset_session(ctx.channel.id, ctx.agent.id)

    # runs in the channel's server: it blocks there until the test says go
    stub(OC, :create_session, fn _dir, _attrs, _opts ->
      send(test_pid, {:creating, self()})

      receive do
        :go -> {:ok, %{"id" => "ses_late"}}
      end
    end)

    assert {:ok, :started} = press(ctx)
    assert_receive {:creating, server}, 2_000
    assert server == ctx.pid
    refute_received {:check_in, true}

    send(server, :go)
    assert_receive {:check_in, true}, 2_000
    assert_check_in_prompt("ses_late")
  end

  # -- Merging, and the stall clock -------------------------------------------------------

  test "a user message while it waits joins it: one turn with both, pending until it ends",
       ctx do
    busy_owner(ctx)
    assert {:ok, {:queued, :owner}} = press(ctx)
    assert_receive {:check_in, true}, 2_000
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "also, is the parser done?")
    sync(ctx)

    emit(ctx.sid, :agent_completed)
    text = assert_check_in_prompt(ctx.sid)
    assert text =~ "also, is the parser done?"
    refute_received {:check_in, false}

    emit(ctx.sid, :agent_completed)
    assert_receive {:check_in, false}, 2_000
    settle()
    refute_received {:prompted, _, _}
  end

  test "R14: a check-in turn leaves the stall clock alone; merged under a user message it does not",
       ctx do
    playbook =
      playbook_fixture("flow-#{Fixtures.unique_suffix()}", [{"plan", "Plan", "coordinator"}])

    {:ok, run, false} =
      Runs.start(%{
        playbook: playbook,
        channel: ctx.channel,
        coordinator: ctx.agent,
        started_by_agent_id: ctx.agent.id,
        brief: "b"
      })

    old = DateTime.add(DateTime.utc_now(), -3600, :second)

    age = fn ->
      Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [last_activity_at: old])
    end

    age.()

    assert {:ok, :started} = press(ctx)
    assert_check_in_prompt(ctx.sid)
    sync(ctx)
    assert DateTime.compare(Runs.get!(run.id).last_activity_at, old) == :eq

    # a user's message merged into a waiting check-in runs as their turn
    emit(ctx.sid, :agent_completed)
    assert_receive {:check_in, false}, 2_000
    busy_owner(ctx)
    assert {:ok, {:queued, :owner}} = press(ctx)
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "and the plan?")
    sync(ctx)
    age.()

    emit(ctx.sid, :agent_completed)
    assert_check_in_prompt(ctx.sid)
    sync(ctx)
    assert DateTime.compare(Runs.get!(run.id).last_activity_at, old) == :gt
  end

  test "R14b: merged into a waiting delegation report, the turn runs as a check-in and leaves the stall clock",
       ctx do
    {:ok, _} = Settings.update(%{serialize_turns: false})

    playbook =
      playbook_fixture("flow-#{Fixtures.unique_suffix()}", [{"plan", "Plan", "coordinator"}])

    {:ok, run, false} =
      Runs.start(%{
        playbook: playbook,
        channel: ctx.channel,
        coordinator: ctx.agent,
        started_by_agent_id: ctx.agent.id,
        brief: "b"
      })

    {:ok, delegation} =
      Delegations.create(%{
        channel_id: ctx.channel.id,
        from_agent_id: ctx.agent.id,
        to_agent_id: ctx.reviewer.id,
        description: "Find the callers"
      })

    reviewer_sid = ctx.reviewer_sid
    assert_receive {:prompted, ^reviewer_sid, _}, 2_000

    # the report waits on the busy owner's session; the press joins it
    busy_owner(ctx)
    {:ok, _} = Delegations.complete(Delegations.get!(delegation.id), "three callers")
    sync(ctx)
    assert {:ok, {:queued, :owner}} = press(ctx)
    old = DateTime.add(DateTime.utc_now(), -3600, :second)
    Repo.update_all(from(r in Run, where: r.id == ^run.id), set: [last_activity_at: old])

    emit(ctx.sid, :agent_completed)
    text = assert_check_in_prompt(ctx.sid)
    assert text =~ "three callers"
    sync(ctx)
    assert DateTime.compare(Runs.get!(run.id).last_activity_at, old) == :eq
  end

  test "B-card: an owner waiting on the user's card gets a queued check-in", ctx do
    busy_owner(ctx)

    emit(ctx.sid, :question_required, %{
      request: %{
        "id" => "que_check_in",
        "sessionID" => ctx.sid,
        "questions" => [%{"question" => "Which port?", "options" => [%{"label" => "4100"}]}],
        "tool" => %{"messageID" => "msg_1", "callID" => "call_1"}
      }
    })

    assert_receive {:timeline, %{event_type: "question_requested"}}, 2_000
    assert {:ok, {:queued, :owner}} = press(ctx)
    assert_receive {:check_in, true}, 2_000
    sid = ctx.sid
    refute_received {:prompted, ^sid, _}

    emit(ctx.sid, :agent_completed)
    assert_check_in_prompt(ctx.sid)
  end

  test "B-lift-busy: a press that lifts the hold while the owner works stays queued behind it",
       ctx do
    {:ok, _} = Settings.update(%{serialize_turns: false, chatter_pause: true, chatter_limit: 1})
    busy_owner(ctx)

    {:ok, _} =
      Delegations.create(%{
        channel_id: ctx.channel.id,
        from_agent_id: ctx.agent.id,
        to_agent_id: ctx.reviewer.id,
        description: "Review the parser"
      })

    assert_receive {:chatter, :paused}, 2_000

    assert {:ok, :lifted_hold} = press(ctx)
    assert_receive {:chatter, :resumed}, 2_000
    assert_receive {:check_in, true}, 2_000
    sid = ctx.sid
    refute_received {:prompted, ^sid, _}
    assert Runtime.check_in_pending?(ctx.channel.id)

    emit(ctx.sid, :agent_completed)
    text = assert_check_in_prompt(ctx.sid)
    assert text =~ "Held and dropped when the user's check-in lifted the hold"
  end

  test "B-no-start: check_in_pending?/1 never starts a channel's process" do
    other = Fixtures.scenario()
    assert Canopy.Runtime.Supervisor.whereis(other.channel.id) == nil
    refute Runtime.check_in_pending?(other.channel.id)
    assert Canopy.Runtime.Supervisor.whereis(other.channel.id) == nil
  end

  test "an owner removed from the members: no owner, no line", ctx do
    Repo.delete_all(
      from(m in Channels.ChannelAgent,
        where: m.channel_id == ^ctx.channel.id and m.agent_id == ^ctx.agent.id
      )
    )

    assert {:error, :no_owner} = press(ctx)
    settle()
    assert check_ins(ctx.channel.id) == 0
    refute_received {:prompted, _, _}
  end

  test "an assistant (PA) chat has no owner to check in with", ctx do
    Repo.update_all(from(c in Channels.Channel, where: c.id == ^ctx.channel.id),
      set: [kind: "pa"]
    )

    assert {:error, :no_owner} = press(ctx)
    assert check_ins(ctx.channel.id) == 0
  end

  test "terminate sends false when one was pending", ctx do
    busy_owner(ctx)
    assert {:ok, {:queued, :owner}} = press(ctx)
    assert_receive {:check_in, true}, 2_000
    Runtime.stop_channel(ctx.channel.id)
    assert_receive {:check_in, false}, 2_000
    refute Runtime.check_in_pending?(ctx.channel.id)
  end

  test "a snapshot that fails to build still sends the check-in, saying so", ctx do
    busy_owner(ctx)
    assert {:ok, {:queued, :owner}} = press(ctx)
    assert_receive {:check_in, true}, 2_000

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

    assert inspect(:sys.get_state(ctx.pid).queues) =~ ":not_a_time" or
             inspect(:sys.get_state(ctx.pid).waiting) =~ ":not_a_time"

    emit(ctx.sid, :agent_completed)
    text = assert_check_in_prompt(ctx.sid)
    assert text =~ "(snapshot unavailable"
    assert text =~ "**Check-in: <the goal in a few words>**"
    assert Runtime.check_in_pending?(ctx.channel.id)
  end
end
