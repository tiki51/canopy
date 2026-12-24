defmodule Canopy.Assistant.Decision do
  @moduledoc """
  One entry in the personal assistant's decision log: an ask it answered for
  the user, or held back for them. Rows are never changed: there is no
  `updated_at` and no update or delete API (`Canopy.Assistant.Decisions`).
  A no-op escalation (a post that asks nothing) writes no row.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: {Canopy.ID, :generate, ["asd"]}}
  @foreign_key_type :string

  @kinds ~w(question signoff escalation)
  @outcomes ~w(answered held)
  @modes ~w(safe all)
  @max 300

  @type t :: %__MODULE__{}

  schema "assistant_decisions" do
    field :kind, :string
    field :ref_id, :string
    field :ask, :string
    field :outcome, :string
    field :answer, :string
    field :reason, :string
    field :mode, :string
    field :low_confidence, :boolean, default: false

    belongs_to :channel, Canopy.Channels.Channel
    belongs_to :asker, Canopy.Agents.Agent, foreign_key: :asker_agent_id

    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  def kinds, do: @kinds
  def outcomes, do: @outcomes

  def changeset(decision, attrs) do
    decision
    |> cast(attrs, [
      :id,
      :channel_id,
      :kind,
      :ref_id,
      :asker_agent_id,
      :ask,
      :outcome,
      :answer,
      :reason,
      :mode,
      :low_confidence
    ])
    |> update_change(:ask, &clip/1)
    |> update_change(:answer, &clip/1)
    |> update_change(:reason, &clip/1)
    |> validate_required([:channel_id, :kind, :ref_id, :ask, :outcome, :reason, :mode])
    |> validate_inclusion(:kind, @kinds)
    |> validate_inclusion(:outcome, @outcomes)
    |> validate_inclusion(:mode, @modes)
    |> unique_constraint(:ref_id, name: :assistant_decisions_one_answer)
  end

  @doc "A one-line text at most #{@max} characters."
  def clip(nil), do: nil

  def clip(text) when is_binary(text) do
    line = text |> String.replace(~r/\s+/u, " ") |> String.trim()

    if String.length(line) > @max,
      do: String.slice(line, 0, @max - 1) <> "…",
      else: line
  end
end
