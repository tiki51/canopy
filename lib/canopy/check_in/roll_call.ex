defmodule Canopy.CheckIn.RollCall do
  @moduledoc """
  A check-in's roll call: who owes what in the channel, what each agent is
  doing now, and a verdict for each, so the owner knows whom to poke.

  Items are open delegations, accepted handoffs not yet completed, and the
  current playbook step's owners. The live state of each agent comes from
  the channel's server (`live: %{agent_id => state}`, an agent absent from it
  is `:quiet`). An agent is idle when it is quiet and has had no turn and
  posted nothing in the channel for 10 minutes.

  Pokes are derived, never stored: the owner's messages posted by a check-in
  turn (their ids are in the `"message_ids"` of the owner's
  `agent_turn_completed` events with `"check_in" => true`) that mention the
  agent directly, after the agent's last post, in the last day.

  Verdicts: `:stuck` (idle, two unanswered pokes), `:poked` (idle, one poke
  under 15 minutes old), `:poke` (idle, otherwise) and `:leave` (anything
  else, with the reason).
  """

  import Ecto.Query, warn: false

  alias Canopy.{Agents, Channels, Delegations, Handoffs, Repo}
  alias Canopy.Messages.Message
  alias Canopy.Playbooks.Runs
  alias Canopy.Timeline.Event

  @idle_s 10 * 60
  @repoke_s 15 * 60
  @lookback_s 24 * 3600

  @post_types ~w(
    message
    delegation_created delegation_completed delegation_failed delegation_cancelled
    handoff_requested handoff_accepted handoff_rejected
    playbook_step_started playbook_step_completed playbook_step_skipped
  )

  @doc """
  The roll call of `channel_id`, one entry per agent that owes something,
  in the order the items were opened. `live` is `%{agent_id => state}`;
  `stuck_reported` is `%{agent_id => iso}` from the cadence's `check_state`.
  """
  def build(channel_id, live \\ %{}, now \\ DateTime.utc_now(), stuck_reported \\ %{}) do
    channel = Channels.get!(channel_id)
    owner_id = channel.owner_agent_id
    items = items(channel_id)
    pokes = pokes(channel_id, owner_id, now)
    carded = if items == [], do: MapSet.new(), else: carded(channel_id)

    items
    |> Enum.group_by(& &1.agent_id)
    |> Enum.sort_by(fn {_id, owed} -> owed |> Enum.map(& &1.order) |> Enum.min() end)
    |> Enum.map(fn {agent_id, owed} ->
      entry(channel, agent_id, owed, {live, carded}, pokes, now, stuck_reported || %{})
    end)
    |> Enum.reject(&is_nil/1)
  end

  @doc "What decides a tick: `[[agent_id, verdict]]`, sorted, in strings (as stored)."
  def fingerprint(entries) do
    entries
    |> Enum.map(&[&1.agent_id, Atom.to_string(&1.verdict)])
    |> Enum.sort()
  end

  @doc "The agents whose verdict is `:stuck`."
  def stuck_ids(entries), do: for(%{verdict: :stuck, agent_id: id} <- entries, do: id)

  @doc """
  The stored `stuck_reported` after a check-in turn: agents stuck in the
  roll call its prompt was built from are added (at `now`), and agents no
  longer stuck now are removed.
  """
  def reported_after(previous, prompt_stuck, stuck_now, now) do
    at = DateTime.to_iso8601(now)
    previous = previous || %{}

    (Map.keys(previous) ++ prompt_stuck)
    |> Enum.uniq()
    |> Enum.filter(&(&1 in stuck_now))
    |> Map.new(&{&1, Map.get(previous, &1, at)})
  end

  # -- Items ----------------------------------------------------------------------

  defp items(channel_id) do
    delegations = Delegations.open_for_channel(channel_id)
    delegated_steps = for d <- delegations, d.playbook_step_id, do: d.playbook_step_id

    for(
      d <- delegations,
      d.to_agent_id,
      do: %{
        agent_id: d.to_agent_id,
        order: d.id,
        kind: :delegation,
        id: d.id,
        what: first_line(d.description)
      }
    ) ++
      for(
        h <- Handoffs.accepted_for_channel(channel_id),
        h.to_agent_id,
        do: %{
          agent_id: h.to_agent_id,
          order: h.id,
          kind: :handoff,
          id: h.id,
          what: first_line(h.summary)
        }
      ) ++ step_items(channel_id, delegated_steps)
  end

  defp step_items(channel_id, delegated_steps) do
    with %{status: "active"} = run <- Runs.active_for_channel(channel_id),
         %{status: "active"} = step <- Runs.current_step(run),
         false <- step.id in delegated_steps do
      for id <- step.owner_ids,
          do: %{
            agent_id: id,
            order: "~" <> step.id,
            kind: :step,
            id: step.step_id,
            what: step.title
          }
    else
      _ -> []
    end
  end

  # -- Entries --------------------------------------------------------------------

  defp entry(channel, agent_id, owed, {live, carded}, pokes, now, stuck_reported) do
    case Agents.get(agent_id) do
      nil ->
        nil

      agent ->
        owes = Enum.map(owed, &Map.take(&1, [:kind, :id, :what]))
        state = live_state(agent, live, carded)
        last_activity = last_at(channel.id, agent_id, ["agent_turn_completed" | @post_types])
        last_post = last_at(channel.id, agent_id, @post_types)

        mine =
          Enum.filter(pokes, fn {at, mentions} ->
            agent_id in mentions and (is_nil(last_post) or DateTime.compare(at, last_post) == :gt)
          end)

        last_poke = mine |> Enum.map(&elem(&1, 0)) |> Enum.max(DateTime, fn -> nil end)
        quiet_s = last_activity && max(DateTime.diff(now, last_activity, :second), 0)

        {verdict, why} =
          verdict(%{
            owner?: agent_id == channel.owner_agent_id,
            usable?: agent.active and Channels.member?(channel, agent),
            state: state,
            quiet_s: quiet_s,
            pokes: length(mine),
            poke_age_s: last_poke && DateTime.diff(now, last_poke, :second)
          })

        %{
          agent: agent.name,
          agent_id: agent_id,
          owes: owes,
          state: state,
          quiet_for: quiet_s && Runs.duration_text(quiet_s),
          pokes: length(mine),
          last_poke: last_poke && Runs.duration_text(DateTime.diff(now, last_poke, :second)),
          verdict: verdict,
          why: why,
          reported_at: if(verdict == :stuck, do: reported_at(stuck_reported, agent_id))
        }
    end
  end

  # what the server knows first (a turn, a line, a hold), then a card waiting
  # on the user, then an engine paused at a limit with no fallback
  defp live_state(agent, live, carded) do
    cond do
      state = Map.get(live, agent.id) -> state
      MapSet.member?(carded, agent.id) -> :waiting_on_card
      match?({:wait, _}, Canopy.Fallback.route(agent)) -> :paused_at_limit
      true -> :quiet
    end
  end

  # agents with a sign-off, question or permission card waiting on the user
  defp carded(channel_id) do
    signoffs = for s <- Canopy.Signoffs.pending_for_channel(channel_id), do: s.agent_id

    sessions =
      for r <-
            Canopy.QuestionRequests.pending_for_channel(channel_id) ++
              Canopy.PermissionRequests.pending_for_channel(channel_id),
          do: r.agent_session && r.agent_session.agent_id

    MapSet.new(Enum.reject(signoffs ++ sessions, &is_nil/1))
  end

  @doc false
  def verdict(%{owner?: true}), do: {:leave, "the owner"}
  def verdict(%{usable?: false}), do: {:leave, "inactive"}
  def verdict(%{state: :running}), do: {:leave, "running"}
  def verdict(%{state: :waiting_on_card}), do: {:leave, "waiting on a card"}
  def verdict(%{state: :queued}), do: {:leave, "queued behind a turn"}
  def verdict(%{state: :paused_at_limit}), do: {:leave, "paused at a limit"}
  def verdict(%{state: :held}), do: {:leave, "held"}

  def verdict(%{quiet_s: s}) when is_integer(s) and s < @idle_s,
    do: {:leave, "active #{Runs.duration_text(s)} ago"}

  def verdict(%{pokes: n}) when n >= 2, do: {:stuck, nil}

  def verdict(%{pokes: 1, poke_age_s: age}) when is_integer(age) and age < @repoke_s,
    do: {:poked, nil}

  def verdict(_idle), do: {:poke, nil}

  defp reported_at(reported, agent_id) do
    with iso when is_binary(iso) <- Map.get(reported, agent_id),
         {:ok, at, _} <- DateTime.from_iso8601(iso) do
      at |> Canopy.Schedules.When.to_local_naive() |> Calendar.strftime("%H:%M")
    else
      _ -> nil
    end
  end

  # -- Queries --------------------------------------------------------------------

  defp last_at(channel_id, agent_id, types) do
    Repo.one(
      from e in Event,
        where: e.channel_id == ^channel_id and e.agent_id == ^agent_id and e.event_type in ^types,
        select: max(e.inserted_at)
    )
  end

  # [{inserted_at, mentions}] of the owner's messages posted by its check-in
  # turns. Only direct @mentions poke: an agent reached through a team or
  # @here alone (its entry's `agent_ids`) was not asked anything.
  defp pokes(_channel_id, nil, _now), do: []

  defp pokes(channel_id, owner_id, now) do
    from = DateTime.add(now, -@lookback_s, :second)

    ids =
      Repo.all(
        from e in Event,
          where:
            e.channel_id == ^channel_id and e.agent_id == ^owner_id and
              e.event_type == "agent_turn_completed" and e.inserted_at > ^from and
              fragment("json_extract(?, '$.check_in') = 1", e.payload),
          select: e.payload
      )
      |> Enum.flat_map(&(&1["message_ids"] || []))

    if ids == [] do
      []
    else
      Repo.all(
        from m in Message,
          where: m.id in ^ids and m.channel_id == ^channel_id and m.agent_id == ^owner_id,
          select: {m.inserted_at, m.mentions, m.team_mentions}
      )
      |> Enum.map(fn {at, mentions, teams} -> {at, direct_mentions(mentions, teams)} end)
    end
  end

  defp direct_mentions(mentions, teams) do
    by_team = for entry <- teams || [], id <- entry["agent_ids"] || [], into: MapSet.new(), do: id
    Enum.reject(mentions || [], &MapSet.member?(by_team, &1))
  end

  defp first_line(nil), do: nil

  defp first_line(text) do
    line = text |> String.trim() |> String.split("\n", parts: 2) |> hd()
    if String.length(line) > 80, do: String.slice(line, 0, 79) <> "…", else: line
  end
end
