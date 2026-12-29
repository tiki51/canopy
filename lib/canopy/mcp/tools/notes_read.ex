defmodule Canopy.MCP.Tools.NotesRead do
  @moduledoc """
  Read the team's shared notes for this repository in full (`.canopy/NOTES.md`).
  The first part of them is already in your system prompt; call this when it
  says the notes continue.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Notes
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, _params ->
      if Canopy.Vault.enabled?(), do: vault(ctx), else: notes(ctx)
    end)
  end

  defp notes(ctx) do
    case Notes.get(ctx.repository.path) do
      "" ->
        {:ok,
         "The shared notes for this repository are empty. Add to them with canopy_notes_write."}

      body ->
        {:ok, body}
    end
  end

  # The memory vault is on: the repository's notes are notes in it (scope
  # "repo"), so this is their index.
  defp vault(ctx) do
    scope = {:repo, ctx.repository.id}
    Canopy.Vault.sweep([scope])
    index = Canopy.Vault.Prompt.block(scope, "repo", "This repository's memory")

    {:ok,
     index <>
       "\n\nThis tool is deprecated: search with canopy_memory_search (scope \"repo\"), open a note with canopy_memory_get, write with canopy_memory_note_write."}
  end
end
