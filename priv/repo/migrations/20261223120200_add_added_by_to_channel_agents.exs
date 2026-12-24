defmodule Canopy.Repo.Migrations.AddAddedByToChannelAgents do
  use Ecto.Migration

  # Who added a member: "user", an agent id, or nil (rows from before this
  # column, and system adds).

  def change do
    alter table(:channel_agents) do
      add :added_by, :string
    end
  end
end
