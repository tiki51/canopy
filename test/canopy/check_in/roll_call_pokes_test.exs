defmodule Canopy.CheckIn.RollCallPokesTest do
  @moduledoc """
  What counts as a poke in the roll call (verify plan §1.4): only the owner's
  direct @mentions in its check-in turns, in the last day. A team mention or
  @here reaches the agent but is not a poke of it.
  """
  use Canopy.DataCase, async: false

  alias Canopy.{Delegations, Fixtures, Messages, Repo, Timeline}
  alias Canopy.CheckIn.RollCall
  alias Canopy.Messages.Message
  alias Canopy.Timeline.Event

  setup do
    reviewer = Fixtures.agent_fixture(%{name: "reviewer#{Fixtures.unique_suffix()}"})
    other = Fixtures.agent_fixture(%{name: "other#{Fixtures.unique_suffix()}"})
    ctx = Fixtures.scenario(members: [reviewer, other])

    {:ok, _} =
      Delegations.create(%{
        channel_id: ctx.channel.id,
        from_agent_id: ctx.agent.id,
        to_agent_id: reviewer.id,
        description: "Review the parser"
      })

    Map.merge(ctx, %{reviewer: reviewer, other: other})
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  # `body` posted by `agent_id` in a check-in turn, `seconds_ago`
  defp check_in_post(ctx, agent_id, body, seconds_ago) do
    {:ok, message} = Messages.post_agent_message(ctx.channel.id, agent_id, body)

    {:ok, turn} =
      Timeline.record(%{
        channel_id: ctx.channel.id,
        agent_id: agent_id,
        event_type: "agent_turn_completed",
        payload: %{"message_ids" => [message.id], "check_in" => true}
      })

    Repo.update_all(from(m in Message, where: m.id == ^message.id),
      set: [inserted_at: ago(seconds_ago)]
    )

    Repo.update_all(from(e in Event, where: e.ref_id == ^message.id or e.id == ^turn.id),
      set: [inserted_at: ago(seconds_ago)]
    )

    message
  end

  defp reviewer_entry(ctx) do
    ctx.channel.id |> RollCall.build() |> Enum.find(&(&1.agent_id == ctx.reviewer.id))
  end

  test "a direct mention in a check-in turn is a poke (control)", ctx do
    check_in_post(ctx, ctx.agent.id, "@#{ctx.reviewer.name} where is it?", 5 * 60)
    assert %{pokes: 1, verdict: :poked} = reviewer_entry(ctx)
  end

  test "a team mention in a check-in turn is not a poke of its members", ctx do
    team = Fixtures.team_fixture([ctx.reviewer, ctx.other])
    message = check_in_post(ctx, ctx.agent.id, "@#{team.name} status, everyone?", 5 * 60)
    # the team reached the reviewer...
    assert ctx.reviewer.id in message.mentions
    # ...but the owner didn't poke it
    assert %{pokes: 0, verdict: :poke} = reviewer_entry(ctx)
  end

  test "@here in a check-in turn is not a poke", ctx do
    message = check_in_post(ctx, ctx.agent.id, "@here where do things stand?", 5 * 60)
    assert ctx.reviewer.id in message.mentions
    assert %{pokes: 0, verdict: :poke} = reviewer_entry(ctx)
  end

  test "another agent's mention in its own check-in-flagged turn is not a poke", ctx do
    check_in_post(ctx, ctx.other.id, "@#{ctx.reviewer.name} where is it?", 5 * 60)
    assert %{pokes: 0} = reviewer_entry(ctx)
  end

  test "a poke over a day old is not counted", ctx do
    check_in_post(ctx, ctx.agent.id, "@#{ctx.reviewer.name} where is it?", 25 * 3600)
    assert %{pokes: 0, verdict: :poke} = reviewer_entry(ctx)
  end
end
