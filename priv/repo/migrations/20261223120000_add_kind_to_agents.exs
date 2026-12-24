defmodule Canopy.Repo.Migrations.AddKindToAgents do
  use Ecto.Migration

  # The personal assistant (`Canopy.Assistant`) is an ordinary agent row with
  # `kind: "assistant"`; every other agent is "agent". The partial unique index
  # allows exactly one assistant.

  def change do
    alter table(:agents) do
      add :kind, :string, null: false, default: "agent"
    end

    create unique_index(:agents, [:kind],
             where: "kind = 'assistant'",
             name: :agents_one_assistant
           )
  end
end
