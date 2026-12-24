defmodule Canopy.MCP.Tools.SectionRename do
  @moduledoc """
  Rename a section of a project's sidebar. Personal assistant only, in its chat.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Assistant.Actions
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
    field :section, {:required, :string}, description: "The section's current name."
    field :name, {:required, :string}, description: "Its new name."

    field :repository, :string,
      description: "Project name or id. Defaults to this chat's project."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      with :ok <- Tool.assistant_only(ctx, session_only: true),
           {:ok, repository} <- Tool.resolve_repository(ctx, Map.get(params, :repository)),
           {:ok, section} <- Tool.resolve_section(repository, Map.get(params, :section)) do
        Tool.pa_receipts(
          ctx,
          Actions.section_rename(
            %{"section_id" => section.id, "name" => Map.get(params, :name) || ""},
            ctx.agent.id
          )
        )
      end
    end)
  end
end
