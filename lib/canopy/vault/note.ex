defmodule Canopy.Vault.Note do
  @moduledoc """
  The index row for one note file (`vault_notes`). The file is the truth;
  this row is what Canopy knows about it as of the last read, and is rebuilt
  from the file whenever it changes.

  `scope`, `path` and `updated_by` are filled in from the stored columns
  when a row leaves `Canopy.Vault` (`hydrate/2`); `body` only by `get`.
  """

  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: {Canopy.ID, :generate, ["nt"]}}

  @type scope :: {:agent, String.t()} | {:repo, String.t()} | :team

  schema "vault_notes" do
    field :scope_kind, :string
    field :owner_id, :string
    field :slug, :string
    field :relpath, :string
    field :title, :string
    field :description, :string, default: ""
    field :tags, {:array, :string}, default: []
    field :pinned, :boolean, default: false
    field :pinned_body, :string
    field :superseded_by, :string
    field :bytes, :integer
    field :rev, :string
    field :mtime, :integer
    field :size, :integer
    field :indexed_s, :integer
    field :stored_updated_by, :string, source: :updated_by
    field :frontmatter_error, :string
    field :link_count, :integer, default: 0
    field :last_read_at, :utc_datetime_usec
    field :indexed_at, :utc_datetime_usec

    field :scope, :any, virtual: true
    field :path, :string, virtual: true
    field :body, :string, virtual: true
    field :updated_by, :any, virtual: true

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The scope a row belongs to."
  def scope(%__MODULE__{scope_kind: "agent", owner_id: id}), do: {:agent, id}
  def scope(%__MODULE__{scope_kind: "repo", owner_id: id}), do: {:repo, id}
  def scope(%__MODULE__{scope_kind: "team"}), do: :team

  @doc "A scope as the `{scope_kind, owner_id}` columns."
  def columns({:agent, id}), do: {"agent", id}
  def columns({:repo, id}), do: {"repo", id}
  def columns(:team), do: {"team", ""}

  @doc "The stored author as `{:agent, id} | :user | :outside`."
  def author("agent:" <> id), do: {:agent, id}
  def author("user"), do: :user
  def author(_), do: :outside

  @doc "An author as stored."
  def store_author({:agent, id}), do: "agent:" <> id
  def store_author(:user), do: "user"
  def store_author(_), do: "outside"

  @doc "The row with its virtual fields filled in, for a vault at `dir`."
  def hydrate(%__MODULE__{} = note, dir) do
    %{
      note
      | scope: scope(note),
        path: Path.join(dir, note.relpath),
        updated_by: author(note.stored_updated_by)
    }
  end
end
