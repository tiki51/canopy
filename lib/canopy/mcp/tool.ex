defmodule Canopy.MCP.Tool do
  @moduledoc """
  Shared plumbing for Canopy tools.

  `run/3` resolves the caller's identity, hands the resulting context to the
  tool body, and turns `{:ok, text}` / `{:error, reason}` into MCP tool
  results. Tool bodies never see raw params before identity is known.
  """

  alias Anubis.Server.Response
  alias Canopy.Repositories
  alias Canopy.{Agents, Channels, Documents, Teams}
  alias Canopy.MCP.Identity

  @identity_description "Set automatically by Canopy; never fill this in."

  @doc "Description for the `canopy_session_id` field every tool declares."
  def identity_description, do: @identity_description

  @doc """
  Resolves identity, then calls `fun.(ctx, params)`. `fun` returns
  `{:ok, text}` or `{:error, reason}`; both become tool responses.
  """
  def run(params, frame, fun) when is_function(fun, 2) do
    result =
      case Identity.resolve(params, frame) do
        {:ok, ctx} ->
          with :ok <- pa_gate(ctx, fun, params), do: fun.(ctx, params)

        {:error, reason} ->
          {:error, reason}
      end

    case result do
      {:ok, text} when is_binary(text) -> reply(text, frame)
      {:ok, text, {:image, data, mime}} -> reply_with_image(text, data, mime, frame)
      {:error, reason} when is_binary(reason) -> error(reason, frame)
    end
  end

  # -- The personal assistant's turn gate -------------------------------------

  alias Canopy.MCP.Tools

  # what any assistant turn may call
  @read_tools [
    Tools.ChannelGet,
    Tools.ChannelsList,
    Tools.MessagesRead,
    Tools.MessageGet,
    Tools.MessagesSearch,
    Tools.TaskGet,
    Tools.DocumentsList,
    Tools.DocumentGet,
    Tools.SchedulesList,
    Tools.PlaybooksList,
    Tools.PlaybookGet,
    Tools.AgentsList,
    Tools.MemorySearch,
    Tools.MemoryGet,
    Tools.MemoryRead,
    Tools.NotesRead,
    Tools.LocksList,
    Tools.CostsReport,
    Tools.HandoffGet,
    Tools.Pass,
    Tools.Permission
  ]

  # what a mention turn may also do, in its own channel only
  @reply_tools [Tools.MessageSend, Tools.ThreadReply, Tools.React]

  @mention_refusal "Changes go through the assistant chat (⌘J): ask the user there."
  @decision_refusal "A decision turn can only read and call canopy_assistant_decide."

  def read_tools, do: @read_tools

  @doc """
  What kind of turn the personal assistant is in: `:session` in its own
  chat, `:mention` for a turn the user's own message started (their `@pa`
  in a channel), else `:decision`, the strictest: a decision wake, no turn
  found, or any other trigger (a schedule, a watch, a lock). Not meaningful
  for other agents.
  """
  def pa_turn(ctx), do: ctx |> pa_turn_info() |> elem(0)

  # the turn's kind and, for a decision turn, what it may do: `refs` (the
  # asks it was woken for; nil, for any, only from the test hook) and
  # `reply?` (the user's own message merged in, so it may also reply in its
  # channel)
  defp pa_turn_info(%{channel: %{kind: "pa"}}), do: {:session, %{}}

  defp pa_turn_info(%{channel: channel, session: session}) do
    case Canopy.Runtime.turn_info(channel.id, session.id) do
      %{trigger: "user"} -> {:mention, %{}}
      %{} = info -> {:decision, %{refs: info.pa_refs, reply?: info.pa_reply?}}
      nil -> {:decision, %{refs: [], reply?: false}}
    end
  end

  @doc """
  Refuses a decision on an ask the personal assistant's turn wasn't woken
  for (one pending before the mode was switched on, say).
  """
  def pa_check_ref(ctx, ref) do
    case pa_turn_info(ctx) do
      {:decision, %{refs: refs}} when is_list(refs) ->
        if ref in refs, do: :ok, else: {:error, "you were woken to decide #{woken_for(refs)}"}

      _ ->
        :ok
    end
  end

  defp woken_for([]), do: "nothing in this turn"
  defp woken_for(refs), do: Enum.join(refs, ", ") <> ", not this ask"

  defp pa_gate(%{agent: %{kind: "assistant"}} = ctx, fun, params) do
    {:module, module} = Function.info(fun, :module)

    case pa_turn_info(ctx) do
      {:session, _} ->
        :ok

      {:decision, %{reply?: reply?}} ->
        cond do
          module in @read_tools or module == Tools.AssistantDecide -> :ok
          reply? and module in @reply_tools and own_channel?(ctx, module, params) -> :ok
          true -> {:error, @decision_refusal}
        end

      {:mention, _} ->
        cond do
          module in @read_tools -> :ok
          module in @reply_tools and own_channel?(ctx, module, params) -> :ok
          true -> {:error, @mention_refusal}
        end
    end
  end

  defp pa_gate(_ctx, _fun, _params), do: :ok

  defp own_channel?(ctx, Tools.MessageSend, params),
    do:
      blank_to_nil(param(params, :channel)) in [
        nil,
        ctx.channel.id,
        ctx.channel.name,
        "#" <> ctx.channel.name
      ]

  defp own_channel?(ctx, _module, params) do
    id = param(params, :message_id) || param(params, :message)

    case is_binary(id) && Canopy.Messages.get(id) do
      %{channel_id: channel_id} -> channel_id == ctx.channel.id
      _ -> false
    end
  end

  defp param(params, key), do: Map.get(params, key) || Map.get(params, to_string(key))

  @doc """
  Refuses a caller other than the personal assistant, and with
  `session_only: true` an assistant outside its own chat.
  """
  def assistant_only(ctx, opts \\ []) do
    cond do
      ctx.agent.kind != "assistant" ->
        {:error, "only the personal assistant can use this tool"}

      opts[:session_only] && ctx.channel.kind != "pa" ->
        {:error, @mention_refusal}

      true ->
        :ok
    end
  end

  @doc """
  The personal assistant's change from its chat: records an
  `assistant_change` receipt per change in the session, and returns the
  labels as the tool's text.
  """
  def pa_receipts(%{channel: session}, {:ok, receipts}) when is_list(receipts) do
    Enum.each(receipts, &Canopy.Assistant.Confirmations.record_change(session.id, &1))

    case receipts do
      [] -> {:ok, "Nothing changed."}
      _ -> {:ok, Enum.map_join(receipts, "; ", & &1["label"]) <> "."}
    end
  end

  def pa_receipts(_ctx, {:error, reason}), do: {:error, reason}

  @doc "Queues a confirm card for a destructive change (`Canopy.Assistant.Confirmations.request/2`)."
  def pa_confirm(ctx, attrs), do: Canopy.Assistant.Confirmations.request(ctx, attrs)

  @doc "A section of a repository's sidebar by name (any case)."
  def resolve_section(repository, name) do
    case blank_to_nil(name) && Canopy.Channels.Sections.find_by_name(repository.id, name) do
      %Canopy.Channels.Section{} = section -> {:ok, section}
      _ -> {:error, "no section #{inspect(name)} in #{repository.name}"}
    end
  end

  @doc "A playbook by name or id."
  def resolve_playbook(ref) do
    ref = blank_to_nil(ref)

    case ref && (Canopy.Playbooks.get_by_name(ref) || Canopy.Playbooks.get(ref)) do
      %Canopy.Playbooks.Playbook{} = playbook -> {:ok, playbook}
      _ -> {:error, "no playbook #{inspect(ref)}; canopy_playbooks_list shows them"}
    end
  end

  @doc "True when the caller is the personal assistant in its own chat."
  def pa_session?(%{agent: %{kind: "assistant"}, channel: %{kind: "pa"}}), do: true
  def pa_session?(_ctx), do: false

  @doc "A text result followed by an image content block (base64 `data`)."
  def reply_with_image(text, data, mime, frame) do
    response = Response.tool() |> Response.text(text) |> Response.image(data, mime)
    {:reply, response, frame}
  end

  @doc "A successful text tool result."
  def reply(text, frame), do: {:reply, Response.text(Response.tool(), text), frame}

  @doc "A failed tool result with a one-line reason."
  def error(reason, frame), do: {:reply, Response.error(Response.tool(), reason), frame}

  @doc """
  Resolves the optional `channel` argument. Nil or blank means the caller's
  own channel. Otherwise the value is a channel id or name inside the caller's
  repository, and the caller must be a member.
  """
  def resolve_channel(ctx, value, opts)

  def resolve_channel(%{agent: %{kind: "assistant"}} = ctx, value, opts) do
    if opts[:reach] do
      case blank_to_nil(value) do
        nil -> {:ok, ctx.channel}
        ref -> reach_channel(ref)
      end
    else
      resolve_channel(ctx, value)
    end
  end

  def resolve_channel(ctx, value, _opts), do: resolve_channel(ctx, value)

  # The assistant's reach: any channel in any repository, by `name` (unique
  # across repositories), `repo/name` or id; never one of its chats.
  defp reach_channel(ref) do
    ref = String.trim_leading(ref, "#")

    found =
      cond do
        String.starts_with?(ref, "ch_") ->
          List.wrap(Channels.get(ref))

        String.contains?(ref, "/") ->
          [repo, name] = String.split(ref, "/", parts: 2)

          case Enum.find(Repositories.list(), &(&1.name == repo or &1.id == repo)) do
            nil -> []
            repository -> List.wrap(Channels.get_by_name(repository.id, name))
          end

        true ->
          Repositories.list() |> Enum.flat_map(&List.wrap(Channels.get_by_name(&1.id, ref)))
      end
      |> Enum.reject(&(&1.kind == "pa"))

    case found do
      [channel] ->
        {:ok, channel}

      [] ->
        {:error, "unknown channel ##{ref}"}

      many ->
        {:error,
         "##{ref} is in several projects; name one: " <>
           Enum.map_join(many, ", ", &"#{&1.repository.name}/#{&1.name}")}
    end
  end

  def resolve_channel(ctx, nil), do: {:ok, ctx.channel}

  def resolve_channel(ctx, value) when is_binary(value) do
    name = value |> String.trim() |> String.trim_leading("#")

    cond do
      name == "" ->
        {:ok, ctx.channel}

      name in [ctx.channel.id, ctx.channel.name] ->
        {:ok, ctx.channel}

      true ->
        lookup_channel(ctx, name)
    end
  end

  defp lookup_channel(ctx, name) do
    channel =
      if String.starts_with?(name, "ch_") do
        Channels.get(name)
      else
        Channels.get_by_name(ctx.repository.id, name)
      end

    cond do
      is_nil(channel) or channel.repository_id != ctx.repository.id ->
        {:error, "unknown channel ##{name}"}

      not Channels.member?(channel, ctx.agent) ->
        {:error, "not a member of ##{channel.name}"}

      true ->
        {:ok, channel}
    end
  end

  @doc """
  A message the caller may read, by id: it must be in the caller's
  repository, in a channel the caller belongs to. `{:ok, message}` (with the
  usual preloads) or a one-line error.
  """
  def readable_message(%{agent: %{kind: "assistant"}} = ctx, id, opts) do
    if opts[:reach] do
      case blank_to_nil(id) && Canopy.Messages.get(id) do
        %Canopy.Messages.Message{} = message -> {:ok, message}
        _ -> {:error, "unknown message #{inspect(id)}"}
      end
    else
      readable_message(ctx, id)
    end
  end

  def readable_message(ctx, id, _opts), do: readable_message(ctx, id)

  def readable_message(ctx, id) do
    with %Canopy.Messages.Message{} = message <- blank_to_nil(id) && Canopy.Messages.get(id),
         channel = Channels.get!(message.channel_id),
         true <- channel.repository_id == ctx.repository.id || {:error, "unknown message"} do
      if Channels.member?(channel, ctx.agent),
        do: {:ok, message},
        else: {:error, "not a member of ##{channel.name}"}
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, "unknown message #{inspect(id)}"}
    end
  end

  @doc "A registered repository by name or id; nil means the caller's own."
  def resolve_repository(ctx, nil), do: {:ok, ctx.repository}

  def resolve_repository(ctx, value) when is_binary(value) do
    ref = String.trim(value)

    cond do
      ref == "" ->
        {:ok, ctx.repository}

      true ->
        case Enum.find(Repositories.list(), &(&1.id == ref or &1.name == ref)) do
          nil ->
            {:error,
             "unknown repository #{inspect(ref)}; registered: " <>
               Enum.map_join(Repositories.list(), ", ", & &1.name)}

          repository ->
            {:ok, repository}
        end
    end
  end

  @doc """
  Resolves an agent reference: `@name`, `name`, or an agent id. A team's name
  is an error that names its members, so the caller can pick one; `verb`
  words it ("delegate" gives "delegate to one member").
  """
  def resolve_agent(value, verb \\ nil)

  def resolve_agent(nil, _verb), do: {:error, "missing agent name"}

  def resolve_agent(value, verb) when is_binary(value) do
    ref = String.trim(value)

    case find_agent(ref) do
      nil ->
        case ref != "" && Teams.get_by_name(ref) do
          %Teams.Team{} = team -> {:error, team_not_agent(team, verb)}
          _ -> {:error, "unknown agent #{ref}"}
        end

      agent ->
        {:ok, agent}
    end
  end

  defp find_agent(""), do: nil
  defp find_agent("agt_" <> _ = ref), do: Agents.get(ref) || Agents.get_by_name(ref)
  defp find_agent(ref), do: Agents.get_by_name(ref)

  defp team_not_agent(team, verb) do
    action = if verb, do: "#{verb} to", else: "name"

    "@#{team.name} is a team; #{action} one member: " <>
      Enum.map_join(Teams.active_members(team), ", ", &("@" <> &1.name))
  end

  @doc """
  Resolves a comma or space separated list of agent and team references to
  `{:ok, agents, teams}`: the agents named directly and the teams named (an
  agent wins a name collision). `except:` drops one agent id (the caller)
  from the direct list. Unknown names and deactivated agents are errors;
  duplicates collapse. Naming the personal assistant is an error unless
  `caller:` is its own id, or `allow_assistant: true` (a removal).
  """
  def resolve_members(nil, _opts), do: {:ok, [], []}

  def resolve_members(value, opts) when is_binary(value) do
    except = Keyword.get(opts, :except)
    # the personal assistant is named only by itself (`caller:` an agent id)
    caller = Keyword.get(opts, :caller, :none)
    # removing it is allowed (`allow_assistant: true`)
    allow_pa? = Keyword.get(opts, :allow_assistant, false)

    value
    |> String.split([",", " "], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, [], []}, fn ref, {:ok, agents, teams} ->
      case find_agent(ref) do
        %{id: ^except} ->
          {:cont, {:ok, agents, teams}}

        %{active: false} ->
          {:halt, {:error, "#{ref} is deactivated"}}

        %Agents.Agent{kind: "assistant"} = agent when not allow_pa? and caller != agent.id ->
          {:halt, {:error, "@#{agent.name} can only be added by the user"}}

        %Agents.Agent{} = agent ->
          {:cont, {:ok, agents ++ [agent], teams}}

        nil ->
          case Teams.get_by_name(ref) do
            nil -> {:halt, {:error, "unknown agent or team #{ref}"}}
            team -> {:cont, {:ok, agents, teams ++ [team]}}
          end
      end
    end)
    |> case do
      {:ok, agents, teams} -> {:ok, Enum.uniq_by(agents, & &1.id), Enum.uniq_by(teams, & &1.id)}
      error -> error
    end
  end

  @doc """
  Like `resolve_members/2`, flattened to agents: each team stands for its
  active members (the `except:` id dropped).
  """
  def resolve_agents(value, opts) do
    except = Keyword.get(opts, :except)

    with {:ok, agents, teams} <- resolve_members(value, opts) do
      members =
        teams
        |> Enum.flat_map(&Teams.active_members/1)
        |> Enum.reject(&(&1.id == except))

      {:ok, Enum.uniq_by(agents ++ members, & &1.id)}
    end
  end

  @doc "Resolves an agent that must be a member of the channel and not the caller."
  def resolve_counterpart(ctx, channel, value, verb) do
    with {:ok, agent} <- resolve_agent(value, verb) do
      cond do
        agent.id == ctx.agent.id ->
          {:error, "cannot #{verb} to yourself"}

        agent.kind == "assistant" ->
          {:error, "@#{agent.name} is the user's assistant; you can't #{verb} to it"}

        not Channels.member?(channel, agent) ->
          {:error, "@#{agent.name} is not a member of ##{channel.name}"}

        true ->
          {:ok, agent}
      end
    end
  end

  @doc """
  Resolves an `attachments` argument: a comma-separated list of document ids
  (`doc_…`) and repository-relative paths. Paths are shared as new documents
  first, credited to the caller and the channel. Returns `{:ok, ids}` in the
  given order or a one-line error naming the bad item.
  """
  def resolve_attachments(_ctx, _channel, nil), do: {:ok, []}

  def resolve_attachments(ctx, channel, value) when is_binary(value) do
    items =
      value
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    if length(items) > Canopy.Messages.max_attachments() do
      {:error, "at most #{Canopy.Messages.max_attachments()} attachments per message"}
    else
      Enum.reduce_while(items, {:ok, []}, fn item, {:ok, acc} ->
        case resolve_attachment(ctx, channel, item) do
          {:ok, id} -> {:cont, {:ok, acc ++ [id]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    end
  end

  defp resolve_attachment(_ctx, _channel, "doc_" <> _ = id) do
    case Documents.get(id) do
      nil -> {:error, "unknown document #{id}"}
      _ -> {:ok, id}
    end
  end

  defp resolve_attachment(ctx, channel, path) do
    case Documents.create_from_repository(ctx.repository.path, path, %{
           agent_id: ctx.agent.id,
           origin_channel_id: channel && channel.id
         }) do
      {:ok, document} -> {:ok, document.id}
      {:error, reason} when is_binary(reason) -> {:error, reason}
      {:error, changeset} -> {:error, "could not share #{path}: " <> changeset_reason(changeset)}
    end
  end

  @doc "Clamps a limit argument into `1..max`, defaulting when absent."
  def clamp_limit(nil, default, _max), do: default
  def clamp_limit(limit, _default, max) when is_integer(limit) and limit > 0, do: min(limit, max)
  def clamp_limit(_, default, _max), do: default

  @doc "Trims a string argument; blank strings become nil."
  def blank_to_nil(nil), do: nil

  def blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  @doc """
  Starts the channel's runtime before a post or event that may wake agents
  there (a message, a thread reply, a delegation, a handoff). The channel
  server routes those only while it runs, and an agent posting into a
  channel nobody has opened (a new one, or any after a restart) would
  otherwise wake nobody. Takes a channel or its id.
  """
  def ensure_runtime(%{id: channel_id}), do: ensure_runtime(channel_id)

  def ensure_runtime(channel_id) when is_binary(channel_id) do
    case Canopy.Runtime.ensure_channel(channel_id) do
      {:ok, _pid} -> :ok
      {:error, :resetting} -> {:error, "Canopy is resetting. Try again when it finishes."}
      {:error, reason} -> {:error, "could not start the channel's runtime: #{inspect(reason)}"}
    end
  end

  @doc "Turns a changeset error into a one-line reason."
  def changeset_reason(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, opts} ->
      Regex.replace(~r"%{(\w+)}", msg, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
    |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end

  def changeset_reason(other), do: inspect(other)

  @doc """
  What a posted message's `@here` did, for a tool's result line ("" without
  one). `spent?` is `Canopy.Runtime.chatter_spent?/1`, read before posting:
  the router routes after the commit, so this reports what it will do with
  the budget as it stood.
  """
  def here_note(message, spent?) do
    case Canopy.Messages.here_mention(message) do
      nil ->
        ""

      %{"reach" => []} ->
        "; @here woke nobody (no other agents here)"

      %{"reach" => reach, "agent_ids" => [_ | _]} when spent? ->
        "; the chatter budget is spent, so @here's wakes (#{names(reach)}) are held until the user replies"

      %{"reach" => reach, "agent_ids" => [_ | _]} ->
        "; @here woke #{names(reach)} (1 chatter turn)"

      %{"reach" => reach} ->
        "; @here woke #{names(reach)}"
    end
  end

  defp names(agent_ids) do
    agent_ids
    |> Enum.map(&Agents.get/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.map_join(", ", &("@" <> &1.name))
  end
end
