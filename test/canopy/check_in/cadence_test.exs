defmodule Canopy.CheckIn.CadenceTest do
  @moduledoc """
  Scheduled check-ins as a schedule row (`Canopy.CheckIn.Cadence`): setting,
  changing and turning them off, the lines, the job, stopping by itself, and
  staying out of the generic schedule paths.
  """
  use Canopy.DataCase, async: false
  use Oban.Testing, repo: Canopy.Repo, engine: Oban.Engines.Lite, notifier: Oban.Notifiers.PG

  import Mox

  alias Canopy.{Agents, Channels, Fixtures, Repo, Runtime, Schedules, Tasks, Timeline}
  alias Canopy.CheckIn.Cadence
  alias Canopy.MCP.Tools.ScheduleCancel
  alias Canopy.Schedules.{Schedule, Worker}

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    ctx = Fixtures.scenario()
    Timeline.subscribe(ctx.channel.id)
    Schedules.subscribe()
    on_exit(fn -> Runtime.stop_channel(ctx.channel.id) end)
    ctx
  end

  defp lines(channel_id, types) do
    Repo.all(
      from e in Timeline.Event,
        where: e.channel_id == ^channel_id and e.event_type in ^types,
        order_by: [asc: e.id]
    )
  end

  defp schedule_lines(channel_id),
    do: lines(channel_id, ~w(schedule_created schedule_fired schedule_skipped schedule_cancelled
        schedule_paused schedule_resumed))

  defp job_at(schedule_id) do
    Repo.one(
      from j in Oban.Job,
        where: j.worker == "Canopy.Schedules.Worker" and j.state in ["scheduled", "available"],
        where: fragment("json_extract(?, '$.schedule_id') = ?", j.args, ^schedule_id),
        select: j.scheduled_at
    )
  end

  test "intervals/0 in menu order" do
    assert Enum.map(Cadence.intervals(), &elem(&1, 0)) == ["off", "5m", "15m", "1h"]
  end

  test "set: the row, its job, the line, the broadcast", ctx do
    cid = ctx.channel.id
    now = DateTime.utc_now()
    assert {:ok, %{id: id, every: "15m", agent_id: owner_id} = c} = Cadence.set(cid, "15m", now)
    assert owner_id == ctx.agent.id
    assert Cadence.get(cid) == c
    refute Map.has_key?(c, :status)

    gap = DateTime.diff(c.next_run_at, now, :second)
    # diff/3 truncates, so a minute ending at :59.9 gives exactly 14 min
    assert gap >= 14 * 60 and gap <= 15 * 60

    schedule = Schedules.get!(id)
    assert schedule.source == "check_in"
    assert schedule.kind == "recurring"
    assert schedule.created_by_agent_id == nil
    assert_enqueued(worker: Worker, args: %{schedule_id: id})
    assert_receive {:schedules, :changed, ^cid}

    assert [%{agent_id: ^owner_id, payload: p}] = lines(cid, ["check_in_cadence_set"])
    assert p["every"] == "15m"
    assert p["previous"] == nil
    assert p["next_run_at"] == DateTime.to_iso8601(c.next_run_at)
    assert schedule_lines(cid) == []
  end

  test "the cron is anchored to the minute it was set" do
    now = DateTime.utc_now()
    %{minute: m} = Canopy.Schedules.When.to_local_naive(now)

    for {every, cron, max_gap} <- [
          {"5m", "#{rem(m, 5)}-59/5 * * * *", 5 * 60},
          {"15m", "#{rem(m, 15)}-59/15 * * * *", 15 * 60},
          {"1h", "#{m} * * * *", 3600}
        ] do
      assert {:ok, ^cron, next} = Cadence.timing(every, now)
      gap = DateTime.diff(next, now, :second)
      assert gap >= max_gap - 60 and gap <= max_gap, "#{every}: #{gap}"
    end
  end

  test "the same value is a no-op with no line; a change moves the job", ctx do
    cid = ctx.channel.id
    {:ok, c} = Cadence.set(cid, "1h")
    assert {:ok, ^c} = Cadence.set(cid, "1h")
    assert length(lines(cid, ["check_in_cadence_set"])) == 1

    hourly_job = job_at(c.id)
    assert {:ok, c5} = Cadence.set(cid, "5m")
    assert c5.id == c.id
    assert DateTime.diff(c5.next_run_at, DateTime.utc_now(), :second) <= 5 * 60
    # the old job is dropped, so the new one fires at the new time
    new_job = job_at(c.id)
    assert DateTime.compare(new_job, hourly_job) == :lt
    assert abs(DateTime.diff(new_job, c5.next_run_at, :second)) <= 1

    assert [_, %{payload: %{"every" => "5m", "previous" => "1h"}}] =
             lines(cid, ["check_in_cadence_set"])
  end

  test "off: cancelled, no job, the cleared line; off again is a no-op", ctx do
    cid = ctx.channel.id
    {:ok, c} = Cadence.set(cid, "15m")
    assert {:ok, nil} = Cadence.set(cid, "off")
    assert Cadence.get(cid) == nil
    assert Schedules.get!(c.id).status == "cancelled"
    refute job_at(c.id)

    assert [%{payload: %{"every" => "15m", "reason" => "user"}}] =
             lines(cid, ["check_in_cadence_cleared"])

    assert {:ok, nil} = Cadence.set(cid, "off")
    assert length(lines(cid, ["check_in_cadence_cleared"])) == 1
    assert schedule_lines(cid) == []
  end

  test "errors: invalid, archived, the PA channel, no owner; off never checks", ctx do
    cid = ctx.channel.id
    assert {:error, :invalid} = Cadence.set(cid, "7")
    {:ok, _} = Cadence.set(cid, "15m")

    {:ok, _} = Agents.update(ctx.agent, %{active: false})
    assert {:error, :no_owner} = Cadence.set(cid, "5m")
    # off works with an inactive owner
    assert {:ok, nil} = Cadence.set(cid, "off")

    Repo.update_all(from(c in Channels.Channel, where: c.id == ^cid), set: [owner_agent_id: nil])
    assert {:error, :no_owner} = Cadence.set(cid, "5m")

    pa = Fixtures.channel_fixture(%{owner_agent_id: Fixtures.agent_fixture().id})
    Repo.update_all(from(c in Channels.Channel, where: c.id == ^pa.id), set: [kind: "pa"])
    assert {:error, :not_allowed} = Cadence.set(pa.id, "15m")

    other = Fixtures.scenario()
    {:ok, _} = Channels.archive(other.channel)
    assert {:error, :archived} = Cadence.set(other.channel.id, "15m")
  end

  test "resetting refuses", ctx do
    Canopy.Environment.raise_gate()
    on_exit(&Canopy.Environment.lower_gate/0)
    assert {:error, :resetting} = Cadence.set(ctx.channel.id, "15m")
  end

  test "a DM may have one", ctx do
    {:ok, dm} = Channels.ensure_dm(ctx.repository.id, ctx.agent)
    assert {:ok, %{every: "1h"}} = Cadence.set(dm.id, "1h")
  end

  test "the task completed stops it", ctx do
    cid = ctx.channel.id
    {:ok, c} = Cadence.set(cid, "15m")
    {:ok, _} = Tasks.update(Tasks.for_channel(cid), %{status: "completed"})
    assert Cadence.get(cid) == nil
    refute job_at(c.id)

    assert [%{payload: %{"reason" => "task_completed"}}] =
             lines(cid, ["check_in_cadence_cleared"])
  end

  test "archiving stops it, and reopening doesn't bring it back", ctx do
    cid = ctx.channel.id
    {:ok, c} = Cadence.set(cid, "15m")
    {:ok, archived} = Channels.archive(ctx.channel)
    assert Schedules.get!(c.id).status == "cancelled"
    assert [%{payload: %{"reason" => "archived"}}] = lines(cid, ["check_in_cadence_cleared"])

    {:ok, _} = Channels.reopen(archived)
    assert Cadence.get(cid) == nil
    assert schedule_lines(cid) == []
  end

  test "a run that ends stops it", ctx do
    cid = ctx.channel.id
    {:ok, _} = Cadence.set(cid, "15m")
    Canopy.PlaybookHelpers.stub_engine(self(), ctx.repository)

    playbook =
      Canopy.PlaybookHelpers.playbook_fixture("flow-#{Fixtures.unique_suffix()}", [
        {"plan", "Plan", "coordinator"}
      ])

    {:ok, run, false} =
      Canopy.Playbooks.Runs.start(%{
        playbook: playbook,
        channel: ctx.channel,
        coordinator: ctx.agent,
        started_by_agent_id: ctx.agent.id,
        brief: "b"
      })

    assert Cadence.get(cid)
    {:ok, _, :cancelled} = Canopy.Playbooks.Runs.cancel(run, :user, "not needed")
    assert Cadence.get(cid) == nil
    assert [%{payload: %{"reason" => "run_ended"}}] = lines(cid, ["check_in_cadence_cleared"])
  end

  test "deactivating the owner never pauses it, and writes no generic line", ctx do
    cid = ctx.channel.id
    {:ok, c} = Cadence.set(cid, "15m")
    {:ok, _} = Agents.deactivate(ctx.agent)
    assert Schedules.get!(c.id).status == "active"
    assert schedule_lines(cid) == []
  end

  test "left out of capacity and the sidebar counts", ctx do
    {:ok, _} = Cadence.set(ctx.channel.id, "15m")
    assert Schedules.active_counts_by_agent()[ctx.agent.id] == nil

    assert Repo.aggregate(
             from(s in Schedule, where: s.agent_id == ^ctx.agent.id and s.status == "active"),
             :count
           ) == 1

    assert :ok = Schedules.check_capacity(ctx.agent.id, ctx.channel.id)
  end

  test "agents can't cancel it", ctx do
    {:ok, c} = Cadence.set(ctx.channel.id, "15m")
    Canopy.PlaybookHelpers.stub_engine(self(), ctx.repository)
    assert {:error, msg} = Canopy.MCPHelpers.call(ScheduleCancel, %{id: c.id}, ctx)

    assert msg =~ "only the user changes it"
    assert Cadence.get(ctx.channel.id)
  end

  test "a tick with the task already completed stops it (the backstop)", ctx do
    cid = ctx.channel.id
    {:ok, c} = Cadence.set(cid, "15m")

    Repo.update_all(from(t in Canopy.Tasks.Task, where: t.channel_id == ^cid),
      set: [status: "completed"]
    )

    assert :stopped = Cadence.tick(Schedules.get!(c.id), DateTime.utc_now())
    assert Cadence.get(cid) == nil

    assert [%{payload: %{"reason" => "task_completed"}}] =
             lines(cid, ["check_in_cadence_cleared"])
  end

  test "a tick in a channel archived meanwhile stops it", ctx do
    cid = ctx.channel.id
    {:ok, c} = Cadence.set(cid, "15m")
    Repo.update_all(from(ch in Channels.Channel, where: ch.id == ^cid), set: [status: "archived"])
    assert :stopped = Cadence.tick(Schedules.get!(c.id), DateTime.utc_now())
    assert [%{payload: %{"reason" => "archived"}}] = lines(cid, ["check_in_cadence_cleared"])
  end
end
