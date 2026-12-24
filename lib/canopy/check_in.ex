defmodule Canopy.CheckIn do
  @moduledoc """
  The user's Check in button: the channel's owner (a DM's agent) is asked to
  post where things stand and unstick what is stuck. The press is decided in
  the channel's server (`Canopy.Runtime.check_in/1`); this module holds what
  it reads.

  A press is recorded as a `check_in_requested` timeline event, and that is
  the only record: the window a snapshot covers runs from the previous one.
  """

  import Ecto.Query, warn: false

  alias Canopy.Repo
  alias Canopy.Timeline.Event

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
