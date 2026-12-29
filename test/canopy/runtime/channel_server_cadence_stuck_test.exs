defmodule Canopy.Runtime.ChannelServerCadenceStuckTest do
  @moduledoc """
  The scheduled check-in's edges in the channel's server, from the round-2
  test plan: when a stuck agent counts as reported (ST1/T6g, ST5, ST6, ST8),
  which owner turn carries the check-in flag (P4/P10), and the order of the
  tick's skip rows (T7). OpenCode is a Mox double.
  """
  use Canopy.DataCase, async: false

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

  defp cadence_lines(channel_id) do
    Repo.all(
      from e in Timeline.Event,
        where: e.channel_id == ^channel_id and e.event_type == "check_in_requested",
        select: e.payload
    )
    |> Enum.count(&(&1["by"] == "cadence"))
  end

  defp prompt(sid) do
    assert_receive {:prompted, ^sid, body}, 2_000
    prompt_text(body)
  end

  defp end_turn(ctx) do
    emit(ctx.sid, :agent_completed)
    assert_receive {:timeline, %{event_type: "agent_turn_completed"}}, 2_000
    assert_receive {:check_in, false}, 2_000
    sync(ctx)
  end

  defp run_tick(ctx) do
    assert {:ok, :started} = tick(ctx)
    text = prompt(ctx.sid)
    end_turn(ctx)
    text
  end

  # a skipped tick: the reason, and no line, no prompt, no broadcast
  defp assert_skipped(ctx, reason) do
    flush_check_in()
    lines = cadence_lines(ctx.channel.id)
    assert {:skipped, ^reason} = tick(ctx)
    settle()
    assert cadence_lines(ctx.channel.id) == lines
    sid = ctx.sid
    refute_received {:prompted, ^sid, _}
    refute_received {:check_in, true}
  end

  defp flush_check_in do
    receive do
      {:check_in, _} -> flush_check_in()
    after
      0 -> :ok
    end
  end

  defp reported(ctx), do: Map.keys(Cadence.check_state(ctx.channel.id)["stuck_reported"] || %{})

  defp quietly(changeset, at \\ DateTime.utc_now()),
    do: changeset |> Ecto.Changeset.put_change(:inserted_at, at) |> Repo.insert!()

  defp quiet_event(ctx, attrs, at \\ DateTime.utc_now()) do
    quietly(
      Timeline.Event.changeset(%Timeline.Event{}, Map.put(attrs, :channel_id, ctx.channel.id)),
      at
    )
  end

  defp reply(ctx, at \\ DateTime.utc_now()),
    do: quiet_event(ctx, %{agent_id: ctx.reviewer.id, event_type: "message", payload: %{}}, at)

  # the reviewer owes a delegation and has two unanswered check-in pokes: stuck
  defp stuck_reviewer(ctx) do
    quietly(
      Canopy.Delegations.Delegation.changeset(%Canopy.Delegations.Delegation{}, %{
        channel_id: ctx.channel.id,
        from_agent_id: ctx.agent.id,
        to_agent_id: ctx.reviewer.id,
        description: "Review the parser"
      })
    )

    for minutes <- [40, 20] do
      at = DateTime.add(DateTime.utc_now(), -minutes * 60, :second)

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
  end

  describe "stuck, reported" do
    test "ST1/T6g: an unreported stuck agent alone makes an unchanged tick run; once reported it skips",
         ctx do
      stuck_reviewer(ctx)
      assert run_tick(ctx) =~ ~r/2 pokes unanswered → stuck$/m
      assert reported(ctx) == [ctx.reviewer.id]
      assert_skipped(ctx, :unchanged)

      # same events, same roll call; only the report is gone
      :ok = Cadence.note_checked(ctx.channel.id, %{"stuck_reported" => %{}})
      text = run_tick(ctx)
      assert text =~ ~r/→ stuck$/m
      refute text =~ ~r/→ stuck \(reported/m
      assert reported(ctx) == [ctx.reviewer.id]
      assert_skipped(ctx, :unchanged)
    end

    test "ST8: stuck when the prompt went out, replied during the turn: not reported", ctx do
      stuck_reviewer(ctx)
      assert {:ok, :started} = tick(ctx)
      assert prompt(ctx.sid) =~ ~r/→ stuck$/m

      reply(ctx)
      end_turn(ctx)

      reviewer_id = ctx.reviewer.id
      cs = Cadence.check_state(ctx.channel.id)
      refute Map.has_key?(cs["stuck_reported"] || %{}, reviewer_id)
      refute [reviewer_id, "stuck"] in cs["roll_call"]
    end

    test "ST5: a reported agent who replies is dropped from the report, and is new when stuck again",
         ctx do
      stuck_reviewer(ctx)
      run_tick(ctx)
      assert reported(ctx) == [ctx.reviewer.id]

      answer = reply(ctx)
      assert run_tick(ctx) =~ "active"
      assert reported(ctx) == []

      # the answer moves back before both pokes: stuck again, and new again
      Repo.update_all(from(e in Timeline.Event, where: e.id == ^answer.id),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), -60 * 60, :second)]
      )

      other = Fixtures.agent_fixture(%{name: "designer#{Fixtures.unique_suffix()}"})
      quiet_event(ctx, %{agent_id: other.id, event_type: "message", payload: %{}})

      text = run_tick(ctx)
      assert text =~ ~r/→ stuck$/m
      refute text =~ ~r/→ stuck \(reported/m
      assert reported(ctx) == [ctx.reviewer.id]
    end

    test "ST6: with no cadence a press lists a stuck agent as plain stuck, and nothing is stored",
         ctx do
      {:ok, nil} = Cadence.set(ctx.channel.id, "off")
      stuck_reviewer(ctx)
      assert {:ok, :started} = press(ctx)
      text = prompt(ctx.sid)
      assert text =~ ~r/→ stuck$/m
      refute text =~ ~r/→ stuck \(reported/m
      end_turn(ctx)
      assert Cadence.check_state(ctx.channel.id) == nil
    end
  end

  test "P4/P10: behind a busy owner, only the check-in turn carries the flag", ctx do
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "what's next?")
    _ = prompt(ctx.sid)
    assert {:ok, {:queued, :owner}} = tick(ctx)

    emit(ctx.sid, :agent_completed)

    assert_receive {:timeline, %{event_type: "agent_turn_completed", payload: first}}, 2_000
    refute first["check_in"]
    refute first["trigger"] == "check_in_scheduled"

    assert prompt(ctx.sid) =~ "Canopy's scheduled check-in (every 15m) fired."
    emit(ctx.sid, :agent_completed)

    assert_receive {:timeline,
                    %{
                      event_type: "agent_turn_completed",
                      payload: %{"trigger" => "check_in_scheduled", "check_in" => true}
                    }},
                   2_000
  end

  describe "T7: skip row order" do
    test "no owner wins over held", ctx do
      {:ok, _} = Runtime.stop_all(ctx.channel.id)
      {:ok, _} = Agents.update(ctx.agent, %{active: false})
      assert_skipped(ctx, :no_owner)
    end

    test "held wins over the spend limit", ctx do
      {:ok, _} =
        Timeline.record(%{
          channel_id: ctx.channel.id,
          agent_id: ctx.agent.id,
          event_type: "agent_turn_completed",
          payload: %{"cost" => 2.0}
        })

      {:ok, _} = Channels.set_spend_limit(ctx.channel, 1.0)
      {:ok, _} = Runtime.stop_all(ctx.channel.id)
      assert_skipped(ctx, :held)
    end
  end

  test "a press at the spend limit is refused even with a tick waiting in line", ctx do
    {:ok, _} = Settings.update(%{serialize_turns: true})
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.reviewer.name} look at #42")
    sid = ctx.reviewer_sid
    assert_receive {:prompted, ^sid, _}, 2_000
    assert {:ok, {:queued, :channel}} = tick(ctx)
    # the tick is in line before the limit is crossed
    assert [{_, %{trigger: "check_in_scheduled"}}] = sync(ctx).waiting

    {:ok, _} =
      Timeline.record(%{
        channel_id: ctx.channel.id,
        agent_id: ctx.agent.id,
        event_type: "agent_turn_completed",
        payload: %{"cost" => 2.0}
      })

    {:ok, _} = Channels.set_spend_limit(ctx.channel, 1.0)
    assert {:error, :limit_reached} = press(ctx)
    refute_received {:timeline, %{event_type: "check_in_requested", payload: %{"by" => "user"}}}
  end
end
