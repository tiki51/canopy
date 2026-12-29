defmodule Canopy.Runtime do
  @moduledoc """
  Facade over the per-channel runtime. LiveViews call this; MCP tools only
  for the turn in flight (`pass/3`, `turn_ref/2`).
  """

  alias Canopy.{
    Agents,
    AgentSessions,
    Channels,
    Delegations,
    Handoffs,
    Messages,
    Tasks,
    Teams,
    Users
  }

  alias Canopy.Runtime.{ChannelServer, Commands, Supervisor}

  @doc "Makes sure the channel's process is running and returns its pid."
  defdelegate ensure_channel(channel_id, opts \\ []), to: Supervisor
  defdelegate stop_channel(channel_id), to: Supervisor

  @doc """
  Posts a message from the local user; the channel process wakes the right agents.

  Slash commands are handled here so every composer gets them:

    * `/handoff @agent reason` → `{:ok, {:handoff, %Handoff{}}}`
    * `/delegate @agent task`  → `{:ok, {:delegation, %Delegation{}}}`
    * `/i @agent`              → `{:ok, {:invite, %Agent{}}}`
    * `/i @team`               → `{:ok, {:invite_team, %Team{}, added_agents}}`
    * `/playbook name [@coordinator] brief` → `{:ok, {:playbook, %Run{}}}`

  Plain text returns `{:ok, %Message{}}`. A malformed or impossible command returns
  `{:error, reason}` with a one-line reason; nothing is written in that case.

  Options:

    * `:attachments` — document ids to carry
    * `:thread_id` — reply inside the thread rooted at this message id (the
      parent's own root is used when it is itself a reply). Commands are
      channel-level actions and cannot be sent in a thread.
    * `:to_channel` — with `:thread_id`, also show the reply in the channel
      feed ("also send to channel")
    * `:interrupt` — whether an agent the message mentions that is working
      reads it after its current step (default: the setting; see
      `Canopy.Messages.post_user_message/4`)
    * `:screen` — in an assistant chat, the screen the user sent with the
      message (`Canopy.Assistant.Screen.normalize/1`); its snapshot is stored
      on the message event (`"screen"`) and the router appends it to the
      assistant's wake
  """
  def post_user_message(channel_id, body, opts \\ []) do
    if Channels.archived?(Channels.get!(channel_id)) do
      {:error, "this channel is archived; reopen it to post"}
    else
      do_post_user_message(channel_id, body, opts)
    end
  end

  defp do_post_user_message(channel_id, body, opts) do
    case ensure_channel(channel_id) do
      {:ok, _pid} -> post_in_channel(channel_id, body, opts)
      {:error, :resetting} -> {:error, "Canopy is resetting. Try again when it finishes."}
    end
  end

  defp post_in_channel(channel_id, body, opts) do
    {screen, opts} = Keyword.pop(opts, :screen)

    opts =
      case Canopy.Assistant.Screen.snapshot(screen) do
        nil -> opts
        snapshot -> Keyword.put(opts, :extra_payload, %{"screen" => snapshot})
      end

    attachments? = Keyword.get(opts, :attachments, []) != []
    {thread_id, opts} = Keyword.pop(opts, :thread_id)
    {to_channel, opts} = Keyword.pop(opts, :to_channel, false)

    case Commands.parse(body) do
      :text when is_binary(thread_id) ->
        Messages.thread_reply(
          thread_id,
          {:user, Users.local().id},
          body,
          Keyword.put(opts, :to_channel, to_channel)
        )

      :text ->
        Messages.post_user_message(channel_id, Users.local().id, body, opts)

      {:command, _, _, _} when is_binary(thread_id) ->
        {:error, "commands cannot be sent in a thread"}

      {:command, _, _, _} when attachments? ->
        {:error, "commands cannot carry attachments"}

      {:command, :handoff, target, reason} ->
        user_handoff(channel_id, target, reason)

      {:command, :delegate, target, task} ->
        user_delegation(channel_id, target, task)

      {:command, :invite, target, note} ->
        user_invite(channel_id, target, note)

      {:command, :stop, _, _} ->
        stop_all(channel_id)

      {:command, :playbook, name, brief} ->
        user_playbook(channel_id, name, brief)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `/i @agent [message]`: the user adds an agent to the channel. With a
  # message, it is posted as a mention so the newcomer wakes with something to
  # do; without one, the agent joins quietly. DMs keep their fixed set.
  # `/i @team [message]` does the same for a team's active members: they join
  # quietly, and a message is posted as a mention of the team, which wakes them.
  defp user_invite(channel_id, target_name, note) do
    channel = Channels.get!(channel_id)

    with :ok <- invitable(channel) do
      case {Agents.get_by_name(target_name), Teams.get_by_name(target_name)} do
        {nil, %Teams.Team{} = team} -> invite_team(channel, team, note)
        _ -> invite_agent(channel, target_name, note)
      end
    end
  end

  defp invite_agent(channel, target_name, note) do
    with {:ok, agent} <- active_agent_named(target_name),
         {:ok, _} <- join(channel, agent) do
      if note == "" do
        {:ok, {:invite, agent}}
      else
        Messages.post_user_message(channel.id, Users.local().id, "@#{agent.name} #{note}")
      end
    end
  end

  defp invite_team(channel, team, note) do
    case Channels.add_team(channel, team, "user") do
      {:ok, %{added: [], already: []}} ->
        {:error, "nobody on @#{team.name} is active"}

      {:ok, %{added: []}} ->
        {:error, "everyone on @#{team.name} is already in ##{channel.name}"}

      {:ok, %{added: added}} when note == "" ->
        {:ok, {:invite_team, team, added}}

      {:ok, _} ->
        Messages.post_user_message(channel.id, Users.local().id, "@#{team.name} #{note}")

      {:error, reason} ->
        {:error, "could not add @#{team.name}: #{inspect(reason)}"}
    end
  end

  # `/playbook name [@coordinator] [brief]`: the user starts a run here. The
  # coordinator is the one named, else the playbook's own, else the owner.
  defp user_playbook(channel_id, name, text) do
    channel = Channels.get!(channel_id)

    {coordinator_name, brief} =
      case Regex.run(~r/\A@([A-Za-z0-9][\w-]*)(?:\s+(\S.*))?\z/s, text) do
        [_, who, rest] -> {String.downcase(who), String.trim(rest)}
        [_, who] -> {String.downcase(who), ""}
        nil -> {nil, text}
      end

    with {:ok, playbook} <- playbook_named(name),
         {:ok, coordinator} <- coordinator_for(playbook, coordinator_name, channel),
         {:ok, run, _new?} <-
           Canopy.Playbooks.Runs.start(%{
             playbook: playbook,
             channel: channel,
             coordinator: coordinator,
             started_by_agent_id: nil,
             brief: brief,
             # the user opens a new channel for a run there, not with channel_name
             new_channel_via: "from the Playbooks page"
           }) do
      {:ok, {:playbook, run}}
    end
  end

  defp playbook_named(name) do
    case Canopy.Playbooks.get_by_name(name) do
      nil -> {:error, "no playbook named #{name}; the Playbooks page lists them"}
      playbook -> {:ok, playbook}
    end
  end

  defp coordinator_for(_playbook, name, _channel) when is_binary(name),
    do: active_agent_named(name)

  defp coordinator_for(playbook, nil, channel) do
    case Canopy.Playbooks.Runs.default_coordinator(playbook, channel) do
      nil -> {:error, "name an active coordinator: /playbook #{playbook.name} @agent"}
      agent -> {:ok, agent}
    end
  end

  defp invitable(%{kind: "dm"}),
    do: {:error, "a DM keeps its agents; start a new one to add someone"}

  defp invitable(%{kind: "pa"}),
    do: {:error, "an assistant chat is just you and the assistant"}

  defp invitable(_channel), do: :ok

  defp active_agent_named(name) do
    case Agents.get_by_name(name) do
      nil -> {:error, "no agent or team named @#{name}"}
      %{active: false} = agent -> {:error, "@#{agent.name} is deactivated"}
      agent -> {:ok, agent}
    end
  end

  defp join(channel, agent) do
    case Channels.add_agent(channel, agent, by: "user") do
      {:ok, :already_member} -> {:error, "@#{agent.name} is already in ##{channel.name}"}
      {:ok, membership} -> {:ok, membership}
      {:error, reason} -> {:error, "could not add @#{agent.name}: #{inspect(reason)}"}
    end
  end

  # The user hands the task to an agent. The current owner (if any) is recorded as
  # the previous owner; the target must accept, exactly like an agent-initiated handoff.
  defp user_handoff(channel_id, target_name, reason) do
    channel = Channels.get!(channel_id)

    with {:ok, target} <- member_named(channel, target_name),
         :ok <- not_current_owner(channel, target),
         {:ok, _} <-
           Messages.post_user_note(
             channel_id,
             Users.local().id,
             "Handing this task to @#{target.name}: #{reason}"
           ) do
      task = Tasks.for_channel(channel.id)
      target_session = AgentSessions.get_root(channel.id, target.id)

      attrs = %{
        channel_id: channel.id,
        task_id: task && task.id,
        from_agent_id: channel.owner_agent_id,
        to_agent_id: target.id,
        target_session_id: target_session && target_session.id,
        summary: reason,
        reason: reason,
        packet: Canopy.MCP.Tools.HandoffTask.build_packet(channel, task)
      }

      case Handoffs.request(attrs) do
        {:ok, handoff} -> {:ok, {:handoff, handoff}}
        {:error, changeset} -> {:error, "could not hand off: " <> changeset_reason(changeset)}
      end
    end
  end

  # The user asks an agent for a bounded subtask. The current owner stays
  # responsible and is notified when it completes; with no owner, only the timeline is.
  # The `delegation_created` line (marked `by: :user`) is the one record of it:
  # no separate note, so the timeline reports the delegation once.
  defp user_delegation(channel_id, target_name, description) do
    channel = Channels.get!(channel_id)

    with {:ok, target} <- member_named(channel, target_name) do
      task = Tasks.for_channel(channel.id)

      attrs = %{
        channel_id: channel.id,
        task_id: task && task.id,
        from_agent_id: channel.owner_agent_id,
        to_agent_id: target.id,
        description: description
      }

      case Delegations.create(attrs, by: :user) do
        {:ok, delegation} -> {:ok, {:delegation, delegation}}
        {:error, changeset} -> {:error, "could not delegate: " <> changeset_reason(changeset)}
      end
    end
  end

  defp member_named(channel, name) do
    case Agents.get_by_name(name) do
      nil ->
        case Teams.get_by_name(name) do
          nil ->
            {:error, "no agent named @#{name}"}

          team ->
            {:error,
             "@#{team.name} is a team; name one member: " <>
               Enum.map_join(Teams.active_members(team), ", ", &("@" <> &1.name))}
        end

      agent ->
        if Channels.member?(channel, agent),
          do: {:ok, agent},
          else: {:error, "@#{agent.name} is not a member of ##{channel.name}"}
    end
  end

  defp not_current_owner(%{owner_agent_id: id}, %{id: id, name: name}),
    do: {:error, "@#{name} already owns this task"}

  defp not_current_owner(_channel, _target), do: :ok

  defp changeset_reason(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _} -> msg end)
    |> Enum.map_join("; ", fn {field, msgs} -> "#{field} #{Enum.join(msgs, ", ")}" end)
  end

  def respond_permission(channel_id, permission_request_id, reply) do
    {:ok, pid} = ensure_channel(channel_id)
    ChannelServer.respond_permission(pid, permission_request_id, reply)
  end

  @doc """
  Has the channel approve its cards that a global permission now covers (a
  card elsewhere was answered Allow globally). The sweep runs in that
  channel's server; this returns once the server is up.

  `ensure_channel/1` starts the channel's server when none runs, an archived
  channel's too: a card there whose tool call is still held is answered like
  any other.
  """
  def sweep_grant(channel_id, grant_id) do
    case ensure_channel(channel_id) do
      {:ok, pid} -> ChannelServer.sweep_grant(pid, grant_id)
      {:error, _} -> :ok
    end
  end

  @doc """
  Answers an agent's question. `outcome` is `{:answered, answers}` with one list
  of chosen option labels per question, in question order, or `:rejected`.
  """
  def respond_question(channel_id, question_request_id, outcome, opts \\ []) do
    {:ok, pid} = ensure_channel(channel_id)
    ChannelServer.respond_question(pid, question_request_id, outcome, opts[:by] || "user")
  end

  @doc "Moves a DM to another repository; agents continue there on their next turn."
  def switch_dm_repository(channel_id, repository_id, by \\ "user") do
    Channels.switch_repository(Channels.get!(channel_id), repository_id, by)
  end

  @doc """
  Forgets an agent's session in a channel; its next wake starts a fresh
  OpenCode session. `{:error, :busy}` while a turn is in flight.
  """
  def reset_session(channel_id, agent_id, by \\ "user") do
    {:ok, pid} = ensure_channel(channel_id)
    ChannelServer.reset_session(pid, agent_id, by)
  end

  def abort(channel_id, agent_id) do
    {:ok, pid} = ensure_channel(channel_id)
    ChannelServer.abort(pid, agent_id)
  end

  @doc """
  Interrupt now: aborts the agent's turn while a message the user steered
  into it is pending, and sends the message as the agent's next turn.
  `{:error, :nothing_pending}` when there is none.
  """
  def interrupt_now(channel_id, agent_id) do
    {:ok, pid} = ensure_channel(channel_id)
    ChannelServer.interrupt_now(pid, agent_id)
  end

  @doc """
  `%{agent_id => %{pending, held, message_id}}` for the turns in flight that
  the user steered messages into; for a view that is mounting. Empty when the
  channel's process is not running.
  """
  def steers(channel_id) do
    case Supervisor.whereis(channel_id) do
      nil -> %{}
      pid -> ChannelServer.steers(pid)
    end
  catch
    :exit, _ -> %{}
  end

  @doc """
  Stops all agent activity in the channel: every turn in flight is aborted,
  every waiting wake dropped, and later wakes are held until the user replies
  or presses Continue. Also what `/stop` in the composer does.
  """
  def stop_all(channel_id) do
    {:ok, pid} = ensure_channel(channel_id)
    ChannelServer.stop_all(pid)
  end

  @doc "True when the channel was stopped by the user and has not been resumed."
  def stopped?(channel_id) do
    case Supervisor.whereis(channel_id) do
      nil -> false
      pid -> ChannelServer.stopped?(pid)
    end
  end

  @doc """
  `%{agent_id => thread_id}` for the turns in flight in the channel that work
  for a thread; for a view that is mounting or reconnecting. Empty when the
  channel's process is not running.
  """
  def turn_threads(channel_id) do
    case Supervisor.whereis(channel_id) do
      nil -> %{}
      pid -> ChannelServer.turn_threads(pid)
    end
  catch
    # stopping, or too busy to answer: nothing to show
    :exit, _ -> %{}
  end

  @doc """
  Every thread an agent is working in right now, across the running
  channels: `[%{channel_id, agent_id, thread_id}]`. For the Threads inbox,
  when it mounts (it follows `Canopy.Threads`' turn messages after that).
  The channels are asked at once; one too busy to answer within `timeout`
  milliseconds is left out.
  """
  def working_threads(timeout \\ 500) do
    Supervisor.running_channel_ids()
    |> Task.async_stream(&{&1, turn_threads(&1)}, timeout: timeout, on_timeout: :kill_task)
    |> Enum.flat_map(fn
      {:ok, {channel_id, threads}} ->
        for {agent_id, thread_id} <- threads,
            do: %{channel_id: channel_id, agent_id: agent_id, thread_id: thread_id}

      {:exit, _reason} ->
        []
    end)
  end

  @doc """
  The activity card (`Canopy.Runtime.Activity`) of the agent's turn in flight
  in the channel, folded so far; an empty card when nothing is running.
  """
  def telemetry(channel_id, agent_id) do
    case Supervisor.whereis(channel_id) do
      nil -> Canopy.Runtime.Activity.new()
      pid -> ChannelServer.telemetry(pid, agent_id)
    end
  end

  @doc "The label of the model the agent runs on (its own, or its engine's default), on its main profile."
  def model_label(agent_id) do
    case Canopy.Agents.get(agent_id) do
      nil -> nil
      agent -> Canopy.Engine.for(agent).model_label(agent)
    end
  end

  @doc """
  The agent in `engine_session_id` declines to respond this turn: its final
  text is not posted as a reply. `{:error, :no_turn}` when nothing is in flight.
  """
  def pass(channel_id, engine_session_id, reason \\ nil) do
    case Supervisor.whereis(channel_id) do
      nil -> {:error, :no_turn}
      pid -> ChannelServer.pass(pid, engine_session_id, reason)
    end
  end

  @doc """
  The agent in `engine_session_id` asks for its main model (model routing):
  on a light turn, the turn ends without a reply and the wake runs again on
  main (`{:ok, :escalating}`); on a main turn nothing changes (`{:ok,
  :main}`). `{:error, :no_turn}` when nothing is in flight.
  """
  def escalate(channel_id, engine_session_id, reason \\ nil) do
    case Supervisor.whereis(channel_id) do
      nil -> {:error, :no_turn}
      pid -> ChannelServer.escalate(pid, engine_session_id, reason)
    end
  end

  @doc """
  The turn in flight for a session (by `AgentSession.id`) in its channel, as
  the `ref` that owns the lock claims the turn takes; nil when none is. A
  channel server too busy to answer also gives nil: the claim then belongs to
  no turn, and the lock lease frees it once the session goes idle.
  """
  def turn_ref(channel_id, session_id) do
    case Supervisor.whereis(channel_id) do
      nil -> nil
      pid -> ChannelServer.turn_ref(pid, session_id)
    end
  catch
    :exit, _ -> nil
  end

  @doc """
  Wakes an agent because one of its schedules fired (or, with trigger
  "watch", a GitHub watch found something). Like a user action, this resets
  the channel's chatter budget: the user asked for it.
  """
  def wake_scheduled(channel_id, agent_id, text, trigger \\ "scheduled") do
    {:ok, pid} = ensure_channel(channel_id)
    ChannelServer.wake(pid, agent_id, text, trigger: trigger)
  end

  @doc """
  Wakes the personal assistant in a channel (its chat after a confirm card,
  say). Options as for `wake_playbook/4`; the trigger defaults to "user".
  """
  def wake_assistant(channel_id, agent_id, text, opts \\ []) do
    with {:ok, pid} <- ensure_channel(channel_id) do
      ChannelServer.wake(pid, agent_id, text, Keyword.put_new(opts, :trigger, "user"))
    end
  end

  @doc """
  The session's turn in flight in a channel, `%{trigger, pa_refs,
  pa_reply?}` (see `ChannelServer.turn_info/2`), or nil.
  """
  def turn_info(channel_id, session_id) do
    case Supervisor.whereis(channel_id) do
      nil -> nil
      pid -> ChannelServer.turn_info(pid, session_id)
    end
  catch
    :exit, _ -> nil
  end

  # Tests stand a turn in (app env `:turn_trigger_hook`, a 2-arity fun
  # returning its trigger, or a map as `turn_info/2` returns; refs nil means
  # any); the seam is compiled only where config `:turn_trigger_hook?` is set
  # (config/test.exs).
  if Application.compile_env(:canopy, :turn_trigger_hook?, false) do
    defoverridable turn_info: 2

    def turn_info(channel_id, session_id) do
      case Application.get_env(:canopy, :turn_trigger_hook) do
        hook when is_function(hook, 2) ->
          case hook.(channel_id, session_id) do
            %{} = info -> Map.merge(%{trigger: nil, pa_refs: nil, pa_reply?: false}, info)
            nil -> nil
            trigger -> %{trigger: trigger, pa_refs: nil, pa_reply?: false}
          end

        nil ->
          super(channel_id, session_id)
      end
    end
  end

  @doc """
  Wakes a playbook run's coordinator. `reset: true` (the default) for what
  the user did (Approve, Request changes, a run started from the UI), which
  resets the chatter budget like a user action; `reset: false` for Canopy's
  own wakes (a stall nudge), counted against it. `:trigger` attributes the
  turn (default "playbook"). While Canopy resets, nobody is woken and
  `{:error, :resetting}` is returned: the run has already changed, and the
  reset is about to clear it.
  """
  def wake_playbook(channel_id, agent_id, text, opts \\ []) do
    with {:ok, pid} <- ensure_channel(channel_id) do
      ChannelServer.wake(pid, agent_id, text, Keyword.put_new(opts, :trigger, "playbook"))
    end
  end

  @doc """
  Wakes the agents `by` (an `%Agent{}`) just brought into the channel, each
  told to read the channel first. Inactive agents are skipped, as `@here`
  skips them. It is an agent's wake: held while the channel is paused and
  dropped at its spend limit, and the invite as a whole counts as one turn
  against the chatter budget, like a team mention.
  """
  def wake_invited(channel_id, agents, by) do
    agents
    |> Enum.uniq_by(& &1.id)
    |> Enum.filter(&(&1.active and &1.id != by.id))
    |> wake_invitees(channel_id, by)
  end

  defp wake_invitees([], _channel_id, _by), do: :ok

  defp wake_invitees(agents, channel_id, by) do
    # while Canopy resets nobody is woken: the reset is about to clear the channel
    with {:ok, pid} <- ensure_channel(channel_id) do
      channel = Canopy.Channels.get!(channel_id)
      text = Canopy.Runtime.Prompts.added_to_channel(%{channel: channel.name, by: by.name})
      charge = {:invite, make_ref()}

      Enum.each(
        agents,
        &ChannelServer.wake(pid, &1.id, text, trigger: "agent", reset: false, charge: charge)
      )
    end
  end

  @doc "True when the channel has hit its chatter budget and is holding wakeups."
  def paused?(channel_id) do
    case Supervisor.whereis(channel_id) do
      nil -> false
      pid -> ChannelServer.paused?(pid)
    end
  end

  @doc """
  True when an agent's wake in the channel would be held now: the channel is
  paused, or its chatter budget is used up. False when no channel server
  runs (a fresh server starts with a full budget); it never starts one.
  """
  def chatter_spent?(channel_id) do
    case Supervisor.whereis(channel_id) do
      nil -> false
      pid -> ChannelServer.chatter_spent?(pid)
    end
  end

  @doc "Lets a paused channel run its held wakeups against a fresh budget."
  def continue(channel_id) do
    {:ok, pid} = ensure_channel(channel_id)
    ChannelServer.continue(pid)
  end

  @doc """
  The user pressed Check in: the channel's owner (a DM's agent) posts where
  things stand and unsticks what is stuck, from a snapshot Canopy builds
  when its prompt goes out.

    * `{:ok, :started}`: accepted, and waiting behind nothing. Should the
      engine then fail to start it, no `{:check_in, true}` follows and the
      channel gets the error line.
    * `{:ok, {:queued, :owner | :channel}}`: it waits behind the owner's
      turn, or behind another agent's (one turn at a time).
    * `{:ok, :lifted_hold}`: a Stop all or a chatter pause was lifted, as a
      reply lifts it (its held wakes are dropped, and the snapshot lists them).
    * `{:ok, :already_pending}`: one is already on its way; nothing changes.
    * `{:error, :limit_reached | :archived | :no_owner | :engine_paused |
      :resetting}`, and `{:error, :busy}` when the channel's server did not
      answer in time.

  A press that is accepted records a `check_in_requested` line. Whether one
  is pending is broadcast as `{:check_in, boolean}` on the channel's topic.

  `by: :cadence, every: "15m"` is a scheduled check-in's tick
  (`Canopy.CheckIn.Cadence`). It never lifts a hold and is never held. It
  answers `{:ok, :started | {:queued, _}}` when it runs (recording
  `check_in_requested` with `"by" => "cadence"`), or `{:skipped, reason}`
  with no line: `:no_owner`, `:already_pending`, `:held`, `:limit_reached`,
  `:engine_paused` or `:unchanged`. A press that finds a tick waiting to
  start takes it over (`{:ok, {:queued, _}}` or `:lifted_hold`).
  """
  def check_in(channel_id, opts \\ []) do
    channel = Channels.get!(channel_id)

    cond do
      Channels.archived?(channel) ->
        {:error, :archived}

      channel.kind == "pa" ->
        {:error, :no_owner}

      true ->
        case ensure_channel(channel_id) do
          {:ok, pid} -> ChannelServer.check_in(pid, opts)
          {:error, :resetting} -> {:error, :resetting}
        end
    end
  catch
    :exit, _ -> {:error, :busy}
  end

  @doc """
  Whether a check-in is waiting, in line, or running in the channel, for a
  view that is mounting. False when the channel's process is not running;
  it never starts one.
  """
  def check_in_pending?(channel_id) do
    case Supervisor.whereis(channel_id) do
      nil -> false
      pid -> ChannelServer.check_in_pending?(pid)
    end
  catch
    :exit, _ -> false
  end

  def status(channel_id) do
    case Supervisor.whereis(channel_id) do
      nil -> %{}
      pid -> ChannelServer.status(pid)
    end
  end

  @activity_topic "runtime:activity"

  @doc """
  Subscribes the caller to what channel processes say about every channel:
  `{:channel_quiet, channel_id, info}` when a channel's run of turns is over
  (see `Canopy.Runtime.ChannelServer`).
  """
  def subscribe_activity, do: Phoenix.PubSub.subscribe(Canopy.PubSub, @activity_topic)

  @doc false
  def broadcast_activity(message),
    do: Phoenix.PubSub.broadcast(Canopy.PubSub, @activity_topic, message)
end
