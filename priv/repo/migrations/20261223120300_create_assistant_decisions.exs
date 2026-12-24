defmodule Canopy.Repo.Migrations.CreateAssistantDecisions do
  use Ecto.Migration

  # The personal assistant's decision log: what it answered for the user, or
  # held back. Rows are never changed. Purely additive: the table starts empty.

  def change do
    create table(:assistant_decisions, primary_key: false) do
      add :id, :string, primary_key: true
      add :channel_id, references(:channels, type: :string, on_delete: :delete_all), null: false
      # question | signoff | escalation
      add :kind, :string, null: false
      # qr_…, so_… or msg_… (the escalating message)
      add :ref_id, :string, null: false
      add :asker_agent_id, references(:agents, type: :string, on_delete: :nilify_all)
      add :ask, :string, null: false
      # answered | held
      add :outcome, :string, null: false
      add :answer, :string
      add :reason, :string, null: false
      # safe | all: the mode when it decided
      add :mode, :string, null: false
      add :low_confidence, :boolean, null: false, default: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:assistant_decisions, [:channel_id, :inserted_at])
    create index(:assistant_decisions, [:ref_id, :outcome])

    create unique_index(:assistant_decisions, [:ref_id],
             where: "outcome = 'answered'",
             name: :assistant_decisions_one_answer
           )
  end
end
