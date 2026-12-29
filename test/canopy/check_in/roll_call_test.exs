defmodule Canopy.CheckIn.RollCallTest do
  # sync: it writes many rows, and an async neighbour waiting on its writer
  # lock past busy_timeout fails with "Database busy"
  use Canopy.DataCase, async: false

  alias Canopy.{Delegations, Fixtures, Messages, Repo, Timeline}
  alias Canopy.CheckIn.RollCall
  alias Canopy.Messages.Message
  alias Canopy.Runtime.Prompts
  alias Canopy.Timeline.Event

  setup do
    reviewer = Fixtures.agent_fixture(%{name: "reviewer#{Fixtures.unique_suffix()}"})
    ctx = Fixtures.scenario(members: [reviewer])

    {:ok, delegation} =
      Delegations.create(%{
        channel_id: ctx.channel.id,
        from_agent_id: ctx.agent.id,
        to_agent_id: reviewer.id,
        description: "Review the parser"
      })

    # the delegation's own event is the reviewer's last activity only if it is its own
    Map.merge(ctx, %{reviewer: reviewer, delegation: delegation})
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  defp age_events(channel_id, agent_id, seconds) do
    Repo.update_all(
      from(e in Event, where: e.channel_id == ^channel_id and e.agent_id == ^agent_id),
      set: [inserted_at: ago(seconds)]
    )
  end

  # an owner message mentioning the reviewer; `check_in?` puts it in a check-in turn's message_ids
  defp owner_mention(ctx, seconds_ago, check_in?) do
    {:ok, message} =
      Messages.post_agent_message(
        ctx.channel.id,
        ctx.agent.id,
        "@#{ctx.reviewer.name} where is it?"
      )

    Repo.update_all(from(m in Message, where: m.id == ^message.id),
      set: [inserted_at: ago(seconds_ago)]
    )

    {:ok, turn} =
      Timeline.record(%{
        channel_id: ctx.channel.id,
        agent_id: ctx.agent.id,
        event_type: "agent_turn_completed",
        payload: %{"message_ids" => [message.id], "check_in" => check_in?}
      })

    Repo.update_all(from(e in Event, where: e.ref_id == ^message.id or e.id == ^turn.id),
      set: [inserted_at: ago(seconds_ago)]
    )

    message
  end

  defp entry(ctx, live \\ %{}, reported \\ %{}) do
    assert [entry] =
             ctx.channel.id
             |> RollCall.build(live, DateTime.utc_now(), reported)
             |> Enum.filter(&(&1.agent_id == ctx.reviewer.id))

    entry
  end

  test "an idle delegate with no pokes: poke", ctx do
    e = entry(ctx)
    assert e.verdict == :poke
    assert e.pokes == 0
    assert [%{kind: :delegation, id: id, what: "Review the parser"}] = e.owes
    assert id == ctx.delegation.id
  end

  test "each live state leaves it alone, saying why", ctx do
    for {state, why} <- [
          running: "running",
          queued: "queued behind a turn",
          waiting_on_card: "waiting on a card",
          held: "held"
        ] do
      assert %{verdict: :leave, why: ^why} = entry(ctx, %{ctx.reviewer.id => state})
    end
  end

  test "active under 10 minutes ago: left alone", ctx do
    {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "on it")
    age_events(ctx.channel.id, ctx.reviewer.id, 9 * 60)
    assert %{verdict: :leave, why: "active 9 min ago"} = entry(ctx)

    age_events(ctx.channel.id, ctx.reviewer.id, 10 * 60)
    assert %{verdict: :poke, quiet_for: "10 min"} = entry(ctx)
  end

  test "pokes are the owner's mentions in check-in turns only", ctx do
    # an ordinary coordination mention doesn't count
    owner_mention(ctx, 20 * 60, false)
    assert %{verdict: :poke, pokes: 0} = entry(ctx)

    owner_mention(ctx, 5 * 60, true)
    assert %{verdict: :poked, pokes: 1} = entry(ctx)
  end

  test "one poke over 15 minutes old: poke again; two: stuck; the agent's post answers them",
       ctx do
    owner_mention(ctx, 20 * 60, true)
    assert %{verdict: :poke, pokes: 1} = entry(ctx)

    owner_mention(ctx, 16 * 60, true)
    assert %{verdict: :stuck, pokes: 2, reported_at: nil} = entry(ctx)

    reported = %{ctx.reviewer.id => DateTime.to_iso8601(ago(60))}
    assert %{verdict: :stuck, reported_at: "" <> _} = entry(ctx, %{}, reported)

    {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "here")
    age_events(ctx.channel.id, ctx.reviewer.id, 11 * 60)
    assert %{verdict: :poke, pokes: 0} = entry(ctx)
  end

  test "the owner is listed but never poked", ctx do
    {:ok, _} =
      Delegations.create(%{
        channel_id: ctx.channel.id,
        from_agent_id: ctx.reviewer.id,
        to_agent_id: ctx.agent.id,
        description: "Decide"
      })

    assert %{verdict: :leave, why: "the owner"} =
             ctx.channel.id |> RollCall.build() |> Enum.find(&(&1.agent_id == ctx.agent.id))
  end

  test "an inactive delegate is left alone", ctx do
    {:ok, _} = Canopy.Agents.update(ctx.reviewer, %{active: false})
    assert %{verdict: :leave, why: "inactive"} = entry(ctx)
  end

  test "fingerprint: sorted [[agent_id, verdict]] strings", ctx do
    assert RollCall.fingerprint(RollCall.build(ctx.channel.id)) == [[ctx.reviewer.id, "poke"]]
  end

  test "reported_after: adds only the prompt's stuck agents still stuck, removes the cleared" do
    now = DateTime.utc_now()
    old = DateTime.to_iso8601(ago(600))

    # stuck only at turn end (the turn sent the second poke): not reported yet
    assert RollCall.reported_after(%{}, [], ["a"], now) == %{}
    # stuck in the prompt and still stuck: reported now
    assert RollCall.reported_after(%{}, ["a"], ["a"], now) == %{"a" => DateTime.to_iso8601(now)}
    # already reported keeps its time; cleared is removed
    assert RollCall.reported_after(%{"a" => old, "b" => old}, ["a"], ["a"], now) == %{"a" => old}
  end

  test "the prompt's roll-call lines" do
    base = %{
      agent: "frontend",
      agent_id: "a",
      owes: [%{kind: :delegation, id: "dl_1", what: "Caret"}]
    }

    assert Prompts.roll_call_line(
             Map.merge(base, %{
               verdict: :poke,
               why: nil,
               quiet_for: "14 min",
               pokes: 0,
               last_poke: nil
             })
           ) == "`frontend` owes dl_1 \"Caret\": idle 14 min, poked 0 times → poke"

    assert Prompts.roll_call_line(
             Map.merge(base, %{
               verdict: :stuck,
               why: nil,
               quiet_for: "40 min",
               pokes: 2,
               last_poke: "5 min",
               reported_at: "10:44"
             })
           ) ==
             "`frontend` owes dl_1 \"Caret\": idle 40 min, 2 pokes unanswered → stuck (reported 10:44)"

    assert Prompts.roll_call_line(%{
             agent: "test",
             owes: [%{kind: :step, id: "verify", what: "Verify"}],
             verdict: :leave,
             why: "queued behind a turn"
           }) == "`test` owes step verify: queued behind a turn → leave"
  end
end
