defmodule Canopy.MCP.Tools.ChannelRename do
  @moduledoc """
  Rename a channel in any project. Personal assistant only, in its chat.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Assistant.Actions
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()

    field :channel, {:required, :string}, description: "Channel name, project/name, or id."

    field :name, {:required, :string},
      description: "The new name: lowercase letters, digits, dashes."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      with :ok <- Tool.assistant_only(ctx, session_only: true),
           {:ok, channel} <- Tool.resolve_channel(ctx, Map.get(params, :channel), reach: true) do
        Tool.pa_receipts(
          ctx,
          Actions.channel_rename(
            %{"channel_id" => channel.id, "name" => Map.get(params, :name) || ""},
            ctx.agent.id
          )
        )
      end
    end)
  end
end
