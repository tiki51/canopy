defmodule Canopy.Repo.Migrations.AddIconToChannelSections do
  use Ecto.Migration

  # An optional emoji shown before a section's name (`Canopy.Channels.Section`).
  # Nullable with no default, so existing sections get no icon and no rows are
  # rewritten.

  def change do
    alter table(:channel_sections) do
      add :icon, :string
    end
  end
end
