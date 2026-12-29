defmodule Canopy.CheckIn.CadenceVerifyTest do
  @moduledoc """
  Check in round 2 cases from the verify plan the build's tests leave out:
  the scheduled trigger's labels (T17), task updates that don't complete the
  task (A2), and stopping with no cadence (A9).
  """
  use Canopy.DataCase, async: false

  alias Canopy.{Fixtures, Repo, Runtime, Tasks, Timeline}
  alias Canopy.CheckIn.Cadence

  setup do
    ctx = Fixtures.scenario()
    on_exit(fn -> Runtime.stop_channel(ctx.channel.id) end)
    ctx
  end

  defp cleared_lines(channel_id) do
    Repo.aggregate(
      from(e in Timeline.Event,
        where: e.channel_id == ^channel_id and e.event_type == "check_in_cadence_cleared"
      ),
      :count
    )
  end

  test "T17: the scheduled trigger routes as a check-in and is labelled in Costs", ctx do
    assert Canopy.Runtime.Routing.kind_for_trigger("check_in_scheduled") == "check_in"

    {:ok, _} =
      Timeline.record(%{
        channel_id: ctx.channel.id,
        agent_id: ctx.agent.id,
        event_type: "agent_turn_completed",
        payload: %{"trigger" => "check_in_scheduled", "cost" => 0.01}
      })

    labels = Canopy.Costs.by_trigger() |> Enum.map(&inspect/1) |> Enum.join("\n")
    assert labels =~ "scheduled check-ins"
  end

  test "A2: a task update that doesn't complete the task leaves the cadence alone", ctx do
    cid = ctx.channel.id
    {:ok, _} = Cadence.set(cid, "15m")
    task = Tasks.for_channel(cid)

    {:ok, task} = Tasks.update(task, %{title: "A new title"})
    assert %{every: "15m"} = Cadence.get(cid)

    {:ok, _} = Tasks.update(task, %{status: "blocked"})
    assert %{every: "15m"} = Cadence.get(cid)
    assert cleared_lines(cid) == 0
  end

  test "A9: stopping with no cadence is a no-op with no line", ctx do
    assert :ok = Cadence.stop(ctx.channel.id, "task_completed")
    assert cleared_lines(ctx.channel.id) == 0
  end
end
