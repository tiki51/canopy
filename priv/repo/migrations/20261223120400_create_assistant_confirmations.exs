defmodule Canopy.Repo.Migrations.CreateAssistantConfirmations do
  use Ecto.Migration

  # A destructive change the personal assistant asked to make, waiting for
  # the user's Confirm in the assistant chat. Purely additive.

  def change do
    create table(:assistant_confirmations, primary_key: false) do
      add :id, :string, primary_key: true
      add :session_id, references(:channels, type: :string, on_delete: :delete_all), null: false
      add :action, :string, null: false
      add :args, :map, null: false, default: %{}
      add :title, :string, null: false
      add :body, :text
      add :confirm_label, :string, null: false
      # pending | confirmed | cancelled | failed | expired
      add :status, :string, null: false, default: "pending"
      add :error, :text
      add :href, :string
      add :resolved_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create index(:assistant_confirmations, [:session_id, :status])
  end
end
