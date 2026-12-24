defmodule Canopy.MCP.Tools.ChannelMove do
  @moduledoc """
  Move a channel to a section of its project's sidebar, or to the top.
  Personal assistant only, in its chat.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Assistant.Actions
  alias Canopy.Channels.Sections
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()

    field :channel, {:required, :string}, description: "Channel name, project/name, or id."

    field :section, :string,
      description: "The section's name in the channel's project. Blank moves it to the top."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      with :ok <- Tool.assistant_only(ctx, session_only: true),
           {:ok, channel} <- Tool.resolve_channel(ctx, Map.get(params, :channel), reach: true),
           {:ok, section_id} <- section(channel, Tool.blank_to_nil(Map.get(params, :section))) do
        Tool.pa_receipts(
          ctx,
          Actions.channel_move(
            %{"channel_id" => channel.id, "section_id" => section_id},
            ctx.agent.id
          )
        )
      end
    end)
  end

  defp section(_channel, nil), do: {:ok, nil}

  defp section(channel, name) do
    case Sections.find_by_name(channel.repository_id, name) do
      nil -> {:error, "no section #{name} in ##{channel.name}'s project"}
      section -> {:ok, section.id}
    end
  end
end
