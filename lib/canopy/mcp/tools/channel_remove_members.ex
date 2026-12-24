defmodule Canopy.MCP.Tools.ChannelRemoveMembers do
  @moduledoc """
  Remove agents from a channel you own. Only the owner can remove members, and
  the owner cannot be removed (hand the task off first). DMs are fixed. The
  personal assistant may remove members anywhere, after the user confirms.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Channels
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
    field :channel, :string, description: "Channel name or id. Defaults to your own channel."

    field :agents, {:required, :string},
      description: "Agents or teams to remove, comma separated (@name). The owner is always kept."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      with {:ok, channel} <- Tool.resolve_channel(ctx, Map.get(params, :channel), reach: true),
           :ok <- owner_check(ctx, channel),
           {:ok, agents} <-
             Tool.resolve_agents(Map.get(params, :agents), allow_assistant: true),
           :ok <- non_empty(agents) do
        if ctx.agent.kind == "assistant",
          do: confirm(ctx, channel, agents),
          else: remove(ctx, channel, agents)
      end
    end)
  end

  defp confirm(ctx, channel, agents) do
    names = Enum.map_join(agents, ", ", &("@" <> &1.name))

    Tool.pa_confirm(ctx, %{
      action: "channel_remove_members",
      args: %{"channel_id" => channel.id, "agent_ids" => Enum.map(agents, & &1.id)},
      title: "Remove #{names} from ##{channel.name}?",
      body: "Their locks there are released. You can add them back later.",
      confirm_label: "Remove",
      href: Canopy.Assistant.Actions.channel_href(channel)
    })
  end

  defp remove(ctx, channel, agents) do
    {removed, skipped} =
      Enum.reduce(agents, {[], []}, fn agent, {removed, skipped} ->
        case Channels.remove_agent(channel, agent, by: ctx.agent.id) do
          {:ok, 1} ->
            {removed ++ [agent], skipped}

          {:ok, 0} ->
            {removed, skipped ++ [{agent, "not a member"}]}

          {:error, :owner} ->
            {removed, skipped ++ [{agent, "is the owner; hand the task off first"}]}
        end
      end)

    {:ok, describe(channel, removed, skipped)}
  end

  defp owner_check(ctx, channel) do
    cond do
      Channels.dm?(channel) or Channels.pa?(channel) ->
        {:error, "##{channel.name} is a DM; its members are fixed"}

      ctx.agent.kind == "assistant" ->
        :ok

      channel.owner_agent_id != ctx.agent.id ->
        {:error, "only the owner of ##{channel.name} can remove members"}

      true ->
        :ok
    end
  end

  defp non_empty([]), do: {:error, "no agents to remove"}
  defp non_empty(_), do: :ok

  defp describe(channel, removed, skipped) do
    [
      removed != [] &&
        "removed #{Enum.map_join(removed, ", ", &("@" <> &1.name))} from ##{channel.name}",
      skipped != [] && Enum.map_join(skipped, "; ", fn {a, why} -> "@#{a.name} #{why}" end)
    ]
    |> Enum.filter(& &1)
    |> Enum.join("; ")
    |> Kernel.<>(".")
  end
end
