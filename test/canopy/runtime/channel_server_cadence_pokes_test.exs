defmodule Canopy.Runtime.ChannelServerCadencePokesTest do
  @moduledoc """
  Pokes across real turns in the channel's server (verify plan P4): behind a
  busy owner, only the check-in turn's own posts are pokes. OpenCode is a Mox
  double.
  """
  use Canopy.DataCase, async: false

  import Mox
  import Canopy.PlaybookHelpers

  alias Canopy.{Fixtures, Messages, Repo, Runtime, Timeline}
  alias Canopy.CheckIn.{Cadence, RollCall}
  alias Canopy.Engine.Event
  alias Canopy.OpenCode.EventStream

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    reviewer = Fixtures.agent_fixture(%{name: "reviewer#{Fixtures.unique_suffix()}"})
    other = Fixtures.agent_fixture(%{name: "other#{Fixtures.unique_suffix()}"})
    ctx = Fixtures.scenario(members: [reviewer, other])
    Fixtures.session_fixture(%{channel: ctx.channel, agent_id: reviewer.id})
    Fixtures.session_fixture(%{channel: ctx.channel, agent_id: other.id})
    Timeline.subscribe(ctx.channel.id)
    stub_engine(self(), ctx.repository)
    {:ok, pid} = Runtime.ensure_channel(ctx.channel.id, start_stream: false)
    on_exit(fn -> Runtime.stop_channel(ctx.channel.id) end)
    {:ok, _} = Cadence.set(ctx.channel.id, "15m")

    Map.merge(ctx, %{
      reviewer: reviewer,
      other: other,
      pid: pid,
      sid: ctx.session.engine_session_id
    })
  end

  defp emit(sid, type) do
    Phoenix.PubSub.broadcast(
      Canopy.PubSub,
      EventStream.session_topic(sid),
      {:engine_event, %Event{type: type, session_id: sid, data: %{}, raw_type: "test"}}
    )
  end

  defp tick(ctx), do: Runtime.check_in(ctx.channel.id, by: :cadence, every: "15m")
  defp sync(ctx), do: :sys.get_state(ctx.pid)

  defp prompt(sid) do
    assert_receive {:prompted, ^sid, body}, 2_000
    prompt_text(body)
  end

  defp end_turn(ctx) do
    emit(ctx.sid, :agent_completed)
    assert_receive {:timeline, %{event_type: "agent_turn_completed", agent_id: id} = e}, 2_000
    assert id == ctx.agent.id
    sync(ctx)
    e
  end

  defp ago(minutes), do: DateTime.add(DateTime.utc_now(), -minutes * 60, :second)

  # rows written straight to the database, so the server routes nothing
  defp quietly(changeset, at),
    do: changeset |> Ecto.Changeset.put_change(:inserted_at, at) |> Repo.insert!()

  defp owes(ctx, agent, what) do
    quietly(
      Canopy.Delegations.Delegation.changeset(%Canopy.Delegations.Delegation{}, %{
        channel_id: ctx.channel.id,
        from_agent_id: ctx.agent.id,
        to_agent_id: agent.id,
        description: what
      }),
      ago(60)
    )
  end

  defp pokes_of(ctx, agent) do
    ctx.channel.id
    |> RollCall.build()
    |> Enum.find(&(&1.agent_id == agent.id))
    |> Map.fetch!(:pokes)
  end

  test "P4: behind the owner's ordinary turn, that turn's mention is not a poke; the check-in turn's is",
       ctx do
    owes(ctx, ctx.reviewer, "Review the parser")
    owes(ctx, ctx.other, "Write the docs")

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.agent.name} look at #42")
    prompt(ctx.sid)
    assert {:ok, {:queued, :owner}} = tick(ctx)

    # the owner's ordinary turn hands over to the reviewer
    {:ok, _} =
      Messages.post_agent_message(
        ctx.channel.id,
        ctx.agent.id,
        "@#{ctx.reviewer.name} over to you"
      )

    sync(ctx)
    first = end_turn(ctx)
    refute first.payload["check_in"] == true

    # then the queued tick runs, and its turn pokes the other agent
    assert prompt(ctx.sid) =~ "Canopy's scheduled check-in (every 15m) fired."

    {:ok, _} =
      Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "@#{ctx.other.name} where is it?")

    sync(ctx)
    second = end_turn(ctx)
    assert second.payload["check_in"] == true

    assert pokes_of(ctx, ctx.reviewer) == 0
    assert pokes_of(ctx, ctx.other) == 1
  end
end
