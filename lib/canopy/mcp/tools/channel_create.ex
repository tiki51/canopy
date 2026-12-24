defmodule Canopy.MCP.Tools.ChannelCreate do
  @moduledoc """
  Create a channel in your repository. You become its owner and first member,
  and you may add other agents at creation or later with
  `canopy_channel_add_members`. Each agent you add is woken to read the
  channel (one the first message mentions is woken with it). Put the kickoff
  in `text`: posting it afterwards wakes each agent you added twice. Use a
  channel for a piece of work that deserves its own history; use a DM for a
  conversation.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.{Channels, Messages, Runtime}
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()

    field :name, {:required, :string},
      description:
        "Channel name: lowercase letters, digits, dashes. Other characters are converted."

    field :topic, :string, description: "One line on what the channel is for."

    field :task, :string,
      description:
        "The channel's task, if it has one beyond the topic. Becomes the task description."

    field :brief, :string,
      description:
        "Standing context every member gets in their instructions: goal, constraints, links, what not to touch (Markdown). The task is for what to do now."

    field :agents, :string,
      description:
        "Other agents or teams to add as members, comma separated (@name). A team adds its active members. You are always a member and the owner."

    field :repository, :string,
      description:
        "Repository name or id to create the channel in. Defaults to your current one; use this to work in another registered repository."

    field :text, :string,
      description:
        "A first message to post, in Markdown. @name mentions wake those agents. Put the kickoff here rather than in a separate canopy_message_send, which wakes each added agent a second time."

    field :section, :string,
      description:
        "Section of the project to file the new channel under, by name (canopy_channels_list shows the sections). An existing section matches in any case; a name that doesn't exist creates the section (added last). Leave it out for the top of the project."

    field :spend_limit, {:either, {:integer, :float}},
      description:
        "Optional total the channel may spend, in dollars. Once reached, agents in it stay quiet until the user raises it. Only the user can change it later."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      with {:ok, name} <- slug(Map.get(params, :name)),
           {:ok, repository} <- Tool.resolve_repository(ctx, Map.get(params, :repository)),
           {:ok, others} <- resolve(ctx, Map.get(params, :agents)),
           {:ok, channel} <- create(ctx, repository, name, params, others),
           :ok <- receipt(ctx, channel),
           {:ok, message} <-
             maybe_post(channel, ctx, Tool.blank_to_nil(Map.get(params, :text))) do
        wake_invited(channel, ctx, others, message)
        message_id = message && message.id
        members = Enum.map_join(channel.agents, ", ", &("@" <> &1.name))
        posted = if message_id, do: "; posted [#{message_id}]", else: ""

        limit =
          if channel.spend_limit,
            do: "; spend limit #{Canopy.Costs.money(channel.spend_limit)}",
            else: ""

        brief = if channel.brief, do: "; brief set", else: ""
        section = section_note(channel.section)

        {:ok,
         "created ##{channel.name} [#{channel.id}] in #{channel.repository.name}; #{owner_note(ctx, channel)}; members #{members}#{limit}#{brief}#{section}#{posted}. " <>
           "Post there with canopy_message_send channel: \"#{channel.name}\"."}
      end
    end)
  end

  # The personal assistant names itself too, and never owns a channel: the
  # first agent it names does.
  defp resolve(%{agent: %{kind: "assistant"} = pa}, agents) do
    with {:ok, others} <- Tool.resolve_agents(agents, caller: pa.id) do
      case Enum.reject(others, &(&1.id == pa.id)) do
        [] -> {:error, "name the agents to add; the first one owns the channel"}
        _ -> {:ok, others}
      end
    end
  end

  defp resolve(ctx, agents), do: Tool.resolve_agents(agents, except: ctx.agent.id)

  defp receipt(ctx, channel) do
    if Tool.pa_session?(ctx) do
      Tool.pa_receipts(
        ctx,
        {:ok,
         [
           %{
             "label" => "Created ##{channel.name} in #{channel.repository.name}",
             "href" => Canopy.Assistant.Actions.channel_href(channel)
           }
         ]}
      )
    end

    :ok
  end

  defp owner_note(ctx, %{owner_agent_id: id}) when id == ctx.agent.id, do: "you own it"
  defp owner_note(_ctx, %{owner: %{name: name}}), do: "@#{name} owns it"
  defp owner_note(_ctx, _channel), do: "nobody owns it"

  defp owner_id(%{agent: %{kind: "assistant"} = pa}, others),
    do: others |> Enum.reject(&(&1.id == pa.id)) |> List.first() |> Map.fetch!(:id)

  defp owner_id(ctx, _others), do: ctx.agent.id

  defp create(ctx, repository, name, params, others) do
    topic = Tool.blank_to_nil(Map.get(params, :topic))

    attrs = %{
      repository_id: repository.id,
      name: name,
      topic: topic,
      owner_agent_id: owner_id(ctx, others),
      by: ctx.agent.id,
      agent_ids: Enum.map(others, & &1.id),
      task_title: topic || name,
      task_description: Tool.blank_to_nil(Map.get(params, :task)),
      spend_limit: limit(Map.get(params, :spend_limit)),
      brief: Tool.blank_to_nil(Map.get(params, :brief)),
      brief_by: ctx.agent.id,
      section: Tool.blank_to_nil(Map.get(params, :section))
    }

    case Channels.create(attrs) do
      {:ok, channel} ->
        {:ok, channel}

      {:error, changeset} ->
        {:error, "could not create channel: " <> Tool.changeset_reason(changeset)}
    end
  end

  defp section_note(%Canopy.Channels.Section{created?: true, name: name}),
    do: "; in the new section #{name}"

  defp section_note(%Canopy.Channels.Section{name: name}), do: "; in section #{name}"
  defp section_note(_), do: ""

  defp limit(n) when is_number(n) and n > 0, do: n / 1
  defp limit(_), do: nil

  defp maybe_post(_channel, _ctx, nil), do: {:ok, nil}

  defp maybe_post(channel, ctx, text) do
    with :ok <- Tool.ensure_runtime(channel) do
      case Messages.post_agent_message(channel.id, ctx.agent.id, text,
             fallback: Canopy.Fallback.marker(ctx.session)
           ) do
        {:ok, message} -> {:ok, message}
        {:error, changeset} -> {:error, "could not post: " <> Tool.changeset_reason(changeset)}
      end
    end
  end

  # The first message already wakes whoever it mentions, with that message;
  # every other invitee is woken to read the channel.
  defp wake_invited(channel, ctx, others, message) do
    mentioned = if message, do: List.wrap(message.mentions), else: []
    Runtime.wake_invited(channel.id, Enum.reject(others, &(&1.id in mentioned)), ctx.agent)
  end

  @doc false
  def slug(value) when is_binary(value) do
    slug =
      value
      |> String.trim()
      |> String.trim_leading("#")
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9_-]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 60)

    if slug == "", do: {:error, "name is empty"}, else: {:ok, slug}
  end

  def slug(_), do: {:error, "name is empty"}
end
