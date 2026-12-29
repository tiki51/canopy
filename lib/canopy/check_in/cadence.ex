defmodule Canopy.CheckIn.Cadence do
  @moduledoc """
  The user's scheduled check-ins: Check in, every 5 minutes, 15 minutes or
  hour. A channel has at most one, stored as a `schedules` row with
  `source: "check_in"` on the usual Oban worker, its cron anchored to the
  minute it was set so the first tick is one interval away.

  Each tick goes through `Canopy.Runtime.check_in/2` with `by: :cadence`, and
  the channel's server decides whether it runs or skips (no owner, one
  pending, held, at the spend limit, engine paused, nothing changed). A
  skipped tick leaves no line. The row is never paused: the ticks just skip.

  It stops by itself when the channel's task is completed, its playbook run
  ends, or it is archived (`stop/2`). Its lines are `check_in_cadence_set`
  and `check_in_cadence_cleared`; the generic `schedule_*` lines are never
  written for it. Changes broadcast the usual `{:schedules, :changed, id}`.

  `check_state` holds `"every"`, and what the last check-in saw:
  `"seen_event_id"`, `"roll_call"` (`Canopy.CheckIn.RollCall.fingerprint/1`)
  and `"stuck_reported"` (`%{agent_id => iso}`, when each stuck agent was
  first reported).
  """

  import Ecto.Query, warn: false

  alias Canopy.{Agents, Channels, Repo, Runtime, Schedules, Tasks, Timeline}
  alias Canopy.Schedules.{Schedule, When}

  @intervals [
    {"off", "Off"},
    {"5m", "Every 5 minutes"},
    {"15m", "Every 15 minutes"},
    {"1h", "Every hour"}
  ]
  @values Enum.map(@intervals, &elem(&1, 0))

  @doc "The choices, in menu order: `[{value, label}]`."
  def intervals, do: @intervals

  @doc """
  The channel's cadence, or nil: `%{id, every, next_run_at, agent_id}`. It is
  always active until it is turned off or stops itself.
  """
  def get(channel_id) do
    case row(channel_id) do
      nil -> nil
      schedule -> view(schedule)
    end
  end

  @doc false
  def row(channel_id) do
    Repo.one(
      from s in Schedule,
        where: s.channel_id == ^channel_id and s.source == "check_in" and s.status == "active",
        order_by: [desc: s.inserted_at],
        limit: 1
    )
  end

  defp view(%Schedule{} = s),
    do: %{
      id: s.id,
      every: s.check_state["every"],
      next_run_at: s.next_run_at,
      agent_id: s.agent_id
    }

  @doc """
  Sets the channel's cadence: `"off"`, `"5m"`, `"15m"` or `"1h"`.

    * `{:ok, cadence}`, or `{:ok, nil}` after `"off"`. The current value is a
      no-op that records nothing.
    * `{:error, :archived | :no_owner | :not_allowed | :invalid | :resetting}`.
      `:not_allowed` is the assistant's channel. `"off"` never checks the
      owner or the channel, so a cadence can always be turned off.
  """
  def set(channel_id, every, now \\ DateTime.utc_now())

  def set(_channel_id, every, _now) when every not in @values, do: {:error, :invalid}

  def set(channel_id, every, now) do
    cond do
      Canopy.Environment.resetting?() -> {:error, :resetting}
      every == "off" -> turn_off(channel_id)
      true -> turn_on(channel_id, every, now)
    end
  end

  defp turn_off(channel_id) do
    case row(channel_id) do
      nil ->
        {:ok, nil}

      schedule ->
        clear(schedule, "user")
        {:ok, nil}
    end
  end

  defp turn_on(channel_id, every, now) do
    channel = Channels.get!(channel_id)
    current = row(channel_id)

    with :ok <- allowed(channel),
         {:ok, owner} <- usable_owner(channel) do
      cond do
        current && current.check_state["every"] == every ->
          {:ok, view(current)}

        true ->
          {:ok, cron, next} = timing(every, now)
          previous = current && current.check_state["every"]
          state = %{"every" => every}

          result =
            if current,
              do:
                Schedules.reschedule(current, %{
                  cron: cron,
                  next_run_at: next,
                  agent_id: owner.id,
                  check_state: Map.merge(current.check_state, state)
                }),
              else:
                Schedules.create_check_in(%{
                  channel_id: channel_id,
                  agent_id: owner.id,
                  instruction: "Scheduled check-in",
                  cron: cron,
                  next_run_at: next,
                  check_state: state
                })

          with {:ok, schedule} <- result do
            record(schedule, "check_in_cadence_set", %{
              "every" => every,
              "previous" => previous,
              "next_run_at" => DateTime.to_iso8601(schedule.next_run_at)
            })

            {:ok, view(schedule)}
          end
      end
    end
  end

  defp allowed(channel) do
    cond do
      Channels.archived?(channel) -> {:error, :archived}
      channel.kind == "pa" -> {:error, :not_allowed}
      true -> :ok
    end
  end

  @doc false
  # The owner a check-in would wake: present, active, and a member.
  def usable_owner(channel) do
    owner = channel.owner_agent_id && Agents.get(channel.owner_agent_id)

    if owner && owner.active && Channels.member?(channel, owner),
      do: {:ok, owner},
      else: {:error, :no_owner}
  end

  @doc """
  The cron line and the first tick for `every` set at `now`, anchored to
  that local minute: set at :14, "15m" is `14-59/15 * * * *` (first 10:29).
  """
  def timing(every, now) do
    %{minute: m} = When.to_local_naive(now)

    cron =
      case every do
        "5m" -> "#{rem(m, 5)}-59/5 * * * *"
        "15m" -> "#{rem(m, 15)}-59/15 * * * *"
        "1h" -> "#{m} * * * *"
      end

    with {:ok, next} <- When.next_run(cron, now), do: {:ok, cron, next}
  end

  @doc """
  Stops the channel's cadence by itself, saying why (`"task_completed"`,
  `"run_ended"`, `"archived"`). A no-op without one.
  """
  def stop(channel_id, reason) do
    case row(channel_id) do
      nil -> :ok
      schedule -> clear(schedule, reason)
    end
  end

  defp clear(schedule, reason) do
    {:ok, schedule} = Schedules.cancel(schedule, reason)

    record(schedule, "check_in_cadence_cleared", %{
      "every" => schedule.check_state["every"],
      "reason" => reason
    })

    :ok
  end

  @doc """
  One tick, from the schedule's job: asks the channel's server for a
  scheduled check-in. `:stopped` when it found the cadence should end (the
  task is done, the channel archived), so no next tick is enqueued.
  """
  def tick(%Schedule{} = schedule, _now) do
    channel = Channels.get!(schedule.channel_id)

    cond do
      Channels.archived?(channel) ->
        clear(schedule, "archived")
        :stopped

      match?(%{status: "completed"}, Tasks.for_channel(channel.id)) ->
        clear(schedule, "task_completed")
        :stopped

      true ->
        repoint(schedule, channel)

        case Runtime.check_in(channel.id, by: :cadence, every: schedule.check_state["every"]) do
          {:error, :archived} ->
            clear(schedule, "archived")
            :stopped

          other ->
            other
        end
    end
  end

  # a new owner takes over the cadence at its first tick
  defp repoint(schedule, %{owner_agent_id: owner_id})
       when is_binary(owner_id) and owner_id != schedule.agent_id,
       do: Schedules.update_quietly(schedule, %{agent_id: owner_id})

  defp repoint(_schedule, _channel), do: :ok

  @doc """
  What a check-in saw, written on the channel's cadence (if any) so the next
  tick can tell whether anything changed. `attrs` merges into `check_state`
  (`"seen_event_id"`, `"roll_call"`, `"stuck_reported"`). No line, no
  broadcast.
  """
  def note_checked(channel_id, attrs) when is_map(attrs) do
    case row(channel_id) do
      nil -> :ok
      schedule -> note(schedule, attrs)
    end
  end

  defp note(schedule, attrs) do
    {:ok, _} =
      Schedules.update_quietly(schedule, %{check_state: Map.merge(schedule.check_state, attrs)})

    :ok
  end

  @doc "The stored `check_state` of the channel's cadence, or nil."
  def check_state(channel_id) do
    case row(channel_id) do
      nil -> nil
      schedule -> schedule.check_state
    end
  end

  defp record(schedule, type, payload) do
    {:ok, _} =
      Timeline.record(%{
        channel_id: schedule.channel_id,
        agent_id: schedule.agent_id,
        event_type: type,
        ref_id: schedule.id,
        payload: Map.put(payload, "schedule_id", schedule.id)
      })
  end
end
