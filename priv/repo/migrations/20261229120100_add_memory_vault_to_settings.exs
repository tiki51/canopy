defmodule Canopy.Repo.Migrations.AddMemoryVaultToSettings do
  use Ecto.Migration

  # The memory vault (Canopy.Vault) is experimental and off by default: off,
  # agents keep the old memory and NOTES.md. When it was first turned on, so
  # the old memory is imported once.

  def change do
    alter table(:settings) do
      add :memory_vault, :boolean, null: false, default: false
      add :memory_vault_imported_at, :utc_datetime_usec
    end
  end
end
