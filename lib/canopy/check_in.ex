defmodule Canopy.CheckIn do
  @moduledoc """
  The user's Check in button: the channel's owner (a DM's agent) is asked to
  post where things stand and unstick what is stuck. The press is decided in
  the channel's server (`Canopy.Runtime.check_in/1`); this module holds what
  it reads.

  A press is recorded as a `check_in_requested` timeline event, and that is
  the only record: the window a snapshot covers runs from the previous one.
  Scheduled check-ins (`Canopy.CheckIn.Cadence`) record the same event, with
  `"by" => "cadence"`, and chain windows the same way.
  """

  import Ecto.Query, warn: false

  alias Canopy.Repo
  alias Canopy.Timeline.Event

  @doc "The id of the channel's newest timeline event, or nil."
  def last_event_id(channel_id) do
    Repo.one(from e in Event, where: e.channel_id == ^channel_id, select: max(e.id))
  end

  @doc """
  Whether anyone but `owner_id` did something in the channel after
  `event_id`: an event of the snapshot's activity types (messages from the
  user or other agents, delegation, handoff, task and step events). Agents'
  turns alone (`agent_turn_completed`) don't count: a poked agent's silent
  turn changes nothing the owner needs to look at.
  """
  def activity_since?(channel_id, event_id, owner_id) do
    Repo.exists?(
      from e in Event,
        where:
          e.channel_id == ^channel_id and e.id > ^event_id and
            e.event_type in ^Canopy.CheckIn.Snapshot.activity_types() and
            (is_nil(e.agent_id) or e.agent_id != ^owner_id)
    )
  end

  @doc "When the channel's last check-in before `event_id` was asked for, or nil."
  def previous_at(channel_id, event_id) do
    Repo.one(
      from e in Event,
        where:
          e.channel_id == ^channel_id and e.event_type == "check_in_requested" and
            e.id < ^event_id,
        order_by: [desc: e.id],
        limit: 1,
        select: e.inserted_at
    )
  end
end
