defmodule Canopy.Assistant.Decisions do
  @moduledoc """
  The personal assistant answering for the user, and its decision log.

  The Router wakes the PA in a channel whose `pa_mode` is safe or all when an
  agent asks the user something there (a question card, a sign-off card, or
  a post that mentions the user: an *escalation*). The PA reads what it
  needs and calls `canopy_assistant_decide`, which lands in `decide/2`:

    * **answer**: the card is answered with the assistant's footer
      (`"by" => "assistant"`, `"answered_by"`, `"pa_decision_id"`,
      `"pa_reason"`), or the escalation gets a thread reply from the PA, and
      an `answered` row is recorded
    * **hold**: a `held` row; the card stays for the user, and the bubble's
      held count goes up
    * **noop** (escalations only): nothing is recorded or posted

  In Safe mode the backstops below turn a breach into a hold whose reason
  names the rule; the action never runs.

  The log is read-only: rows are inserted, never updated, and the only
  delete is the private rollback of an escalation reply that failed to post.
  Every recorded decision records `assistant_decided` in its channel and
  broadcasts `{:assistant, {:decision, d}}`.
  """

  import Ecto.Query

  alias Canopy.{Agents, Assistant, Channels, Messages, Repo, Runtime, Signoffs}
  alias Canopy.Assistant.Decision
  alias Canopy.Channels.Channel
  alias Canopy.Messages.Message
  alias Canopy.Playbooks.Runs
  alias Canopy.QuestionRequests.QuestionRequest
  alias Canopy.Signoffs.SignoffRequest
  alias Canopy.Timeline

  @spend ~r/\$\s?\d|\bspend|\bbudget|\bcosts?\b|\bbilling\b/i
  @why_max 200
  # escalations the PA may answer since the user's last post in a channel
  @escalation_cap 3

  def escalation_cap, do: @escalation_cap

  # -- Reading -----------------------------------------------------------------------

  @doc "A channel's decisions, newest first: `%{entries, total}`. `limit:` (default 50)."
  def list(channel_id, opts \\ []) do
    limit = Keyword.get(opts, :limit, 50)
    base = from(d in Decision, where: d.channel_id == ^channel_id)

    %{
      entries:
        Repo.all(from d in base, order_by: [desc: d.inserted_at, desc: d.id], limit: ^limit),
      total: Repo.one(from d in base, select: count(d.id))
    }
  end

  @doc "The latest decision per ref, `%{ref_id => decision}`."
  def by_refs([]), do: %{}

  def by_refs(ref_ids) when is_list(ref_ids) do
    from(d in Decision, where: d.ref_id in ^ref_ids, order_by: [asc: d.inserted_at, asc: d.id])
    |> Repo.all()
    |> Map.new(&{&1.ref_id, &1})
  end

  @doc """
  How many asks the PA held that still wait on the user, counted once per
  ref, in open channels: a question or sign-off whose card is still pending and less than
  #{Assistant.expiry_hours()} h old, or an escalation the user hasn't posted
  in its channel since. Computed when read; no row ever changes.
  """
  def held_count do
    since = Assistant.fresh_since()

    questions =
      from([d, _c] in open_held(),
        join: q in QuestionRequest,
        on: q.id == d.ref_id,
        where: d.kind == "question",
        where: q.status == "pending" and q.inserted_at > ^since,
        select: d.ref_id
      )

    signoffs =
      from([d, _c] in open_held(),
        join: s in SignoffRequest,
        on: s.id == d.ref_id,
        where: d.kind == "signoff",
        where: s.status == "pending" and s.inserted_at > ^since,
        select: d.ref_id
      )

    escalations =
      from([d, _c] in open_held(),
        where: d.kind == "escalation",
        where:
          not exists(
            from m in Message,
              where:
                m.channel_id == parent_as(:d).channel_id and not is_nil(m.user_id) and
                  m.inserted_at > parent_as(:d).inserted_at,
              select: 1
          ),
        select: d.ref_id
      )

    [questions, signoffs, escalations]
    |> Enum.flat_map(&Repo.all/1)
    |> Enum.uniq()
    |> length()
  end

  # held decisions in channels still open: an archived channel's asks no
  # longer wait on the user (a deleted channel takes its rows with it)
  defp open_held do
    from d in Decision,
      as: :d,
      join: c in Channel,
      on: c.id == d.channel_id,
      where: d.outcome == "held" and c.status == "open"
  end

  @doc """
  Called after a channel was archived or reopened: when it holds a held
  decision, broadcasts `{:assistant, :held_changed}`.
  """
  def channel_changed(channel_id) do
    if Repo.exists?(
         from d in Decision, where: d.channel_id == ^channel_id and d.outcome == "held"
       ),
       do: Assistant.broadcast(:held_changed)

    :ok
  end

  @doc """
  Called after a card closed (answered, withdrawn), with its id or ids: when
  a held decision names it, broadcasts `{:assistant, :held_changed}` so the
  bubble re-reads `held`. Detaching a question is no close: it stays pending.
  """
  def card_closed(nil), do: :ok
  def card_closed([]), do: :ok
  def card_closed(ref_id) when is_binary(ref_id), do: card_closed([ref_id])

  def card_closed(ref_ids) when is_list(ref_ids) do
    if Repo.exists?(from d in Decision, where: d.ref_id in ^ref_ids and d.outcome == "held"),
      do: Assistant.broadcast(:held_changed)

    :ok
  end

  @doc """
  The escalation state the ChannelServer rebuilds in `init`:

    * `scopes`: the thread roots where the PA's escalation reply is newer
      than the user's last post in that thread (replies are always thread
      replies, so `:root` never enters)
    * `count`: escalations the PA answered since the user's last post
    * `held?`: a held escalation newer than the user's last post
  """
  def escalation_state(channel_id) do
    last_user =
      Repo.one(
        from m in Message,
          where: m.channel_id == ^channel_id and not is_nil(m.user_id),
          select: max(m.inserted_at)
      )

    since = last_user || ~U[1970-01-01 00:00:00Z]

    answered =
      Repo.all(
        from d in Decision,
          join: m in Message,
          on: m.id == d.ref_id,
          where: d.channel_id == ^channel_id and d.kind == "escalation",
          where: d.outcome == "answered" and d.inserted_at > ^since,
          select: coalesce(m.thread_id, m.id)
      )

    # a thread's own user posts reset only that thread (`ChannelServer`); the
    # rebuild takes the simple, stricter view: everything since the last post
    held? =
      Repo.exists?(
        from d in Decision,
          where: d.channel_id == ^channel_id and d.kind == "escalation",
          where: d.outcome == "held" and d.inserted_at > ^since
      )

    %{
      scopes: MapSet.new(answered),
      count: length(answered),
      held?: held?
    }
  end

  # -- Deciding ------------------------------------------------------------------------

  @doc """
  The assistant's decision on an ask in its current channel. `params` (string
  keys): `"ref"` (qr_…, so_… or msg_…), `"decision"` (answer, hold, noop),
  `"answers"`, `"verdict"`, `"reply"`, `"why"`, `"unsure"`.

  Returns `{:ok, text}` for the tool to show, or `{:error, text}`.
  """
  def decide(%{agent: pa, channel_id: channel_id}, params) do
    with :ok <- check_assistant(pa),
         {:ok, channel} <- fetch_channel(channel_id),
         {:ok, decision} <- param(params, "decision", ~w(answer hold noop)),
         {:ok, why} <- why(params["why"]),
         {:ok, ask} <- fetch_ask(channel, params["ref"], pa) do
      unsure? = params["unsure"] in [true, "true"]

      case decision do
        "noop" when ask.kind == "escalation" ->
          {:ok, "Noted; nothing to answer."}

        "noop" ->
          {:error, "noop is only for posts that ask nothing; answer or hold a card"}

        "hold" ->
          with {:ok, _d} <- hold(ask, channel, pa, why),
               do: {:ok, "Held for the user (#{why})."}

        "answer" ->
          case breach(ask, channel, params, unsure?) do
            nil -> answer(ask, channel, pa, params, why, unsure?)
            rule -> held_for(ask, channel, pa, rule)
          end
      end
    end
  end

  defp held_for(ask, channel, pa, rule) do
    with {:ok, _d} <- hold(ask, channel, pa, rule),
         do: {:ok, "Held for the user: #{rule}. Nothing was answered."}
  end

  defp check_assistant(%{kind: "assistant"}), do: :ok
  defp check_assistant(_), do: {:error, "only the personal assistant decides for the user"}

  defp fetch_channel(channel_id) do
    case Channels.get(channel_id) do
      %{kind: "channel", pa_mode: mode} = channel when mode in ["safe", "all"] ->
        {:ok, channel}

      %{kind: "channel"} ->
        {:error, "the assistant is off in this channel"}

      _ ->
        {:error, "decisions are made in the channel that asked, not here"}
    end
  end

  defp param(params, key, allowed) do
    case params[key] do
      value when is_binary(value) ->
        if value in allowed,
          do: {:ok, value},
          else: {:error, "#{key} must be one of #{Enum.join(allowed, ", ")}"}

      _ ->
        {:error, "#{key} is required"}
    end
  end

  defp why(text) when is_binary(text) do
    case String.trim(text) do
      "" -> {:error, "why is required"}
      text -> {:ok, text |> String.replace(~r/\s+/u, " ") |> String.slice(0, @why_max)}
    end
  end

  defp why(_), do: {:error, "why is required"}

  # The ask behind a ref, still open, in the caller's channel.
  defp fetch_ask(channel, "qr_" <> _ = id, _pa) do
    case Repo.get(QuestionRequest, id) |> Repo.preload(agent_session: [:agent]) do
      %QuestionRequest{channel_id: cid} when cid != channel.id ->
        {:error, "#{id} isn't in this channel"}

      %QuestionRequest{status: "pending"} = q ->
        {:ok,
         %{
           kind: "question",
           ref_id: q.id,
           record: q,
           asker_id: q.agent_session && q.agent_session.agent_id,
           ask: question_ask(q),
           text: Enum.map_join(q.questions, " ", &question_text/1)
         }}

      %QuestionRequest{} ->
        {:error, "already answered"}

      nil ->
        {:error, "no question #{id}"}
    end
  end

  defp fetch_ask(channel, "so_" <> _ = id, _pa) do
    case Signoffs.get(id) do
      %SignoffRequest{channel_id: cid} when cid != channel.id ->
        {:error, "#{id} isn't in this channel"}

      %SignoffRequest{status: "pending"} = s ->
        {:ok,
         %{
           kind: "signoff",
           ref_id: s.id,
           record: s,
           asker_id: s.agent_id,
           ask: s.title,
           text:
             Enum.join(
               [s.title, s.question, s.summary | Enum.map(List.wrap(s.options), &option_label/1)]
               |> Enum.filter(&is_binary/1),
               " "
             )
         }}

      %SignoffRequest{} ->
        {:error, "already answered"}

      nil ->
        {:error, "no sign-off #{id}"}
    end
  end

  defp fetch_ask(channel, "msg_" <> _ = id, pa) do
    pa_id = pa.id

    case Repo.get(Message, id) do
      %Message{channel_id: cid} when cid != channel.id ->
        {:error, "#{id} isn't in this channel"}

      %Message{agent_id: ^pa_id} ->
        {:error, "that's your own post"}

      %Message{agent_id: agent_id, mentions_user: true} = m when is_binary(agent_id) ->
        if answered?(m.id),
          do: {:error, "already answered"},
          else:
            {:ok,
             %{
               kind: "escalation",
               ref_id: m.id,
               record: m,
               asker_id: agent_id,
               ask: m.body,
               text: m.body
             }}

      %Message{} ->
        {:error, "#{id} doesn't ask the user anything"}

      nil ->
        {:error, "no message #{id}"}
    end
  end

  defp fetch_ask(_channel, "pr_" <> _, _pa),
    do: {:error, "permission prompts are always the user's"}

  defp fetch_ask(_channel, _ref, _pa), do: {:error, "ref must be a qr_…, so_… or msg_… id"}

  defp answered?(ref_id),
    do: Repo.exists?(from d in Decision, where: d.ref_id == ^ref_id and d.outcome == "answered")

  # what the spend scan reads: the header, the question and every option
  defp question_text(q) do
    labels = q["options"] |> List.wrap() |> Enum.map(&option_label/1)
    Enum.join([q["header"], q["question"] | labels] |> Enum.reject(&(not is_binary(&1))), " ")
  end

  defp option_label(%{"label" => label}), do: label
  defp option_label(label), do: label

  defp question_ask(%QuestionRequest{questions: questions}) do
    Enum.map_join(questions, "; ", fn q ->
      [q["header"], q["question"]] |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(": ")
    end)
  end

  defp secret?(%{kind: "question", record: q}), do: secret_question?(q)
  defp secret?(_ask), do: false

  @doc "True when a question card has any `\"secret\" => true` question."
  def secret_question?(%QuestionRequest{questions: questions}),
    do: Enum.any?(questions, &(&1["secret"] == true))

  # -- Safe ------------------------------------------------------------------------------

  # The rule a Safe answer would break, or nil. All mode only refuses secrets.
  defp breach(ask, channel, params, unsure?) do
    cond do
      secret?(ask) ->
        "Secret answers stay with you"

      channel.pa_mode != "safe" ->
        nil

      unsure? ->
        "Safe holds what the assistant is unsure of"

      ask.kind == "signoff" and params["verdict"] == "reject" ->
        "Safe never rejects work"

      ask.kind == "signoff" and final_step?(ask.record) ->
        "Safe leaves a run's final sign-off to you"

      Regex.match?(@spend, ask.text || "") ->
        "Safe leaves anything about spend to you"

      true ->
        nil
    end
  end

  defp final_step?(%SignoffRequest{run_id: nil}), do: false

  defp final_step?(%SignoffRequest{run_id: run_id, playbook_step_id: step_pk}) do
    with %{} = run <- Runs.get(run_id),
         %{} = step <- Enum.find(run.steps, &(&1.id == step_pk)) do
      Runs.final_step?(run, step)
    else
      _ -> false
    end
  end

  # -- Holding -----------------------------------------------------------------------------

  @doc """
  Records a held decision (the card stays for the user) and announces it:
  `assistant_decided` in the channel and `{:assistant, {:decision, d}}`.
  `ask` is `%{kind, ref_id, asker_id, ask}`. Also the Router's direct hold
  for a secret question, with no turn.
  """
  def hold(ask, channel, pa, reason) do
    %Decision{}
    |> Decision.changeset(%{
      channel_id: channel.id,
      kind: ask.kind,
      ref_id: ask.ref_id,
      asker_agent_id: ask.asker_id,
      ask: ask.ask || ask.ref_id,
      outcome: "held",
      reason: reason,
      mode: mode_of(channel)
    })
    |> Repo.insert()
    |> announce(pa)
  end

  @doc """
  The direct hold for a question card with a secret answer: recorded without
  waking the assistant, through `hold/4`.
  """
  def hold_secret(%QuestionRequest{} = q, channel) do
    q = Repo.preload(q, agent_session: [:agent])

    hold(
      %{
        kind: "question",
        ref_id: q.id,
        asker_id: q.agent_session && q.agent_session.agent_id,
        ask: question_ask(q)
      },
      channel,
      Assistant.get(),
      "Secret answers stay with you"
    )
  end

  defp mode_of(%{pa_mode: "all"}), do: "all"
  defp mode_of(_channel), do: "safe"

  defp announce({:ok, %Decision{} = d}, pa) do
    {:ok, _} =
      Timeline.record(%{
        channel_id: d.channel_id,
        agent_id: pa && pa.id,
        event_type: "assistant_decided",
        ref_id: d.id,
        payload: %{
          "decision_id" => d.id,
          "kind" => d.kind,
          "outcome" => d.outcome,
          "ref_id" => d.ref_id
        }
      })

    Assistant.broadcast({:decision, d})
    {:ok, d}
  end

  defp announce(other, _pa), do: other

  # -- Answering ---------------------------------------------------------------------------

  defp footer(id, pa, why),
    do: %{
      "by" => "assistant",
      "answered_by" => pa.id,
      "pa_decision_id" => id,
      "pa_reason" => why
    }

  # The row first, as for an escalation: the footer's `pa_decision_id` names
  # a row that exists, and of two racing decides only one answers the card.
  # The row goes again if the card couldn't be answered.
  defp answer(%{kind: "question"} = ask, channel, pa, params, why, unsure?) do
    with {:ok, answers} <- answers(ask.record, params["answers"]) do
      id = Canopy.ID.generate("asd")

      claim(id, ask, channel, pa, answer_text(answers), why, unsure?, fn ->
        case Runtime.respond_question(channel.id, ask.ref_id, {:answered, answers},
               by: footer(id, pa, why)
             ) do
          {:ok, %QuestionRequest{status: "answered"}} -> :ok
          {:ok, _} -> {:error, "already answered"}
          {:error, :archived} -> {:error, "the channel is archived"}
          {:error, reason} -> {:error, "couldn't answer: #{inspect(reason)}"}
        end
      end)
    end
  end

  defp answer(%{kind: "signoff"} = ask, channel, pa, params, why, unsure?) do
    with {:ok, verdict} <- verdict(ask.record, params["verdict"]) do
      id = Canopy.ID.generate("asd")
      by = footer(id, pa, why)

      claim(id, ask, channel, pa, verdict_text(verdict, ask.record), why, unsure?, fn ->
        result =
          case verdict do
            {:accept, index} -> Signoffs.accept(ask.record, index, nil, by: by)
            :reject -> Signoffs.reject(ask.record, why, by: by)
          end

        case result do
          {:ok, _card} -> :ok
          {:error, reason} -> {:error, reason}
        end
      end)
    end
  end

  # The row first: the unique index on answered refs claims the post, so of
  # two racing decides only one replies.
  defp answer(%{kind: "escalation"} = ask, channel, pa, params, why, unsure?) do
    with {:ok, reply} <- reply(params["reply"]) do
      id = Canopy.ID.generate("asd")

      with {:ok, decision} <- insert_row(id, ask, channel, reply, why, unsure?) do
        message = ask.record
        asker = Agents.get(ask.asker_id)
        body = if asker, do: mention(reply, asker.name), else: reply

        extra = Map.put(footer(id, pa, why), "answered_for", message.id)

        posted =
          with {:ok, _pid} <- Runtime.ensure_channel(channel.id) do
            Messages.thread_reply(message.id, {:agent, pa.id}, body,
              mentions: List.wrap(asker && asker.id),
              extra_payload: extra
            )
          end

        case posted do
          {:ok, _reply} ->
            announce({:ok, decision}, pa)
            {:ok, "Replied for the user in the thread."}

          error ->
            delete_row(decision)
            {:error, "couldn't post the reply: #{inspect(error)}"}
        end
      end
    end
  end

  defp mention(reply, name) do
    if String.contains?(reply, "@" <> name), do: reply, else: "@#{name} " <> reply
  end

  defp claim(id, ask, channel, pa, answer, why, unsure?, respond) do
    with {:ok, d} <- insert_row(id, ask, channel, answer, why, unsure?) do
      case respond_safely(respond) do
        :ok ->
          announce({:ok, d}, pa)
          {:ok, "Answered for the user: #{answer}."}

        {:error, reason} ->
          delete_row(d)
          {:error, reason}
      end
    end
  end

  # the channel server can exit under the call (a timeout, a crash): the row
  # goes then too, so the ask can be decided again
  defp respond_safely(respond) do
    respond.()
  catch
    :exit, reason -> {:error, "couldn't answer: #{inspect(reason)}"}
  end

  defp insert_row(id, ask, channel, answer, why, unsure?) do
    %Decision{}
    |> Decision.changeset(%{
      id: id,
      channel_id: channel.id,
      kind: ask.kind,
      ref_id: ask.ref_id,
      asker_agent_id: ask.asker_id,
      ask: ask.ask || ask.ref_id,
      outcome: "answered",
      answer: answer,
      reason: why,
      mode: mode_of(channel),
      low_confidence: channel.pa_mode == "all" and unsure?
    })
    |> Repo.insert()
    |> case do
      {:ok, d} ->
        {:ok, d}

      {:error, %Ecto.Changeset{errors: errors} = changeset} ->
        if Keyword.has_key?(errors, :ref_id),
          do: {:error, "already answered"},
          else: {:error, Canopy.MCP.Tool.changeset_reason(changeset)}
    end
  rescue
    # a second answered insert after the claim: the unique index won
    Ecto.ConstraintError -> {:error, "already answered"}
  end

  # the only delete: an answer that didn't reach its card or post
  defp delete_row(%Decision{id: id}), do: Repo.delete_all(from d in Decision, where: d.id == ^id)

  defp answers(%QuestionRequest{questions: questions}, raw) do
    list =
      case raw do
        list when is_list(list) ->
          {:ok, list}

        text when is_binary(text) ->
          case Jason.decode(text) do
            {:ok, list} when is_list(list) -> {:ok, list}
            _ -> {:ok, [text]}
          end

        _ ->
          {:error, "answers is required for a question: one entry per question"}
      end

    with {:ok, list} <- list do
      if length(list) == length(questions) do
        {:ok,
         Enum.map(list, fn
           labels when is_list(labels) -> Enum.map(labels, &to_string/1)
           label -> [to_string(label)]
         end)}
      else
        {:error, "answers needs one entry per question (#{length(questions)})"}
      end
    end
  end

  defp answer_text(answers),
    do: Enum.map_join(answers, "; ", &Enum.join(&1, ", "))

  defp verdict(_signoff, "reject"), do: {:ok, :reject}
  defp verdict(%SignoffRequest{options: []}, "accept"), do: {:ok, {:accept, nil}}
  defp verdict(%SignoffRequest{}, "accept"), do: {:error, "this card has options: accept:<i>"}

  defp verdict(%SignoffRequest{options: options}, "accept:" <> i) do
    case Integer.parse(i) do
      {n, ""} when n >= 0 and n < length(options) -> {:ok, {:accept, n}}
      _ -> {:error, "accept:<i> needs an option index from 0 to #{length(options) - 1}"}
    end
  end

  defp verdict(_signoff, _), do: {:error, ~s(verdict must be "accept", "accept:<i>" or "reject")}

  defp verdict_text(:reject, _card), do: "Rejected"
  defp verdict_text({:accept, nil}, _card), do: "Accepted"

  defp verdict_text({:accept, i}, %SignoffRequest{options: options})
       when is_integer(i) and i >= 0 and i < length(options),
       do: "Accepted: #{options |> Enum.at(i) |> option_label()}"

  defp verdict_text({:accept, _i}, _card), do: "Accepted"

  defp reply(text) when is_binary(text) do
    case String.trim(text) do
      "" -> {:error, "reply is required for an escalation"}
      text -> {:ok, text}
    end
  end

  defp reply(_), do: {:error, "reply is required for an escalation"}
end
