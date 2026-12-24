defmodule Canopy.MCP.Tools.ChannelAddMembers do
  @moduledoc """
  Add agents or teams to a channel you are in. Any member may bring others
  in; only the owner can remove them. A team brings its active members, as
  they are now. Each agent added is woken once, told to read the channel
  first. A DM's members are fixed (open another with `canopy_dm_start`
  instead). Only the user adds the personal assistant (it may add itself).
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.{Channels, Runtime}
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
    field :channel, :string, description: "Channel name or id. Defaults to your own channel."

    field :agents, {:required, :string},
      description: "Agents or teams to add, comma separated (@name)."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      with {:ok, channel} <- Tool.resolve_channel(ctx, Map.get(params, :channel), reach: true),
           :ok <- not_dm(channel),
           {:ok, agents, teams} <- resolve(ctx, Map.get(params, :agents)),
           :ok <- non_empty(agents, teams) do
        # teams first, so an agent named on its own after its team reads as already there
        team_results =
          Enum.map(teams, fn team ->
            {:ok, result} = Channels.add_team(channel, team, ctx.agent.id)
            {team, result}
          end)

        {added, already} =
          Enum.split_with(agents, fn agent ->
            match?(
              {:ok, %Channels.ChannelAgent{}},
              Channels.add_agent(channel, agent, by: ctx.agent.id)
            )
          end)

        newcomers = Enum.flat_map(team_results, fn {_team, r} -> r.added end) ++ added
        # the assistant adding itself isn't woken
        newcomers = Enum.reject(newcomers, &(&1.id == ctx.agent.id))
        Runtime.wake_invited(channel.id, newcomers, ctx.agent)
        receipts(ctx, channel, team_results, added)

        {:ok, describe(channel, team_results, added, already)}
      end
    end)
  end

  # The assistant names itself too (it adds itself to a channel it reaches).
  defp resolve(%{agent: %{kind: "assistant"} = pa}, agents),
    do: Tool.resolve_members(agents, caller: pa.id)

  defp resolve(ctx, agents), do: Tool.resolve_members(agents, except: ctx.agent.id)

  defp receipts(ctx, channel, team_results, added) do
    if Tool.pa_session?(ctx) do
      newcomers = Enum.flat_map(team_results, fn {_team, r} -> r.added end) ++ added

      Tool.pa_receipts(
        ctx,
        {:ok,
         Enum.map(newcomers, fn agent ->
           %{
             "label" => "Added @#{agent.name} to ##{channel.name}",
             "href" => Canopy.Assistant.Actions.channel_href(channel)
           }
         end)}
      )
    end
  end

  defp not_dm(channel) do
    if Channels.dm?(channel) or Channels.pa?(channel),
      do: {:error, "##{channel.name} is a DM; open another with canopy_dm_start"},
      else: :ok
  end

  defp non_empty([], []), do: {:error, "no agents to add"}
  defp non_empty(_agents, _teams), do: :ok

  defp describe(channel, team_results, added, already) do
    names = fn agents -> Enum.map_join(agents, ", ", &("@" <> &1.name)) end

    already =
      Enum.flat_map(team_results, fn {_team, r} -> r.already end)
      |> Kernel.++(already)
      |> Enum.uniq_by(& &1.id)

    teams =
      Enum.map(team_results, fn
        {team, %{added: []}} -> "nobody new from @#{team.name}"
        {team, %{added: members}} -> "@#{team.name} (#{names.(members)})"
      end)

    added_part =
      case teams ++ if(added == [], do: [], else: [names.(added)]) do
        [] -> nil
        parts -> "added #{Enum.join(parts, ", ")} to ##{channel.name}"
      end

    woken? = added != [] or Enum.any?(team_results, fn {_team, r} -> r.added != [] end)

    mention =
      case team_results do
        [] ->
          "Mention them in a message when you need them."

        teams ->
          "Mention #{Enum.map_join(teams, " or ", fn {t, _} -> "@" <> t.name end)} when you need them."
      end

    mention =
      if woken?, do: "Each one added is woken to read the channel. " <> mention, else: mention

    [added_part, already != [] && "#{names.(already)} already there"]
    |> Enum.filter(& &1)
    |> Enum.join("; ")
    |> Kernel.<>(". " <> mention)
  end
end
