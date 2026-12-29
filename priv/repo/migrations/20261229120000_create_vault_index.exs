defmodule Canopy.Repo.Migrations.CreateVaultIndex do
  use Ecto.Migration

  # The memory vault's index (see Canopy.Vault): one row per note file, the
  # links between them, and the columns the rest of the app needs for it. The
  # files are the truth; every row here can be rebuilt from them.
  def change do
    create table(:vault_notes, primary_key: false) do
      add :id, :string, primary_key: true
      # "agent" | "repo" | "team", and the agent or repository id ("" for team)
      add :scope_kind, :string, null: false
      add :owner_id, :string, null: false
      # nil for a duplicate or a name with no slug left
      add :slug, :string
      add :relpath, :string, null: false
      add :title, :string, null: false
      add :description, :string, null: false, default: ""
      add :tags, :text, null: false, default: "[]"
      add :pinned, :boolean, null: false, default: false
      add :pinned_body, :text
      add :superseded_by, :string
      # body bytes
      add :bytes, :integer, null: false
      add :rev, :string, null: false
      # posix seconds, file bytes, and the second the file was last hashed
      add :mtime, :integer, null: false
      add :size, :integer, null: false
      add :indexed_s, :integer, null: false
      # "agent:<id>" | "user" | "outside"
      add :updated_by, :string
      add :frontmatter_error, :string
      add :link_count, :integer, null: false, default: 0
      add :last_read_at, :utc_datetime_usec
      # when the index learned of the note's current bytes (updated_at is the
      # file's mtime for an outside edit, which can be older): the delta's clock
      add :indexed_at, :utc_datetime_usec, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:vault_notes, [:relpath])
    create unique_index(:vault_notes, [:scope_kind, :owner_id, :slug])
    create index(:vault_notes, [:scope_kind, :owner_id, :updated_at])
    create index(:vault_notes, [:scope_kind, :owner_id, :indexed_at])

    create table(:vault_links, primary_key: false) do
      add :from_id, references(:vault_notes, type: :string, on_delete: :delete_all), null: false
      add :to_scope_kind, :string, null: false
      add :to_owner_id, :string, null: false
      add :to_slug, :string, null: false
      add :heading, :string
      add :to_id, :string
    end

    create index(:vault_links, [:from_id])
    create index(:vault_links, [:to_scope_kind, :to_owner_id, :to_slug])
    create index(:vault_links, [:to_id])

    # A repository's folder under repos/: assigned once, kept across renames.
    alter table(:repositories) do
      add :vault_folder, :string
    end

    create unique_index(:repositories, [:vault_folder])

    alter table(:settings) do
      add :memory_recall, :boolean, null: false, default: true
      add :show_obsidian_links, :boolean, null: false, default: true
    end

    # The memory blocks a session's system prompt carries, rendered once
    # (Canopy.Vault.Prompt), and when the session last saw vault changes.
    alter table(:agent_sessions) do
      add :memory_prompt, :map
      add :memory_prompt_at, :utc_datetime_usec
      add :memory_seen_at, :utc_datetime_usec
    end
  end
end
