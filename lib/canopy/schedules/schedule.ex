defmodule Canopy.Schedules.Schedule do
  @moduledoc "Something an agent will be woken to do later, once or on a cron."

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: {Canopy.ID, :generate, ["sch"]}}
  @foreign_key_type :string

  # a watch is recurring too, but Canopy runs its check (Canopy.Watches)
  # and wakes the agent only when the check finds something new
  @kinds ~w(once recurring watch)
  @statuses ~w(active paused done cancelled)

  schema "schedules" do
    field :instruction, :string
    field :kind, :string
    field :run_at, :utc_datetime_usec
    field :cron, :string
    field :next_run_at, :utc_datetime_usec
    field :last_run_at, :utc_datetime_usec
    field :run_count, :integer, default: 0
    field :status, :string, default: "active"
    field :status_reason, :string
    # watches: what to check, what the checks have seen, and the playbook a
    # new item starts (nil: wake the agent)
    field :check, :map
    field :check_state, :map, default: %{}
    field :playbook, :string
    # "auto": a nudge Canopy made when the agent's engine paused at a limit
    # (`Canopy.EnginePauses`), with the pause's id in source_ref; "check_in":
    # the user's check-in cadence (`Canopy.CheckIn.Cadence`); nil otherwise
    field :source, :string
    field :source_ref, :string

    belongs_to :channel, Canopy.Channels.Channel
    belongs_to :agent, Canopy.Agents.Agent
    belongs_to :created_by, Canopy.Agents.Agent, foreign_key: :created_by_agent_id

    timestamps(type: :utc_datetime_usec)
  end

  def kinds, do: @kinds
  def statuses, do: @statuses

  def changeset(schedule, attrs) do
    schedule
    |> cast(attrs, [
      :instruction,
      :kind,
      :run_at,
      :cron,
      :next_run_at,
      :last_run_at,
      :run_count,
      :status,
      :status_reason,
      :check,
      :check_state,
      :playbook,
      :source,
      :source_ref,
      :channel_id,
      :agent_id,
      :created_by_agent_id
    ])
    |> update_change(:instruction, &String.trim/1)
    |> validate_required([:instruction, :kind, :next_run_at, :status, :channel_id, :agent_id])
    |> validate_length(:instruction, min: 1, max: 4_000)
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:source, ["auto", "check_in"])
    |> foreign_key_constraint(:channel_id)
    |> foreign_key_constraint(:agent_id)
  end
end
