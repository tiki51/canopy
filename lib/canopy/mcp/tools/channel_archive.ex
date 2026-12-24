defmodule Canopy.MCP.Tools.ChannelArchive do
  @moduledoc """
  Archive a channel in any project. Asks the user to confirm first: end your
  turn after calling it. Personal assistant only, in its chat.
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
           {:ok, channel} <- Tool.resolve_channel(ctx, Map.get(params, :channel), reach: true),
           :ok <- open(channel) do
        Tool.pa_confirm(ctx, %{
          action: "channel_archive",
          args: %{"channel_id" => channel.id},
          title: "Archive ##{channel.name}?",
          body: "Its agents stop, and its schedules pause. You can reopen it later.",
          confirm_label: "Archive",
          href: Actions.channel_href(channel)
        })
      end
    end)
  end

  defp open(%{status: "archived", name: name}), do: {:error, "##{name} is already archived"}
  defp open(_channel), do: :ok
end
