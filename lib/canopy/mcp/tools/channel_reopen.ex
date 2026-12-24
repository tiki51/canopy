defmodule Canopy.MCP.Tools.ChannelReopen do
  @moduledoc """
  Reopen an archived channel in any project. Personal assistant only, in its chat.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Assistant.Actions
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()

    field :channel, {:required, :string}, description: "Channel name, project/name, or id."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      with :ok <- Tool.assistant_only(ctx, session_only: true),
           {:ok, channel} <- Tool.resolve_channel(ctx, Map.get(params, :channel), reach: true) do
        Tool.pa_receipts(ctx, Actions.channel_reopen(%{"channel_id" => channel.id}, ctx.agent.id))
      end
    end)
  end
end
