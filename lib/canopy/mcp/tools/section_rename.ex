defmodule Canopy.MCP.Tools.SectionRename do
  @moduledoc """
  Rename a section of a project's sidebar, or set or remove its emoji icon.
  Personal assistant only, in its chat.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Assistant.Actions
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
    field :section, {:required, :string}, description: "The section's current name."
    field :name, :string, description: "Its new name. Omit to keep it."

    field :icon, :string,
      description: "An emoji shown before the name. \"\" removes it; omit to keep it."

    field :repository, :string,
      description: "Project name or id. Defaults to this chat's project."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      name = Map.get(params, :name)
      icon = Map.get(params, :icon)

      with :ok <- Tool.assistant_only(ctx, session_only: true),
           :ok <- some_change(name, icon),
           {:ok, repository} <- Tool.resolve_repository(ctx, Map.get(params, :repository)),
           {:ok, section} <- Tool.resolve_section(repository, Map.get(params, :section)) do
        # an omitted name or icon stays out of args, so Actions keeps it
        args =
          %{"section_id" => section.id}
          |> put_given("name", name)
          |> put_given("icon", icon)

        Tool.pa_receipts(ctx, Actions.section_rename(args, ctx.agent.id))
      end
    end)
  end

  defp some_change(nil, nil), do: {:error, "give a new name, an icon, or both"}
  defp some_change(_name, _icon), do: :ok

  # nil is an omitted field: leave the key out
  defp put_given(args, _key, nil), do: args
  defp put_given(args, key, value), do: Map.put(args, key, value)
end
