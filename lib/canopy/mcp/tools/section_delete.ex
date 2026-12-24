defmodule Canopy.MCP.Tools.SectionDelete do
  @moduledoc """
  Delete a section of a project's sidebar; its channels move to the top.
  Asks the user to confirm first: end your turn after calling it. Personal
  assistant only, in its chat.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Assistant.Actions
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
    field :section, {:required, :string}, description: "The section's name."

    field :repository, :string,
      description: "Project name or id. Defaults to this chat's project."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      with :ok <- Tool.assistant_only(ctx, session_only: true),
           {:ok, repository} <- Tool.resolve_repository(ctx, Map.get(params, :repository)),
           {:ok, section} <- Tool.resolve_section(repository, Map.get(params, :section)) do
        Tool.pa_confirm(ctx, %{
          action: "section_delete",
          args: %{"section_id" => section.id},
          title: "Delete the section #{section.name} in #{repository.name}?",
          body: "Its channels move to the top of the project; none is archived.",
          confirm_label: "Delete",
          href: Actions.repository_href(repository.id)
        })
      end
    end)
  end
end
