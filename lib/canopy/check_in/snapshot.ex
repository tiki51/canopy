defmodule Canopy.CheckIn.Snapshot do
  @moduledoc """
  What the owner is told when the user presses Check in: the channel's goal,
  its playbook run, open delegations and handoffs, the cards waiting on the
  user, who is working, what was held, spend, and what happened since the
  last check-in. Built when the check-in's prompt goes out (a check-in that
  waited behind a turn sees what that turn did), from the contexts' own
  queries. A plain map of display-ready values; `Canopy.Runtime.Prompts.check_in/1`
  renders it.
  """

  import Ecto.Query, warn: false

  alias Canopy.{
    Agents,
    Channels,
    Costs,
    Delegations,
    Handoffs,
    PermissionRequests,
    QuestionRequests,
    Repo,
    Signoffs,
    Tasks,
    Users
  }

  alias Canopy.CheckIn.RollCall
  alias Canopy.Playbooks.Runs
  alias Canopy.Schedules.When
  alias Canopy.Timeline.Event

  # with no earlier check-in, the activity window is the last day
  @default_window_s 24 * 3600
  @activity_max 30
  @line_chars 120
  @short_chars 160

  @activity_types ~w(
    message
    delegation_created delegation_completed delegation_failed delegation_cancelled
    handoff_requested handoff_accepted handoff_rejected
    task_updated
    playbook_step_started playbook_step_completed playbook_step_skipped
    playbook_approval_resolved playbook_stalled
    signoff_resolved question_resolved
    agent_error spend_limit_reached engine_paused
  )

  @doc "The event types a snapshot's activity lists."
  def activity_types, do: @activity_types

  @doc """
  The snapshot of `channel_id`. Options: `:since` (when the previous
  check-in was asked for, nil for none), `:now` (default now), `:working`
  (`[{agent_id, seconds}]`, the turns in flight, which only the channel's
  server knows), `:held` (`[%{agent_id, trigger, delegation_ids}]`, the
  wakes the press dropped by lifting a hold), `:live` (`%{agent_id =>
  state}` for the roll call, `Canopy.CheckIn.RollCall`), `:stuck_reported`
  (from the cadence's `check_state`), and `:by` (`:user`, or `:cadence` with
  `:every`, a scheduled check-in's tick).
  """
  def build(channel_id, opts \\ []) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    since = Keyword.get(opts, :since)
    from = since || DateTime.add(now, -@default_window_s, :second)
    channel = Channels.get!(channel_id)
    {activity, turns} = activity(channel_id, from, now)

    %{
      now: local_time(now),
      since: since && local_time(since),
      goal: goal(channel),
      run: run(channel_id, now),
      delegations: delegations(channel_id, now),
      handoffs: handoffs(channel_id, now),
      cards: cards(channel_id, now),
      working: working(Keyword.get(opts, :working, [])),
      held: held(Keyword.get(opts, :held) || []),
      spend: spend(channel_id),
      activity: Enum.take(activity, -@activity_max),
      activity_left_out: max(length(activity) - @activity_max, 0),
      turns: turns,
      roll_call:
        RollCall.build(
          channel_id,
          Keyword.get(opts, :live, %{}),
          now,
          Keyword.get(opts, :stuck_reported) || %{}
        ),
      by: Keyword.get(opts, :by, :user),
      every: Keyword.get(opts, :every)
    }
  end

  defp goal(channel) do
    case Tasks.for_channel(channel.id) do
      %{} = task ->
        %{
          kind: :task,
          id: task.id,
          title: task.title,
          status: task.status,
          description: cut(task.description, 1_500),
          result: cut(task.result, 500)
        }

      nil ->
        if present?(channel.brief), do: %{kind: :brief, text: cut(channel.brief, 800)}
    end
  end

  defp run(channel_id, now) do
    with %{} = run <- Runs.active_for_channel(channel_id) do
      step = Runs.current_step(run)

      %{
        playbook: run.playbook_name,
        id: run.id,
        status: run.status,
        position: step && step.position,
        total: length(run.steps),
        step: step && step.step_id,
        title: step && step.title,
        on_step: step && age(step.started_at, now),
        last_activity: age(run.last_activity_at, now),
        stall_after: run.stall_after_minutes
      }
    end
  end

  defp delegations(channel_id, now) do
    for d <- Delegations.open_for_channel(channel_id) do
      %{
        id: d.id,
        from: d.from_agent && d.from_agent.name,
        to: d.to_agent && d.to_agent.name,
        status: d.status,
        age: age(d.inserted_at, now),
        description: d.description |> first_line() |> cut(@short_chars),
        step: d.playbook_step && d.playbook_step.step_id
      }
    end
  end

  defp handoffs(channel_id, now) do
    for h <- Handoffs.pending_for_channel(channel_id) do
      %{
        id: h.id,
        from: h.from_agent && h.from_agent.name,
        to: h.to_agent && h.to_agent.name,
        age: age(h.inserted_at, now),
        reason: h.reason |> first_line() |> cut(@short_chars)
      }
    end
  end

  defp cards(channel_id, now) do
    signoffs =
      for s <- Signoffs.pending_for_channel(channel_id) do
        card("sign-off", s.id, s.agent && s.agent.name, s.inserted_at, s.title || s.question, now)
      end

    questions =
      for q <- QuestionRequests.pending_for_channel(channel_id) do
        label = q.questions |> List.first(%{}) |> Map.get("question")
        card("question", q.id, session_agent(q), q.inserted_at, label, now)
      end

    permissions =
      for p <- PermissionRequests.pending_for_channel(channel_id) do
        label = Enum.join([p.permission | p.patterns], " ")
        card("permission", p.id, session_agent(p), p.inserted_at, label, now)
      end

    signoffs ++ questions ++ permissions
  end

  defp card(kind, id, agent, at, label, now),
    do: %{kind: kind, id: id, agent: agent, age: age(at, now), label: cut(first_line(label), 120)}

  defp session_agent(%{agent_session: %{agent: %{name: name}}}), do: name
  defp session_agent(_request), do: nil

  defp working(turns) do
    for {agent_id, seconds} <- turns,
        do: %{agent: agent_name(agent_id), duration: Runs.duration_text(max(seconds, 0))}
  end

  defp held(entries) do
    for %{agent_id: agent_id} = entry <- entries,
        do: %{agent: agent_name(agent_id), what: held_what(entry)}
  end

  defp held_what(%{delegation_ids: [_ | _] = ids}),
    do: "#{if length(ids) == 1, do: "a delegation", else: "delegations"}, #{Enum.join(ids, ", ")}"

  defp held_what(%{trigger: trigger}) when trigger in ["user", "agent"], do: "a message"
  defp held_what(%{trigger: "lock"}), do: "a lock it waited for"
  defp held_what(%{trigger: "handoff"}), do: "a handoff"
  defp held_what(%{trigger: trigger}) when is_binary(trigger), do: "a #{trigger} wake"
  defp held_what(_entry), do: "a wake"

  defp spend(channel_id) do
    spent = Costs.channel_spend(channel_id).cost

    case Channels.spend_limit(channel_id) do
      limit when is_number(limit) -> "#{money(spent)} of #{money(limit)}"
      _ -> "#{money(spent)} (no limit)"
    end
  end

  defp money(amount), do: "$" <> :erlang.float_to_binary(amount / 1, decimals: 2)

  # -- Activity -------------------------------------------------------------------

  # Every kept line in the window, oldest first, and how many agent turns ran.
  defp activity(channel_id, from, now) do
    events =
      Repo.all(
        from e in Event,
          where:
            e.channel_id == ^channel_id and e.inserted_at > ^from and e.inserted_at <= ^now and
              e.event_type in ^["agent_turn_completed" | @activity_types],
          order_by: [asc: e.id],
          preload: [:agent, message: [:agent]]
      )

    {turns, kept} = Enum.split_with(events, &(&1.event_type == "agent_turn_completed"))
    {Enum.flat_map(kept, &line/1), length(turns)}
  end

  defp line(%Event{event_type: "message", message: %{kind: kind} = message} = event)
       when kind != "system" do
    who = if message.agent, do: message.agent.name, else: user_name()
    thread = if message.thread_id, do: " (thread)", else: ""
    [stamp(event) <> " " <> who <> thread <> ": " <> cut(first_line(message.body), @line_chars)]
  end

  defp line(%Event{event_type: "message"}), do: []

  defp line(%Event{event_type: type, payload: p} = event) do
    detail =
      Enum.find_value(["description", "title", "summary", "reason", "choice"], fn key ->
        if present?(p[key]), do: p[key]
      end)

    what = String.replace(type, "_", " ")
    what = if detail, do: what <> ": " <> cut(first_line(detail), @line_chars), else: what
    [stamp(event) <> " " <> event_actor(event) <> ": " <> what]
  end

  defp event_actor(%Event{agent: %{name: name}}), do: name
  defp event_actor(_event), do: "Canopy"

  defp stamp(%Event{inserted_at: at}), do: at |> local_naive() |> Calendar.strftime("%H:%M")

  # -- Helpers ------------------------------------------------------------------

  defp local_time(at), do: at |> local_naive() |> Calendar.strftime("%H:%M")
  defp local_naive(%DateTime{} = at), do: When.to_local_naive(at)

  defp age(nil, _now), do: nil
  defp age(at, now), do: Runs.duration_text(max(DateTime.diff(now, at, :second), 0))

  defp agent_name(agent_id) do
    case Agents.get(agent_id) do
      %{name: name} -> name
      nil -> "an agent"
    end
  end

  defp user_name, do: Users.local().display_name

  defp first_line(nil), do: nil
  defp first_line(text), do: text |> String.trim() |> String.split("\n", parts: 2) |> hd()

  defp cut(nil, _max), do: nil

  defp cut(text, max) do
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end

  defp present?(text), do: is_binary(text) and String.trim(text) != ""
end
