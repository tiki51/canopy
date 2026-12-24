defmodule Canopy.Repo.Migrations.AddPaModeToChannels do
  use Ecto.Migration

  # Whether the personal assistant answers for the user in a channel: off,
  # safe or all. Channels of kind "pa" (assistant chats) need no column of
  # their own: `kind` has no CHECK constraint.

  def change do
    alter table(:channels) do
      add :pa_mode, :string, null: false, default: "off"
    end
  end
end
