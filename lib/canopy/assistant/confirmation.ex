defmodule Canopy.Assistant.Confirmation do
  @moduledoc """
  A destructive change the personal assistant asked to make, frozen with its
  resolved ids, waiting for the user's Confirm in the assistant chat
  (`Canopy.Assistant.confirm/1`). The assistant has no tool that confirms.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: {Canopy.ID, :generate, ["acf"]}}
  @foreign_key_type :string

  @statuses ~w(pending confirmed cancelled failed expired)
  @actions ~w(channel_archive channel_remove_members channel_brief_set playbook_update
              playbook_delete section_delete playbook_start agent_update)

  @type t :: %__MODULE__{}

  schema "assistant_confirmations" do
    field :action, :string
    field :args, :map, default: %{}
    field :title, :string
    field :body, :string
    field :confirm_label, :string
    field :status, :string, default: "pending"
    field :error, :string
    field :href, :string
    field :resolved_at, :utc_datetime_usec

    belongs_to :session, Canopy.Channels.Channel

    timestamps(type: :utc_datetime_usec)
  end

  def statuses, do: @statuses
  def actions, do: @actions

  def changeset(confirmation, attrs) do
    confirmation
    |> cast(attrs, [:session_id, :action, :args, :title, :body, :confirm_label, :href])
    |> validate_required([:session_id, :action, :title, :confirm_label])
    |> validate_inclusion(:action, @actions)
    |> validate_length(:title, max: 200)
    |> validate_length(:confirm_label, max: 40)
    |> foreign_key_constraint(:session_id)
  end
end
