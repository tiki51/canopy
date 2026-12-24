defmodule Canopy.CheckInTest do
  use Canopy.DataCase, async: true

  alias Canopy.{CheckIn, Costs, Delegations, Fixtures, Handoffs, Repo, Timeline}
  alias Canopy.CheckIn.Snapshot
  alias Canopy.Runtime.Prompts
  alias Canopy.Timeline.Event

  defp record(channel, attrs) do
    {:ok, event} =
      Timeline.record(Map.merge(%{channel_id: channel.id, ref_id: channel.id}, attrs))

    event
  end

  defp at(event, seconds_ago) do
    at = DateTime.add(DateTime.utc_now(), -seconds_ago, :second)
    Repo.update_all(from(e in Event, where: e.id == ^event.id), set: [inserted_at: at])
    at
  end

  defp check_in(channel), do: record(channel, %{event_type: "check_in_requested", payload: %{}})

  describe "previous_at/2" do
    test "the newest earlier check-in in the channel, never the current one or another channel's" do
      ctx = Fixtures.scenario()
      other = Fixtures.scenario()
      assert CheckIn.previous_at(ctx.channel.id, "evt_zzzz") == nil

      first = check_in(ctx.channel)
      first_at = at(first, 600)
      _elsewhere = check_in(other.channel)
      current = check_in(ctx.channel)

      assert CheckIn.previous_at(ctx.channel.id, current.id) == first_at
      assert CheckIn.previous_at(ctx.channel.id, first.id) == nil
    end
  end

  describe "Snapshot.build/2" do
    setup do
      reviewer = Fixtures.agent_fixture(%{name: "reviewer" <> Fixtures.unique_suffix()})
      Map.put(Fixtures.scenario(members: [reviewer]), :reviewer, reviewer)
    end

    test "goal from the task, open work, the activity window, spend", ctx do
      {:ok, open} =
        Delegations.create(%{
          channel_id: ctx.channel.id,
          from_agent_id: ctx.agent.id,
          to_agent_id: ctx.reviewer.id,
          description: "Write the parser\nwith details"
        })

      {:ok, done} =
        Delegations.create(%{
          channel_id: ctx.channel.id,
          from_agent_id: ctx.agent.id,
          to_agent_id: ctx.reviewer.id,
          description: "Old job"
        })

      {:ok, _} = Delegations.complete(done, "ok")

      {:ok, handoff} =
        Handoffs.request(%{
          channel_id: ctx.channel.id,
          from_agent_id: ctx.agent.id,
          to_agent_id: ctx.reviewer.id,
          summary: "s",
          reason: "you know the parser"
        })

      before = check_in(ctx.channel)
      since = at(before, 3600)
      old = record(ctx.channel, %{event_type: "agent_error", payload: %{"reason" => "old"}})
      at(old, 7200)

      record(ctx.channel, %{
        event_type: "agent_turn_completed",
        agent_id: ctx.agent.id,
        payload: %{"cost" => 1.25}
      })

      {:ok, _} = Canopy.Channels.set_spend_limit(ctx.channel, 5.0)

      s = Snapshot.build(ctx.channel.id, since: since, working: [{ctx.reviewer.id, 240}])

      assert %{kind: :task, title: title} = s.goal
      assert title == ctx.task.title

      assert [%{id: id, description: "Write the parser", from: from, status: "requested"}] =
               s.delegations

      assert id == open.id
      assert from == ctx.agent.name
      assert [%{id: hid, reason: "you know the parser"}] = s.handoffs
      assert hid == handoff.id
      assert s.working == [%{agent: ctx.reviewer.name, duration: "4 min"}]
      assert s.spend == "$1.25 of $5.00"
      assert s.turns == 1
      assert is_binary(s.since)
      # the window starts at the previous check-in: the older error is out
      assert Enum.any?(s.activity, &(&1 =~ "delegation created: Write the parser"))
      refute Enum.any?(s.activity, &(&1 =~ "agent error: old"))
    end

    test "no task falls back to the brief; with no earlier check-in, the last day", ctx do
      Repo.delete!(ctx.task)

      {:ok, _} =
        Canopy.Channels.set_brief(ctx.channel, "Ship the parser", "user")

      old = record(ctx.channel, %{event_type: "agent_error", payload: %{"reason" => "ancient"}})
      at(old, 2 * 24 * 3600)
      record(ctx.channel, %{event_type: "agent_error", payload: %{"reason" => "fresh"}})

      s = Snapshot.build(ctx.channel.id)
      assert s.goal == %{kind: :brief, text: "Ship the parser"}
      assert s.since == nil
      assert s.run == nil
      assert Enum.any?(s.activity, &(&1 =~ "agent error: fresh"))
      refute Enum.any?(s.activity, &(&1 =~ "ancient"))
      assert s.spend == "$0.00 (no limit)"
    end

    test "activity keeps the newest 30 lines and counts the rest", ctx do
      for n <- 1..35,
          do: record(ctx.channel, %{event_type: "agent_error", payload: %{"reason" => "e#{n}"}})

      s = Snapshot.build(ctx.channel.id)
      assert length(s.activity) == 30
      assert s.activity_left_out == 5
      assert List.last(s.activity) =~ "e35"
    end

    test "held wakes are named", ctx do
      s =
        Snapshot.build(ctx.channel.id,
          held: [
            %{agent_id: ctx.reviewer.id, trigger: "delegation", delegation_ids: ["dl_1"]},
            %{agent_id: ctx.agent.id, trigger: "agent", delegation_ids: []}
          ]
        )

      assert s.held == [
               %{agent: ctx.reviewer.name, what: "a delegation, dl_1"},
               %{agent: ctx.agent.name, what: "a message"}
             ]
    end
  end

  describe "Prompts.check_in/1" do
    setup do
      %{
        snapshot: %{
          now: "10:42",
          since: "10:00",
          goal: %{
            kind: :task,
            id: "tsk_1",
            title: "Parser",
            status: "working",
            description: "Build it",
            result: nil
          },
          run: nil,
          delegations: [],
          handoffs: [],
          cards: [%{kind: "sign-off", id: "so_1", agent: "pm", age: "3 min", label: "Pick one"}],
          working: [],
          held: [],
          spend: "$1.00 (no limit)",
          activity: ["10:05 pm: delegation created: Write it"],
          activity_left_out: 0,
          turns: 2
        }
      }
    end

    test "the facts, then the shape, with names in code", %{snapshot: s} do
      text = Prompts.check_in(s)
      assert text =~ "The user pressed Check in."
      assert text =~ "Snapshot from Canopy at 10:42 (since the last check-in at 10:00):"
      assert text =~ "Goal: task tsk_1 \"Parser\" (working)\n  Build it"
      assert text =~ "Playbook: none running"
      assert text =~ "Open delegations: none"
      assert text =~ "- sign-off so_1 from `pm`, 3 min: \"Pick one\""
      assert text =~ "Since then (2 agent turns):\n- 10:05 pm: delegation created: Write it"
      assert text =~ "write agent names in `code`, not @name"
      # a blank line ends the list, so Did now isn't rendered inside the last bullet
      assert text =~ "- **Waiting on you:** …\n\n**Did now:**"
      refute text =~ "Held and dropped"
      refute text =~ "re-send a held item"
    end

    test "held items get their section and their action", %{snapshot: s} do
      text = Prompts.check_in(%{s | held: [%{agent: "frontend", what: "a delegation, dl_1"}]})

      assert text =~
               "Held and dropped when the user's check-in lifted the hold (they did not run):\n- `frontend`: a delegation, dl_1"

      assert text =~ "re-send a held item that still matters"
    end

    test "kept under about 8 KB: activity trimmed first", %{snapshot: s} do
      lines = for n <- 1..200, do: "10:#{n} pm: " <> String.duplicate("x", 100)
      text = Prompts.check_in(%{s | activity: lines})
      assert byte_size(text) <= 8_000
      assert text =~ "(trimmed)"
      assert text =~ "earlier lines not shown"
      assert text =~ "Build it"
    end
  end

  test "Costs names check-in turns" do
    ctx = Fixtures.scenario()

    record(ctx.channel, %{
      event_type: "agent_turn_completed",
      agent_id: ctx.agent.id,
      payload: %{"cost" => 0.5, "trigger" => "check_in"}
    })

    assert %{label: "check-ins"} = Enum.find(Costs.by_trigger(), &(&1.key == "check_in"))
  end

  test "check_in_requested is an event type" do
    assert "check_in_requested" in Event.event_types()
  end
end
