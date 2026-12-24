defmodule Canopy.MCP.Tools.SectionCreate do
  @moduledoc """
  Create a section in a project's sidebar (added last). Personal assistant
  only, in its chat.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Assistant.Actions
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
    field :name, {:required, :string}, description: "The section's name."

    field :repository, :string,
      description: "Project name or id. Defaults to this chat's project."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      with :ok <- Tool.assistant_only(ctx, session_only: true),
           {:ok, repository} <- Tool.resolve_repository(ctx, Map.get(params, :repository)) do
        Tool.pa_receipts(
          ctx,
          Actions.section_create(
            %{"repository_id" => repository.id, "name" => Map.get(params, :name) || ""},
            ctx.agent.id
          )
        )
      end
    end)
  end
end
