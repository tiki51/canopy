defmodule Canopy.MCP.Tools.SectionCreate do
  @moduledoc """
  Create a section in a project's sidebar (added first), optionally with an
  emoji icon. Personal assistant only, in its chat.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Assistant.Actions
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
    field :name, {:required, :string}, description: "The section's name."

    field :icon, :string, description: "An optional emoji shown before the name, e.g. 🚀."

    field :repository, :string,
      description: "Project name or id. Defaults to this chat's project."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      with :ok <- Tool.assistant_only(ctx, session_only: true),
           {:ok, repository} <- Tool.resolve_repository(ctx, Map.get(params, :repository)) do
        args =
          %{"repository_id" => repository.id, "name" => Map.get(params, :name) || ""}
          |> put_given("icon", Map.get(params, :icon))

        Tool.pa_receipts(ctx, Actions.section_create(args, ctx.agent.id))
      end
    end)
  end

  # nil is an omitted field: leave the key out
  defp put_given(args, _key, nil), do: args
  defp put_given(args, key, value), do: Map.put(args, key, value)
end
