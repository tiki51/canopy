defmodule Canopy.MCP.Tools.AgentUpdate do
  @moduledoc """
  Edit an agent, yourself included: its display name, name, role, prompt,
  group, color, engine, model or effort. Changing the engine, model or
  effort (spend), the role prompt (no copy of the old one is kept) or the
  @name (old mentions stop reaching it) asks the user to confirm first: end
  your turn after it.
  Permissions, allowed tools and turning agents off stay with the user.
  Personal assistant only, in its chat.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Assistant.Actions
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
    field :agent, {:required, :string}, description: "The agent (@name or id)."
    field :display_name, :string, description: "Display name."
    field :name, :string, description: "The @name: lowercase letters, digits, dashes."
    field :role, :string, description: "One-line role."

    field :system_prompt, :string,
      description: "The whole role prompt; it replaces the current one."

    field :group, :string, description: "Sidebar group."
    field :color, :string, description: "Color, as #rrggbb."
    field :engine, :string, description: "claude_code, codex or opencode."
    field :model, :string, description: "Model (Claude Code: fable, opus, sonnet, haiku)."
    field :effort, :string, description: "Effort (low, medium, high, xhigh, max)."

    field :permission_mode, :string,
      description: "Not settable here: only the user changes an agent's permissions."
  end

  @spend ~w(engine model effort)
  @confirmed @spend ++ ~w(system_prompt name)

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      changes =
        params
        |> Map.new(fn {k, v} -> {to_string(k), v} end)
        |> Map.take(Actions.agent_fields())
        |> Enum.reject(fn {_k, v} -> is_nil(v) end)
        |> Map.new()

      with :ok <- Tool.assistant_only(ctx, session_only: true),
           :ok <- no_permissions(params),
           {:ok, agent} <- Tool.resolve_agent(Map.get(params, :agent)),
           :ok <- if(changes == %{}, do: {:error, "nothing to change"}, else: :ok) do
        args = %{"agent_id" => agent.id, "changes" => changes}

        case Map.take(changes, @confirmed) do
          confirmed when confirmed == %{} ->
            Tool.pa_receipts(ctx, Actions.agent_update(args, ctx.agent.id))

          confirmed ->
            Tool.pa_confirm(ctx, %{
              action: "agent_update",
              args: args,
              title: "Change @#{agent.name}'s #{Enum.map_join(confirmed, ", ", &what/1)}?",
              body: confirmed |> Map.keys() |> body(agent),
              confirm_label: "Change",
              href: Actions.agent_href(agent)
            })
        end
      end
    end)
  end

  defp what({"system_prompt", _}), do: "role prompt"
  defp what({"name", name}), do: "@name to @#{name}"
  defp what({k, v}), do: "#{k} #{v}"

  defp body(keys, agent) do
    [
      Enum.any?(keys, &(&1 in @spend)) && "This changes what its turns cost.",
      "system_prompt" in keys && "The new prompt replaces the old one, and no copy is kept.",
      "name" in keys && "Mentions of @#{agent.name} stop reaching it."
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" ")
  end

  defp no_permissions(params) do
    if Tool.blank_to_nil(Map.get(params, :permission_mode)),
      do: {:error, "only the user changes an agent's permissions"},
      else: :ok
  end
end
