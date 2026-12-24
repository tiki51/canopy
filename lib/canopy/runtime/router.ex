defmodule Canopy.Runtime.Router do
  @moduledoc """
  Pure decisions about which agents a timeline event should wake, and with what
  prompt. Keeping this out of the GenServer makes the routing rules unit-testable.

  Returns a list of `{target, text}` where target is `{:root, agent_id}`: the
  agent's one engine session in the channel.
  """

  alias Canopy.Runtime.Prompts
  alias Canopy.Timeline.Event

  @doc """
  `ctx` carries `channel`, `members` (agent ids), `owner_agent_id`, a `lookup`
  function `agent_id -> %Agent{} | nil` for display names, `thread_root`
  (`message_id -> message | nil`), optionally `thread_last_agent`
  (`(root_id, opts) -> agent_id | nil`, see `Canopy.Messages.thread_last_agent/2`:
  the agent that replied last in a thread before a message, among the members,
  leaving the sender out), and optionally `teams` (names of the teams
  the channel holds whole, for the wake prompt). Targets without an agent (for
  example the previous owner of a user-initiated handoff) are dropped.

  Threads: an unaddressed reply goes to the other side of the thread: the
  agent (in the channel, not the sender) that replied last in the thread
  before it, else the root's author when that is another agent in the
  channel. When there is none, a user's reply falls back to the usual
  listener (the owner; every agent in a DM) and an agent's wakes nobody,
  never the owner: a thread is a side conversation, and the owner can read
  it. Mentions always win.

  Interrupts: a wake for a user's message sent to interrupt
  (`message.interrupt`, decided at send time) carries `steer?: true` for
  each agent the message mentions, or every target in a DM, where every
  message is addressed. The channel server then hands it to the agent's turn
  in flight at its next step instead of queueing it behind the turn. Owner
  and thread fallbacks, agents only `@here` woke, and anything an agent
  sent, never steer.

  `@here` (the message's `"here"` entry in `team_mentions`, see
  `Canopy.Messages.resolve_mentions/2`) adds its agents to the mentions, so
  they are woken like a team's: charged once as `{message.id, "here"}`.

  The personal assistant (`ctx.assistant_id`): in its own chats (`kind:
  "pa"`) it is talked to like a DM. Elsewhere only the user's mentions wake
  it, never an agent's, `@here`, a thread's other side or the owner
  fallback. And where the user turned it on (`ctx.pa_mode` safe or all, with
  `ctx.pa_member?`), the asks it may answer for the user wake it with
  `trigger: "assistant"`: a question card (not a secret one), a sign-off
  card, and an agent's post that mentions the user, unless the loop guard
  says to wait for the user (`ctx.pa_scope_answered`,
  `ctx.pa_escalations_since_user`). Decided from `ctx` alone: no DB reads.
  """
  def wakeups(event, ctx) do
    event
    |> do_wakeups(ctx)
    |> Enum.reject(fn {{_kind, id}, _text} -> is_nil(id) end)
  end

  @doc """
  Why a message woke `agent_id` (one of the targets `wakeups/2` returned):
  `:mention`, `:thread_author` (the other side of a thread), `:dm` (the user
  talking to everyone in a DM), or `:owner_fallback` (an unaddressed message
  reaching the owner). Model routing records it and routes on it.
  """
  def reason(%{} = message, agent_id, ctx) do
    cond do
      agent_id in List.wrap(message.mentions) ->
        :mention

      not is_nil(message.thread_id) and message.kind != "reply" and
          thread_side?(message, agent_id, ctx) ->
        :thread_author

      is_nil(message.agent_id) and dm?(ctx) ->
        :dm

      true ->
        :owner_fallback
    end
  end

  # A thread reply's target that is not the owner fallback: its counterpart.
  defp thread_side?(message, agent_id, ctx) do
    thread_counterpart(message, ctx, message.agent_id) == [agent_id]
  end

  # Notes left by user commands never wake anyone; the command's own event does.
  defp do_wakeups(%Event{event_type: "message", message: %{kind: "system"}}, _ctx), do: []

  # A run's kickoff post wakes nobody: the run's own start wakes the coordinator with its files.
  defp do_wakeups(%Event{event_type: "message", payload: %{"kickoff_run_id" => id}}, _ctx)
       when is_binary(id),
       do: []

  defp do_wakeups(%Event{event_type: "message", message: message} = event, ctx)
       when not is_nil(message) do
    sender_agent_id = message.agent_id
    sender = sender_name(message, ctx)

    targets =
      message.mentions
      |> Enum.reject(&(&1 == sender_agent_id))
      |> Enum.filter(&(&1 in ctx.members))
      # only the user's mentions wake the assistant outside its own chats
      |> Enum.reject(&(&1 == assistant(ctx) and not is_nil(sender_agent_id) and not pa?(ctx)))

    # An unaddressed reply in a thread goes to the thread's other side (the
    # agent that replied last before it, else the agent that started it),
    # even in a DM. Outside a thread, or with nobody on the other side, an
    # unaddressed user message wakes the owner, or every agent in a DM, where
    # the user is talking to everyone. An unaddressed post from an agent
    # reaches the owner, who is responsible for the task, unless the owner
    # wrote it; an agent's thread reply never does.
    threaded? = not is_nil(message.thread_id)

    counterpart =
      if targets == [] and threaded? and message.kind != "reply",
        do:
          message
          |> thread_counterpart(ctx, sender_agent_id)
          |> Enum.reject(&(&1 == assistant(ctx) and not pa?(ctx))),
        else: []

    targets =
      cond do
        targets != [] ->
          targets

        counterpart != [] ->
          counterpart

        is_nil(sender_agent_id) and dm?(ctx) ->
          ctx.members

        is_nil(sender_agent_id) ->
          List.wrap(ctx.owner_agent_id)

        # The "reply" kind is the turn's final text that Canopy captures on its
        # own: narration, not a question. It wakes only who it mentions, or
        # acknowledgements would bounce between agents forever.
        message.kind == "reply" ->
          []

        threaded? ->
          []

        true ->
          owner_fallback(ctx, sender_agent_id)
      end

    attachments = message |> documents_of() |> Canopy.Documents.prompt_plan()

    args = %{
      channel: ctx.channel.name,
      sender: sender,
      message_id: message.id,
      thread?: threaded?,
      thread: thread_info(message, ctx),
      members: member_names(ctx),
      teams: Map.get(ctx, :teams, []),
      body: Map.get(message, :body),
      attachments: attachments,
      here?: here_ids(message) != nil,
      screen: screen_prompt(message, event, ctx)
    }

    text = Prompts.new_message(args)

    # With attachments the wake carries the plan too, so the channel server
    # can add the file parts the text promises. A thread message's wake also
    # carries the same prompt without the thread's instructions: a wake
    # merged with one from elsewhere starts a channel turn and uses it.
    wake =
      case {attachments, threaded?} do
        {[], false} ->
          text

        {_, false} ->
          %{text: text, attachments: attachments}

        {_, true} ->
          %{
            text: text,
            channel_text: Prompts.new_message(%{args | thread?: false, thread: nil}),
            attachments: attachments
          }
      end

    charges = team_charges(message)
    interrupt? = interrupt?(message)
    here_only = here_ids(message) || []

    targets
    |> Enum.uniq()
    |> Enum.map(fn target ->
      wake =
        case Map.get(charges, target) do
          nil -> wake
          charge -> put_key(wake, :charge, charge)
        end

      if interrupt? and ((target in message.mentions and target not in here_only) or dm?(ctx)),
        do: {{:root, target}, put_key(wake, :steer?, true)},
        else: {{:root, target}, wake}
    end)
    |> Kernel.++(escalation_wake(message, ctx))
  end

  # Whoever delegated, the delegate does the work in its own session.
  defp do_wakeups(%Event{event_type: "delegation_created", payload: p} = ev, ctx) do
    [
      {{:root, p["to_agent_id"]},
       Prompts.delegation(%{
         channel: ctx.channel.name,
         from: name(ctx, p["from_agent_id"]),
         delegation_id: ev.ref_id,
         task: p["description"],
         playbook: p["playbook"]
       })}
    ]
  end

  defp do_wakeups(%Event{event_type: type, payload: p} = ev, ctx)
       when type in ["delegation_completed", "delegation_failed"] do
    [
      {{:root, p["from_agent_id"]},
       Prompts.delegation_completed(%{
         channel: ctx.channel.name,
         to: name(ctx, p["to_agent_id"]),
         delegation_id: ev.ref_id,
         result: p["result"],
         status: if(type == "delegation_completed", do: "completed", else: "marked failed")
       })}
    ]
  end

  defp do_wakeups(%Event{event_type: "handoff_requested", payload: p} = ev, ctx) do
    [
      {{:root, p["to_agent_id"]},
       Prompts.handoff(%{
         channel: ctx.channel.name,
         from: name(ctx, p["from_agent_id"]),
         handoff_id: ev.ref_id
       })}
    ]
  end

  defp do_wakeups(%Event{event_type: "handoff_accepted", payload: p} = ev, ctx) do
    [
      {{:root, p["from_agent_id"]},
       Prompts.handoff_accepted(%{
         channel: ctx.channel.name,
         to: name(ctx, p["to_agent_id"]),
         handoff_id: ev.ref_id
       })}
    ]
  end

  defp do_wakeups(%Event{event_type: "handoff_rejected", payload: p} = ev, ctx) do
    [
      {{:root, p["from_agent_id"]},
       Prompts.handoff_rejected(%{
         channel: ctx.channel.name,
         to: name(ctx, p["to_agent_id"]),
         handoff_id: ev.ref_id,
         reason: p["reason"] || p["rejection_reason"]
       })}
    ]
  end

  # The asks the assistant may answer for the user.
  defp do_wakeups(%Event{event_type: "question_requested", payload: p} = ev, ctx) do
    if pa_on?(ctx) and ev.agent_id != assistant(ctx) and p["secret"] != true do
      decide_wake(ctx, %{
        kind: "question",
        ref: ev.ref_id,
        asker: name(ctx, ev.agent_id),
        ask: question_ask(p)
      })
    else
      []
    end
  end

  defp do_wakeups(%Event{event_type: "signoff_requested", payload: p} = ev, ctx) do
    if pa_on?(ctx) and ev.agent_id != assistant(ctx) do
      decide_wake(ctx, %{
        kind: "signoff",
        ref: ev.ref_id,
        asker: name(ctx, ev.agent_id),
        ask:
          [p["title"], p["question"]]
          |> Enum.reject(&(&1 in [nil, ""]))
          |> Enum.join(": ")
          |> Kernel.<>(if p["run_id"], do: " (playbook step #{p["step"]})", else: "")
      })
    else
      []
    end
  end

  defp do_wakeups(_event, _ctx), do: []

  # Each question as "Header: question (options: a, b)"; older events carry
  # only the headers.
  defp question_ask(%{"asks" => [_ | _] = asks}) do
    Enum.map_join(asks, "; ", fn a ->
      text = [a["header"], a["question"]] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(": ")

      case List.wrap(a["options"]) do
        [] -> text
        options -> "#{text} (options: #{Enum.join(options, ", ")})"
      end
    end)
  end

  defp question_ask(p), do: Enum.join(List.wrap(p["headers"]), "; ")

  defp assistant(ctx), do: Map.get(ctx, :assistant_id)

  defp pa?(%{channel: channel}), do: Map.get(channel, :kind) == "pa"

  defp pa_on?(ctx) do
    Map.get(ctx.channel, :kind) == "channel" and Map.get(ctx, :pa_mode) in ["safe", "all"] and
      Map.get(ctx, :pa_member?) == true and is_binary(assistant(ctx))
  end

  # An agent's post that mentions the user, while the loop guard allows: the
  # post's scope (its thread root, or :root) isn't answered since the user
  # last posted there, and the assistant answered fewer than the cap.
  defp escalation_wake(%{agent_id: author} = message, ctx) when is_binary(author) do
    scope = message.thread_id || :root

    if pa_on?(ctx) and author != assistant(ctx) and Map.get(message, :mentions_user) == true and
         message.kind != "system" and
         not MapSet.member?(Map.get(ctx, :pa_scope_answered, MapSet.new()), scope) and
         Map.get(ctx, :pa_escalations_since_user, 0) < Canopy.Assistant.Decisions.escalation_cap() do
      decide_wake(ctx, %{
        kind: "escalation",
        ref: message.id,
        asker: name(ctx, author),
        ask: Map.get(message, :body)
      })
    else
      []
    end
  end

  defp escalation_wake(_message, _ctx), do: []

  defp decide_wake(ctx, ask) do
    text =
      Prompts.pa_decide(
        Map.merge(ask, %{channel: ctx.channel.name, mode: Map.get(ctx, :pa_mode)})
      )

    [{{:root, assistant(ctx)}, %{text: text, trigger: "assistant", pa_refs: [ask.ref]}}]
  end

  # The screen the user sent with a message in an assistant chat.
  defp screen_prompt(%{agent_id: nil}, %Event{payload: payload}, %{channel: %{kind: "pa"}}) do
    case payload do
      %{"screen" => %{"prompt" => prompt}} when is_binary(prompt) and prompt != "" -> prompt
      _ -> nil
    end
  end

  defp screen_prompt(_message, _event, _ctx), do: nil

  # A team mention costs one turn of the chatter budget however many members
  # it wakes: every wake it alone caused carries the same charge key, and the
  # channel server counts a key once. Agents also named directly carry none,
  # so they are charged on their own. `@here` is charged the same way, keyed
  # on its name.
  defp team_charges(message) do
    for %{"agent_ids" => ids} = entry <- Map.get(message, :team_mentions) || [],
        id <- ids,
        into: %{},
        do: {id, {message.id, entry["team_id"] || entry["name"]}}
  end

  # The agents only `@here` woke, or nil when the message has no `@here`.
  defp here_ids(message) do
    case Enum.find(Map.get(message, :team_mentions) || [], &here_entry?/1) do
      %{"agent_ids" => ids} -> ids
      nil -> nil
    end
  end

  defp here_entry?(entry), do: entry["name"] == "here" and is_nil(entry["team_id"])

  defp put_key(text, key, value) when is_binary(text), do: Map.put(%{text: text}, key, value)
  defp put_key(%{} = wake, key, value), do: Map.put(wake, key, value)

  # Only the user's own post or thread reply, sent to interrupt.
  defp interrupt?(%{agent_id: nil, kind: kind} = message) when kind in ["post", "thread_reply"],
    do: Map.get(message, :interrupt) == true

  defp interrupt?(_message), do: false

  defp documents_of(message) do
    case Map.get(message, :documents) do
      docs when is_list(docs) -> docs
      _ -> []
    end
  end

  # Who an unaddressed reply in a thread is addressed to: the agent in the
  # channel, other than the sender, that replied last before it; else the
  # root's author when that is another agent in the channel.
  defp thread_counterpart(%{thread_id: root_id, id: message_id}, ctx, sender_agent_id) do
    lookup = Map.get(ctx, :thread_last_agent, fn _root, _opts -> nil end)

    case lookup.(root_id, except: sender_agent_id, before: message_id, among: ctx.members) do
      agent_id when is_binary(agent_id) -> [agent_id]
      _ -> thread_root_author(root_id, ctx, sender_agent_id)
    end
  end

  defp thread_root_author(root_id, ctx, sender_agent_id) do
    case ctx.thread_root.(root_id) do
      %{agent_id: author} when is_binary(author) and author != sender_agent_id ->
        if author in ctx.members, do: [author], else: []

      _ ->
        []
    end
  end

  # The wake prompt names the thread's root and quotes the start of it.
  defp thread_info(%{thread_id: nil}, _ctx), do: nil

  defp thread_info(%{thread_id: root_id}, ctx) do
    case ctx.thread_root.(root_id) do
      %{body: body} = root ->
        %{id: root_id, sender: sender_name(root, ctx), excerpt: body}

      _ ->
        %{id: root_id, sender: nil, excerpt: nil}
    end
  end

  # an assistant chat is talked to like a DM
  defp dm?(%{channel: channel}), do: Map.get(channel, :kind) in ["dm", "pa"]

  defp owner_fallback(%{owner_agent_id: owner, members: members}, sender)
       when is_binary(owner) and owner != sender do
    if owner in members, do: [owner], else: []
  end

  defp owner_fallback(_ctx, _sender), do: []

  defp member_names(ctx) do
    ctx.members
    |> Enum.map(&ctx.lookup.(&1))
    |> Enum.flat_map(fn
      %{name: n} -> [n]
      _ -> []
    end)
  end

  defp sender_name(%{agent_id: nil, user: %{display_name: n}}, _ctx) when is_binary(n), do: n
  defp sender_name(%{agent_id: nil}, ctx), do: ctx.user_name
  defp sender_name(%{agent_id: id}, ctx), do: name(ctx, id)

  # A nil agent id means the user did it (user-initiated handoff or delegation).
  defp name(ctx, nil), do: ctx.user_name

  defp name(ctx, agent_id) do
    case ctx.lookup.(agent_id) do
      %{name: n} -> "@" <> n
      _ -> "an agent"
    end
  end
end
