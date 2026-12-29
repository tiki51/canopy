defmodule Canopy.Timeline.Event do
  @moduledoc """
  One row of the channel feed. Messages appear here as `event_type: "message"`
  with `ref_id` pointing at the message; other rows describe collaboration
  events and carry their details in `payload`. A row that belongs to a thread
  (a reply, or a turn card of work done for one) names its root in
  `thread_id`; with `in_channel: false` only the thread shows it.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: {Canopy.ID, :generate, ["evt"]}}
  @foreign_key_type :string

  @event_types ~w(
    message
    agent_started agent_turn_completed agent_error agent_interrupted session_reset session_compacted
    delegation_created delegation_completed delegation_failed delegation_cancelled
    handoff_requested handoff_accepted handoff_rejected
    task_updated owner_changed
    member_added member_removed team_added channel_archived channel_reopened repository_switched
    spend_limit_changed spend_limit_reached brief_updated
    schedule_created schedule_fired schedule_skipped schedule_cancelled schedule_paused schedule_resumed
    permission_requested permission_resolved permission_detached permission_auto_approved
    question_requested question_resolved question_detached
    signoff_requested signoff_resolved signoff_withdrawn
    lock_granted lock_queued lock_released
    playbook_started playbook_step_started playbook_step_completed playbook_step_skipped
    playbook_approval_requested playbook_approval_resolved playbook_completed playbook_cancelled
    playbook_coordinator_changed playbook_coordinator_kept playbook_stalled
    engine_fallback engine_paused engine_wake_dropped engine_resumed
    assistant_confirm_requested assistant_confirm_resolved assistant_change assistant_decided
    pa_mode_changed channel_renamed
    check_in_requested check_in_cadence_set check_in_cadence_cleared
  )

  schema "timeline_events" do
    field :event_type, :string
    field :ref_id, :string
    field :payload, :map, default: %{}
    # the root message of the thread the event belongs to: a thread reply, or
    # a turn card of work done for a thread
    field :thread_id, :string
    # false for what only the thread shows; true for the channel feed, which
    # includes a thread reply also sent to the channel
    field :in_channel, :boolean, default: true

    belongs_to :channel, Canopy.Channels.Channel
    belongs_to :agent, Canopy.Agents.Agent

    # Only populated for `message` events; other event types preload as nil.
    belongs_to :message, Canopy.Messages.Message, foreign_key: :ref_id, define_field: false

    timestamps(type: :utc_datetime_usec)
  end

  def event_types, do: @event_types

  def changeset(event, attrs) do
    event
    |> cast(attrs, [
      :channel_id,
      :agent_id,
      :event_type,
      :ref_id,
      :payload,
      :thread_id,
      :in_channel
    ])
    |> validate_required([:channel_id, :event_type, :payload])
    |> validate_inclusion(:event_type, @event_types)
    |> foreign_key_constraint(:channel_id)
    |> foreign_key_constraint(:agent_id)
  end
end
