defmodule Canopy.Vault.Link do
  @moduledoc """
  One `[[link]]` from a note (`vault_links`): the target as resolved when the
  note was indexed (scope and normalised slug), and `to_id` once a note with
  that slug exists. A link to a note that doesn't exist yet is dangling
  (`to_id` nil) and is re-pointed when the note is created.
  """

  use Ecto.Schema

  @primary_key false

  schema "vault_links" do
    field :from_id, :string
    field :to_scope_kind, :string
    field :to_owner_id, :string
    field :to_slug, :string
    field :heading, :string
    field :to_id, :string
  end
end
