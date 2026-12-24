defmodule Canopy.MCP.Tools.ChannelGet do
  @moduledoc "Get the state of a channel in one call: owner, task, members, branch, last handoff, and the most recent messages."

  use Anubis.Server.Component, type: :tool

  alias Canopy.{Channels, Handoffs, Messages, Repositories, Timeline}
  alias Canopy.MCP.{Format, Tool}

  @handoff_events ~w(handoff_requested handoff_accepted handoff_rejected)

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
    field :channel, :string, description: "Channel name or id. Defaults to your own channel."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      with {:ok, channel} <- Tool.resolve_channel(ctx, Map.get(params, :channel), reach: true) do
        {:ok, render(channel, channel.id == ctx.channel.id)}
      end
    end)
  end

  defp render(channel, own?) do
    repository = channel.repository

    branch =
      case Repositories.current_branch(repository) do
        {:ok, branch} -> branch
        {:error, _} -> "unknown"
      end

    members = channel |> Channels.members() |> Enum.map_join(", ", &Format.agent_ref/1)
    task = Canopy.Tasks.for_channel(channel.id)
    recent = Messages.list(channel.id, limit: 5)

    [
      "##{channel.name} [#{channel.id}] #{channel.status} in #{repository.name} (#{repository.path}), branch #{branch}",
      Format.optional_line("Topic: ", channel.topic),
      "Owner: #{Format.agent_ref(channel.owner)}",
      Format.task_block(task),
      brief_block(channel, own?),
      "Members: #{members}",
      spend_line(channel),
      handoff_line(channel),
      "Recent messages (oldest first):",
      recent |> Enum.map(&Format.message_line(&1, bodies: false)) |> preview(recent)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  # Your own channel's brief is already in your instructions, so it is not
  # printed twice; another channel's is shown in full.
  defp brief_block(%{brief: nil}, _own?), do: nil

  defp brief_block(channel, true) do
    "Brief: set by #{brief_author(channel)} #{brief_date(channel)} (it is in your instructions)"
  end

  defp brief_block(channel, false) do
    "Brief (set by #{brief_author(channel)} #{brief_date(channel)}):\n#{channel.brief}"
  end

  defp brief_author(%{brief_updated_by: "user"}), do: "the user"
  defp brief_author(%{brief_updated_by: nil}), do: "the user"

  defp brief_author(%{brief_updated_by: agent_id}) do
    case Canopy.Agents.get(agent_id) do
      nil -> "an agent"
      agent -> Format.agent_ref(agent)
    end
  end

  defp brief_date(%{brief_updated_at: nil}), do: ""
  defp brief_date(%{brief_updated_at: at}), do: Format.relative_time(at)

  defp spend_line(%{spend_limit: limit} = channel) when is_number(limit) do
    spent = Canopy.Costs.channel_total(channel.id)
    held = if spent >= limit, do: " (reached: agents are held until the user raises it)", else: ""

    "Spend: #{Canopy.Costs.money(spent)} of a #{Canopy.Costs.money(limit)} limit set by the user#{held}"
  end

  defp spend_line(_channel), do: nil

  defp preview([], _), do: "(no messages yet)"

  defp preview(lines, messages) do
    lines
    |> Enum.zip(messages)
    |> Enum.map_join("\n", fn {line, message} ->
      "#{line}: #{message.body |> Format.single_line() |> Format.truncate(80)}"
    end)
  end

  defp handoff_line(channel) do
    case Handoffs.pending_for_channel(channel.id) do
      [handoff | _] ->
        "Pending handoff: [#{handoff.id}] #{Format.agent_ref(handoff.from_agent)} → " <>
          "#{Format.agent_ref(handoff.to_agent)}: #{Format.truncate(Format.single_line(handoff.summary), 120)}"

      [] ->
        last_handoff_line(channel)
    end
  end

  defp last_handoff_line(channel) do
    with [event] <- Timeline.list(channel.id, types: @handoff_events, limit: 1),
         %{} = handoff <- Handoffs.get(event.ref_id) do
      "Last handoff: [#{handoff.id}] #{handoff.status}, " <>
        "#{Format.agent_ref(handoff.from_agent)} → #{Format.agent_ref(handoff.to_agent)}"
    else
      _ -> "Last handoff: none"
    end
  end
end
