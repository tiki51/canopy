defmodule Canopy.Runtime.ChannelServer do
  @moduledoc """
  One process per open channel. It owns the engine sessions of the channel's
  agents, turns durable collaboration events into agent wake-ups, and turns
  engine execution events into durable state and live telemetry. Everything
  engine-specific goes through the `Canopy.Engine` adapter of the agent's engine.

  Inputs:
    * `{:timeline, %Canopy.Timeline.Event{}}` from `Canopy.Timeline` (messages,
      delegations, handoffs). Routed by `Canopy.Runtime.Router`.
    * `{:engine_event, %Canopy.Engine.Event{}}` from the engine's event source,
      delivered on per-session topics.

  Outputs on the channel topic (`"channel:<id>"`):
    * `{:telemetry, agent_id, %Canopy.Engine.Event{}}` — ephemeral tool/text activity,
      stamped with `at` and slimmed (`Canopy.Runtime.Activity.slim_event/1`)
    * `{:agent_status, agent_id, :idle | :queued | :busy | :awaiting_user | :error}`
    * `{:turn_thread, agent_id, thread_id | nil}` — the thread a turn that just
      started works for (nil: the channel), and nil again when it ends; also
      sent on `Canopy.Threads`' topic for views that span channels

  Output on the global `"runtime:activity"` topic (`Canopy.Runtime.subscribe_activity/0`):
    * `{:channel_quiet, channel_id, %{run_id, agent_ids, turns, errors,
      duration_ms, paused?, trigger}}` — a run of turns is over: the channel
      went quiet (see Quiet below). Desktop notifications use it.

  Quiet. A run starts with the first turn after the channel was last quiet,
  and every turn that starts meanwhile joins it. When a turn ends with
  nothing else in flight or waiting (no turn, a turn blocked on a card
  included; nothing queued, in line, or deferred), a quiet check follows
  after `:quiet_ms` (default 3 s, longer while a late steer may still be
  adopted), which absorbs the reply a turn posts and the wake it causes.
  The channel is quiet if nothing started meanwhile, no session of it waits
  for a lock, and no playbook run is in progress (a run mid-step or held for
  a sign-off is not over); lock and run changes check again. A Stop, or the
  user aborting the last turn, ends the run without a signal; a run that was
  only a compaction has none. `trigger` is "user" when any turn of the run
  was the user's, otherwise the first turn's trigger.

  Thread-scoped turns. A wake for a message in a thread remembers the thread's
  root; a turn started from it works for that thread: its started, finished,
  and error lines belong to the thread (only the thread panel shows them),
  and a final text the agent did not post itself lands in the thread. Wakes
  merged from different threads, or from a thread and the channel, make a
  channel turn, as before threads had a place of their own.

  Permission and question prompts. A turn whose engine holds a tool call open
  on a card is marked as awaiting the user (`:awaiting_user`). It still holds
  its session (the agent's later wakes queue behind it), but under
  `serialize_turns` it no longer holds the channel: other agents' wakes start
  while it waits. When the answer comes and the blocked turn resumes, another
  turn may already be running; that is the one sanctioned overlap of
  serialized turns. When a turn ends with cards still pending, or the engine
  stops waiting on one, the cards are detached rather than cleared: they stay
  answerable, and a late answer is posted to the channel as a message from
  the user mentioning the agent, which wakes it like any other message.

  Locks (`Canopy.Locks`). A lock claim belongs to the turn that holds it:
  every turn carries a `ref`, and however the turn ends (done, error, stopped,
  watchdog) its claims are released. A turn blocked on a card is still in
  flight, so it keeps its locks until it ends. When a lock passes to a waiting
  session of this channel, `{:lock_granted, claim}` arrives on the
  repository's locks topic and that session is woken through the normal wake
  path (holds, spend limit, chatter budget, serialize_turns); the turn the
  wake starts takes ownership of the claim. The watchdog also runs the lock
  lease for this channel's claims.

  Interrupts (steering). A user's message sent to interrupt that mentions an
  agent already working in this channel, in the scope that turn works for
  (the channel, or the same thread), is handed to that turn rather than
  queued behind it: the engine gives it to the model at its next tool or
  step boundary (`Canopy.Engine.steer/4`). It starts no turn, so neither the
  chatter budget nor one turn at a time applies. A turn blocked on a card
  holds the message until the card is answered, so it is never taken as the
  answer. A steered message is never lost: when the turn ends without having
  read it (the engine says so with `:prompts_unconsumed`, or the user pressed
  Interrupt now, which aborts the turn), it is sent again as the agent's next
  turn. Off by default (`Canopy.Settings.interrupt_on_mention?/0`).

  Model routing (experimental, `Canopy.Runtime.Routing`). Every wake carries
  its kinds (one per wake merged into it); when its prompt goes out, an agent
  with routing on may run it on its light profile. A light turn's wake text
  says so, and the agent can call `canopy_escalate`: the turn then ends
  without a reply and the same wake runs again on main, ahead of anything
  else waiting (it is the same work continuing), already counted against the
  chatter budget, still subject to an engine pause and the spend limit. A light turn
  that fails is re-run once on main the same way. A light turn takes no
  steered messages: they wait and run on main. With routing off (every
  agent, by default) every wake runs on main and nothing above applies.

  The MCP tools rarely call this process (`canopy_pass`, `canopy_escalate`,
  and lock tools asking for the turn in flight); they write through contexts
  and the resulting timeline events arrive here like any other.
  """

  use GenServer
  require Logger

  alias Canopy.{
    Agents,
    AgentSessions,
    Channels,
    Costs,
    Delegations,
    EnginePauses,
    Fallback,
    GlobalPermissions,
    Locks,
    Messages,
    PermissionRequests,
    QuestionRequests,
    Repositories,
    Settings,
    Teams,
    Timeline,
    Users
  }

  alias Canopy.Engine
  alias Canopy.Engine.Event
  alias Canopy.PermissionRequests.PermissionRequest
  alias Canopy.Runtime
  alias Canopy.QuestionRequests.QuestionRequest
  alias Canopy.Runtime.{Activity, Prompts, Router, Routing}
  alias Canopy.Timeline.ActivityDetails

  @reconcile_grace_ms 15_000

  # How often the turn watchdog looks for turns that have gone quiet, and how
  # long a turn may go without an engine event before it is reconciled.
  @watchdog_ms 60_000
  @turn_stall_ms 120_000
  # A turn waiting on the user emits nothing, and that is not a stall; it is
  # still checked against the engine now and then, so a dead engine is noticed.
  @awaiting_stall_ms 10 * @turn_stall_ms

  # How long the engine may keep retrying a failing model call (a provider's
  # usage limit, an outage) before the turn is ended and the channel told.
  @retry_give_up_ms 300_000

  # Wakes Canopy sends on its own account, whose text is the whole message:
  # merged with another wake, neither text may be dropped.
  @automation_triggers ~w(scheduled watch playbook playbook_nudge)

  # A busy report for a session whose turn just ended with steers the engine
  # could not confirm (OpenCode): a steer that landed after the idle started
  # a new busy period, adopted as a turn so its work lands.
  @adopt_window_ms 10_000

  # Appended to a wake that replaced an earlier one still waiting for the same agent.
  @merged_wake_note "\nOther messages arrived while you were busy; this wake stands for all of them, and canopy_messages_read returns everything new.\n"

  # how many auto-approved prompt ids each session remembers
  @auto_approved_keep 32

  @fields [
    :channel,
    :repository,
    # options handed to every engine's attach/2 (tests pass start_stream: false)
    engine_opts: [],
    # engine module => the adapter's own state for this channel
    engines: %{},
    # agent_id => %AgentSession{}: one session per agent in the channel
    sessions: %{},
    # engine_session_id => %{agent_id}
    index: %{},
    # engine_session_id => turn accumulator while busy
    turns: %{},
    # engine_session_id => [pending prompt text]
    queues: %{},
    # agent_id => the activity card (`Canopy.Runtime.Activity`) of the turn
    # in flight, folded as its events arrive
    telemetry: %{},
    stream_seen?: false,
    # agent turns started since the user last did something
    chatter: 0,
    # the team-mention charges already counted in `chatter` (one turn per team mention)
    charged: MapSet.new(),
    # nil, or the wakeups held back once the chatter budget ran out
    paused: nil,
    # the user pressed Stop: wakes stay held (paused) until they reply or continue
    stopped?: false,
    # a DM moved to another repository: applied once no turn is in flight
    pending_switch?: false,
    # wakes waiting for the channel's one turn at a time (serialize_turns)
    waiting: [],
    # the spend limit this channel already recorded as reached (one line per limit)
    limit_noted: nil,
    # agent_id => [{target, wake, message}] caused by that agent's posts while
    # its turn was still running; released, merged per target, when it ends
    deferred: %{},
    # agent_id => [{to_agent_id, delegation_id}] it delegated during that same
    # turn: its deferred mention of such a delegate adds no wake of its own
    delegated: %{},
    # engine_session_id => when its last turn ended with steers the engine
    # could not confirm (monotonic ms); a busy report soon after is adopted
    steered_ends: %{},
    # the run of turns in progress, nil while the channel is quiet:
    # %{id, ref, started_at, agent_ids, turns, errors, trigger} (see Quiet)
    run: nil,
    # model routing: engine_session_id => %{main, light, context, profile},
    # when the session's last main and light turns ended (monotonic ms), the
    # context of its last turn, and the profile it ran on. Lost on restart,
    # which costs one cold-cache guess.
    routing_cache: %{},
    # engine_session_id => the ids of its prompts last answered under a global
    # grant, newest first (at most @auto_approved_keep): such a prompt leaves
    # no card, so this is what tells a second delivery of it from a new one
    auto_approved: %{},
    # the personal assistant (`Canopy.Assistant`): its agent id, if it
    # exists. And its escalation loop guard here: the thread roots where its
    # reply is newer than the user's last post there, how many escalations
    # it answered since the user's last post, and whether one it held still
    # waits on the user (cleared, with `{:assistant, :held_changed}`, by the
    # user's next post)
    assistant_id: nil,
    pa_scopes: MapSet.new(),
    pa_escalations: 0,
    pa_held_escalation?: false,
    # whether a check-in (the user pressed Check in) is waiting, in line,
    # or running, as last broadcast; derived from the state by every
    # callback (see synced/1)
    check_in_pending?: false
  ]

  defstruct @fields

  # A dev code reload swaps this module under running servers without touching
  # their state, so a server started before a struct field was added would
  # crash on its first access. Each callback fills in defaults first.
  @field_count length(@fields) + 1

  @doc "Agent turns allowed between user actions before the channel pauses itself; nil when off."
  def chatter_limit, do: Canopy.Settings.chatter_limit()

  # -- API --------------------------------------------------------------------

  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)
    GenServer.start_link(__MODULE__, opts, if(name, do: [name: name], else: []))
  end

  @doc """
  Answers a permission prompt. When the engine no longer holds it, an approval
  is posted to the channel as a message mentioning the agent, saying what it
  may now do; a rejection only clears the card. `{:error, :archived}` for an
  approval in an archived channel.

  `:global` also grants the tool to the agent everywhere
  (`Canopy.GlobalPermissions`) and then approves the agent's other cards for
  it that still hold a tool call, in every channel. It is `{:error,
  :not_grantable}` or `{:error, :no_agent}`, before the engine is told
  anything, when no grant can be made.
  """
  def respond_permission(server, permission_request_id, reply)
      when reply in [:once, :always, :global, :reject],
      do: GenServer.call(server, {:respond_permission, permission_request_id, reply})

  @doc """
  Approves this channel's cards that `grant_id` now covers and whose tool
  call is still held (see `respond_permission/3`). A cast: a channel granting
  never waits on another.
  """
  def sweep_grant(server, grant_id), do: GenServer.cast(server, {:sweep_grant, grant_id})

  @doc """
  Answers the question an agent asked through its engine's question tool.
  `{:answered, answers}` carries one list of chosen option labels (or free
  text) per question, in question order; `:rejected` declines to answer. When
  the engine no longer holds the question, the answer is posted to the
  channel as a message mentioning the agent. `{:error, :archived}` for an
  answer in an archived channel.
  """
  def respond_question(server, question_request_id, outcome, by \\ "user")
      when outcome == :rejected or elem(outcome, 0) == :answered,
      do: GenServer.call(server, {:respond_question, question_request_id, outcome, by})

  def abort(server, agent_id), do: GenServer.call(server, {:abort, agent_id})

  @doc """
  Interrupt now: while a message steered into the agent's turn is still
  pending, aborts the turn (the running tool too) and sends the message as
  the agent's next turn at once. `{:error, :nothing_pending}` when the turn
  has no steered message, or is already being interrupted.
  """
  def interrupt_now(server, agent_id), do: GenServer.call(server, {:interrupt_now, agent_id})

  @doc "`%{agent_id => %{pending, held, message_id, queued}}` for every turn messages were steered into (`queued`: message id => held?)."
  def steers(server), do: GenServer.call(server, :steers)

  @doc """
  Stops everything in the channel: aborts every turn in flight, drops every
  wake still waiting, and holds any wake agents cause afterwards until the
  user replies or presses Continue. Returns how many turns were aborted and
  how many wakes dropped.
  """
  def stop_all(server), do: GenServer.call(server, :stop_all)

  @doc """
  Aborts every turn in flight through its engine, before a reset
  (`Canopy.Environment`) terminates this server. Unlike `stop_all/1` it posts
  no note and broadcasts nothing: the channel is about to be deleted.
  """
  def shutdown(server), do: GenServer.call(server, :shutdown, 15_000)

  def stopped?(server), do: GenServer.call(server, :stopped?)

  def reset_session(server, agent_id, by),
    do: GenServer.call(server, {:reset_session, agent_id, by})

  def telemetry(server, agent_id), do: GenServer.call(server, {:telemetry, agent_id})
  def status(server), do: GenServer.call(server, :status)
  def paused?(server), do: GenServer.call(server, :paused?)

  @doc """
  True when the next agent-sent wake would be held: the channel is holding
  wakes, or the chatter budget is used up. A forecast, read-only.
  """
  def chatter_spent?(server), do: GenServer.call(server, :chatter_spent?)

  def pass(server, engine_session_id, reason),
    do: GenServer.call(server, {:pass, engine_session_id, reason})

  @doc """
  The agent on a light turn asks for its main model: the turn ends without a
  reply and the wake runs again on main. `{:ok, :escalating}` for a light
  turn, `{:ok, :main}` when the turn already runs on main (nothing changes),
  `{:error, :no_turn}` when nothing is in flight.
  """
  def escalate(server, engine_session_id, reason),
    do: GenServer.call(server, {:escalate, engine_session_id, reason})

  def continue(server), do: GenServer.call(server, :continue)

  @doc """
  The user pressed Check in: the channel's owner is asked where things stand
  (see `Canopy.Runtime.check_in/1` for the replies). The reply comes before
  any engine work: the wake goes out from `handle_continue/2`, so
  `{:check_in, true}` follows the reply, and a session or prompt that then
  fails sends nothing and leaves its error line.
  """
  def check_in(server, opts \\ []) do
    case Keyword.get(opts, :by, :user) do
      :user -> GenServer.call(server, :check_in)
      :cadence -> GenServer.call(server, {:check_in, :cadence, Keyword.get(opts, :every)})
    end
  end

  @doc "Whether a check-in is waiting, in line, or running."
  def check_in_pending?(server), do: GenServer.call(server, :check_in_pending?)

  @doc "`%{agent_id => thread_id}` for every turn in flight that works for a thread."
  def turn_threads(server), do: GenServer.call(server, :turn_threads)

  @doc "The `ref` of the session's turn in flight (by `AgentSession.id`), or nil."
  def turn_ref(server, session_id), do: GenServer.call(server, {:turn_ref, session_id}, 15_000)

  @doc """
  The trigger of the session's turn in flight (by `AgentSession.id`): "user",
  "agent", "assistant" (a decision wake), …; nil when none runs.
  """
  def turn_info(server, session_id),
    do: GenServer.call(server, {:turn_info, session_id}, 15_000)

  def wake(server, agent_id, text),
    do: GenServer.cast(server, {:wake, {:root, agent_id}, %{text: text, trigger: "scheduled"}})

  @doc """
  Wakes an agent with `text`. Options: `:trigger` (what the turn is
  attributed to, default "scheduled"), `:reset` (default true): a wake the
  user asked for resets the chatter budget like a user action; with `reset:
  false` it is an agent wake, counted against the budget and held when the
  channel is paused; and `:check` (a stall nudge's `{run_id, step_id,
  round}`): the wake is dropped if, when its prompt would go out, the run has
  moved on; and `:attachments` (a `Canopy.Documents.prompt_plan/1`): files
  materialised and sent along as for a message wake; and `:charge` (a key
  shared by wakes that count as one turn against the budget, like a team
  mention's).
  """
  def wake(server, agent_id, text, opts) do
    wake =
      %{text: text, trigger: Keyword.get(opts, :trigger, "scheduled")}
      |> then(&if check = opts[:check], do: Map.put(&1, :playbook_check, check), else: &1)
      |> then(&if plan = opts[:attachments], do: Map.put(&1, :attachments, plan), else: &1)
      |> then(&if key = opts[:charge], do: Map.put(&1, :charge, key), else: &1)

    if Keyword.get(opts, :reset, true),
      do: GenServer.cast(server, {:wake, {:root, agent_id}, wake}),
      else: GenServer.cast(server, {:wake_counted, {:root, agent_id}, wake})
  end

  # -- Callbacks --------------------------------------------------------------

  @impl true
  def init(opts) do
    # Finish the message in flight before a supervisor shutdown takes effect, so a
    # timeline write is never cut off mid-transaction.
    Process.flag(:trap_exit, true)
    channel_id = Keyword.fetch!(opts, :channel_id)
    channel = Channels.get!(channel_id)
    repository = Repositories.get!(channel.repository_id)

    state =
      %__MODULE__{
        channel: channel,
        repository: repository,
        engine_opts: Keyword.take(opts, [:base_url, :start_stream]),
        assistant_id: Canopy.Assistant.id()
      }
      |> load_escalations()

    # a turn this server didn't see end (a crash) leaves no working ring
    Canopy.Assistant.Working.put(channel_id, false)

    # Subscribe and load sessions before start_link returns, so a message posted
    # right after ensure_channel/1 cannot be broadcast before we are listening.
    schedule_watchdog()
    {:ok, attach(state)}
  end

  defp schedule_watchdog, do: Process.send_after(self(), :watchdog, @watchdog_ms)

  # The escalation loop guard, rebuilt from the decision log (one query each
  # for the answered replies and the held escalations since the user's last post).
  defp load_escalations(%{channel: %{kind: "channel"}, assistant_id: id} = state)
       when is_binary(id) do
    %{scopes: scopes, count: count, held?: held?} =
      Canopy.Assistant.Decisions.escalation_state(state.channel.id)

    %{state | pa_scopes: scopes, pa_escalations: count, pa_held_escalation?: held?}
  end

  defp load_escalations(state), do: state

  defp upgrade(state), do: struct(__MODULE__, Map.from_struct(state))

  defp attach(state) do
    :ok = Timeline.subscribe(state.channel.id)
    :ok = Engine.subscribe_repository(state.repository.id)
    :ok = Settings.subscribe()
    :ok = Locks.subscribe(state.repository.id)
    # a playbook run in progress keeps the channel from going quiet
    :ok = Canopy.Playbooks.Runs.subscribe()
    :ok = Canopy.Vault.subscribe_enabled()
    # a lock granted to a session here while no server ran (a restart) still
    # waits for its wake; sent to self so init does not prompt an engine
    send(self(), :wake_pending_grants)
    state = attach_engines(state)

    # Turns in flight are not restored: a server restarted mid-turn does not
    # know that turn, so a wake for its agent is not queued behind it.
    # Rebuilding turns from sessions marked busy would need the engine's word
    # that they still run; the gap is accepted. Child sessions, left from when
    # an agent's delegations ran in sessions of their own, are never woken.
    #
    # An agent with a fallback root as well loads the one it routes to now:
    # `state.sessions` holds one session per agent.
    state.channel.id
    |> AgentSessions.list_for_channel()
    |> Enum.filter(&is_nil(&1.parent_session_id))
    |> Enum.group_by(& &1.agent_id)
    |> Enum.reduce(state, fn {agent_id, roots}, acc ->
      put_root(acc, routed_root(agent_id, roots))
    end)
  end

  defp routed_root(_agent_id, [root]), do: root

  defp routed_root(agent_id, roots) do
    primary = Enum.find(roots, &is_nil(&1.fallback_of)) || hd(roots)

    with %{} = agent <- Agents.get(agent_id),
         {:fallback, %{engine: engine}} <- Fallback.route(agent),
         %{} = root <- Enum.find(roots, &(&1.fallback_of && &1.engine == engine)) do
      root
    else
      _ -> primary
    end
  end

  # The choke point. Every callback goes through one of these four: the
  # state is upgraded first (`@field_count`), and whether a check-in is
  # pending is derived from what the clause returned, and broadcast when it
  # changed. So no path that starts, queues, ends, or drops a check-in (a
  # turn's end, a reconcile, a repository switch, a lock grant, Stop all)
  # can leave the button's spinner wrong. A new message gets a
  # `do_call`/`do_cast`/`do_info`/`do_continue` clause; a `handle_*` clause
  # of its own would skip the sync.
  @impl true
  def handle_call(msg, from, state), do: msg |> do_call(from, current(state)) |> synced()

  @impl true
  def handle_cast(msg, state), do: msg |> do_cast(current(state)) |> synced()

  @impl true
  def handle_info(msg, state), do: msg |> do_info(current(state)) |> synced()

  @impl true
  def handle_continue(msg, state), do: msg |> do_continue(current(state)) |> synced()

  defp current(%__MODULE__{} = state) when map_size(state) != @field_count, do: upgrade(state)
  defp current(state), do: state

  @doc false
  # every return shape a callback here uses; `{:stop, …}` goes to terminate/2
  def synced({:reply, reply, state}), do: {:reply, reply, sync_check_in(state)}
  def synced({:reply, reply, state, extra}), do: {:reply, reply, sync_check_in(state), extra}
  def synced({:noreply, state}), do: {:noreply, sync_check_in(state)}
  def synced({:noreply, state, extra}), do: {:noreply, sync_check_in(state), extra}
  def synced(other), do: other

  defp sync_check_in(state) do
    case check_in_now?(state) do
      same when same == state.check_in_pending? ->
        state

      pending? ->
        broadcast(state, {:check_in, pending?})
        %{state | check_in_pending?: pending?}
    end
  end

  # Derived, never set by hand: a check-in waiting in line, queued on a
  # session, held (never, but kept for safety), or running as a turn.
  defp check_in_now?(state) do
    Enum.any?(state.waiting, fn {_target, wake} -> check_in_wake?(wake) end) or
      Enum.any?(state.queues, fn {_sid, queue} -> Enum.any?(queue, &check_in_wake?/1) end) or
      Enum.any?(state.paused || [], fn {_target, wake} -> check_in_wake?(wake) end) or
      Enum.any?(state.turns, fn {_sid, turn} -> Map.get(turn, :check_in?, false) end)
  end

  defp check_in_wake?(wake), do: is_map(wake) and Map.has_key?(wake, :check_in)

  # The user pressed Check in. Only what is cheap is decided here, so the
  # reply is quick and honest: an owner, nothing pending yet, the spend limit,
  # the owner's engine able to run it. The hold (Stop all, a chatter pause) is
  # lifted as a reply lifts it, and the line is recorded; the wake itself
  # (session, snapshot, prompt) goes out from handle_continue/2, before this
  # server reads another message, so the outcome told here still holds.
  defp do_call(:check_in, _from, state) do
    channel = Channels.get!(state.channel.id)
    owner = channel.owner_agent_id && Agents.get(channel.owner_agent_id)
    target = owner && {:root, owner.id}

    cond do
      # an owner taken out of the members is not woken here
      is_nil(owner) or not owner.active or not Channels.member?(channel, owner) ->
        {:reply, {:error, :no_owner}, state}

      # a scheduled check-in still waiting to start: the press takes it over,
      # unless the spend limit would drop it (it queues a press: refused first)
      waiting_tick(state) && over_spend_limit?(state) ->
        {:reply, {:error, :limit_reached}, state}

      waiting_tick(state) ->
        upgrade_tick(state, owner, target)

      state.check_in_pending? or check_in_now?(state) ->
        {:reply, {:ok, :already_pending}, state}

      over_spend_limit?(state) ->
        {:reply, {:error, :limit_reached}, state}

      match?({:wait, _}, engine_route(target)) ->
        {:reply, {:error, :engine_paused}, state}

      true ->
        held = if is_list(state.paused), do: state.paused
        state = resume(state)
        behind = check_in_behind(state, target)

        outcome =
          cond do
            held -> :lifted_hold
            behind -> {:queued, behind}
            true -> :started
          end

        {:ok, event} =
          Timeline.record(%{
            channel_id: state.channel.id,
            agent_id: owner.id,
            event_type: "check_in_requested",
            ref_id: state.channel.id,
            payload: %{
              "by" => "user",
              "outcome" => outcome |> check_in_outcome() |> Atom.to_string(),
              "behind" => if(match?({:queued, _}, outcome), do: Atom.to_string(behind))
            }
          })

        wake = %{
          text: "",
          trigger: "check_in",
          user_requested?: true,
          check_in: %{
            event_id: event.id,
            since: Canopy.CheckIn.previous_at(state.channel.id, event.id),
            held: held_summary(held || [])
          }
        }

        {:reply, {:ok, outcome}, state, {:continue, {:check_in, target, wake}}}
    end
  end

  # A scheduled check-in's tick (`Canopy.CheckIn.Cadence`). It runs only
  # when it can run now and something changed; otherwise it skips, with no
  # line. It never lifts a hold, is never counted, and never held.
  defp do_call({:check_in, :cadence, every}, _from, state) do
    channel = Channels.get!(state.channel.id)
    owner = channel.owner_agent_id && Agents.get(channel.owner_agent_id)
    target = owner && {:root, owner.id}

    cond do
      is_nil(owner) or not owner.active or not Channels.member?(channel, owner) ->
        {:reply, {:skipped, :no_owner}, state}

      state.check_in_pending? or check_in_now?(state) ->
        {:reply, {:skipped, :already_pending}, state}

      is_list(state.paused) ->
        {:reply, {:skipped, :held}, state}

      over_spend_limit?(state) ->
        {:reply, {:skipped, :limit_reached}, state}

      match?({:wait, _}, engine_route(target)) ->
        {:reply, {:skipped, :engine_paused}, state}

      tick_unchanged?(state, owner) ->
        {:reply, {:skipped, :unchanged}, state}

      true ->
        behind = check_in_behind(state, target)
        outcome = if behind, do: {:queued, behind}, else: :started

        {:ok, event} =
          Timeline.record(%{
            channel_id: state.channel.id,
            agent_id: owner.id,
            event_type: "check_in_requested",
            ref_id: state.channel.id,
            payload: %{
              "by" => "cadence",
              "every" => every,
              "outcome" => outcome |> check_in_outcome() |> Atom.to_string(),
              "behind" => if(behind, do: Atom.to_string(behind))
            }
          })

        wake = %{
          text: "",
          trigger: "check_in_scheduled",
          counted?: true,
          check_in: %{
            event_id: event.id,
            since: Canopy.CheckIn.previous_at(state.channel.id, event.id),
            held: [],
            by: :cadence,
            every: every
          }
        }

        {:reply, {:ok, outcome}, state, {:continue, {:check_in, target, wake}}}
    end
  end

  defp do_call(:check_in_pending?, _from, state), do: {:reply, state.check_in_pending?, state}

  # The engine is always told, even for a detached card. `:ok` means the
  # waiting tool call took the answer (a detached card can still be held by
  # an engine whose abort failed), so the card simply resolves. When the
  # engine no longer holds the prompt, or a detached card's engine reply
  # fails, the answer is late: it is posted to the channel instead. An
  # archived channel takes no answers or approvals, since one may wake an
  # agent; dismissing still works.
  # Allow globally is checked first, so the engine is never told yes for a
  # card that cannot then resolve.
  defp do_call({:respond_permission, request_id, reply}, _from, state) do
    if reply != :reject and archived?(state) do
      {:reply, {:error, :archived}, state}
    else
      request = PermissionRequests.get!(request_id)
      reply = once_only_reply(request, reply)

      case reply == :global && PermissionRequests.grant_check(request) do
        {:error, _} = error -> {:reply, error, state}
        _ -> answer_permission(state, request, reply)
      end
    end
  end

  defp do_call({:respond_question, request_id, outcome, by}, _from, state) do
    if outcome != :rejected and archived?(state) do
      {:reply, {:error, :archived}, state}
    else
      request = QuestionRequests.get!(request_id)
      {mod, es, state} = engine_for_request(state, request)

      case mod.reply_question(ctx(state), es, request, outcome) do
        :ok ->
          {:reply, resolve_question_if_pending(request, outcome, by),
           clear_awaiting(state, request)}

        # the engine could not take the answer in place and released the agent
        {:ok, :as_message} ->
          state = clear_awaiting(state, request)

          {:reply, deliver_late_answer(state, request, outcome, as_message?: true, by: by), state}

        {:error, reason} when reason != :gone and is_nil(request.detached_at) ->
          {:reply, {:error, reason}, state}

        _late ->
          state = clear_awaiting(state, request)
          {:reply, deliver_late_answer(state, request, outcome, by: by), state}
      end
    end
  end

  # Drops the agent's root session in this channel so its next wake starts a
  # fresh engine session: the cure for a poisoned or bloated context.
  # Both roots go: the primary and a fallback one.
  defp do_call({:reset_session, agent_id, by}, _from, state) do
    roots =
      [Map.get(state.sessions, agent_id) | AgentSessions.list_roots(state.channel.id, agent_id)]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1.id)

    cond do
      roots == [] ->
        {:reply, {:error, :no_session}, state}

      Enum.any?(roots, &Map.has_key?(state.turns, &1.engine_session_id)) ->
        {:reply, {:error, :busy}, state}

      true ->
        # one line for the reset, with the session the agent is on now
        [first | rest] = roots
        state = drop_session(state, first, %{"by" => by})
        {:reply, :ok, Enum.reduce(rest, state, &drop_session(&2, &1, nil))}
    end
  end

  defp do_call({:abort, agent_id}, _from, state) do
    case Map.get(state.sessions, agent_id) do
      nil ->
        {:reply, {:error, :no_session}, state}

      # The engine reports the abort later, as an error (OpenCode) or a clean
      # finish (Claude Code); the mark makes either close the turn as stopped.
      session ->
        {mod, es, state} = engine_of(state, session)

        case mod.abort(ctx(state), es, session) do
          {:ok, _} = ok ->
            {:reply, ok,
             update_turn(state, session.engine_session_id, &Map.put(&1, :stopped?, true))}

          error ->
            {:reply, error, state}
        end
    end
  end

  defp do_call(:shutdown, _from, state) do
    state =
      Enum.reduce(state.turns, state, fn {sid, turn}, acc ->
        {mod, es, acc} = engine_of(acc, turn.session)

        case mod.abort(ctx(acc), es, turn.session) do
          {:ok, _} ->
            :ok

          {:error, error} ->
            Logger.warning("abort of #{sid} for a reset failed: #{inspect(error)}")
        end

        acc
      end)

    {:reply, :ok, state}
  end

  # The user's stop button. Every turn in flight is aborted and closed here,
  # rather than waiting for the engine to say so; the engine's own report of
  # the abort (an "Aborted" error, an idle) lands after the turn is gone and is
  # ignored. Every wake still waiting (queued behind a turn, held by the
  # chatter budget, deferred until a poster's turn ends) is dropped first, so
  # closing the turns starts nothing. The channel then holds wakes like a
  # chatter pause: the user's next message or Continue lifts it.
  defp do_call(:stop_all, _from, state) do
    # messages steered into the turns are dropped with them: with the channel
    # stopped, finishing those turns sends nothing again
    dropped =
      length(state.waiting) + length(state.paused || []) +
        (state.queues |> Map.values() |> Enum.map(&length/1) |> Enum.sum()) +
        (state.deferred |> Map.values() |> Enum.map(&length/1) |> Enum.sum()) +
        (state.turns |> Map.values() |> Enum.map(&length(Map.get(&1, :steers, []))) |> Enum.sum())

    Enum.each(waiting_agent_ids(state), &broadcast(state, {:agent_status, &1, :idle}))

    state = %{
      state
      | waiting: [],
        queues: %{},
        deferred: %{},
        delegated: %{},
        paused: [],
        stopped?: true,
        chatter: 0,
        charged: MapSet.new(),
        steered_ends: %{}
    }

    turns = state.turns

    state =
      Enum.reduce(turns, state, fn {sid, turn}, acc ->
        abort_turn(acc, sid, turn, :stopped)
      end)

    aborted = map_size(turns)

    # what the channel's sessions hold or wait for goes too: a waiter left in
    # line would be granted the lock and woken into a stopped channel
    Enum.each(state.sessions, fn {_agent_id, session} ->
      Locks.release_session(session.id, "user", "Stop all")
    end)

    {:ok, _} =
      Messages.post_user_note(
        state.channel.id,
        Users.local().id,
        "Stopped all agent activity: #{count(aborted, "turn")} aborted, " <>
          "#{count(dropped, "queued wake")} dropped. " <>
          "Agents stay quiet until you reply or press Continue."
      )

    broadcast(state, {:chatter, :stopped})
    {:reply, {:ok, %{aborted: aborted, dropped: dropped}}, state}
  end

  defp do_call(:stopped?, _from, state), do: {:reply, state.stopped? == true, state}

  # The turn is aborted rather than stopped: when the engine reports the end,
  # it closes as interrupted and every message steered into it goes out
  # again, at once, as the agent's next turn.
  defp do_call({:interrupt_now, agent_id}, _from, state) do
    with %{} = session <- Map.get(state.sessions, agent_id),
         %{steers: [_ | _]} = turn <- Map.get(state.turns, session.engine_session_id),
         false <- Map.get(turn, :interrupted?, false) or Map.get(turn, :stopped?, false) do
      {mod, es, state} = engine_of(state, session)

      case mod.abort(ctx(state), es, session) do
        {:ok, _} ->
          record_interrupted(state, turn, List.last(turn.steers), "now")

          {:reply, :ok,
           update_turn(state, session.engine_session_id, &Map.put(&1, :interrupted?, true))}

        error ->
          {:reply, error, state}
      end
    else
      _ -> {:reply, {:error, :nothing_pending}, state}
    end
  end

  defp do_call(:steers, _from, state) do
    steers =
      for {_sid, %{steers: [_ | _]} = turn} <- state.turns,
          into: %{},
          do: {turn.agent_id, steer_info(turn)}

    {:reply, steers, state}
  end

  defp do_call({:telemetry, agent_id}, _from, state),
    do: {:reply, Map.get(state.telemetry, agent_id) || Activity.new(), state}

  defp do_call(:status, _from, state) do
    # An agent with a turn in flight is busy, even with a wake waiting in line
    # for it; one blocked on a card is shown as waiting on the user.
    idle = Map.new(state.sessions, fn {agent_id, _session} -> {agent_id, :idle} end)
    queued = Map.new(waiting_agent_ids(state), &{&1, :queued})
    busy = Map.new(state.turns, fn {_sid, turn} -> {turn.agent_id, :busy} end)

    awaiting =
      for {_sid, turn} <- state.turns, awaiting?(turn), into: %{} do
        {turn.agent_id, :awaiting_user}
      end

    {:reply, idle |> Map.merge(queued) |> Map.merge(busy) |> Map.merge(awaiting), state}
  end

  defp do_call(:paused?, _from, state), do: {:reply, is_list(state.paused), state}

  defp do_call(:chatter_spent?, _from, state) do
    limit = chatter_limit()
    {:reply, is_list(state.paused) or (is_integer(limit) and state.chatter >= limit), state}
  end

  defp do_call(:turn_threads, _from, state) do
    threads =
      for {_sid, %{thread_id: thread_id} = turn} <- state.turns,
          is_binary(thread_id),
          into: %{},
          do: {turn.agent_id, thread_id}

    {:reply, threads, state}
  end

  defp do_call({:turn_info, session_id}, _from, state) do
    info =
      Enum.find_value(state.turns, fn {_sid, turn} ->
        if turn.session.id == session_id,
          do: %{
            trigger: turn.trigger,
            # no decision wake behind the turn: it may decide nothing
            pa_refs: Map.get(turn, :pa_refs) || [],
            pa_reply?: Map.get(turn, :pa_reply?, false)
          }
      end)

    {:reply, info, state}
  end

  defp do_call({:turn_ref, session_id}, _from, state) do
    ref =
      Enum.find_value(state.turns, fn {_sid, turn} ->
        if turn.session.id == session_id, do: Map.get(turn, :ref)
      end)

    {:reply, ref, state}
  end

  # The agent chose not to respond: the turn ends without a reply message.
  defp do_call({:pass, sid, reason}, _from, state) do
    if Map.has_key?(state.turns, sid),
      do: {:reply, :ok, update_turn(state, sid, &%{&1 | passed: reason || ""})},
      else: {:reply, {:error, :no_turn}, state}
  end

  defp do_call({:escalate, sid, reason}, _from, state) do
    case Map.get(state.turns, sid) do
      nil ->
        {:reply, {:error, :no_turn}, state}

      %{profile: :light} ->
        {:reply, {:ok, :escalating},
         update_turn(state, sid, &Map.put_new(&1, :escalate, reason || ""))}

      _main ->
        {:reply, {:ok, :main}, state}
    end
  end

  # The user pressed Continue: the held wakeups run, against a fresh budget.
  defp do_call(:continue, _from, state) do
    held = state.paused || []
    state = %{state | chatter: 0, charged: MapSet.new(), paused: nil, stopped?: false}
    broadcast(state, {:chatter, :resumed})

    {:reply, :ok,
     Enum.reduce(held, state, fn {t, text}, acc -> wake_within_budget(acc, t, text) end)}
  end

  # A check-in's wake, right after its reply (see do_call(:check_in, …)). It
  # is never held or counted (`user_requested?`); the spend limit or an
  # engine pause written meanwhile by another process still drops it, with
  # the usual line.
  defp do_continue({:check_in, target, wake}, state),
    do: {:noreply, wake_within_budget(state, target, wake)}

  # What a check-in waits behind, as `wake_or_queue/5` and `prompt/4` will
  # decide it: the owner's own turn (a fallback's, or one blocked on a card,
  # included), or the channel's one turn at a time; nil when it starts now.
  defp check_in_behind(state, {:root, owner_id} = target) do
    cond do
      agent_busy?(state, owner_id) -> :owner
      List.keymember?(state.waiting, target, 0) -> :channel
      Canopy.Settings.serialize_turns?() and running_turns(state) > 0 -> :channel
      true -> nil
    end
  end

  defp check_in_outcome({:queued, _behind}), do: :queued
  defp check_in_outcome(outcome), do: outcome

  # -- Scheduled check-ins ----------------------------------------------------------

  # a wake carrying a scheduled check-in the user has not taken over
  defp cadence_tick?(wake),
    do:
      is_map(wake) and match?(%{by: :cadence}, Map.get(wake, :check_in)) and
        not user_requested?(wake)

  # Where a scheduled check-in waits to start, if it does: `:channel` (in
  # line) or `:owner` (queued on the owner's session). Not once it runs.
  defp waiting_tick(state) do
    cond do
      Enum.any?(state.waiting, fn {_t, wake} -> cadence_tick?(wake) end) -> :channel
      Enum.any?(state.queues, fn {_sid, q} -> Enum.any?(q, &cadence_tick?/1) end) -> :owner
      true -> nil
    end
  end

  # The user pressed Check in while a scheduled one waited to start: the
  # press takes it over where it stands, so it keeps its place in line. It
  # runs as a press (the user asked: no pass rule, the hold lifted), and
  # keeps its other parts (a delegation report it was merged with). It waits
  # behind what the tick said it waited behind: a tick in line while the
  # owner works waits for the owner.
  defp upgrade_tick(state, owner, target) do
    behind = check_in_behind(state, target) || waiting_tick(state)
    held = if is_list(state.paused), do: state.paused
    state = resume(state)
    outcome = if held, do: :lifted_hold, else: {:queued, behind}

    {:ok, event} =
      Timeline.record(%{
        channel_id: state.channel.id,
        agent_id: owner.id,
        event_type: "check_in_requested",
        ref_id: state.channel.id,
        payload: %{
          "by" => "user",
          "outcome" => outcome |> check_in_outcome() |> Atom.to_string(),
          "behind" => if(match?({:queued, _}, outcome), do: Atom.to_string(behind))
        }
      })

    upgrade = fn wake ->
      if cadence_tick?(wake) do
        wake
        |> Map.put(:user_requested?, true)
        |> Map.put(:check_in, %{
          event_id: event.id,
          since: wake.check_in.since,
          held: held_summary(held || []),
          by: :user
        })
        |> then(
          &if(Map.get(&1, :trigger) == "check_in_scheduled",
            do: Map.put(&1, :trigger, "check_in"),
            else: &1
          )
        )
      else
        wake
      end
    end

    state = %{
      state
      | waiting: Enum.map(state.waiting, fn {t, wake} -> {t, upgrade.(wake)} end),
        queues: Map.new(state.queues, fn {sid, q} -> {sid, Enum.map(q, upgrade)} end)
    }

    {:reply, {:ok, outcome}, state}
  end

  # A held wake never carries a scheduled check-in (a press answers
  # already_pending before it lifts a hold, so a held one would block it): a
  # tick alone is dropped, and one merged into another wake leaves it. The
  # next tick skips while held, and the first after Continue runs.
  defp unhold_tick(wake) do
    cond do
      not cadence_tick?(wake) -> wake
      Map.get(wake, :trigger) == "check_in_scheduled" -> nil
      true -> Map.delete(wake, :check_in)
    end
  end

  # Nothing new since the last check-in: no event from anyone but the owner
  # (its own posts and pokes don't count), the same roll call, and no stuck
  # agent left unreported. A cadence never checked before runs.
  defp tick_unchanged?(state, owner) do
    case Canopy.CheckIn.Cadence.check_state(state.channel.id) do
      %{"seen_event_id" => seen, "roll_call" => stored} = cs when is_binary(seen) ->
        roll =
          Canopy.CheckIn.RollCall.build(
            state.channel.id,
            live_states(state),
            DateTime.utc_now(),
            cs["stuck_reported"]
          )

        reported = Map.keys(cs["stuck_reported"] || %{})

        not Canopy.CheckIn.activity_since?(state.channel.id, seen, owner.id) and
          Canopy.CheckIn.RollCall.fingerprint(roll) == stored and
          Enum.all?(Canopy.CheckIn.RollCall.stuck_ids(roll), &(&1 in reported))

      _ ->
        false
    end
  end

  # What each agent is doing now, as only this server knows it, for the roll
  # call (an agent left out is quiet).
  defp live_states(state) do
    held = for {t, _w} <- state.paused || [], into: %{}, do: {target_agent_id(t), :held}

    deferred =
      for {_poster, entries} <- state.deferred,
          {t, _w, _m} <- entries,
          into: %{},
          do: {target_agent_id(t), :queued}

    waiting = for {t, _w} <- state.waiting, into: %{}, do: {target_agent_id(t), :queued}

    turns =
      for {_sid, turn} <- state.turns,
          into: %{},
          do: {turn.agent_id, if(awaiting?(turn), do: :waiting_on_card, else: :running)}

    held |> Map.merge(deferred) |> Map.merge(waiting) |> Map.merge(turns)
  end

  # A check-in turn ended: what it saw is stored on the channel's cadence for
  # the next tick. The roll call is built again now (the owner's pokes are in),
  # and an agent is marked reported only if it was stuck in the roll call the
  # prompt was built from, read before it is overwritten.
  defp note_check_in_end(state) do
    with %{} = cs <- Canopy.CheckIn.Cadence.check_state(state.channel.id) do
      now = DateTime.utc_now()
      prompt_stuck = for [id, "stuck"] <- cs["roll_call"] || [], do: id

      roll =
        Canopy.CheckIn.RollCall.build(
          state.channel.id,
          live_states(state),
          now,
          cs["stuck_reported"]
        )

      Canopy.CheckIn.Cadence.note_checked(state.channel.id, %{
        "roll_call" => Canopy.CheckIn.RollCall.fingerprint(roll),
        "stuck_reported" =>
          Canopy.CheckIn.RollCall.reported_after(
            cs["stuck_reported"],
            prompt_stuck,
            Canopy.CheckIn.RollCall.stuck_ids(roll),
            now
          )
      })
    end
  rescue
    e -> Logger.error("check-in turn note failed: #{Exception.message(e)}")
  end

  # The wakes a check-in dropped by lifting a hold, for its snapshot: who,
  # and what each was (texts are not needed).
  defp held_summary(held) do
    for {target, wake} <- held do
      %{
        agent_id: target_agent_id(target),
        trigger: Map.get(wake, :trigger),
        delegation_ids: delegation_ids(wake)
      }
    end
  end

  # a channel stopped mid-turn (archive, shutdown) leaves no working ring,
  # and no check-in spinner
  @impl true
  def terminate(_reason, %__MODULE__{channel: %{id: id}} = state) do
    if Map.get(state, :check_in_pending?, false), do: broadcast(state, {:check_in, false})
    Canopy.Assistant.Working.put(id, false)
  end

  def terminate(_reason, _state), do: :ok

  defp do_cast({:wake, target, text}, state),
    do:
      {:noreply,
       wake_within_budget(%{state | chatter: 0, charged: MapSet.new(), paused: nil}, target, text)}

  defp do_cast({:wake_counted, target, wake}, state),
    do: {:noreply, wake_within_budget(state, target, wake)}

  # another channel's card was answered Allow globally
  defp do_cast({:sweep_grant, grant_id}, state),
    do: {:noreply, sweep_channel(state, grant_id)}

  defp do_info({:timeline, %Timeline.Event{event_type: "repository_switched"}}, state),
    do: {:noreply, apply_switch(%{state | pending_switch?: true})}

  defp do_info({:timeline, %Timeline.Event{} = event}, state) do
    state =
      event
      |> note_agent_post(state)
      |> then(&maybe_refresh_channel(event, &1))
      |> then(&note_delegation(event, &1))
      |> then(&note_assistant(event, &1))

    ctx = router_ctx(state)

    # Anything the user does resets the budget and drops whatever was held:
    # their message wakes whoever it should on its own.
    state = if user_action?(event), do: resume(state), else: state

    trigger = trigger_of(event)

    wakes =
      Enum.map(Router.wakeups(event, ctx), fn {target, wake} ->
        {target,
         wake
         |> wake_message(trigger)
         |> put_message_id(event)
         |> put_delegation(event)
         |> put_wake_kind(event, target, ctx)}
      end)

    state =
      case posting_agent_mid_turn(event, state) do
        nil ->
          Enum.reduce(wakes, state, fn {target, wake}, acc ->
            wake_within_budget(acc, target, wake)
          end)

        agent_id ->
          defer_wakes(state, agent_id, wakes, event.message)
      end

    {:noreply, state}
  rescue
    e ->
      Logger.error(
        "channel runtime failed handling #{inspect(event.event_type)}: #{Exception.message(e)}"
      )

      {:noreply, state}
  end

  # OpenCode's `file.edited` carries no session id; attribute it to every turn
  # in flight in this channel (almost always exactly one agent is busy).
  defp do_info({:engine_event, %Event{type: :file_changed, session_id: nil} = event}, state) do
    state =
      Enum.reduce(state.turns, state, fn {sid, _turn}, acc ->
        case Map.get(acc.index, sid) do
          nil -> acc
          who -> handle_execution(%{event | session_id: sid}, who, touch_turn(acc, sid, event))
        end
      end)

    {:noreply, state}
  end

  defp do_info({:engine_event, %Event{session_id: sid} = event}, state) do
    case Map.get(state.index, sid) do
      nil -> {:noreply, state}
      who -> {:noreply, handle_execution(event, who, touch_turn(state, sid, event))}
    end
  end

  # A session's engine id changed under it (Codex names its thread on the
  # first turn; the session was created under a placeholder). Everything keyed
  # by the old id moves to the new one, and the server follows the new topic
  # before the turn broadcasts anything there: the turn waits for the ack.
  defp do_info({:engine_session_renamed, old, new, ack}, state) do
    state =
      case Map.get(state.index, old) do
        nil -> state
        _who -> rename_session(state, old, new)
      end

    with {pid, ref} when is_pid(pid) <- ack, do: send(pid, {:engine_session_renamed_ack, ref})
    {:noreply, state}
  end

  # a card here was answered Allow globally (see sweep_others/1)
  defp do_info({:sweep_grant, grant_id}, state) do
    state = sweep_channel(state, grant_id)
    sweep_elsewhere(state, grant_id)
    {:noreply, state}
  end

  # The event stream reconnected: events may have been missed, so reconcile
  # against the engine's view of session status and pending prompts. The very
  # first connect after start carries nothing to reconcile and races the first
  # prompt, so it is skipped.
  defp do_info({:engine_stream, :connected, _repository_id}, %{stream_seen?: false} = state),
    do: {:noreply, %{state | stream_seen?: true}}

  # A reconnect usually means the engine restarted: whatever the adapters
  # memoised about it (an MCP registration) may be gone.
  defp do_info({:engine_stream, :connected, _repository_id}, state),
    do: {:noreply, state |> invalidate_engines(:stream_reconnected) |> reconcile()}

  # The MCP token changed: any registration an engine holds is stale.
  defp do_info({:settings, :mcp_token_rotated}, state),
    do: {:noreply, invalidate_engines(state, :mcp_token_rotated)}

  # A default model changed: nothing to do, every turn re-reads its agent and
  # the adapter resolves the default then.
  defp do_info({:settings, :default_models_changed}, state), do: {:noreply, state}

  # Likewise a light model, or a routing rule paused or resumed: read when the
  # next prompt goes out.
  defp do_info({:settings, :light_profiles_changed}, state), do: {:noreply, state}

  # A turn ends when the engine reports the session idle. If that never arrives —
  # the stream dropped it, or the session died still holding an open tool call —
  # the turn stays in flight forever and every later wake for that agent queues
  # behind it, which looks like a channel that has stopped responding. Any turn
  # that has gone quiet, or has been stuck retrying a failing model call, gets
  # reconciled against the engine's own view. The same tick then runs the lock
  # lease for this channel's claims, once any turn that was gone is finished.
  defp do_info(:watchdog, state) do
    schedule_watchdog()

    state =
      if stalled_turn?(state) or retrying_turn?(state), do: reconcile(state), else: state

    {:noreply, expire_locks(state)}
  end

  # A lock passed to a waiting session of this channel: wake that session.
  defp do_info(
         {:lock_granted, %Locks.Claim{channel_id: id} = claim},
         %{channel: %{id: id}} = state
       ),
       do: {:noreply, wake_grant(state, claim)}

  defp do_info(:wake_pending_grants, state) do
    state =
      state.channel.id
      |> Locks.pending_grants_in_channel()
      |> Enum.reduce(state, &wake_grant(&2, &1))

    {:noreply, state}
  end

  defp do_info({:quiet_check, ref}, %{run: %{ref: ref}} = state),
    do: {:noreply, quiet_check(state)}

  # A playbook run moved on, or a lock's line changed: a run held open for
  # either may be over now.
  defp do_info({:playbook_runs, :changed, id}, %{channel: %{id: id}} = state),
    do: {:noreply, schedule_quiet(state)}

  defp do_info({:locks_changed, _repository_id}, state),
    do: {:noreply, schedule_quiet(state)}

  # The memory vault was turned on or off: the sessions' stored memory blocks
  # are dropped (`AgentSessions.forget_memory_prompts/0` did the rows), so the
  # next turn renders them from what's there now.
  defp do_info({:memory_vault, _on?}, state) do
    sessions =
      Map.new(state.sessions, fn {id, session} ->
        {id, %{session | memory_prompt: nil, memory_seen_at: nil}}
      end)

    {:noreply, %{state | sessions: sessions}}
  end

  # `{:reactions, _}` from `Canopy.Reactions` ends here on purpose: a reaction
  # never wakes anyone, lifts a pause, or steers a turn. So does a stale
  # `{:quiet_check, _}`: a turn started after it was scheduled.
  defp do_info(_msg, state), do: {:noreply, state}

  defp stalled_turn?(state) do
    now = System.monotonic_time(:millisecond)
    Enum.any?(state.turns, fn {_sid, turn} -> stalled?(turn, now) end)
  end

  # A turn waiting on the user is quiet by design; only the slow check applies.
  defp stalled?(turn, now) do
    if awaiting?(turn),
      do: now - Map.get(turn, :awaiting_since, now) > @awaiting_stall_ms,
      else: now - Map.get(turn, :last_event_at, turn.started_at) > @turn_stall_ms
  end

  defp retrying_turn?(state) do
    now = System.monotonic_time(:millisecond)
    Enum.any?(state.turns, fn {_sid, turn} -> retrying_too_long?(turn, now) end)
  end

  defp retrying_too_long?(turn, now) do
    case Map.get(turn, :retrying) do
      %{since: since} -> now - since > @retry_give_up_ms
      _ -> false
    end
  end

  @doc false
  def reconcile(state) do
    state.engines
    |> Enum.reduce(state, fn {mod, es}, acc ->
      view = mod.reconcile(ctx(acc), es)

      acc
      |> abort_stuck_turns(mod, view.retrying)
      |> finish_idle_turns(mod, view)
      # prompts raised while we were disconnected (best effort)
      |> replay_prompts(view.permissions)
      |> replay_prompts(view.questions)
    end)
    |> restart_awaiting_clocks()
  end

  # A turn still waiting on the user after a reconcile was just checked: its
  # slow window starts again, so the next check is another window away.
  defp restart_awaiting_clocks(state) do
    now = System.monotonic_time(:millisecond)

    turns =
      Map.new(state.turns, fn {sid, turn} ->
        if awaiting?(turn), do: {sid, Map.put(turn, :awaiting_since, now)}, else: {sid, turn}
      end)

    %{state | turns: turns}
  end

  # Turns we think are running but the engine reports idle: finish them. A turn
  # younger than the grace period may not be marked busy yet, and one waiting on
  # a permission or question prompt is blocked rather than finished — OpenCode
  # can report such a session idle while it still holds the tool call open.
  # While the busy list or either prompt list is unknown, nothing is finished.
  defp finish_idle_turns(state, _mod, %{
         busy: busy,
         permissions: permissions,
         questions: questions
       })
       when busy == :unknown or permissions == :unknown or questions == :unknown,
       do: state

  defp finish_idle_turns(state, mod, %{
         busy: busy_ids,
         permissions: permissions,
         questions: questions
       }) do
    blocked_ids = Enum.map(permissions ++ questions, & &1.session_id)
    now = System.monotonic_time(:millisecond)

    state.turns
    |> Enum.reject(fn {sid, turn} ->
      Engine.for(turn.session) != mod or sid in busy_ids or sid in blocked_ids or
        now - turn.started_at < @reconcile_grace_ms
    end)
    |> Enum.map(&elem(&1, 0))
    |> Enum.reduce(state, fn sid, acc ->
      case Map.get(acc.index, sid) do
        nil ->
          acc

        who ->
          Logger.warning(
            "channel #{acc.channel.name}: finishing orphaned turn #{sid} (engine reports it idle)"
          )

          finish_turn(acc, sid, who, :ok)
      end
    end)
  end

  # Turns the engine reports as retrying a failing model call, and which have
  # been at it too long (retrying since well before now, or quiet for the stall
  # window because the retry notices themselves have spaced out), are ended:
  # the engine is told to abort, the turn closes with the provider's message as
  # its error, and the channel gets a note so nobody waits on an agent that
  # will not answer. A fresh retry is left to the engine, which handles
  # transient failures on its own.
  defp abort_stuck_turns(state, _mod, :unknown), do: state

  defp abort_stuck_turns(state, mod, retrying) do
    now = System.monotonic_time(:millisecond)

    Enum.reduce(retrying, state, fn %{session_id: sid} = retry, acc ->
      with %{} = turn <- Map.get(acc.turns, sid),
           true <- Engine.for(turn.session) == mod,
           true <- retrying_too_long?(turn, now) or stalled?(turn, now),
           %{} = who <- Map.get(acc.index, sid) do
        end_stuck_turn(acc, mod, sid, turn, who, retry)
      else
        _ -> acc
      end
    end)
  end

  defp end_stuck_turn(state, mod, sid, turn, who, retry) do
    reason = stuck_reason(mod, retry)
    agent_name = agent_name(who.agent_id)
    Logger.warning("channel #{state.channel.name}: ending #{agent_name}'s turn #{sid}: #{reason}")

    {:ok, _} =
      Timeline.record(
        Map.merge(
          %{
            channel_id: state.channel.id,
            agent_id: who.agent_id,
            event_type: "agent_error",
            payload: %{"reason" => reason}
          },
          thread_scope(Map.get(turn, :thread_id))
        )
      )

    {:ok, _} =
      Messages.post_user_note(
        state.channel.id,
        Users.local().id,
        "Ended #{agent_name}'s turn: #{reason}. Mention the agent again to retry."
      )

    abort_turn(state, sid, turn, {:error, reason})
  end

  # Tells the engine to abort the turn and closes it here with `outcome`
  # (`:stopped` for the user's stop, `{:error, reason}` otherwise), without
  # waiting for the engine's report.
  defp abort_turn(state, sid, turn, outcome) do
    {mod, es, state} = engine_of(state, turn.session)

    case mod.abort(ctx(state), es, turn.session) do
      {:ok, _} -> :ok
      {:error, error} -> Logger.warning("abort of #{sid} failed: #{inspect(error)}")
    end

    case Map.get(state.index, sid) do
      # nobody to finish the turn for: what waited on its end goes out here
      nil ->
        Locks.release_turn(turn.session.id, Map.get(turn, :ref))
        state = %{state | turns: Map.delete(state.turns, sid)}
        assistant_status(state, turn.session.agent_id, :idle)

        state
        |> release_deferred(turn.agent_id)
        |> release_addenda(sid, turn)

      who ->
        finish_turn(state, sid, who, outcome)
    end
  end

  defp count(1, noun), do: "1 #{noun}"
  defp count(n, noun), do: "#{n} #{noun}s"

  defp stuck_reason(mod, %{message: message, attempt: attempt}) do
    attempts =
      case attempt do
        n when is_integer(n) and n > 0 -> " after #{n} attempts"
        _ -> ""
      end

    message = if is_binary(message) and message != "", do: ": #{message}", else: ""
    "#{mod.name()} was still retrying#{attempts}#{message}"
  end

  defp agent_name(agent_id) do
    case Agents.get(agent_id) do
      nil -> "the agent"
      agent -> agent.name
    end
  end

  defp replay_prompts(state, :unknown) do
    Logger.debug("prompt reconciliation skipped: the engine did not answer")
    state
  end

  # A prompt the engine still lists is re-recorded (a card resolved or detached
  # here comes back) and marks its turn as awaiting the user again.
  defp replay_prompts(state, events) do
    Enum.reduce(events, state, fn %Event{session_id: sid} = event, acc ->
      case Map.get(acc.index, sid) do
        nil -> acc
        who -> handle_execution(event, who, acc)
      end
    end)
  end

  # The session's turn is over: nothing waits on its cards any more. They stay
  # answerable; an answer now reaches the agent as a new message.
  defp detach_prompts(session) do
    Enum.each(QuestionRequests.waiting_for_session(session.id), &QuestionRequests.detach/1)
    Enum.each(PermissionRequests.waiting_for_session(session.id), &PermissionRequests.detach/1)
  end

  # -- Waking agents ----------------------------------------------------------

  # -- Chatter budget ---------------------------------------------------------
  #
  # Agents waking agents is what keeps a conversation alive, and also what
  # could keep it running unattended. Each turn started since the user's last
  # action counts; past the limit, wakeups are held and the channel says so.

  # While paused, wakes are held, except one whose team mention (or @here) is
  # already paid for: it neither counts nor pauses, so it waits its turn as
  # usual. Otherwise the rest of a user's @here, still in line when the
  # members' answers spend the budget, would never start.
  #
  # `behind_line: true` is for wakes released when a turn ends, before the
  # next in line starts: with turns serialized they join the end of the line
  # rather than start ahead of it.
  defp wake_within_budget(state, target, text, opts \\ [])

  defp wake_within_budget(%{paused: held} = state, target, text, opts) when is_list(held) do
    cond do
      charged?(state, text) or user_requested?(text) -> wake_unheld(state, target, text, opts)
      wake = unhold_tick(text) -> %{state | paused: put_once(held, target, wake)}
      true -> state
    end
  end

  defp wake_within_budget(state, target, text, opts), do: wake_unheld(state, target, text, opts)

  defp wake_unheld(state, target, text, opts) do
    limit = chatter_limit()

    cond do
      # A lock grant that passed on while its wake waited (the lease, a Force
      # release) has nothing left to hand over, and costs no turn.
      stale_grant?(state, target, text) ->
        state

      # Its engine is paused at a limit and it has no usable fallback: the
      # wake is dropped, said once per pause, and the Auto nudge after the
      # reset picks it up.
      match?({:wait, _}, route = engine_route(target)) ->
        note_waiting(state, target_agent_id(target), elem(route, 1), :dropped)

      # The channel has spent its limit: drop the wake and say so once per limit.
      # Raising the limit and posting again wakes agents.
      over_spend_limit?(state) ->
        note_spend_limit(state)

      # The user's message for an agent at work here goes into that turn: it
      # starts no turn, so it neither waits in line nor counts as one.
      steerable?(state, target, text) ->
        steer(state, target, text)

      true ->
        wake_or_queue(state, target, Map.delete(text, :steer?), limit, opts)
    end
  end

  defp wake_or_queue(state, target, text, limit, opts \\ []) do
    cond do
      is_integer(limit) and state.chatter >= limit and not counted?(text) and
        not charged?(state, text) and not user_requested?(text) ->
        pause(state, limit, [{target, text}])

      # Already in line (a delegation waiting for its delegate, then a message
      # about it): merged into that entry, which keeps its place and its task.
      List.keymember?(state.waiting, target, 0) ->
        enqueue_waiting(state, target, text)

      # One turn at a time: agents woken while another works wait their turn,
      # in order. They are counted against the budget when they actually start.
      # A turn waiting on the user does not count: it is not working.
      # A wake released as a turn ends waits behind those already in line, so
      # two agents answering each other cannot keep the rest from their turn.
      Canopy.Settings.serialize_turns?() and
          (running_turns(state) > 0 or (opts[:behind_line] == true and state.waiting != [])) ->
        enqueue_waiting(state, target, text)

      true ->
        state |> charge(text) |> do_wake(target, Map.delete(text, :counted?))
    end
  end

  # Each turn that starts counts once, except a wake already counted when it
  # queued, and the second and later wakes of one team mention: the mention
  # as a whole is one turn (its wakes share a `:charge` key from the router).
  defp charge(state, text) do
    cond do
      user_requested?(text) ->
        state

      counted?(text) ->
        state

      charged?(state, text) ->
        state

      key = Map.get(text, :charge) ->
        %{state | chatter: state.chatter + 1, charged: MapSet.put(state.charged, key)}

      true ->
        %{state | chatter: state.chatter + 1}
    end
  end

  # What the user asked for in person (a check-in, and any wake merged into
  # it): never held, never counted, never pauses the channel. On the wake, so
  # the resets of `charged` (a reply, Continue, a reset wake) cannot clear it.
  defp user_requested?(wake), do: Map.get(wake, :user_requested?, false) == true

  # A team mention already paid for: its other wakes neither count nor pause.
  defp charged?(state, text) do
    case Map.get(text, :charge) do
      nil -> false
      key -> MapSet.member?(state.charged, key)
    end
  end

  # Read fresh: the user changes the limit while the server runs.
  defp over_spend_limit?(state) do
    case Channels.spend_limit(state.channel.id) do
      limit when is_number(limit) -> Costs.channel_total(state.channel.id) >= limit
      _ -> false
    end
  end

  defp note_spend_limit(state) do
    limit = Channels.spend_limit(state.channel.id)

    if state.limit_noted == limit do
      state
    else
      spend = Costs.channel_spend(state.channel.id)

      {:ok, _} =
        Timeline.record(%{
          channel_id: state.channel.id,
          event_type: "spend_limit_reached",
          ref_id: state.channel.id,
          # `estimated`: the part of `spent` that is an estimate (Codex), for the ≈
          payload: %{"limit" => limit, "spent" => spend.cost, "estimated" => spend.estimated}
        })

      %{state | limit_noted: limit}
    end
  end

  # -- Engine pauses ------------------------------------------------------------
  #
  # An engine paused at a usage or billing limit (`Canopy.EnginePauses`):
  # its agents run on their fallback model (`Canopy.Fallback`) or wait. Each
  # (pause, agent, channel) gets one line per state.

  # Where the target agent's next turn goes, or nil for a target that is not
  # an agent.
  defp engine_route(target) do
    case target_agent_id(target) && Agents.get(target_agent_id(target)) do
      nil -> nil
      agent -> Fallback.route(agent)
    end
  end

  # The agent waits for the pause: its row, its Auto nudge, and (once per
  # row) its line: `:dropped` for a wake that arrived while paused, or
  # `{:paused, unavailable}` for the turn that hit the limit.
  defp note_waiting(state, agent_id, %{engine: engine}, line) do
    case EnginePauses.active(engine) do
      nil ->
        state

      pause ->
        {note, row} = EnginePauses.mark(pause, agent_id, state.channel.id, "waiting")
        row = EnginePauses.ensure_nudge(pause, row)

        case line do
          :dropped when note == :note ->
            EnginePauses.record(state.channel.id, agent_id, "engine_wake_dropped", pause, %{})

          :dropped ->
            :ok

          # the turn that hit the limit says so; the first wake dropped after
          # it still gets its own line
          {:paused, unavailable} ->
            EnginePauses.record(state.channel.id, agent_id, "engine_paused", pause, %{
              "fallback_unavailable" => unavailable
            })

            EnginePauses.unnote(row)
        end

        unless agent_busy?(state, agent_id),
          do: broadcast(state, {:agent_status, agent_id, :idle})

        state
    end
  end

  # The agent works on its fallback while its engine is paused: its row and
  # (once per row) the `engine_fallback` line. `hit` is true for the agent
  # whose own turn reported the limit, false for a wake routed around a
  # pause already in place.
  defp note_fallback(state, agent, target, hit?, new_session?) do
    from_engine = Agents.effective_engine(agent)

    case EnginePauses.active(from_engine) do
      nil ->
        state

      pause ->
        case EnginePauses.mark(pause, agent.id, state.channel.id, "fallback") do
          {:note, _row} ->
            EnginePauses.record(state.channel.id, agent.id, "engine_fallback", pause, %{
              "from_engine" => from_engine,
              "from_model" => Agents.effective_model(agent).model_id |> model_ref(agent),
              "to_engine" => target.engine,
              "to_model" => Fallback.model_ref(target),
              "new_session" => new_session?,
              "hit" => hit?
            })

          {:noted, _row} ->
            :ok
        end

        state
    end
  end

  # An OpenCode model id as payloads carry it: provider/model.
  defp model_ref(nil, _agent), do: nil

  defp model_ref(model, agent) do
    case Agents.effective_model(agent) do
      %{model_provider: provider} when is_binary(provider) -> provider <> "/" <> model
      _ -> model
    end
  end

  # A turn reported a limit: its own session's engine pauses (a fallback
  # turn pauses the fallback's engine). The agent then reruns the wake on its
  # fallback, or waits with a nudge; a fallback turn never reruns, and the
  # agent's rows on its own engine's pause flip to waiting. The generic
  # error line is not written.
  defp handle_limit(state, event, who, limit, reason) do
    sid = event.session_id
    turn = Map.fetch!(state.turns, sid)
    engine = turn.session.engine
    {:ok, _pause} = EnginePauses.engage(engine, limit)
    agent = Agents.get(who.agent_id)
    wake = Map.get(turn, :limit_wake)

    {state, rerun} =
      cond do
        is_nil(agent) ->
          {state, nil}

        from = turn.session.fallback_of ->
          :ok = EnginePauses.flip_to_waiting(from, agent.id)

          state =
            case EnginePauses.get(from) do
              nil ->
                state

              entry ->
                label = with %{} = t <- Fallback.resolve(agent), do: Fallback.label(t)
                note_waiting(state, agent.id, entry, {:paused, label})
            end

          {state, nil}

        true ->
          case Fallback.route(agent) do
            # an adopted turn has no wake to run again: the next wake routes
            {:fallback, _target} when is_nil(wake) ->
              {state, nil}

            # noted once the rerun is allowed (send_limit_rerun/5), so a
            # stopped or over-budget channel isn't told the agent carried on
            {:fallback, target} ->
              existing = AgentSessions.get_fallback_root(state.channel.id, agent.id)
              new? = not match?(%{engine: e} when e == target.engine, existing)
              {state, {:limit, engine, limit, {agent, target, new?}}}

            {:wait, entry} ->
              {note_waiting(state, agent.id, entry, {:paused, Fallback.unavailable_label(agent)}),
               nil}

            {:primary, _engine} ->
              {state, nil}
          end
      end

    turn = turn |> Map.put(:limit, limit) |> Map.put(:limit_rerun, rerun)
    state = %{state | turns: Map.put(state.turns, sid, turn)}
    finish_turn(state, sid, who, {:error, reason})
  end

  # An agent already working stays shown as busy; its waiting wake follows
  # when that turn ends.
  defp enqueue_waiting(state, target, text) do
    state = %{state | waiting: put_once(state.waiting, target, text)}
    agent_id = target_agent_id(target)

    if agent_id && not agent_busy?(state, agent_id),
      do: broadcast(state, {:agent_status, agent_id, :queued})

    state
  end

  # After a turn ends: if the channel is free, start the next waiting wake.
  # A target waits in a list at most once: a later wake for one already there
  # is merged into its entry, which keeps its place in line.
  defp put_once(list, target, wake) do
    case List.keyfind(list, target, 0) do
      nil -> list ++ [{target, wake}]
      {_, old} -> List.keyreplace(list, target, 0, {target, merge_wake(old, wake)})
    end
  end

  # Two wakes for the same target become one: the newer message is the one to
  # start from, and the agent reads everything new when it wakes, so the text
  # is the newer wake's plus a line saying it stands for more. A delegation
  # carries its task, so a delegation wake keeps its text and the message
  # follows it; two delegation wakes keep both texts, in order, so no task is
  # lost. A lock grant has no text of its own (it is written when the prompt
  # goes out): it rides along on the other wake, and the lock claims of both
  # are handed over. Attachments from both ride along, and so do the kinds of
  # both (model routing: any part that needs the main model keeps it there).
  defp merge_wake(old, new) do
    attachments =
      (Map.get(old, :attachments, []) ++ Map.get(new, :attachments, []))
      |> Enum.uniq_by(fn {document, _mode} -> document.id end)

    keeps_text? = keeps_text?(old) or keeps_text?(new)

    merged =
      case {Map.get(old, :trigger), Map.get(new, :trigger)} do
        {"lock", _} ->
          new

        {_, "lock"} ->
          old

        # A schedule, a watch, or a playbook wake (a start, an approval, a
        # nudge) carries what it is about in its text, like a delegation: the
        # two texts are kept, in order, and the turn is a channel turn. So
        # does an escalated wake running again on the main model.
        _ when keeps_text? ->
          new
          |> Map.put(:text, scoped_text(old, nil) <> "\n" <> scoped_text(new, nil))
          |> Map.delete(:channel_text)
          |> Map.delete(:playbook_check)
          |> Map.put(:delegation_ids, delegation_ids(old) ++ delegation_ids(new))

        {"delegation", "delegation"} ->
          old
          |> Map.put(:text, old.text <> "\n" <> new.text)
          |> Map.put(:delegation_ids, delegation_ids(old) ++ delegation_ids(new))

        {"delegation", trigger} when trigger != "delegation" ->
          Map.put(old, :text, old.text <> Prompts.delegation_followup(Map.get(new, :message_id)))

        {trigger, "delegation"} when trigger != "delegation" ->
          Map.put(new, :text, new.text <> Prompts.delegation_followup(Map.get(old, :message_id)))

        _ ->
          Map.put(new, :text, scoped_text(new, merged_thread(old, new)) <> @merged_wake_note)
      end

    sources = Enum.uniq(sources(old) ++ sources(new))
    thread_id = merged_thread(old, new)

    # a merge with a decision wake runs as one decision turn, every ask kept;
    # merged with the user's own message it may also reply to that
    triggers = [Map.get(old, :trigger), Map.get(new, :trigger)]

    merged =
      if "assistant" in triggers do
        mention? = "user" in triggers

        merged
        |> Map.put(:trigger, "assistant")
        |> Map.put(:pa_refs, pa_refs(old) ++ pa_refs(new))
        |> Map.put(:pa_reply, mention? or pa_reply?(old) or pa_reply?(new))
        |> Map.update!(:text, &if(mention?, do: &1 <> Prompts.pa_merged_mention(), else: &1))
      else
        merged
      end

    merged
    |> put_charge(Map.get(old, :charge) || Map.get(new, :charge))
    |> Map.put(:kinds, wake_kinds(old) ++ wake_kinds(new))
    |> Map.put(:escalation, escalation?(old) or escalation?(new))
    |> Map.put(:attachments, attachments)
    |> Map.put(:lock_claim_ids, Enum.uniq(lock_claim_ids(old) ++ lock_claim_ids(new)))
    |> Map.put(:sources, sources)
    |> Map.put(:thread_id, thread_id)
    |> scope_merged(thread_id, sources)
    |> put_check_in(old, new)
    |> put_counted(old, new)
  end

  # counted only if both were: a counted tick merged into a delegation report
  # does not make the report free
  defp put_counted(merged, old, new) do
    if counted?(old) and counted?(new),
      do: Map.put(merged, :counted?, true),
      else: Map.delete(merged, :counted?)
  end

  # A check-in merged with another wake: the merged turn is the check-in (its
  # snapshot goes out with it), and like it, the user asked for it.
  defp put_check_in(merged, old, new) do
    merged = Map.delete(merged, :check_in)

    merged =
      case Map.get(old, :check_in) || Map.get(new, :check_in) do
        nil -> merged
        check_in -> Map.put(merged, :check_in, check_in)
      end

    # a scheduled check-in merged into another wake keeps that wake's trigger
    merged =
      case {Map.get(old, :trigger), Map.get(new, :trigger)} do
        {"check_in_scheduled", other} when other != "check_in_scheduled" ->
          Map.put(merged, :trigger, other)

        {other, "check_in_scheduled"} when other != "check_in_scheduled" ->
          Map.put(merged, :trigger, other)

        _ ->
          merged
      end

    if user_requested?(old) or user_requested?(new),
      do: Map.put(merged, :user_requested?, true),
      else: Map.delete(merged, :user_requested?)
  end

  # a decision wake carries its ask in its text, so none is lost in a merge
  defp keeps_text?(wake),
    do:
      Map.get(wake, :trigger) in [
        "assistant",
        "check_in",
        "check_in_scheduled" | @automation_triggers
      ] or
        escalation?(wake)

  defp pa_refs(wake), do: Map.get(wake, :pa_refs, [])
  defp pa_reply?(wake), do: Map.get(wake, :pa_reply, false) == true

  # A merged wake keeps a team mention's (or @here's) charge key from either
  # side: the turn it stands for is the one that mention woke, so it is paid
  # for once with the rest of that mention.
  defp put_charge(wake, nil), do: Map.delete(wake, :charge)
  defp put_charge(wake, key), do: Map.put(wake, :charge, key)

  # A wake a light turn escalated (or failed on), running again on main.
  defp escalation?(wake), do: Map.get(wake, :escalation, false) == true

  # The messages a wake stands for, as `[{message_id, thread_id | nil}]`.
  defp sources(wake), do: Map.get(wake, :sources, [])

  # The text of the newest wake, without its thread's instructions when the
  # merged wakes do not all share that thread.
  defp scoped_text(wake, nil), do: Map.get(wake, :channel_text, wake.text)
  defp scoped_text(wake, _thread_id), do: wake.text

  # A channel turn standing for messages from more than one place (two
  # threads, or a thread and the channel) lists each and where to answer it.
  # Its text is channel-scoped from here on, for any later merge too.
  defp scope_merged(wake, nil, sources) do
    if Enum.any?(sources, fn {_id, thread_id} -> thread_id end) do
      wake
      |> Map.put(:text, wake.text <> Prompts.mixed_scope(sources))
      |> Map.delete(:channel_text)
    else
      wake
    end
  end

  defp scope_merged(wake, _thread_id, _sources), do: wake

  # The thread a merged wake works for: the one both wakes share, or nil (the
  # channel) when they differ. A lock grant has no scope of its own and takes
  # the other wake's.
  defp merged_thread(%{trigger: "lock"}, new), do: Map.get(new, :thread_id)
  defp merged_thread(old, %{trigger: "lock"}), do: Map.get(old, :thread_id)

  defp merged_thread(old, new) do
    case {Map.get(old, :thread_id), Map.get(new, :thread_id)} do
      {thread_id, thread_id} -> thread_id
      _ -> nil
    end
  end

  defp lock_claim_ids(wake), do: Map.get(wake, :lock_claim_ids, [])

  defp start_next_waiting(%{waiting: []} = state), do: state

  defp start_next_waiting(state) do
    if Canopy.Settings.serialize_turns?(),
      do: start_first_waiting(state),
      else: start_free_waiting(state)
  end

  # One turn at a time: the first in line starts once no turn is running
  # (turns waiting on the user do not count). A wake that cannot start (held,
  # dropped, its session failed, or queued on a session that is waiting on the
  # user) leaves the channel free, so the next in line is tried until one runs.
  defp start_first_waiting(state) do
    case {running_turns(state), state.waiting} do
      {0, [{target, text} | rest]} ->
        %{state | waiting: rest}
        |> wake_within_budget(target, text)
        |> start_next_waiting()

      _ ->
        state
    end
  end

  # Turns actually working: a turn blocked on a card is waiting on the user.
  defp running_turns(state),
    do: Enum.count(state.turns, fn {_sid, turn} -> not awaiting?(turn) end)

  # Turns run side by side: every waiting wake goes out, in order; one for an
  # agent still working queues on its session.
  defp start_free_waiting(state) do
    Enum.reduce(state.waiting, %{state | waiting: []}, fn {target, text}, acc ->
      wake_within_budget(acc, target, text)
    end)
  end

  defp waiting_agent_ids(state), do: Enum.map(state.waiting, fn {t, _} -> target_agent_id(t) end)

  defp target_agent_id({:root, agent_id}), do: agent_id

  defp pause(state, limit, held) do
    held =
      held
      |> Enum.map(fn {t, w} -> {t, unhold_tick(w)} end)
      |> Enum.reject(fn {_t, w} -> is_nil(w) end)

    {:ok, _} =
      Messages.post_user_note(
        state.channel.id,
        Users.local().id,
        "Paused after #{limit} agent #{if limit == 1, do: "turn", else: "turns"} without you. Reply to keep going, or press Continue."
      )

    broadcast(state, {:chatter, :paused})
    %{state | paused: held}
  end

  defp resume(%{paused: nil, chatter: 0} = state), do: %{state | charged: MapSet.new()}

  defp resume(state) do
    if is_list(state.paused), do: broadcast(state, {:chatter, :resumed})
    %{state | chatter: 0, charged: MapSet.new(), paused: nil, stopped?: false}
  end

  defp user_action?(%Timeline.Event{
         event_type: "message",
         message: %{agent_id: nil, kind: kind}
       }),
       do: kind != "system"

  defp user_action?(%Timeline.Event{event_type: type, payload: p})
       when type in ["delegation_created", "handoff_requested"],
       do: is_nil(p["from_agent_id"])

  defp user_action?(_event), do: false

  # What a wake is attributed to on the turn summary (the Costs page groups by it).
  # An agent that posts while its own turn is still running may post again
  # before it is done (a heads-up, then the file). Wakes its posts cause wait
  # for the turn to end, so whoever is woken reads everything at once.
  defp posting_agent_mid_turn(
         %Timeline.Event{event_type: "message", message: %{agent_id: agent_id, kind: kind}},
         state
       )
       when is_binary(agent_id) and kind in ["post", "thread_reply"] do
    if agent_busy?(state, agent_id), do: agent_id, else: nil
  end

  defp posting_agent_mid_turn(_event, _state), do: nil

  defp agent_busy?(state, agent_id),
    do: Enum.any?(state.turns, fn {_sid, turn} -> turn.agent_id == agent_id end)

  defp defer_wakes(state, _agent_id, [], _message), do: state

  defp defer_wakes(state, agent_id, wakes, message) do
    entries = Enum.map(wakes, fn {target, wake} -> {target, wake, message} end)
    %{state | deferred: Map.update(state.deferred, agent_id, entries, &(&1 ++ entries))}
  end

  # A delegation an agent makes mid-turn wakes the delegate at once; the
  # agent's posts in that turn wait for it to end (see release_deferred/2).
  defp note_delegation(
         %Timeline.Event{event_type: "delegation_created", ref_id: id, payload: p},
         state
       ) do
    from = p["from_agent_id"]

    if is_binary(from) and p["by"] != "user" and agent_busy?(state, from) do
      entry = {p["to_agent_id"], id}
      %{state | delegated: Map.update(state.delegated, from, [entry], &[entry | &1])}
    else
      state
    end
  end

  defp note_delegation(_event, state), do: state

  # Releases the wakes an agent's posts caused during its turn: one wake per
  # target, built from the last post, carrying every attachment and a note
  # about the earlier posts. A post mentioning an agent it delegated to in
  # that turn (before or after the delegation) starts no turn of its own: the
  # delegation is the wake. While that wake still waits, the post joins it (a
  # line pointing at the message). Once the delegate is at work, the post
  # waits for that turn to end and then wakes it only if the delegation is
  # still open (see hand_to_delegate/4).
  defp release_deferred(state, agent_id, opts \\ []) do
    # the agent's session is compacting: the wakes go out once that ends
    if agent_busy?(state, agent_id) do
      state
    else
      entries = Map.get(state.deferred, agent_id, [])
      delegated = Map.get(state.delegated, agent_id, [])

      state = %{
        state
        | deferred: Map.delete(state.deferred, agent_id),
          delegated: Map.delete(state.delegated, agent_id)
      }

      entries
      |> Enum.group_by(fn {target, _, _} -> target end)
      |> Enum.sort_by(fn {_target, [{_, _, first} | _]} -> first.id end)
      |> Enum.reduce(state, fn {target, group}, acc ->
        case delegations_at_work(acc, target, delegated) do
          [] -> wake_within_budget(acc, target, merge_wakes(group), opts)
          ids -> hand_to_delegate(acc, target, merge_wakes(group), ids)
        end
      end)
    end
  end

  # The delegations the poster made to the target in its turn, when their
  # wake no longer waits anywhere (it has gone out); [] otherwise.
  defp delegations_at_work(state, {:root, to_agent_id}, delegated) do
    ids = for {^to_agent_id, id} <- delegated, do: id

    if Enum.any?(pending_wakes(state, to_agent_id), &carries_any?(&1, ids)),
      do: [],
      else: ids
  end

  # The delegate's turn in flight keeps the wake until it ends (a light turn
  # or a compaction included); with none, the delegate's turn already ended.
  defp hand_to_delegate(state, {:root, agent_id} = target, wake, ids) do
    entry = {target, wake, ids}

    with %{engine_session_id: sid} <- Map.get(state.sessions, agent_id),
         true <- Map.has_key?(state.turns, sid) do
      update_turn(state, sid, &Map.update(&1, :addenda, [entry], fn a -> a ++ [entry] end))
    else
      _ -> deliver_addenda(state, [entry])
    end
  end

  # A turn ended with a delegator's posts kept for it: they wake the agent as
  # the mentions they were, unless every delegation a post was about is done
  # (the delegate read the channel when it reported). A compaction or re-run
  # still working the session keeps them until it ends; a stopped channel
  # drops them.
  defp release_addenda(%{stopped?: true} = state, _sid, _turn), do: state

  defp release_addenda(state, sid, turn) do
    case Map.get(turn, :addenda, []) do
      [] ->
        state

      addenda ->
        if Map.has_key?(state.turns, sid),
          do:
            update_turn(state, sid, &Map.update(&1, :addenda, addenda, fn a -> a ++ addenda end)),
          else: deliver_addenda(state, addenda)
    end
  end

  # The posts still about an open delegation, one wake per agent.
  defp deliver_addenda(state, addenda) do
    addenda
    |> Enum.filter(fn {_target, _wake, ids} -> Enum.any?(ids, &Delegations.open?/1) end)
    |> Enum.group_by(fn {target, _, _} -> target end, fn {_, wake, _} -> wake end)
    |> Enum.reduce(state, fn {target, wakes}, acc -> deliver_addendum(acc, target, wakes) end)
  end

  # A wake already queued on the agent's session (it drains right after
  # this) takes the posts along, as prompt/4 merges, so they make one turn.
  # One at a time: a delegation wake keeps one message id per merge, so each
  # post keeps its own. With none queued, the posts make one wake.
  defp deliver_addendum(state, {:root, agent_id} = target, [first | rest] = wakes) do
    with %{engine_session_id: sid} <- Map.get(state.sessions, agent_id),
         [queued | more] <- Map.get(state.queues, sid, []) do
      queued = Enum.reduce(wakes, queued, &merge_wake(&2, &1))
      %{state | queues: Map.put(state.queues, sid, [queued | more])}
    else
      _ -> wake_within_budget(state, target, Enum.reduce(rest, first, &merge_wake(&2, &1)))
    end
  end

  defp carries_any?(wake, ids) when is_map(wake),
    do: Enum.any?(delegation_ids(wake), &(&1 in ids))

  defp carries_any?(_wake, _ids), do: false

  # Every wake still waiting for an agent: in line for the channel, held by
  # the chatter budget, or queued on its session.
  defp pending_wakes(state, agent_id) do
    target = {:root, agent_id}

    in_line =
      for {^target, wake} <- state.waiting ++ List.wrap(state.paused), do: wake

    queued =
      case Map.get(state.sessions, agent_id) do
        %{engine_session_id: sid} -> Map.get(state.queues, sid, [])
        _ -> []
      end

    in_line ++ queued
  end

  defp merge_wakes([{_target, wake, _message}]), do: wake

  defp merge_wakes(group) do
    {_, last, _} = List.last(group)
    earlier = group |> Enum.drop(-1) |> Enum.map(fn {_, _, message} -> message end)

    documents =
      group
      |> Enum.flat_map(fn {_, _, message} -> List.wrap(Map.get(message, :documents)) end)
      |> Enum.reject(&(&1 == %Ecto.Association.NotLoaded{}))
      |> Enum.uniq_by(& &1.id)

    plan = Canopy.Documents.prompt_plan(documents)

    threads = group |> Enum.map(fn {_, wake, _} -> Map.get(wake, :thread_id) end) |> Enum.uniq()
    thread_id = if match?([_], threads), do: hd(threads)
    sources = group |> Enum.flat_map(fn {_, wake, _} -> sources(wake) end) |> Enum.uniq()
    text = scoped_text(last, thread_id)

    last
    |> Map.put(:text, text <> Prompts.earlier_posts(earlier, plan))
    |> Map.put(:attachments, plan)
    |> Map.put(:sources, sources)
    |> Map.put(:thread_id, thread_id)
    |> scope_merged(thread_id, sources)
  end

  # The router hands back plain text, or a map with the attachments plan when
  # the message carried files.
  defp wake_message(text, trigger) when is_binary(text), do: %{text: text, trigger: trigger}
  # a decision wake for the personal assistant keeps its own trigger
  defp wake_message(%{trigger: "assistant"} = wake, _trigger), do: wake
  defp wake_message(%{text: _} = wake, trigger), do: Map.put(wake, :trigger, trigger)

  # A message wake remembers its message, so a merge can point at it, and the
  # thread it is in (its root, nil outside a thread), so the turn works there.
  defp put_message_id(wake, %Timeline.Event{event_type: "message", message: %{id: id} = m}) do
    thread_id = Map.get(m, :thread_id)

    wake
    |> Map.put(:message_id, id)
    |> Map.put(:thread_id, thread_id)
    |> Map.put(:sources, [{id, thread_id}])
  end

  defp put_message_id(wake, _event), do: wake

  # A delegation wake remembers its delegation, so the turn it starts is
  # attributed to it and the delegation is marked working when it goes out.
  defp put_delegation(wake, %Timeline.Event{event_type: "delegation_created", ref_id: id}),
    do: Map.put(wake, :delegation_ids, [id])

  defp put_delegation(wake, _event), do: wake

  defp delegation_ids(wake), do: Map.get(wake, :delegation_ids, [])

  # What kind of wake this is, for model routing and the turn summary: from
  # the event, the router's reason for the target, and (agent messages only)
  # whether the message reads as an acknowledgement. A merged wake keeps one
  # `{kind, ack}` per part in `kinds`.
  defp put_wake_kind(wake, event, {:root, agent_id}, ctx) do
    facts =
      case event do
        %Timeline.Event{event_type: "message", message: %{} = message} ->
          ack? =
            is_binary(message.agent_id) and Routing.ack?(Map.get(message, :body)) and
              documents_of(message) == []

          Routing.event_kind(event, Router.reason(message, agent_id, ctx), ack?)

        _ ->
          Routing.event_kind(event, nil, nil)
      end

    wake
    |> Map.merge(facts)
    |> Map.put(:kinds, [{facts.wake_kind, facts.ack == true}])
  end

  defp documents_of(message) do
    case Map.get(message, :documents) do
      docs when is_list(docs) -> docs
      _ -> []
    end
  end

  # A wake Canopy sent on its own account (a schedule, a watch, a playbook, a
  # lock grant) has no event behind it: its kind comes from its trigger.
  defp wake_kinds(wake),
    do: Map.get(wake, :kinds) || [{Routing.kind_for_trigger(Map.get(wake, :trigger)), false}]

  defp trigger_of(%Timeline.Event{event_type: "message", message: %{agent_id: nil}}), do: "user"
  defp trigger_of(%Timeline.Event{event_type: "message"}), do: "agent"
  defp trigger_of(%Timeline.Event{event_type: "delegation_" <> _}), do: "delegation"
  defp trigger_of(%Timeline.Event{event_type: "handoff_" <> _}), do: "handoff"
  defp trigger_of(_event), do: "other"

  # -- Steering ---------------------------------------------------------------
  #
  # A wake marked `steer?` by the router (the user's message sent to
  # interrupt, mentioning the agent) goes into the agent's turn in flight when
  # there is one it can join: the same scope (a thread turn takes messages
  # from its thread, a channel turn from the channel), not a compaction, not
  # already being stopped or interrupted, on an engine that can steer.
  # Anything else wakes as before.

  defp steerable?(state, {:root, agent_id}, %{steer?: true} = wake) do
    with %{} = session <- Map.get(state.sessions, agent_id),
         %{} = turn <- Map.get(state.turns, session.engine_session_id) do
      # a light turn takes no steers: the message waits and runs on main
      turn.trigger != "compact" and Map.get(turn, :profile, :main) != :light and
        not Map.get(turn, :stopped?, false) and
        not Map.get(turn, :interrupted?, false) and
        Map.get(turn, :thread_id) == Map.get(wake, :thread_id) and
        can_steer?(Engine.for(session)) and current_engine?(session)
    else
      _ -> false
    end
  end

  defp steerable?(_state, _target, _wake), do: false

  # A capability check, not an engine branch: `steer/4` is optional.
  defp can_steer?(mod), do: Code.ensure_loaded?(mod) and function_exported?(mod, :steer, 4)

  # A turn blocked on a card holds the message until the card is answered;
  # otherwise it goes to the engine now. One the engine refuses (the turn
  # just ended, an engine too old) wakes the way it would have without
  # steering.
  defp steer(state, {:root, agent_id} = target, wake) do
    wake = Map.delete(wake, :steer?)
    session = Map.fetch!(state.sessions, agent_id)
    sid = session.engine_session_id
    turn = Map.fetch!(state.turns, sid)

    entry = %{
      ref: nil,
      wake: wake,
      message_id: Map.get(wake, :message_id),
      confirms: false,
      held?: false,
      at: System.system_time(:millisecond)
    }

    if awaiting?(turn) do
      add_steer(state, sid, %{entry | held?: true})
    else
      case deliver_steer(state, session, entry) do
        {:ok, entry, state} ->
          add_steer(state, sid, entry)

        # the turn just ended, or an engine too old to steer: expected
        {:error, reason, state} when reason in [:not_running, :unsupported] ->
          wake_or_queue(state, target, wake, chatter_limit())

        {:error, reason, state} ->
          Logger.warning(
            "channel #{state.channel.name}: could not steer #{agent_name(agent_id)}'s turn: #{inspect(reason)}"
          )

          wake_or_queue(state, target, wake, chatter_limit())
      end
    end
  end

  # The engine gets the wake's text behind a preface saying it arrived
  # mid-turn; attachments ride along as in a prompt.
  defp deliver_steer(state, session, entry) do
    {mod, es, state} = engine_of(state, session)
    plan = materialize_attachments(state, Map.get(entry.wake, :attachments, []))
    ref = Ecto.UUID.generate()
    agent = Agents.get!(session.agent_id)

    {memory, state} = memory_blocks(state, session, agent)

    message = %{
      text: Prompts.steer_preface() <> entry.wake.text,
      system: Prompts.system(agent, state.channel, state.repository, Repositories.list(), memory),
      attachments: plan,
      ref: ref
    }

    case mod.steer(ctx(state), es, session, message) do
      {:ok, %{confirms: confirms}} ->
        {:ok, %{entry | ref: ref, confirms: confirms == true, held?: false}, state}

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp add_steer(state, sid, entry) do
    state = update_turn(state, sid, &Map.update(&1, :steers, [entry], fn s -> s ++ [entry] end))
    turn = Map.fetch!(state.turns, sid)
    record_interrupted(state, turn, entry, "next_step")
    broadcast(state, {:steer, turn.agent_id, steer_info(turn)})
    state
  end

  # The card the turn was blocked on is answered: the messages it held go to
  # the engine now. One the engine refuses stays held and goes out again when
  # the turn ends.
  defp deliver_held(state, sid) do
    with %{steers: steers, session: session} <- Map.get(state.turns, sid),
         true <- Enum.any?(steers, & &1.held?) do
      {steers, state} =
        Enum.map_reduce(steers, state, fn
          %{held?: true} = entry, acc ->
            case deliver_steer(acc, session, entry) do
              {:ok, entry, acc} ->
                {entry, acc}

              {:error, reason, acc} ->
                Logger.info(
                  "channel #{acc.channel.name}: a held message stays queued: #{inspect(reason)}"
                )

                {entry, acc}
            end

          entry, acc ->
            {entry, acc}
        end)

      state = update_turn(state, sid, &Map.put(&1, :steers, steers))
      turn = Map.fetch!(state.turns, sid)
      broadcast(state, {:steer, turn.agent_id, steer_info(turn)})
      state
    else
      _ -> state
    end
  end

  # What the live card shows: how many messages went into the turn, how many
  # wait for a card to be answered, and the newest.
  defp steer_info(turn) do
    steers = Map.get(turn, :steers, [])

    %{
      pending: length(steers),
      held: Enum.count(steers, & &1.held?),
      message_id: steers |> List.last() |> then(&(&1 && &1.message_id)),
      # each steered message still waiting to be read, and whether a card holds it
      queued: for(%{message_id: id} = s <- steers, is_binary(id), into: %{}, do: {id, s.held?})
    }
  end

  # `mode`: "next_step" when a message went into the turn (or waits for its
  # card), "now" for Interrupt now. `tool` is the call running at that moment.
  defp record_interrupted(state, turn, entry, mode) do
    tool =
      case Activity.current(Map.get(state.telemetry, turn.agent_id) || Activity.new()) do
        %{label: label} -> label
        _ -> nil
      end

    {:ok, _} =
      Timeline.record(
        Map.merge(
          %{
            channel_id: state.channel.id,
            agent_id: turn.agent_id,
            event_type: "agent_interrupted",
            ref_id: turn.session.id,
            payload: %{
              "message_id" => entry && entry.message_id,
              "mode" => mode,
              "tool" => tool,
              "held" => (entry && entry.held?) == true
            }
          },
          thread_scope(Map.get(turn, :thread_id))
        )
      )
  end

  # The turn ended. Every message it held, every one it never read (the
  # engine's `:prompts_unconsumed`), or all of them when it was interrupted,
  # go to the front of the session's queue, merged in order, with a line
  # saying the last turn may not have read them: the next turn starts from
  # them. Nothing goes out again once the user stopped the channel.
  defp redeliver_steers(%{stopped?: true} = state, _turn, _outcome), do: state

  defp redeliver_steers(state, turn, outcome) do
    unconsumed = Map.get(turn, :unconsumed, MapSet.new())

    wakes =
      for entry <- Map.get(turn, :steers, []),
          outcome == :interrupted or entry.held? or MapSet.member?(unconsumed, entry.ref),
          do: redelivery(entry.wake)

    case wakes do
      [] ->
        state

      [first | rest] ->
        wake = Enum.reduce(rest, first, &merge_wake(&2, &1))
        sid = turn.session.engine_session_id

        queue =
          case Map.get(state.queues, sid, []) do
            [] -> [wake]
            [queued | more] -> [merge_wake(wake, queued) | more]
          end

        %{state | queues: Map.put(state.queues, sid, queue)}
    end
  end

  defp redelivery(wake) do
    preface = Prompts.steer_redelivery()

    wake
    |> Map.update!(:text, &(preface <> &1))
    |> then(
      &if &1[:channel_text],
        do: Map.update!(&1, :channel_text, fn t -> preface <> t end),
        else: &1
    )
  end

  # Remembers a turn that ended with steers the engine could not confirm, so
  # a busy report soon after (the steer landed just after the idle) is
  # adopted; any other end forgets it.
  defp note_steered_end(state, sid, turn, :ok) do
    if Enum.any?(Map.get(turn, :steers, []), &(not &1.held? and not &1.confirms)),
      do: %{
        state
        | steered_ends: Map.put(state.steered_ends, sid, System.monotonic_time(:millisecond))
      },
      else: %{state | steered_ends: Map.delete(state.steered_ends, sid)}
  end

  defp note_steered_end(state, sid, _turn, _outcome),
    do: %{state | steered_ends: Map.delete(state.steered_ends, sid)}

  defp adoptable?(state, sid) do
    case Map.get(state.steered_ends, sid) do
      nil ->
        false

      ended_at ->
        not Map.has_key?(state.turns, sid) and
          System.monotonic_time(:millisecond) - ended_at < @adopt_window_ms
    end
  end

  # The engine went busy for a steer that landed after its turn ended: that
  # run becomes a turn here, so its activity, cost and reply land as usual.
  defp adopt_turn(state, sid, who) do
    state = %{state | steered_ends: Map.delete(state.steered_ends, sid)}

    case session_for(state, sid) do
      nil ->
        state

      session ->
        Logger.info(
          "channel #{state.channel.name}: adopting #{agent_name(who.agent_id)}'s run #{sid} started by a late steer"
        )

        begin_turn(state, session, who.agent_id, "user", 0, adopted: true)
    end
  end

  defp do_wake(state, {:root, agent_id}, text) do
    case ensure_root_session(state, agent_id) do
      {:ok, session, state} ->
        prompt(state, session, agent_id, text)

      {:error, {:fallback, reason}, state} ->
        fallback_failed(state, agent_id, reason)

      {:error, reason, state} ->
        record_error(state, agent_id, "could not start session: #{inspect(reason)}")
    end
  end

  defp prompt(state, session, agent_id, text) do
    sid = session.engine_session_id

    if Map.has_key?(state.turns, sid) do
      queue =
        case Map.get(state.queues, sid, []) do
          [] -> [text]
          [old | _] -> [merge_wake(old, text)]
        end

      %{state | queues: Map.put(state.queues, sid, queue)}
    else
      send_prompt(state, session, agent_id, text)
    end
  end

  defp send_prompt(state, session, agent_id, %{playbook_check: check} = wake) do
    if Canopy.Playbooks.Runs.nudge_current?(check) do
      send_prompt(state, session, agent_id, Map.delete(wake, :playbook_check))
    else
      Logger.info(
        "channel #{state.channel.name}: dropped a stall nudge for #{agent_name(agent_id)}: the run moved on"
      )

      unless agent_busy?(state, agent_id),
        do: broadcast(state, {:agent_status, agent_id, :idle})

      state
    end
  end

  defp send_prompt(state, session, agent_id, wake) do
    case lock_grants(state, session, wake) do
      :drop ->
        Logger.info(
          "channel #{state.channel.name}: dropped a lock wake for #{agent_name(agent_id)}: the lock passed on before it could start"
        )

        unless agent_busy?(state, agent_id),
          do: broadcast(state, {:agent_status, agent_id, :idle})

        state

      {lock_text, claim_ids} ->
        send_prompt(state, session, agent_id, wake, lock_text, claim_ids)
    end
  end

  defp send_prompt(state, session, agent_id, wake, locks, claims) do
    # Re-routed as it goes out, so a wake that queued or waited in line
    # before a pause (or a lift) lands where the agent runs now.
    agent = Agents.get!(agent_id)

    case slot(session, agent) do
      {:wait, entry} ->
        note_waiting(state, agent_id, entry, :dropped)

      :reroute ->
        do_wake(state, {:root, agent_id}, wake)

      {:ok, view, nil} ->
        send_prompt(state, session, agent_id, wake, locks, claims, view, nil)

      {:ok, view, target} ->
        # a session never prompted yet is the one this wake starts
        state = note_fallback(state, agent, target, false, is_nil(session.brief_seen_at))
        marker = Fallback.marker_for(target, session.fallback_of)
        send_prompt(state, session, agent_id, wake, locks, claims, view, marker)
    end
  end

  defp send_prompt(
         state,
         session,
         agent_id,
         %{text: text, trigger: trigger} = wake,
         locks,
         claims,
         agent,
         fallback
       ) do
    Canopy.Notes.ensure_workspace(state.repository.path)
    {mod, es, state} = engine_of(state, session)
    es = mod.prepare(ctx(state), es)
    state = put_engine_state(state, mod, es)
    plan = materialize_attachments(state, Map.get(wake, :attachments, []))
    ids = delegation_ids(wake)
    # before the prompt: a quick delegate may report back before it returns
    start_delegations(ids, session)
    {brief_note, state} = brief_note(state, session)
    {memory, state} = memory_blocks(state, session, agent)
    {memory_note, state} = memory_note(state, agent_id, agent, wake, text)
    # decided now, not when the wake queued: on its merged form and the
    # session's cache as it stands
    kinds = wake_kinds(wake)
    {profile, rule} = route(state, session, agent, Map.put(wake, :kinds, kinds))

    prompt = %{
      text:
        check_in_text(state, wake, text)
        |> Prompts.with_memory(memory_note)
        |> Kernel.<>(
          locks <>
            pending_delegations(state, agent_id, ids) <>
            playbook_note(state, agent_id) <> brief_note <> light_note(profile)
        ),
      system: Prompts.system(agent, state.channel, state.repository, Repositories.list(), memory),
      attachments: plan,
      profile: profile,
      # a decision turn of the personal assistant reads, and changes nothing
      restrict: if(trigger == "assistant", do: :read_only)
    }

    case mod.send_prompt(ctx(state), es, session, agent, prompt) do
      {:ok, %{attachments: attachments}} ->
        begin_turn(state, session, agent_id, trigger, attachments,
          delegation_ids: ids,
          lock_claim_ids: claims,
          thread_id: Map.get(wake, :thread_id),
          profile: profile,
          route_rule: rule,
          kinds: kinds,
          wake: wake,
          fallback: fallback,
          view: if(fallback, do: agent)
        )

      {:error, reason} ->
        if fallback,
          do: fallback_failed(state, agent_id, reason),
          else: record_error(state, agent_id, "prompt failed: #{inspect(reason)}")
    end
  end

  # Whether the session is the slot the agent routes to now: `{:ok, agent,
  # nil}` on its own engine, `{:ok, view, target}` on its fallback (the view
  # is the agent as the fallback's adapter sees it), `{:wait, pause}` while
  # it can only wait, `:reroute` for the other slot.
  defp slot(session, agent) do
    case Fallback.route(agent) do
      {:wait, entry} ->
        {:wait, entry}

      {:fallback, %{engine: engine} = target} ->
        if session.fallback_of && session.engine == engine,
          do: {:ok, fallback_view(agent, target), target},
          else: :reroute

      {:primary, _engine} ->
        if is_nil(session.fallback_of), do: {:ok, agent, nil}, else: :reroute
    end
  end

  # The agent as the fallback's adapter sees it: a plain agent on the
  # target's engine and model, at that engine's default effort, unrouted.
  defp fallback_view(agent, target) do
    %{
      agent
      | engine: target.engine,
        model_provider: target.provider,
        model_id: target.model,
        effort: nil,
        routing_enabled: false
    }
  end

  # The fallback could not start (its session or its prompt failed): the
  # agent waits as if it had none, saying which fallback couldn't be used.
  defp fallback_failed(state, agent_id, reason) do
    Logger.warning(
      "channel #{state.channel.name}: #{agent_name(agent_id)}'s fallback failed: #{inspect(reason)}"
    )

    agent = Agents.get!(agent_id)

    case EnginePauses.get(Agents.effective_engine(agent)) do
      nil ->
        record_error(state, agent_id, "fallback failed: #{inspect(reason)}")

      entry ->
        label = with %{} = t <- Fallback.resolve(agent), do: Fallback.label(t)
        note_waiting(state, agent_id, entry, {:paused, label})
    end
  end

  # A check-in's snapshot is built as its prompt goes out, not at the press:
  # one that waited behind a turn sees what that turn did. A wake merged into
  # it (the user's message) follows the snapshot. A snapshot that fails to
  # build does not keep the check-in from going out.
  defp check_in_text(state, %{check_in: check_in}, text) do
    now = System.monotonic_time(:millisecond)
    working = for {_sid, t} <- state.turns, do: {t.agent_id, div(now - t.started_at, 1000)}

    by = Map.get(check_in, :by, :user)
    every = Map.get(check_in, :every)

    snapshot =
      try do
        cs = Canopy.CheckIn.Cadence.check_state(state.channel.id)

        snapshot =
          Canopy.CheckIn.Snapshot.build(state.channel.id,
            since: check_in.since,
            working: working,
            held: Map.get(check_in, :held, []),
            live: live_states(state),
            stuck_reported: cs && cs["stuck_reported"],
            by: by,
            every: every
          )

        # what this check-in saw, for the next tick (read above, before this)
        if cs do
          Canopy.CheckIn.Cadence.note_checked(state.channel.id, %{
            "seen_event_id" => Canopy.CheckIn.last_event_id(state.channel.id),
            "roll_call" => Canopy.CheckIn.RollCall.fingerprint(snapshot.roll_call)
          })
        end

        Prompts.check_in(snapshot)
      rescue
        e ->
          Logger.error("check-in snapshot failed: #{Exception.message(e)}")
          forget_prompt_roll_call(state.channel.id)
          Prompts.check_in_unavailable(by, every)
      end

    case String.trim_leading(text) do
      "" -> snapshot
      rest -> snapshot <> "\n" <> rest
    end
  end

  defp check_in_text(_state, _wake, text), do: text

  # A prompt with no roll call reported nobody: its turn end must not read
  # the previous turn's roll call as this prompt's.
  defp forget_prompt_roll_call(channel_id) do
    if Canopy.CheckIn.Cadence.check_state(channel_id),
      do: Canopy.CheckIn.Cadence.note_checked(channel_id, %{"roll_call" => []})
  rescue
    e -> Logger.error("check-in state not cleared: #{Exception.message(e)}")
  end

  # Model routing: the profile the wake runs on. An agent with routing off
  # (the default) runs every wake on main, without a look at anything else.
  defp route(_state, _session, %{routing_enabled: enabled}, _wake) when enabled != true,
    do: {:main, "off"}

  defp route(state, session, agent, wake) do
    Routing.route(wake, %{
      enabled?: true,
      light?: Agents.effective_profile(agent, :light) != nil,
      paused: Agents.paused_kinds(agent.id),
      cache: Map.get(state.routing_cache, session.engine_session_id, %{}),
      now: System.monotonic_time(:millisecond),
      ttl: Routing.cache_ttl_ms()
    })
  end

  defp light_note(:light), do: Prompts.light_note()
  defp light_note(_main), do: ""

  # The delegations a wake carries are worked on in the delegate's session from
  # now on; one already working (or finished) is left as it is.
  defp start_delegations(ids, session) do
    Enum.each(ids, fn id ->
      case Delegations.get(id) do
        %{status: "requested"} = delegation ->
          {:ok, _} = Delegations.start(delegation, session.id)

        _ ->
          :ok
      end
    end)
  end

  # Every prompt reminds the agent of the delegations it still has open in
  # the channel, read when the prompt goes out so a wake that waited is
  # current; the ones this wake hands over are already spelled out in it.
  defp pending_delegations(state, agent_id, except) do
    pending =
      state.channel.id
      |> Delegations.list_pending_for(agent_id)
      |> Enum.reject(&(&1.id in except))
      |> Enum.map(fn d ->
        from = if d.from_agent, do: "@" <> d.from_agent.name, else: Users.local().display_name
        %{id: d.id, description: d.description, from: from}
      end)

    Prompts.pending_delegations(state.channel.name, pending)
  end

  # A session that had a turn before the brief last changed is told so, once:
  # its history follows the old brief, and its instructions moved under it. A
  # fresh session (nothing seen yet) gets the brief in its first system text
  # and no note. The stamp is written only when it is missing or stale.
  defp brief_note(state, session) do
    seen = session.brief_seen_at
    changed = state.channel.brief_updated_at

    cond do
      is_nil(seen) ->
        {"", put_session(state, AgentSessions.mark_brief_seen(session))}

      changed && DateTime.after?(changed, seen) ->
        by = brief_editor(state.channel.brief_updated_by)

        {Prompts.brief_changed(by), put_session(state, AgentSessions.mark_brief_seen(session))}

      true ->
        {"", state}
    end
  end

  # The memory blocks of the session's system prompt: with the vault on,
  # rendered once and stored with the session, then reused byte for byte, so
  # notes written meanwhile never cost the prompt cache. A new, reset or
  # compacted session, or one the engine replaced, renders afresh. With it
  # off, nil: the prompt carries the memory document and NOTES.md as read now.
  defp memory_blocks(state, session, agent) do
    if Canopy.Vault.enabled?(), do: vault_blocks(state, session, agent), else: {nil, state}
  end

  defp vault_blocks(state, session, agent) do
    # the state's copy: an earlier note this prompt (the brief's) may have
    # updated the session, and storing a stale one would undo it
    session =
      case Map.get(state.sessions, session.agent_id) do
        %{id: id} = current when id == session.id -> current
        _ -> session
      end

    case session.memory_prompt do
      %{"sid" => sid} = blocks when sid == session.engine_session_id ->
        {blocks, state}

      _ ->
        blocks =
          try do
            Canopy.Vault.Prompt.blocks(
              %{id: session.agent_id, name: agent.name},
              state.repository
            )
          rescue
            e ->
              Logger.error("memory blocks failed: #{Exception.message(e)}")
              %{"memory" => "", "notes" => ""}
          end

        session = AgentSessions.put_memory_prompt(session, blocks)
        {session.memory_prompt, put_session(state, session)}
    end
  end

  # What changed in the agent's notes since its last turn (written by
  # others), and notes that look relevant to the wake. Read as the prompt
  # goes out; the moment is taken before the query, so a note written while
  # it runs shows next time. Best effort.
  defp memory_note(state, agent_id, agent, wake, text) do
    if Canopy.Vault.enabled?(),
      do: vault_note(state, agent_id, agent, wake, text),
      else: {"", state}
  end

  defp vault_note(state, agent_id, agent, wake, text) do
    session = Map.fetch!(state.sessions, agent_id)

    try do
      t0 = DateTime.utc_now()
      seen = session.memory_seen_at || t0
      me = %{id: agent_id, name: agent.name}
      {delta, ids} = Canopy.Vault.Prompt.changed(me, state.repository, seen)
      session = AgentSessions.mark_memory_seen(session, t0)

      recall =
        if Map.get(wake, :trigger) == "assistant",
          do: "",
          else:
            Canopy.Vault.Prompt.recall(me, state.repository, recall_text(text),
              exclude: ids,
              session_id: session.id
            )

      note = [delta, recall] |> Enum.reject(&(&1 == "")) |> Enum.join("\n")
      {note, put_session(state, session)}
    rescue
      e ->
        Logger.error("memory note failed: #{Exception.message(e)}")
        {"", state}
    end
  end

  # What recall searches for: the message text when the wake carries it,
  # else the wake itself.
  defp recall_text(text) do
    case String.split(text, "Message text:\n", parts: 2) do
      [_, body] -> body
      [whole] -> whole
    end
    |> String.slice(0, 1_000)
  end

  defp brief_editor("user"), do: "the user"

  defp brief_editor(agent_id) do
    case Agents.get(agent_id) do
      %{name: name} -> "@" <> name
      nil -> "an agent"
    end
  end

  defp put_session(state, session),
    do: %{state | sessions: Map.put(state.sessions, session.agent_id, session)}

  # The coordinator of the channel's playbook run is told where it stands on
  # every prompt, read when the prompt goes out, so the run survives
  # compaction; nobody else is.
  defp playbook_note(state, agent_id) do
    Canopy.Playbooks.Runs.prompt_note(state.channel.id, agent_id) || ""
  end

  # A wake for a lock the session was granted from the line hands it over,
  # read when the prompt goes out: a claim that passed on meanwhile (the
  # lease, a Force release, used and released by an earlier turn) is left
  # out, and a wake that was only the grant is dropped when nothing is left.
  # Returns the text to add and the claims the turn takes over.
  defp lock_grants(state, session, wake) do
    case lock_claim_ids(wake) do
      [] ->
        {"", []}

      ids ->
        lock? = Map.get(wake, :trigger) == "lock"

        case Locks.pending_grants(root_ids(state, session), ids) do
          [] when lock? ->
            :drop

          [] ->
            {"", []}

          claims ->
            # granted to the agent's other root (before a reroute): this one takes it
            :ok = Locks.move_grants(claims, session.id)
            {Prompts.lock_granted(claims, standalone?: lock?), Enum.map(claims, & &1.id)}
        end
    end
  end

  # The agent's root sessions in the channel, its own and its fallback: a
  # lock claim queued on one is the agent's, whichever the wake runs on.
  defp root_ids(state, %{agent_id: agent_id} = session) do
    ids = state.channel.id |> AgentSessions.list_roots(agent_id) |> Enum.map(& &1.id)
    Enum.uniq([session.id | ids])
  end

  # The engine accepted a prompt: the session is busy until it reports done.
  # Options: `delegation_ids`, the delegations the wake handed over;
  # `lock_claim_ids`, the granted locks the turn now owns; `thread_id`, the
  # thread the turn works for (nil: the channel); `adopted`, a run the engine
  # started on its own for a late steer; model routing's `profile` (default
  # `:main`), `route_rule`, `kinds`, and `wake` (kept so an escalation can
  # run it again).
  defp begin_turn(state, session, agent_id, trigger, attachments, opts \\ []) do
    delegation_ids = Keyword.get(opts, :delegation_ids, [])
    profile = Keyword.get(opts, :profile, :main)
    wake = Keyword.get(opts, :wake)
    lock_claim_ids = Keyword.get(opts, :lock_claim_ids, [])
    adopted? = Keyword.get(opts, :adopted, false)
    thread_id = Keyword.get(opts, :thread_id)
    ref = Canopy.ID.generate("turn")
    :ok = Locks.stamp_turn(session.id, lock_claim_ids, ref)
    # a coordinator at work is playbook activity; the turn a stall nudge
    # starts is not, or every nudge would clear itself, and neither is a
    # check-in (a status that only says "moving" must not hide a stall)
    if trigger not in ["playbook_nudge", "check_in", "check_in_scheduled"],
      do: Canopy.Playbooks.Runs.note_coordinator_turn(state.channel.id, agent_id)

    {:ok, _} = AgentSessions.set_status(session, "busy")
    broadcast(state, {:agent_status, agent_id, :busy})
    assistant_status(state, agent_id, :working)
    broadcast_turn_thread(state, agent_id, thread_id)

    {:ok, _} =
      Timeline.record(
        Map.merge(
          %{
            channel_id: state.channel.id,
            agent_id: agent_id,
            event_type: "agent_started",
            ref_id: session.id,
            payload: %{
              "engine_session_id" => session.engine_session_id,
              "engine" => session.engine,
              "directory" => state.repository.path,
              "thread_id" => thread_id
            }
          },
          thread_scope(thread_id)
        )
      )

    turn = %{
      # owns the lock claims taken or handed over during the turn
      ref: ref,
      agent_id: agent_id,
      session: session,
      started_at: System.monotonic_time(:millisecond),
      # bumped by every engine event for this session; the watchdog uses
      # it to tell a working turn from one nothing will ever finish
      last_event_at: System.monotonic_time(:millisecond),
      texts: [],
      tools: 0,
      files: MapSet.new(),
      cost: 0.0,
      # some of `cost` is an estimate (Codex: tokens at list prices)
      cost_estimated?: false,
      passed: nil,
      # set once the agent posts through Canopy tools during this turn
      posted?: false,
      # %{since, message, attempt} while the engine is retrying a failing
      # model call; cleared when the call goes through
      retrying: nil,
      # context of the largest model call (input + cached input tokens)
      context: 0,
      # model calls, and their tokens summed
      steps: 0,
      tokens: %{},
      trigger: trigger,
      # the thread the turn works for, nil for the channel
      thread_id: thread_id,
      delegation_ids: delegation_ids,
      # documents sent along in the prompt; they stay in the session's context
      attachments: attachments,
      # the messages the agent posted during the turn (its fallback reply too)
      message_ids: [],
      # messages the user steered into the turn (see steer/3), in order
      steers: [],
      # [{target, wake, delegation_ids}]: a delegator's posts that mentioned
      # this agent while it worked (see hand_to_delegate/4), for when it ends
      addenda: [],
      # the engine message ids of the turn's first and last model calls, so
      # the transcript can find the turn ({first, last}, nil before any)
      engine_message_ids: nil,
      adopted?: adopted?,
      # model routing: the profile the turn runs on and why, the wake's kinds,
      # the wake itself on a light turn (an escalation runs it again), and
      # whether the session ran on the other profile last time
      profile: profile,
      route_rule: Keyword.get(opts, :route_rule),
      kinds: Keyword.get(opts, :kinds) || [{Routing.kind_for_trigger(trigger), false}],
      wake: if(profile == :light, do: wake),
      # the wake, kept so a turn that hits a usage limit can rerun it on the
      # agent's fallback (handle_limit/5)
      limit_wake: if(wake && !Map.get(wake, :limit_rerun), do: wake),
      # on the agent's fallback: the marker its messages carry, and the agent
      # as the fallback's adapter saw it
      fallback: Keyword.get(opts, :fallback),
      view: Keyword.get(opts, :view),
      wake_facts: wake && Map.take(wake, [:wake_reason, :ack]),
      # the personal assistant's decision turn: the asks it may decide, and
      # whether it also answers the user's own message (a merged mention)
      pa_refs: wake && Map.get(wake, :pa_refs),
      pa_reply?: wake != nil and Map.get(wake, :pa_reply, false) == true,
      fallback?: wake != nil and Map.get(wake, :fallback, false) == true,
      # the turn a check-in started (or was merged into): pending until it ends
      check_in?: is_map(wake) and Map.has_key?(wake, :check_in),
      model_switch?:
        match?(
          %{profile: p} when p != profile,
          Map.get(state.routing_cache, session.engine_session_id)
        )
    }

    {model, _source} = turn_model(agent_id, profile, Keyword.get(opts, :view))

    card =
      Map.put(Activity.new(System.system_time(:millisecond)), :model, card_model(model, profile))

    %{
      state
      | turns: Map.put(state.turns, session.engine_session_id, turn),
        telemetry: Map.put(state.telemetry, agent_id, card)
    }
    |> open_run(trigger)
  end

  # Every attachment is materialised under the repository's .canopy/files/ so
  # the agent can read it; the plan then tells the engine which ones ride along.
  defp materialize_attachments(state, plan) do
    Enum.each(plan, fn {document, _mode} ->
      case Canopy.Documents.materialize(document, state.repository.path) do
        {:ok, _path} ->
          :ok

        {:error, reason} ->
          Logger.warning("could not materialise #{document.id}: #{inspect(reason)}")
      end
    end)

    plan
  end

  # -- Quiet ------------------------------------------------------------------

  # Every turn that starts joins the run in progress, or opens one, and moves
  # its ref on, so a quiet check scheduled before it lapses. A compaction
  # only keeps an open run going: on its own it is not work anyone asked for.
  defp open_run(%{run: nil} = state, "compact"), do: state

  defp open_run(%{run: nil} = state, trigger) do
    run = %{
      id: Canopy.ID.generate("run"),
      ref: make_ref(),
      started_at: System.monotonic_time(:millisecond),
      agent_ids: MapSet.new(),
      turns: 0,
      errors: 0,
      trigger: trigger
    }

    %{state | run: run}
  end

  defp open_run(%{run: run} = state, trigger) do
    trigger = if trigger == "user", do: "user", else: run.trigger
    %{state | run: %{run | ref: make_ref(), trigger: trigger}}
  end

  # A finished turn counts toward its run (a compaction does not). The user's
  # Stop, or their abort of the last turn, ends the run unreported: they were
  # there. Otherwise, once nothing is in flight or waiting, a check follows.
  defp note_run_turn(%{run: nil} = state, _turn, _outcome), do: state

  defp note_run_turn(%{run: run} = state, turn, outcome) do
    run =
      if turn.trigger == "compact",
        do: run,
        else: %{
          run
          | agent_ids: MapSet.put(run.agent_ids, turn.agent_id),
            turns: run.turns + 1,
            errors: run.errors + if(match?({:error, _}, outcome), do: 1, else: 0)
        }

    state = %{state | run: run}

    if state.stopped? or (outcome == :stopped and idle?(state)),
      do: %{state | run: nil},
      else: schedule_quiet(state)
  end

  defp schedule_quiet(%{run: %{ref: ref}} = state) do
    if idle?(state), do: Process.send_after(self(), {:quiet_check, ref}, quiet_delay(state))
    state
  end

  defp schedule_quiet(state), do: state

  # Nothing in flight (a turn blocked on a card is in flight), queued behind a
  # turn, in line for the channel, or deferred until a poster's turn ends.
  # Wakes held by a chatter pause do not count: the run is over until the user
  # says go on, and the signal says it paused.
  defp idle?(state) do
    state.turns == %{} and state.waiting == [] and
      Enum.all?(state.queues, fn {_sid, queue} -> queue == [] end) and
      Enum.all?(state.deferred, fn {_agent_id, entries} -> entries == [] end)
  end

  # A turn that ended with steers the engine could not confirm may be
  # followed by a busy period that is adopted as a turn: wait that out too.
  defp quiet_delay(state) do
    now = System.monotonic_time(:millisecond)

    adopt =
      state.steered_ends
      |> Map.values()
      |> Enum.map(&(&1 + @adopt_window_ms - now))
      |> Enum.max(fn -> 0 end)

    max(Application.get_env(:canopy, :quiet_ms, 3_000), adopt)
  end

  # Still idle and nothing ahead: the run is over. A session waiting for a
  # lock, or a playbook run in progress, keeps it open; their changes check
  # again (`{:locks_changed, _}`, `{:playbook_runs, :changed, _}`).
  defp quiet_check(%{run: run} = state) do
    cond do
      state.stopped? ->
        %{state | run: nil}

      not idle?(state) ->
        state

      Locks.waiting_in_channel?(state.channel.id) or
          Canopy.Playbooks.Runs.live_status(state.channel.id) != nil ->
        state

      true ->
        Canopy.Runtime.broadcast_activity(
          {:channel_quiet, state.channel.id,
           %{
             run_id: run.id,
             agent_ids: MapSet.to_list(run.agent_ids),
             turns: run.turns,
             errors: run.errors,
             duration_ms: System.monotonic_time(:millisecond) - run.started_at,
             paused?: is_list(state.paused),
             trigger: run.trigger
           }}
        )

        %{state | run: nil}
    end
  end

  # -- Locks ------------------------------------------------------------------

  # The lease is a backstop: a pass that fails is tried again on the next tick.
  defp expire_locks(state) do
    Locks.expire(channel_id: state.channel.id, active_session_ids: active_session_ids(state))
    state
  rescue
    e ->
      Logger.warning("channel #{state.channel.name}: lock lease failed: #{Exception.message(e)}")
      state
  end

  # A lock passed to a session of this channel: that session is woken like any
  # other wake (holds, spend limit, chatter budget, serialize_turns; queued
  # behind its own turn when busy). The wake carries only the claim; its text
  # is written when the prompt goes out. A user's claim wakes nobody.
  defp wake_grant(state, %Locks.Claim{session_id: session_id, id: claim_id})
       when is_binary(session_id) do
    session =
      session_for_id(state, session_id) ||
        Enum.find(
          AgentSessions.list_for_channel(state.channel.id),
          &(&1.id == session_id and is_nil(&1.parent_session_id))
        )

    case session do
      nil ->
        state

      session ->
        state
        |> put_root(session)
        |> wake_within_budget(
          {:root, session.agent_id},
          %{text: "", trigger: "lock", lock_claim_ids: [claim_id]}
        )
    end
  end

  defp wake_grant(state, _claim), do: state

  defp stale_grant?(state, target, %{trigger: "lock"} = wake) do
    case Map.get(state.sessions, target_agent_id(target)) do
      nil -> false
      session -> Locks.pending_grants(root_ids(state, session), lock_claim_ids(wake)) == []
    end
  end

  defp stale_grant?(_state, _target, _wake), do: false

  # Sessions that are working, or have a wake on its way (queued behind their
  # turn, or in the channel's line): a lock granted to one of them is about to
  # be used. A wake held by the chatter budget is not on its way; the user is
  # away, and the lease passes such a lock on.
  defp active_session_ids(state) do
    working = Enum.map(state.turns, fn {_sid, turn} -> turn.session.id end)

    queued =
      for {sid, [_ | _]} <- state.queues,
          %{agent_id: agent_id} <- [Map.get(state.index, sid)],
          %{} = session <- [Map.get(state.sessions, agent_id)],
          do: session.id

    waiting =
      for {target, _wake} <- state.waiting,
          %{} = session <- [Map.get(state.sessions, target_agent_id(target))],
          do: session.id

    Enum.uniq(working ++ queued ++ waiting)
  end

  # -- Sessions ---------------------------------------------------------------

  # The agent's root session in this channel, created when it has none. A
  # session belongs to the engine it was created on: when the agent's
  # effective engine changed since (the default engine changed, or the agent
  # switched), the old session is dropped with a timeline line and a fresh
  # one starts on the new engine. Memory and the channel's history carry
  # over, as after a reset.
  #
  # While its engine is paused (`Canopy.Fallback.route/1`), the agent runs
  # in a second root session on its fallback's engine; back on its own
  # engine, that one is dropped quietly. A session with a turn in flight
  # always wins, whatever the route: the wake queues on it, and the queue
  # drains through here (and `send_prompt/6` re-routes it), so an agent
  # never runs two turns at once.
  defp ensure_root_session(state, agent_id) do
    agent = Agents.get!(agent_id)
    current = Map.get(state.sessions, agent_id)

    cond do
      current && Map.has_key?(state.turns, current.engine_session_id) ->
        {:ok, current, put_root(state, current)}

      match?({:fallback, _}, route = Fallback.route(agent)) ->
        ensure_fallback_root(state, agent, elem(route, 1))

      true ->
        ensure_primary_root(state, agent)
    end
  end

  defp ensure_primary_root(state, agent) do
    engine = Agents.effective_engine(agent)
    state = drop_fallback_root(state, agent.id)

    primary =
      case Map.get(state.sessions, agent.id) do
        %AgentSessions.AgentSession{fallback_of: nil} = session -> session
        _ -> AgentSessions.get_root(state.channel.id, agent.id)
      end

    case primary do
      %AgentSessions.AgentSession{engine: ^engine} = session ->
        {:ok, session, put_root(state, session)}

      %AgentSessions.AgentSession{} = session ->
        if Map.has_key?(state.turns, session.engine_session_id) do
          {:ok, session, put_root(state, session)}
        else
          Logger.info(
            "channel #{state.channel.name}: @#{agent.name} moved from #{session.engine} to #{engine}; starting a fresh session"
          )

          create_root_session(state, agent, engine, session)
        end

      nil ->
        create_root_session(state, agent, engine, nil)
    end
  end

  # The fallback root on the target's engine; one left on another engine
  # (the fallback changed) is replaced quietly.
  defp ensure_fallback_root(state, agent, target) do
    from = Agents.effective_engine(agent)

    case AgentSessions.get_fallback_root(state.channel.id, agent.id) do
      %AgentSessions.AgentSession{engine: engine} = session when engine == target.engine ->
        {:ok, session, put_root(state, session)}

      other ->
        state = if other, do: forget_session(state, other), else: state

        case create_root_session(state, fallback_view(agent, target), target.engine, nil,
               fallback_of: from
             ) do
          {:ok, _session, _state} = ok -> ok
          {:error, reason, state} -> {:error, {:fallback, reason}, state}
        end
    end
  end

  # Back on its own engine: the idle fallback root goes, with no line (the
  # `engine_resumed` line already says the agent is back).
  defp drop_fallback_root(state, agent_id) do
    case AgentSessions.get_fallback_root(state.channel.id, agent_id) do
      nil ->
        state

      session ->
        if Map.has_key?(state.turns, session.engine_session_id),
          do: state,
          else: forget_session(state, session)
    end
  end

  defp forget_session(state, session) do
    {:ok, _} = AgentSessions.delete(session)

    sessions =
      case Map.get(state.sessions, session.agent_id) do
        %{id: id} when id == session.id -> Map.delete(state.sessions, session.agent_id)
        _ -> state.sessions
      end

    %{
      state
      | sessions: sessions,
        index: Map.delete(state.index, session.engine_session_id),
        queues: Map.delete(state.queues, session.engine_session_id)
    }
  end

  # Creates the root session on `engine`. One replacing a session of another
  # engine drops it only once the new engine made its session, so a new
  # engine that cannot start one leaves the old row (and the next wake tries
  # again) rather than a line saying it moved. `fallback_of:` makes it a
  # fallback root standing in for that engine.
  defp create_root_session(state, agent, engine, replacing, opts \\ []) do
    title = "##{state.channel.name} · @#{agent.name}"
    {mod, es, state} = engine_of(state, %{engine: engine})

    case mod.create_session(ctx(state), es, agent, title: title) do
      {:ok, attrs} ->
        state = drop_replaced(state, replacing, engine)

        case AgentSessions.create(
               Map.merge(attrs, %{
                 channel_id: state.channel.id,
                 agent_id: agent.id,
                 engine: engine,
                 fallback_of: Keyword.get(opts, :fallback_of)
               })
             ) do
          {:ok, session} -> {:ok, session, put_root(state, session)}
          {:error, reason} -> {:error, reason, state}
        end

      {:error, reason} ->
        {:error, reason, state}
    end
  end

  defp drop_replaced(state, nil, _engine), do: state

  defp drop_replaced(state, session, engine) do
    drop_session(state, session, %{
      "by" => "engine_change",
      "from_engine" => session.engine,
      "to_engine" => engine
    })
  end

  # A session belongs to the engine it was created on; its agent may have
  # moved since (the default engine changed, or its own). A generic check:
  # the runtime compares names, never branches on them.
  defp current_engine?(session) do
    case Agents.get(session.agent_id) do
      nil -> true
      agent -> Agents.effective_engine(agent) == session.engine
    end
  end

  # Drops a root session (a reset, or an engine change): its row goes, a
  # `session_reset` line records why (none for a nil payload: the agent's
  # other root, dropped by the same reset), and the next wake starts fresh.
  # The engine keeps the session itself, enough to read its transcript later.
  defp drop_session(state, session, payload) do
    {:ok, _} = AgentSessions.delete(session)

    if payload, do: record_session_reset(state, session, payload)

    %{
      state
      | sessions: Map.delete(state.sessions, session.agent_id),
        index: Map.delete(state.index, session.engine_session_id),
        queues: Map.delete(state.queues, session.engine_session_id),
        telemetry: Map.delete(state.telemetry, session.agent_id)
    }
  end

  defp record_session_reset(state, session, payload) do
    {:ok, _} =
      Timeline.record(%{
        channel_id: state.channel.id,
        agent_id: session.agent_id,
        event_type: "session_reset",
        ref_id: session.id,
        payload:
          Map.merge(payload, %{
            "engine_session_id" => session.engine_session_id,
            "engine" => session.engine,
            "directory" => state.repository.path
          })
      })
  end

  defp rename_session(state, old, new) do
    if Map.has_key?(state.index, new) do
      state
    else
      :ok = Engine.subscribe_session(new)
      Phoenix.PubSub.unsubscribe(Canopy.PubSub, Engine.session_topic(old))
      rekey = fn map -> rekey(map, old, new) end

      renamed = fn
        # the stored memory blocks are the same conversation's: kept, not re-rendered
        %{engine_session_id: ^old} = s ->
          %{s | engine_session_id: new}
          |> Map.update(:memory_prompt, nil, &AgentSessions.rename_memory_prompt(&1, old, new))

        s ->
          s
      end

      sessions = Map.new(state.sessions, fn {agent_id, s} -> {agent_id, renamed.(s)} end)

      turns =
        state.turns
        |> rekey.()
        |> Map.new(fn {sid, turn} ->
          {sid,
           if(is_map(turn[:session]), do: %{turn | session: renamed.(turn.session)}, else: turn)}
        end)

      %{
        state
        | sessions: sessions,
          index: rekey.(state.index),
          turns: turns,
          queues: rekey.(state.queues),
          steered_ends: rekey.(state.steered_ends),
          routing_cache: rekey.(state.routing_cache),
          auto_approved: rekey.(state.auto_approved)
      }
    end
  end

  defp rekey(map, old, new) do
    case Map.pop(map, old) do
      {nil, map} -> map
      {value, map} -> Map.put(map, new, value)
    end
  end

  defp put_root(state, session) do
    state = subscribe_once(state, session)

    %{
      state
      | sessions: Map.put(state.sessions, session.agent_id, session),
        index: Map.put(state.index, session.engine_session_id, %{agent_id: session.agent_id})
    }
  end

  defp subscribe_once(state, session) do
    {mod, _es, state} = engine_of(state, session)

    unless Map.has_key?(state.index, session.engine_session_id) do
      :ok = mod.subscribe(session)
    end

    state
  end

  # -- Engines ----------------------------------------------------------------

  defp ctx(state), do: %{repository: state.repository, channel: state.channel}

  # Every member's engine is attached up front so event sources are connected
  # before the first prompt; anything else attaches on first use.
  defp attach_engines(state) do
    state.channel
    |> Channels.members()
    |> Enum.reduce(state, fn agent, acc -> ensure_engine(acc, Engine.for(agent)) end)
  end

  defp ensure_engine(state, mod) do
    if Map.has_key?(state.engines, mod),
      do: state,
      else: put_engine_state(state, mod, mod.attach(ctx(state), state.engine_opts))
  end

  # The adapter and its state for an agent or session, attaching it if needed.
  defp engine_of(state, %{engine: _} = agent_or_session) do
    mod = Engine.for(agent_or_session)
    state = ensure_engine(state, mod)
    {mod, Map.fetch!(state.engines, mod), state}
  end

  # A permission or question request belongs to the session it was recorded
  # for; one recorded without a session goes to the channel's only engine.
  defp engine_for_request(state, %{agent_session_id: id}) when is_binary(id) do
    case session_for_id(state, id) do
      nil -> engine_of(state, AgentSessions.get!(id))
      session -> engine_of(state, session)
    end
  end

  defp engine_for_request(state, _request) do
    case Map.keys(state.engines) do
      [mod] -> {mod, Map.fetch!(state.engines, mod), state}
      _ -> engine_of(state, %{engine: "opencode"})
    end
  end

  defp engine_for_session(state, nil), do: engine_for_request(state, %{})
  defp engine_for_session(state, session), do: engine_of(state, session)

  defp put_engine_state(state, mod, es), do: %{state | engines: Map.put(state.engines, mod, es)}

  defp invalidate_engines(state, reason) do
    engines = Map.new(state.engines, fn {mod, es} -> {mod, mod.invalidate(es, reason)} end)
    %{state | engines: engines}
  end

  # -- Execution events -------------------------------------------------------

  @activity_types [
    :tool_started,
    :tool_completed,
    :file_changed,
    :step_completed,
    :patch,
    :diff,
    :text_delta,
    :text_done
  ]

  # An engine keeps emitting for a session after it reports idle (OpenCode's
  # session.diff, late part updates). Activity outside a turn must not reopen
  # the working card, so it is dropped.
  defp handle_execution(%{type: type, session_id: sid}, _who, %{turns: turns} = state)
       when type in @activity_types and not is_map_key(turns, sid),
       do: state

  # session.diff is empty on every capture so far; an empty diff says nothing.
  defp handle_execution(%{type: :diff, data: %{files: []}}, _who, state), do: state

  defp handle_execution(%{type: type} = event, %{agent_id: agent_id}, state)
       when type in [
              :tool_started,
              :tool_completed,
              :file_changed,
              :step_completed,
              :patch,
              :diff
            ] do
    state = fold_activity(state, agent_id, event)

    update_turn(state, event.session_id, fn turn ->
      turn |> note_message_id(event) |> turn_stats(event)
    end)
  end

  # Streamed text goes to the views only; the finished part replaces it.
  defp handle_execution(%{type: :text_delta} = event, %{agent_id: agent_id}, state) do
    broadcast(state, {:telemetry, agent_id, stamp(event)})
    state
  end

  defp handle_execution(
         %{type: :text_done, data: %{text: text}} = event,
         %{agent_id: agent_id},
         state
       ) do
    # kept with the tool rows so the finished card shows the narration in place
    state = fold_activity(state, agent_id, event)
    update_turn(state, event.session_id, fn turn -> %{turn | texts: [text | turn.texts]} end)
  end

  defp handle_execution(%{type: :turn_usage, data: %{cost: cost}} = event, _who, state)
       when is_number(cost) do
    estimated? = Map.get(event.data, :cost_estimated) == true

    update_turn(state, event.session_id, fn turn ->
      turn
      |> Map.put(:cost, turn.cost + cost)
      |> Map.put(:cost_estimated?, Map.get(turn, :cost_estimated?, false) or estimated?)
    end)
  end

  # A permission or question prompt holds the agent's tool call open until
  # someone answers it, so the turn stays in flight, marked as awaiting the
  # user; the card in the feed is the only way to release it. A replayed
  # prompt (the engine still lists it) brings back a card resolved or
  # detached here; one already showing is not announced again. A prompt that cannot be recorded would block with no card,
  # so the engine is told to reject it at once. A prompt the agent's global
  # permission covers gets no card (`auto_approve/4`).
  defp handle_execution(
         %{type: :approval_required, data: %{request: req}} = event,
         %{agent_id: agent_id},
         state
       ) do
    session = session_for(state, event.session_id)

    case auto_approve(state, event, session, req) do
      {:approved, state} -> state
      {:card, state} -> record_permission(state, event, agent_id, session, req)
    end
  end

  defp handle_execution(
         %{type: :approval_resolved, data: %{request_id: rid, reply: reply}},
         _who,
         state
       ) do
    case PermissionRequests.get_by_opencode_id(rid) do
      %{status: "pending"} = request ->
        {:ok, _} = PermissionRequests.resolve(request, reply_atom(reply))
        clear_awaiting(state, request)

      _ ->
        state
    end
  end

  defp handle_execution(
         %{type: :question_required, data: %{request: req}} = event,
         %{agent_id: agent_id},
         state
       ) do
    session = session_for(state, event.session_id)

    attrs = %{
      channel_id: state.channel.id,
      agent_session_id: session && session.id,
      opencode_question_id: req["id"],
      questions: req["questions"] || [],
      tool_call_id: get_in(req, ["tool", "callID"]),
      status: "pending"
    }

    known? = attached?(QuestionRequests.get_by_opencode_id(req["id"] || ""))

    case QuestionRequests.record(attrs, reopen: replay?(event)) do
      {:ok, request} ->
        unless known?, do: broadcast(state, {:telemetry, agent_id, event})
        mark_awaiting(state, event.session_id, request)

      {:error, error} ->
        Logger.warning(
          "channel #{state.channel.name}: could not record question #{inspect(req["id"])}, rejecting it: #{inspect(error)}"
        )

        request = %QuestionRequest{
          opencode_question_id: req["id"],
          questions: req["questions"] || [],
          agent_session: session
        }

        {mod, es, state} = engine_for_session(state, session)
        _ = mod.reply_question(ctx(state), es, request, :rejected)
        state
    end
  end

  defp handle_execution(
         %{type: :question_resolved, data: %{request_id: rid} = data},
         _who,
         state
       ),
       do:
         resolve_question(state, rid, {:answered, normalize_answers(Map.get(data, :answers, []))})

  defp handle_execution(%{type: :question_rejected, data: %{request_id: rid}}, _who, state),
    do: resolve_question(state, rid, :rejected)

  # The engine stopped waiting (Claude Code's question wait ran out, or a
  # prompt's timeout): the agent moves on and the card is detached.
  defp handle_execution(%{type: :question_expired, data: %{request_id: rid}}, _who, state) do
    case QuestionRequests.get_by_opencode_id(rid) do
      %{status: "pending"} = request ->
        {:ok, request} = QuestionRequests.detach(request)
        clear_awaiting(state, request)

      _ ->
        state
    end
  end

  defp handle_execution(%{type: :approval_expired, data: %{request_id: rid}}, _who, state) do
    case PermissionRequests.get_by_opencode_id(rid) do
      %{status: "pending"} = request ->
        {:ok, request} = PermissionRequests.detach(request)
        clear_awaiting(state, request)

      _ ->
        state
    end
  end

  defp handle_execution(
         %{type: :agent_status, data: %{status: :busy}, session_id: sid},
         who,
         state
       ) do
    if adoptable?(state, sid), do: adopt_turn(state, sid, who), else: state
  end

  # Steered messages the turn never read; they go out again when it ends.
  defp handle_execution(%{type: :prompts_unconsumed, data: %{refs: refs}} = event, _who, state) do
    update_turn(state, event.session_id, fn turn ->
      Map.update(turn, :unconsumed, MapSet.new(refs), &MapSet.union(&1, MapSet.new(refs)))
    end)
  end

  # The engine's model call failed and it is backing off before trying again.
  # Remembered on the turn, so the watchdog can tell a long retry loop from
  # one that just started; the first notice fixes when it began, and any other
  # event for the session (the call went through) clears it, in touch_turn/3.
  defp handle_execution(
         %{type: :agent_status, data: %{status: :retry} = data} = event,
         _who,
         state
       ) do
    raw = Map.get(data, :raw, %{})

    update_turn(state, event.session_id, fn turn ->
      since =
        case Map.get(turn, :retrying) do
          %{since: since} -> since
          _ -> System.monotonic_time(:millisecond)
        end

      Map.put(turn, :retrying, %{
        since: since,
        message: raw["message"],
        attempt: raw["attempt"]
      })
    end)
  end

  defp handle_execution(%{type: :agent_completed} = event, who, state),
    do: finish_turn(state, event.session_id, who, :ok)

  # OpenCode can emit session.error several times for one failure (with and
  # without a stack trace). Only the first one, while a turn is in flight, is recorded.
  defp handle_execution(%{type: :agent_error, session_id: sid}, _who, %{turns: turns} = state)
       when not is_map_key(turns, sid),
       do: state

  defp handle_execution(%{type: :agent_error, data: %{error: error}} = event, who, state) do
    turn = state.turns[event.session_id]

    # the engine's report of an abort the user asked for is not an error
    cond do
      Map.get(turn, :stopped?) ->
        finish_turn(state, event.session_id, who, :stopped)

      Map.get(turn, :interrupted?) ->
        finish_turn(state, event.session_id, who, :interrupted)

      true ->
        reason = error_message(error)

        # the adapter's own reading of a limit, else the old wording check
        # (the error's name decides for Codex, whatever its wording)
        case Map.get(event.data, :limit) || EnginePauses.generic_limit(error) ||
               EnginePauses.generic_limit(reason) do
          nil -> record_agent_error(state, event, who, reason)
          limit -> handle_limit(state, event, who, limit, reason)
        end
    end
  end

  # What the session loaded this turn (Claude Code's init), kept for the
  # repository page.
  defp handle_execution(%{type: :mcp_servers, data: %{servers: servers}} = event, _who, state) do
    case session_for(state, event.session_id) do
      nil -> :ok
      session -> AgentSessions.record_mcp_servers(session, servers)
    end

    state
  end

  defp handle_execution(_event, _who, state), do: state

  defp record_agent_error(state, event, who, reason) do
    thread_id = state.turns |> Map.get(event.session_id, %{}) |> Map.get(:thread_id)

    {:ok, _} =
      Timeline.record(
        Map.merge(
          %{
            channel_id: state.channel.id,
            agent_id: who.agent_id,
            event_type: "agent_error",
            payload: %{"reason" => reason}
          },
          thread_scope(thread_id)
        )
      )

    finish_turn(state, event.session_id, who, {:error, reason})
  end

  defp finish_turn(state, sid, who, outcome) do
    case Map.pop(state.turns, sid) do
      {nil, _} ->
        state

      {turn, turns} ->
        state = %{state | turns: turns}
        assistant_status(state, who.agent_id, :idle)

        # the user's Abort or Interrupt now, however the engine reported it
        outcome =
          cond do
            Map.get(turn, :stopped?) -> :stopped
            Map.get(turn, :interrupted?) -> :interrupted
            true -> outcome
          end

        detach_prompts(turn.session)
        # reload: the struct captured at prompt time still says "idle", so a
        # changeset built from it would see no change
        session = AgentSessions.get!(turn.session.id)

        # model routing: a light turn that escalated, or failed, runs its
        # wake again on main (nil for every other turn)
        rerun = light_rerun(turn, outcome)
        # a usage or billing limit (handle_limit/5): the engine paused, and the
        # wake reruns on the fallback or waits for the reset
        limit? = is_map(Map.get(turn, :limit))

        {:ok, _} =
          case outcome do
            # the user stopped it: nothing went wrong, the session is idle
            ok when ok in [:ok, :stopped, :interrupted] ->
              AgentSessions.set_status(session, "idle")

            # the main model takes the wake over, or the engine paused at a
            # limit: not an error left standing
            {:error, _reason} when rerun != nil or limit? ->
              AgentSessions.set_status(session, "idle")

            {:error, reason} ->
              AgentSessions.set_status(session, "error", reason)
          end

        # The summary goes in before the reply so its activity card sits above
        # the message, where the live card was while the agent worked. The
        # reply's id is chosen first, so the summary can name it.
        card =
          (Map.get(state.telemetry, who.agent_id) || Activity.new())
          |> Activity.drop_trailing_text()

        # a wake that runs again on main gets its reply from there
        reply_id =
          if is_nil(rerun) and not limit? and reply_text(turn), do: Canopy.ID.generate("msg")

        message_ids = Enum.reverse(Map.get(turn, :message_ids, [])) ++ List.wrap(reply_id)

        profile = Map.get(turn, :profile, :main)
        {model, model_source} = turn_model(who.agent_id, profile, Map.get(turn, :view))
        thread_id = Map.get(turn, :thread_id)

        # The rows' details go in with the summary, so a view that opens a
        # row as soon as the card arrives finds them.
        summary_attrs = %{
          channel_id: state.channel.id,
          agent_id: who.agent_id,
          event_type: "agent_turn_completed",
          ref_id: session.id,
          thread_id: thread_id,
          in_channel: is_nil(thread_id),
          payload:
            %{
              "tools" => turn.tools,
              "files" => MapSet.to_list(turn.files),
              "cost" => turn.cost,
              # the turn's own cost (Claude Code turns before this recorded
              # the session's running total; the upgrade corrected them)
              "cost_scope" => "turn",
              "duration_ms" => System.monotonic_time(:millisecond) - turn.started_at,
              "outcome" => outcome_label(outcome),
              "model" => model,
              "model_source" => model_source,
              # the delegations the turn was woken for: the first, and all
              "delegation_id" => List.first(Map.get(turn, :delegation_ids, [])),
              "delegation_ids" => Map.get(turn, :delegation_ids, []),
              "activity" => Activity.to_payload(card),
              "activity_meta" => Activity.meta_payload(card),
              # what the turn posted, so a reply can link back to its activity
              "message_ids" => message_ids,
              "passed" => is_binary(turn.passed),
              "note" => turn.passed,
              "trigger" => turn.trigger,
              # a check-in turn (a press or a tick, merged or not): its posts
              # are the pokes the roll call counts
              "check_in" => Map.get(turn, :check_in?, false),
              "thread_id" => thread_id,
              "attachments" => Map.get(turn, :attachments, 0),
              "steps" => turn.steps,
              "context" => turn.context,
              "tokens" => turn.tokens,
              "final_text" => if(turn.posted?, do: final_text(turn)),
              # the messages the user steered into the turn, that reached it
              "interrupted_by" =>
                for(%{held?: false} = s <- Map.get(turn, :steers, []), do: s.message_id),
              # where the turn sits in the engine's own history (the transcript)
              "engine_session_id" => turn.session.engine_session_id,
              "engine_message_ids" => message_ids_payload(Map.get(turn, :engine_message_ids)),
              "engine" => turn.session.engine
            }
            |> then(&if Map.get(turn, :adopted?), do: Map.put(&1, "adopted", true), else: &1)
            |> then(
              &if Map.get(turn, :cost_estimated?),
                do: Map.put(&1, "cost_estimated", true),
                else: &1
            )
            |> Map.merge(routing_payload(turn))
            |> Map.merge(limit_payload(turn))
        }

        {:ok, %{summary: summary}} =
          Ecto.Multi.new()
          |> Timeline.multi_record(:summary, summary_attrs)
          |> Ecto.Multi.run(:details, fn _repo, %{summary: summary} ->
            case Activity.details_payload(card) do
              details when map_size(details) == 0 -> {:ok, nil}
              details -> ActivityDetails.put(summary.id, details)
            end
          end)
          |> Canopy.Repo.transaction()

        Timeline.broadcast(summary)
        note_light_turn(state, turn, who, outcome)
        # checked once the turn's own cost is in
        {rerun, state} = rerun_allowed(state, rerun)
        {limit_rerun, state} = rerun_allowed(state, Map.get(turn, :limit_rerun))

        # The final text is the reply only when the agent said nothing through
        # the tools; after a message_send it is a recap, kept on the card.
        if reply_id, do: post_reply(state, turn, who, reply_id)

        # after the summary and the reply, so this turn's pokes are counted
        if Map.get(turn, :check_in?, false), do: note_check_in_end(state)

        # Whatever the turn held is free now, however it ended; a waiter that
        # gets a lock is woken through {:lock_granted, _}, after this.
        Locks.release_turn(session.id, Map.get(turn, :ref))
        if awaiting?(turn), do: Locks.touch(state.repository.id, session.id)

        status =
          cond do
            rerun || limit_rerun -> :busy
            limit? -> :idle
            true -> status_after_turn(state, who, outcome)
          end

        broadcast(state, {:agent_status, who.agent_id, status})
        broadcast_turn_thread(state, who.agent_id, nil)
        if Map.get(turn, :steers, []) != [], do: broadcast(state, {:steer, who.agent_id, nil})

        state = %{state | telemetry: Map.delete(state.telemetry, who.agent_id)}

        state =
          state
          |> redeliver_steers(turn, outcome)
          |> note_steered_end(sid, turn, outcome)
          |> note_routing_cache(sid, turn)

        state = if outcome == :ok, do: maybe_compact(state, session, turn, who), else: state

        # the re-run goes out before the wakes this turn's posts caused, which
        # then wait for it like for a compaction
        state = send_rerun(state, session, who, turn, rerun)
        state = send_limit_rerun(state, session, who, turn, limit_rerun)

        # the line drains just below: these wakes join its end
        state = release_deferred(state, who.agent_id, behind_line: true)

        # before the queue drains, so only a compaction or the re-run can be
        # working the session and keep them; a wake queued there takes them
        # along instead of following them as a second turn
        state = release_addenda(state, sid, turn)

        state =
          cond do
            state.pending_switch? ->
              state = apply_switch(state)
              if state.pending_switch?, do: state, else: start_next_waiting(state)

            # compaction runs as a turn of its own: the queue drains after it
            Map.has_key?(state.turns, sid) ->
              state

            true ->
              state |> drain_queue(session, who.agent_id) |> start_next_waiting()
          end

        # a light turn's error the main model takes over is not the run's error
        note_run_turn(state, turn, if(rerun || limit?, do: :ok, else: outcome))
    end
  end

  # -- Model routing ------------------------------------------------------------

  # Whether a finished light turn runs its wake again on main: `{:escalated,
  # reason}` after canopy_escalate, `{:fallback, error}` after an error (not a
  # usage or billing limit, which pauses the engine), nil otherwise. Not after
  # the user's Stop or Interrupt now, and not past the spend limit, or
  # a stopped channel (each says so as it would for any wake).
  defp light_rerun(turn, outcome) do
    cond do
      Map.get(turn, :profile) != :light or outcome in [:stopped, :interrupted] ->
        nil

      is_binary(Map.get(turn, :escalate)) ->
        {:escalated, turn.escalate}

      match?({:error, _}, outcome) and is_nil(Map.get(turn, :limit)) and
          not EnginePauses.limit_error?(elem(outcome, 1)) ->
        {:fallback, elem(outcome, 1)}

      true ->
        nil
    end
  end

  defp rerun_allowed(state, rerun) do
    cond do
      is_nil(rerun) -> {nil, state}
      state.stopped? -> {nil, state}
      over_spend_limit?(state) -> {nil, note_spend_limit(state)}
      true -> {rerun, state}
    end
  end

  # The re-run joins the front of the session's queue (merged with a wake
  # already there) and, unless a compaction is running on the session, goes
  # out now; under serialize_turns with another turn running it waits at the
  # head of the line.
  defp send_rerun(state, _session, _who, _turn, nil), do: state

  defp send_rerun(state, session, who, turn, rerun),
    do: queue_rerun(state, session, who, rerun_wake(turn.wake, rerun))

  defp queue_rerun(state, session, who, wake) do
    sid = session.engine_session_id

    queue =
      case Map.get(state.queues, sid, []) do
        [] -> [wake]
        [queued | more] -> [merge_wake(wake, queued) | more]
      end

    state = %{state | queues: Map.put(state.queues, sid, queue)}

    if Map.has_key?(state.turns, sid) or state.pending_switch?,
      do: state,
      else: drain_queue(state, session, who.agent_id)
  end

  # A turn that hit a limit runs its wake again on the agent's fallback: it
  # goes through the same queue as a light rerun, and `ensure_root_session/2`
  # picks the fallback session, since the agent now routes there.
  defp send_limit_rerun(state, _session, _who, _turn, nil), do: state

  defp send_limit_rerun(state, session, who, turn, {:limit, engine, limit, note}) do
    {agent, target, new?} = note
    state = note_fallback(state, agent, target, true, new?)
    queue_rerun(state, session, who, limit_wake(Map.fetch!(turn, :limit_wake), engine, limit))
  end

  # Told why it moved; already counted, it neither counts again nor reruns.
  defp limit_wake(wake, engine, limit) do
    preface = Prompts.moved_to_fallback(Engine.label(engine), Map.get(limit, :reason))

    wake
    |> Map.update!(:text, &(preface <> &1))
    |> then(
      &if &1[:channel_text],
        do: Map.update!(&1, :channel_text, fn t -> preface <> t end),
        else: &1
    )
    |> Map.drop([:lock_claim_ids, :playbook_check, :steer?])
    |> Map.put(:limit_rerun, true)
    |> counted()
  end

  # The light turn's wake, told why it runs again; already counted against
  # the chatter budget, it neither counts again nor pauses the channel.
  defp rerun_wake(wake, {why, reason}) do
    preface =
      if why == :escalated, do: Prompts.escalated(reason), else: Prompts.light_failed(reason)

    wake
    |> Map.update!(:text, &(preface <> &1))
    |> then(
      &if &1[:channel_text],
        do: Map.update!(&1, :channel_text, fn t -> preface <> t end),
        else: &1
    )
    |> Map.drop([:lock_claim_ids, :playbook_check, :steer?])
    |> Map.merge(%{
      kinds: [{"escalation", false}],
      wake_kind: "escalation",
      escalation: true,
      fallback: why == :fallback
    })
    |> counted()
  end

  # What the summary says about routing. Every turn records its wake kind
  # (and, for one message, why it woke the agent and whether it read as an
  # acknowledgement) and its profile; the rest only when it applies.
  defp routing_payload(turn) do
    kinds = turn |> Map.get(:kinds, []) |> Enum.map(&elem(&1, 0))
    facts = Map.get(turn, :wake_facts) || %{}
    single? = length(kinds) == 1

    %{
      "wake_kind" => List.last(kinds),
      "wake_kinds" => if(length(Enum.uniq(kinds)) > 1, do: Enum.uniq(kinds)),
      "wake_reason" => if(single?, do: Map.get(facts, :wake_reason)),
      "ack" => if(single?, do: Map.get(facts, :ack)),
      "profile" => Atom.to_string(Map.get(turn, :profile, :main)),
      "route_rule" => Map.get(turn, :route_rule),
      "escalated" =>
        (Map.get(turn, :profile) == :light and is_binary(Map.get(turn, :escalate))) || nil,
      # a light turn that failed and reran on main
      "light_fallback" => Map.get(turn, :fallback?) || nil,
      # the turn ran on the agent's fallback model while its engine was paused
      "fallback" => Map.get(turn, :fallback),
      "model_switch" => Map.get(turn, :model_switch?) || nil
    }
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
  end

  # A turn that hit a usage or billing limit says which.
  defp limit_payload(%{limit: %{} = limit}) do
    %{
      "limit" => %{
        "kind" => Map.get(limit, :kind),
        "reason" => Map.get(limit, :reason),
        "resets_at" =>
          with(%DateTime{} = at <- Map.get(limit, :resets_at), do: DateTime.to_iso8601(at))
      }
    }
  end

  defp limit_payload(_turn), do: %{}

  # When the session's last main and light turns ended, the context it now
  # carries, and the profile it ran on: the cache-warmth guard and the
  # model_switch flag read them.
  defp note_routing_cache(state, sid, turn) do
    profile = Map.get(turn, :profile, :main)
    entry = Map.get(state.routing_cache, sid, %{})

    entry =
      entry
      |> Map.put(profile, System.monotonic_time(:millisecond))
      |> Map.put(:profile, profile)
      |> then(&if turn.context > 0, do: Map.put(&1, :context, turn.context), else: &1)

    %{state | routing_cache: Map.put(state.routing_cache, sid, entry)}
  end

  # After a light turn's summary: its rule pauses when too many of its recent
  # light turns escalated (`Canopy.Costs.Routing`), and every rule pauses when
  # the light model itself failed (a model the engine does not know).
  defp note_light_turn(state, %{profile: :light} = turn, who, outcome) do
    case outcome do
      {:error, reason} ->
        {mod, _es, _state} = engine_of(state, turn.session)

        if Code.ensure_loaded?(mod) and function_exported?(mod, :model_error?, 1) and
             mod.model_error?(reason) do
          Agents.pause_routing(who.agent_id, "*", "the light model failed: #{reason}")
        end

      _ ->
        :ok
    end

    turn.kinds
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.each(&Canopy.Costs.Routing.check_pause(who.agent_id, &1))
  rescue
    e -> Logger.warning("routing check failed: #{Exception.message(e)}")
  end

  defp note_light_turn(_state, _turn, _who, _outcome), do: :ok

  # A wake for the agent waiting in line shows it queued rather than idle
  # until it starts.
  defp status_after_turn(_state, _who, {:error, _}), do: :error

  defp status_after_turn(state, who, _outcome) do
    cond do
      agent_busy?(state, who.agent_id) -> turn_status(state, who.agent_id)
      who.agent_id in waiting_agent_ids(state) -> :queued
      true -> :idle
    end
  end

  # The status of an agent with a turn in flight: waiting on the user when
  # any of its turns is blocked on a card.
  defp turn_status(state, agent_id) do
    if Enum.any?(state.turns, fn {_sid, t} -> t.agent_id == agent_id and awaiting?(t) end),
      do: :awaiting_user,
      else: :busy
  end

  defp outcome_label(:ok), do: "ok"
  defp outcome_label(:stopped), do: "stopped"
  defp outcome_label(:interrupted), do: "interrupted"
  defp outcome_label({:error, _}), do: "error"

  # The DM now works in another repository. Once nothing is in flight, forget
  # every session (they belong to the old directory), reload the channel, and
  # follow the new repository's event stream; the next wake starts fresh there.
  defp apply_switch(%{turns: turns} = state) when map_size(turns) > 0, do: state

  defp apply_switch(state) do
    Enum.each(AgentSessions.list_for_channel(state.channel.id), &AgentSessions.delete/1)
    channel = Channels.get!(state.channel.id)
    repository = Repositories.get!(channel.repository_id)
    :ok = Engine.subscribe_repository(repository.id)
    :ok = Locks.unsubscribe(state.repository.id)
    :ok = Locks.subscribe(repository.id)

    attach_engines(%{
      state
      | channel: channel,
        repository: repository,
        sessions: %{},
        index: %{},
        queues: %{},
        telemetry: %{},
        engines: %{},
        pending_switch?: false
    })
  end

  # A message the agent posted itself (post or thread reply) while its turn is
  # in flight marks that turn, so the closing text is not posted a second time.
  defp note_agent_post(
         %Timeline.Event{
           event_type: "message",
           message: %{id: message_id, agent_id: agent_id, kind: kind}
         },
         state
       )
       when is_binary(agent_id) and kind in ["post", "thread_reply"] do
    turns =
      Map.new(state.turns, fn
        {sid, %{agent_id: ^agent_id} = turn} ->
          {sid,
           turn
           |> Map.put(:posted?, true)
           |> Map.update(:message_ids, [message_id], &[message_id | &1])}

        other ->
          other
      end)

    %{state | turns: turns}
  end

  defp note_agent_post(_event, state), do: state

  defp final_text(%{texts: [last | _]}) when is_binary(last) do
    case String.trim(last) do
      "" -> nil
      text -> text
    end
  end

  defp final_text(_turn), do: nil

  # The last text part of the turn is the agent's reply, unless it passed,
  # escalated, or already posted through the tools; earlier parts are narration.
  # a decision turn's final text stays private: its decision is the answer
  defp reply_text(%{trigger: "assistant"}), do: nil

  defp reply_text(%{passed: nil, posted?: false} = turn) do
    if Map.has_key?(turn, :escalate), do: nil, else: final_text(turn)
  end

  defp reply_text(_turn), do: nil

  # A turn working for a thread answers in that thread.
  defp post_reply(state, turn, who, id) do
    text = reply_text(turn)
    fallback = Map.get(turn, :fallback)

    case Map.get(turn, :thread_id) do
      nil ->
        {:ok, _} =
          Messages.post_agent_reply(state.channel.id, who.agent_id, text,
            id: id,
            fallback: fallback
          )

      thread_id ->
        {:ok, _} =
          Messages.thread_reply(thread_id, {:agent, who.agent_id}, text,
            kind: "reply",
            id: id,
            fallback: fallback
          )
    end
  end

  # The engine's label for the model the agent runs on for the profile, and
  # whether that is the agent's own choice, its engine's default from
  # Settings, or the engine's pick.
  defp turn_model(agent_id, profile, view) do
    case view || Agents.get(agent_id) do
      nil ->
        {"unknown", nil}

      agent ->
        source =
          case profile == :light && Agents.effective_profile(agent, :light) do
            %{source: source} -> source
            _ -> Agents.effective_model(agent).source
          end

        {Engine.for(agent).model_label(agent, profile), Atom.to_string(source)}
    end
  end

  # The live card names a light turn's model as such.
  defp card_model(model, :light), do: model <> " · light"
  defp card_model(model, _main), do: model

  # The wake that queued on the session while its turn ran. Under
  # serialize_turns, with another turn running (one that started while this
  # turn waited on the user), it joins the line instead of starting beside it;
  # it was already counted against the chatter budget when it queued.
  defp drain_queue(state, session, agent_id) do
    sid = session.engine_session_id

    case Map.get(state.queues, sid, []) do
      [] ->
        state

      [next | rest] ->
        state = %{state | queues: Map.put(state.queues, sid, rest)}

        cond do
          # through the session lookup, so a wake that queued on a session of
          # an engine the agent has since left starts on a fresh session instead
          not Canopy.Settings.serialize_turns?() or running_turns(state) == 0 ->
            do_wake(state, {:root, agent_id}, next)

          # the same work continuing: ahead of everything already in line
          escalation?(next) ->
            enqueue_first(state, {:root, agent_id}, counted(next))

          true ->
            enqueue_waiting(state, {:root, agent_id}, counted(next))
        end
    end
  end

  defp enqueue_first(state, target, wake) do
    wake =
      case List.keyfind(state.waiting, target, 0) do
        nil -> wake
        {_, waiting} -> merge_wake(wake, waiting)
      end

    state = %{state | waiting: [{target, wake} | List.keydelete(state.waiting, target, 0)]}
    agent_id = target_agent_id(target)
    unless agent_busy?(state, agent_id), do: broadcast(state, {:agent_status, agent_id, :queued})
    state
  end

  # A wake already counted against the chatter budget: it neither counts again
  # nor pauses the channel when it finally starts.
  defp counted(wake), do: Map.put(wake, :counted?, true)
  defp counted?(wake), do: Map.get(wake, :counted?, false)

  # Every model call names its engine message; the first and the last place
  # the turn in the session's transcript.
  defp note_message_id(turn, %{type: :step_completed, data: %{message_id: id}})
       when is_binary(id) do
    case Map.get(turn, :engine_message_ids) do
      nil -> Map.put(turn, :engine_message_ids, {id, id})
      {first, _last} -> Map.put(turn, :engine_message_ids, {first, id})
    end
  end

  defp note_message_id(turn, _event), do: turn

  defp message_ids_payload({first, last}), do: %{"first" => first, "last" => last}
  defp message_ids_payload(nil), do: nil

  defp turn_stats(turn, %{type: :tool_completed}), do: %{turn | tools: turn.tools + 1}

  # Notes are memory, not work: edits under .canopy/ do not count as changed files.
  defp turn_stats(turn, %{type: :file_changed, data: %{path: path}}) do
    if String.contains?(path, "/.canopy/"),
      do: turn,
      else: %{turn | files: MapSet.put(turn.files, path)}
  end

  # Each step is one model call; keep the largest context it carried and sum
  # the tokens, the way the provider bills them.
  defp turn_stats(turn, %{type: :step_completed, data: %{tokens: tokens}}) when is_map(tokens) do
    context = number(tokens["input"]) + number(get_in(tokens, ["cache", "read"]))

    step = %{
      "input" => number(tokens["input"]),
      "output" => number(tokens["output"]),
      "reasoning" => number(tokens["reasoning"]),
      "cache_read" => number(get_in(tokens, ["cache", "read"])),
      "cache_write" => number(get_in(tokens, ["cache", "write"]))
    }

    %{
      turn
      | context: max(turn.context, context),
        steps: turn.steps + 1,
        tokens: Map.merge(turn.tokens, step, fn _k, a, b -> a + b end)
    }
  end

  defp turn_stats(turn, _), do: turn

  defp number(n) when is_number(n), do: n
  defp number(_), do: 0

  @doc "The default context cap (tokens per model call); engines may set their own."
  def context_cap, do: Application.get_env(:canopy, :context_cap, 40_000)

  # A session that has grown past the cap gets compacted by its engine: its
  # history becomes a summary, so the next turn starts small. Memory and the
  # channel tools carry everything else. Best effort: a failure is logged.
  # A session its agent has left (the engine changed) is not compacted: the
  # next wake replaces it anyway.
  defp maybe_compact(state, session, %{context: context}, who) when context > 0 do
    {mod, es, state} = engine_of(state, session)
    cap = mod.context_cap()

    if context > cap and current_engine?(session) do
      record = fn ->
        {:ok, _} =
          Timeline.record(%{
            channel_id: state.channel.id,
            agent_id: who.agent_id,
            event_type: "session_compacted",
            ref_id: session.id,
            payload: %{"context" => context, "cap" => cap}
          })
      end

      # the history becomes a summary, so the prefix is cold anyway: the
      # next turn renders the memory blocks afresh
      forget = fn state ->
        case Enum.find(state.sessions, fn {_, s} -> s.id == session.id end) do
          {_, s} -> put_session(state, AgentSessions.clear_memory_prompt(s))
          nil -> state
        end
      end

      case mod.compact(ctx(state), es, session, Agents.get!(who.agent_id)) do
        # the engine's own busy period for the summary is not a late steer
        :ok ->
          record.()
          state = forget.(state)
          %{state | steered_ends: Map.delete(state.steered_ends, session.engine_session_id)}

        # The engine compacts by running a turn: track it so its events and
        # cost land, and so nothing else is sent until it ends.
        {:ok, :turn} ->
          record.()
          state |> forget.() |> begin_turn(session, who.agent_id, "compact", 0)

        {:error, :no_model} ->
          Logger.warning("no model to compact #{session.engine_session_id} with")
          state

        {:error, reason} ->
          Logger.warning("compaction failed for #{session.engine_session_id}: #{inspect(reason)}")
          state
      end
    else
      state
    end
  end

  defp maybe_compact(state, _session, _turn, _who), do: state

  # Map.put, not %{turn | ...}: a turn started before this field existed (a dev
  # code reload mid-turn) would otherwise crash the server. A retry notice is
  # not progress: it keeps the retry clock running; anything else stops it.
  defp touch_turn(state, sid, %Event{type: :agent_status, data: %{status: :retry}}),
    do: update_turn(state, sid, &Map.put(&1, :last_event_at, System.monotonic_time(:millisecond)))

  defp touch_turn(state, sid, _event) do
    update_turn(state, sid, fn turn ->
      turn
      |> Map.put(:last_event_at, System.monotonic_time(:millisecond))
      |> Map.put(:retrying, nil)
    end)
  end

  defp update_turn(state, sid, fun) do
    case Map.get(state.turns, sid) do
      nil -> state
      turn -> %{state | turns: Map.put(state.turns, sid, fun.(turn))}
    end
  end

  # An activity event is stamped and slimmed once, broadcast to the views,
  # and folded into the turn's card here, so a view that mounts mid-turn gets
  # the same card the others folded.
  defp fold_activity(state, agent_id, event) do
    event = event |> stamp() |> Activity.slim_event()
    broadcast(state, {:telemetry, agent_id, event})
    card = Map.get(state.telemetry, agent_id) || Activity.new()
    %{state | telemetry: Map.put(state.telemetry, agent_id, Activity.fold(event, card))}
  end

  defp stamp(%Event{data: data} = event),
    do: %{event | data: Map.put(data, :at, System.system_time(:millisecond))}

  defp session_for(state, sid),
    do: Enum.find_value(state.sessions, fn {_, s} -> s.engine_session_id == sid && s end)

  defp session_for_id(state, id),
    do: Enum.find_value(state.sessions, fn {_, s} -> s.id == id && s end)

  # -- Helpers ----------------------------------------------------------------

  defp router_ctx(state) do
    members = Enum.map(Channels.members(state.channel), & &1.id)

    %{
      channel: state.channel,
      members: members,
      teams: Teams.complete_in(members),
      owner_agent_id: state.channel.owner_agent_id,
      user_name: Users.local().display_name,
      lookup: &Agents.get/1,
      thread_root: &Messages.get/1,
      thread_last_agent: &Messages.thread_last_agent/2,
      # the personal assistant (`Router` decides from these alone)
      pa_mode: state.channel.pa_mode,
      assistant_id: state.assistant_id,
      pa_member?: not is_nil(state.assistant_id) and state.assistant_id in members,
      pa_scope_answered: state.pa_scopes,
      pa_escalations_since_user: state.pa_escalations
    }
  end

  # a brief edit reloads too, so the next prompt's system text carries it
  defp maybe_refresh_channel(%{event_type: type}, state)
       when type in ["owner_changed", "handoff_accepted", "brief_updated"],
       do: %{state | channel: Channels.get!(state.channel.id)}

  # the assistant's mode and membership decide its wakes here
  defp maybe_refresh_channel(%{event_type: type}, state)
       when type in ["pa_mode_changed", "member_added", "member_removed"],
       do: %{
         state
         | channel: Channels.get!(state.channel.id),
           assistant_id: state.assistant_id || Canopy.Assistant.id()
       }

  defp maybe_refresh_channel(_event, state), do: state

  # -- The personal assistant -------------------------------------------------

  # The bubble's working ring: the registry first, then the broadcast, so a
  # re-read of `Canopy.Assistant.bubble/0` on the message sees the new value.
  # Called after a finished turn left `state.turns`: the assistant can have a
  # root and a thread turn at once, and stays working while any of them runs.
  defp assistant_status(%{assistant_id: id} = state, id, status) when is_binary(id) do
    status =
      if status == :working or
           Enum.any?(state.turns, fn {_sid, t} -> t.session.agent_id == id end),
         do: :working,
         else: :idle

    Canopy.Assistant.Working.put(state.channel.id, status == :working)
    Canopy.Assistant.broadcast({:status, status, state.channel.id})
  end

  defp assistant_status(_state, _agent_id, _status), do: :ok

  # The escalation loop guard and the held-escalation flag, kept from the
  # channel's own events (no DB read per message).
  defp note_assistant(%Timeline.Event{event_type: "message", message: %{} = m} = event, state) do
    cond do
      # the assistant's reply to an escalation: its thread is answered
      is_binary(state.assistant_id) and m.agent_id == state.assistant_id and
          is_binary(event.payload["answered_for"]) ->
        %{
          state
          | pa_scopes: MapSet.put(state.pa_scopes, m.thread_id || m.id),
            pa_escalations: state.pa_escalations + 1
        }

      is_nil(m.agent_id) and m.kind != "system" ->
        # a top-level post clears every thread; a thread reply its own
        scopes =
          if m.thread_id,
            do: MapSet.delete(state.pa_scopes, m.thread_id),
            else: MapSet.new()

        if state.pa_held_escalation?, do: Canopy.Assistant.broadcast(:held_changed)
        %{state | pa_scopes: scopes, pa_escalations: 0, pa_held_escalation?: false}

      true ->
        state
    end
  end

  defp note_assistant(
         %Timeline.Event{
           event_type: "assistant_decided",
           payload: %{"kind" => "escalation", "outcome" => "held"}
         },
         state
       ),
       do: %{state | pa_held_escalation?: true}

  # A question with a secret answer is never routed to the assistant: it is
  # held for the user straight away, without a turn.
  defp note_assistant(
         %Timeline.Event{event_type: "question_requested", payload: %{"secret" => true}} = event,
         state
       ) do
    if state.channel.kind == "channel" and state.channel.pa_mode in ["safe", "all"] and
         is_binary(state.assistant_id) and event.agent_id != state.assistant_id and
         Channels.member?(state.channel, state.assistant_id) do
      with %{status: "pending"} = q <-
             Canopy.Repo.get(QuestionRequests.QuestionRequest, event.ref_id),
           false <- held?(q.id) do
        Canopy.Assistant.Decisions.hold_secret(q, state.channel)
      end
    end

    state
  end

  defp note_assistant(_event, state), do: state

  defp held?(ref_id),
    do: Canopy.Assistant.Decisions.by_refs([ref_id]) |> Map.has_key?(ref_id)

  defp record_permission(state, event, agent_id, session, req) do
    attrs = %{
      channel_id: state.channel.id,
      agent_session_id: session && session.id,
      opencode_permission_id: req["id"],
      permission: req["permission"],
      patterns: req["patterns"] || [],
      metadata: req["metadata"] || %{},
      tool_call_id: get_in(req, ["tool", "callID"]),
      status: "pending"
    }

    known? = attached?(PermissionRequests.get_by_opencode_id(req["id"] || ""))

    case PermissionRequests.record(attrs, reopen: replay?(event)) do
      {:ok, request} ->
        unless known?, do: broadcast(state, {:telemetry, agent_id, event})
        mark_awaiting(state, event.session_id, request)

      {:error, error} ->
        Logger.warning(
          "channel #{state.channel.name}: could not record permission #{inspect(req["id"])}, rejecting it: #{inspect(error)}"
        )

        request = %PermissionRequest{
          opencode_permission_id: req["id"],
          permission: req["permission"],
          agent_session: session
        }

        {mod, es, state} = engine_for_session(state, session)
        _ = mod.reply_permission(ctx(state), es, request, :reject)
        state
    end
  end

  # A once-only card (a read-only Codex agent's command outside the sandbox)
  # offers Once and Reject only: Always or Allow globally from a stale tab or a
  # crafted event counts as Once, so no rule or grant is kept for it.
  defp once_only_reply(%PermissionRequest{metadata: %{"once_only" => true}}, reply)
       when reply in [:always, :global],
       do: :once

  # a Codex git command no Always rule could match (`git push`) offers no Always
  defp once_only_reply(%PermissionRequest{metadata: %{"no_always" => true}}, :always), do: :once

  defp once_only_reply(_request, reply), do: reply

  defp answer_permission(state, request, reply) do
    {mod, es, state} = engine_for_request(state, request)

    case mod.reply_permission(ctx(state), es, request, reply) do
      :ok ->
        result = resolve_if_pending(request, reply)
        sweep_others(result)
        {:reply, result, clear_awaiting(state, request)}

      {:error, reason} when reason != :gone and is_nil(request.detached_at) ->
        {:reply, {:error, reason}, state}

      _late ->
        state = clear_awaiting(state, request)
        result = deliver_late_permission(state, request, reply)
        sweep_others(result)
        {:reply, result, state}
    end
  end

  # -- Global permissions -------------------------------------------------------

  # A card answered Allow globally: the agent's other cards for the tool that
  # still hold a tool call are approved in their own channels, after this
  # call has replied (one engine reply per card, or starting another
  # channel's server, must not run on the caller's clock). Detached cards
  # are left alone: approving one would post a message that wakes the agent
  # unasked.
  defp sweep_others({:ok, %PermissionRequest{status: "global"} = request}) do
    agent_id = PermissionRequests.agent_id_of(request)

    with %GlobalPermissions.Grant{} = grant <-
           GlobalPermissions.match(agent_id, request.permission) do
      send(self(), {:sweep_grant, grant.id})
    end

    :ok
  end

  defp sweep_others(_result), do: :ok

  # Other channels holding the agent's waiting cards for the tool sweep their own.
  defp sweep_elsewhere(state, grant_id) do
    with %GlobalPermissions.Grant{} = grant <- GlobalPermissions.get_by_id(grant_id) do
      grant.agent_id
      |> PermissionRequests.waiting_for_agent_tool(grant.tool)
      |> Enum.map(& &1.channel_id)
      |> Enum.uniq()
      |> Enum.reject(&(&1 == state.channel.id))
      |> Enum.each(&Runtime.sweep_grant(&1, grant.id))
    end

    :ok
  end

  # The grant is read again: it may have been removed since.
  defp sweep_channel(state, grant_id) do
    case GlobalPermissions.get_by_id(grant_id) do
      nil ->
        state

      grant ->
        grant.agent_id
        |> PermissionRequests.waiting_for_agent_tool(grant.tool, channel_id: state.channel.id)
        |> Enum.reduce(state, &sweep_request(&2, &1, grant))
    end
  end

  # A card whose engine reply fails stays for the user; one the engine no
  # longer holds is detached by the usual expiry and reconcile paths.
  defp sweep_request(state, request, grant) do
    {mod, es, state} = engine_for_request(state, request)

    with :ok <- mod.reply_permission(ctx(state), es, request, :once) do
      case PermissionRequests.auto_resolve(request, grant) do
        {:ok, request} ->
          clear_awaiting(state, request)

        {:error, reason} ->
          Logger.warning(
            "channel #{state.channel.name}: approved #{inspect(request.opencode_permission_id)} under a global grant but could not resolve its card: #{inspect(reason)}"
          )

          state
      end
    else
      _ -> state
    end
  end

  # A fresh prompt the agent's grant covers is answered Once at once, with a
  # line instead of a card. A prompt already recorded (a replay, a reopen)
  # keeps its card, and one already auto-approved is not answered again.
  # When the engine reply fails the card is shown after all. A once-only
  # prompt (a read-only Codex agent's command outside the sandbox) always
  # shows its card: no grant answers it.
  defp auto_approve(state, event, session, req) do
    cond do
      auto_approved?(state, event.session_id, req["id"]) ->
        {:approved, state}

      grant =
          (not once_only?(req) and is_nil(PermissionRequests.get_by_opencode_id(req["id"] || ""))) &&
            session && GlobalPermissions.match(session.agent_id, req["permission"]) ->
        auto_approve(state, event, session, req, grant)

      true ->
        {:card, state}
    end
  end

  # Claude Code and OpenCode requests may carry no metadata at all.
  defp once_only?(req), do: get_in(req, ["metadata", "once_only"]) == true

  defp auto_approved?(_state, _sid, nil), do: false

  defp auto_approved?(state, sid, id),
    do: id in Map.get(state.auto_approved, sid, [])

  defp note_auto_approved(state, _sid, nil), do: state

  defp note_auto_approved(state, sid, id) do
    ids = Enum.take([id | Map.get(state.auto_approved, sid, [])], @auto_approved_keep)
    %{state | auto_approved: Map.put(state.auto_approved, sid, ids)}
  end

  defp auto_approve(state, event, session, req, grant) do
    request = %PermissionRequest{
      opencode_permission_id: req["id"],
      permission: req["permission"],
      patterns: req["patterns"] || [],
      agent_session_id: session.id,
      agent_session: session
    }

    {mod, es, state} = engine_for_session(state, session)

    case mod.reply_permission(ctx(state), es, request, :once) do
      :ok ->
        # a prompt from a thread turn records its line in that thread
        thread_id = state.turns |> Map.get(event.session_id, %{}) |> Map.get(:thread_id)

        attrs =
          Map.merge(
            %{
              channel_id: state.channel.id,
              agent_id: session.agent_id,
              permission: req["permission"],
              patterns: request.patterns
            },
            thread_scope(thread_id)
          )

        with {:error, reason} <- GlobalPermissions.record_use(grant, attrs) do
          Logger.warning(
            "channel #{state.channel.name}: could not record the auto-approval of #{inspect(req["id"])}: #{inspect(reason)}"
          )
        end

        {:approved, note_auto_approved(state, event.session_id, req["id"])}

      # nobody waits for it any more
      {:error, :gone} ->
        {:approved, state}

      {:error, reason} ->
        Logger.warning(
          "channel #{state.channel.name}: could not auto-approve #{inspect(req["id"])}, showing a card: #{inspect(reason)}"
        )

        {:card, state}
    end
  end

  defp resolve_if_pending(%{status: "pending"} = request, reply),
    do: PermissionRequests.resolve(request, reply)

  defp resolve_if_pending(request, _reply), do: {:ok, request}

  defp resolve_question_if_pending(%{status: "pending"} = request, outcome, by),
    do: QuestionRequests.resolve(request, outcome, by: by)

  defp resolve_question_if_pending(request, _outcome, _by), do: {:ok, request}

  # Answered or rejected elsewhere (another engine client, or our own reply
  # coming back around as an event): record it once.
  defp resolve_question(state, opencode_question_id, outcome) do
    case QuestionRequests.get_by_opencode_id(opencode_question_id) do
      %{status: "pending"} = request ->
        {:ok, _} = QuestionRequests.resolve(request, outcome)
        clear_awaiting(state, request)

      _ ->
        state
    end
  end

  # -- Waiting on the user ----------------------------------------------------

  # Reconciliation marks the prompts it lists as replays (`data.replay`).
  defp replay?(%Event{data: %{replay: true}}), do: true
  defp replay?(_event), do: false

  # A card already showing and waiting: a replay of it changes nothing on screen.
  defp attached?(%{status: "pending", detached_at: nil}), do: true
  defp attached?(_request), do: false

  defp awaiting?(turn), do: MapSet.size(Map.get(turn, :awaiting_user, MapSet.new())) > 0

  # A card the agent's turn is blocked on. The first one marks the turn as
  # awaiting the user and, under serialize_turns, frees the channel for the
  # next wake in line.
  defp mark_awaiting(state, sid, %{status: "pending", detached_at: nil, id: id}) do
    case Map.get(state.turns, sid) do
      nil ->
        state

      turn ->
        first? = not awaiting?(turn)

        turn =
          turn
          |> Map.put(:awaiting_user, MapSet.put(Map.get(turn, :awaiting_user, MapSet.new()), id))
          |> Map.put_new(:awaiting_since, System.monotonic_time(:millisecond))

        state = %{state | turns: Map.put(state.turns, sid, turn)}

        if first? do
          broadcast(state, {:agent_status, turn.agent_id, :awaiting_user})
          # a lock it holds now waits on the user too; the lock views say so
          Locks.touch(state.repository.id, turn.session.id)
          start_next_waiting(state)
        else
          state
        end
    end
  end

  defp mark_awaiting(state, _sid, _request), do: state

  # The card no longer blocks its turn (answered, rejected, expired). With
  # none left, the turn is working again.
  defp clear_awaiting(state, %{id: id, agent_session: %{engine_session_id: sid}}) do
    case Map.get(state.turns, sid) do
      %{awaiting_user: %MapSet{} = ids} = turn ->
        if MapSet.member?(ids, id) do
          ids = MapSet.delete(ids, id)

          turn =
            if MapSet.size(ids) == 0,
              do: turn |> Map.delete(:awaiting_user) |> Map.delete(:awaiting_since),
              else: Map.put(turn, :awaiting_user, ids)

          state = %{state | turns: Map.put(state.turns, sid, turn)}
          broadcast(state, {:agent_status, turn.agent_id, turn_status(state, turn.agent_id)})

          if MapSet.size(ids) == 0 do
            Locks.touch(state.repository.id, turn.session.id)
            deliver_held(state, sid)
          else
            state
          end
        else
          state
        end

      _ ->
        state
    end
  end

  defp clear_awaiting(state, _request), do: state

  # Read fresh: the channel may have been archived since the server started.
  defp archived?(state), do: Channels.archived?(Channels.get!(state.channel.id))

  # The agent stopped waiting before the user answered. The answer is posted to
  # the channel as a message from the user mentioning the agent, so it wakes it
  # through the router like any message (merging, holds, spend limits, the
  # chatter budget) and stays in the channel for canopy_messages_read. Only
  # then is the card resolved, naming the message. A rejection only clears the
  # card.
  defp deliver_late_answer(_state, %{status: "pending"} = request, :rejected, opts),
    do: QuestionRequests.resolve(request, :rejected, by: opts[:by] || "user")

  defp deliver_late_answer(state, %{status: "pending"} = request, {:answered, answers}, opts) do
    if Canopy.Assistant.Decisions.secret_question?(request),
      do: withhold_secret(request, opts),
      else: post_late_answer(state, request, answers, opts)
  end

  defp deliver_late_answer(_state, request, _outcome, _opts), do: {:ok, request}

  # A secret answer is never posted where the channel (and the personal
  # assistant's reach) could read it: the card closes unanswered and the
  # agent is told to ask again.
  defp withhold_secret(request, opts) do
    with {:ok, resolved} <- QuestionRequests.resolve(request, :rejected, by: opts[:by] || "user") do
      case Canopy.Repo.preload(request, :agent_session).agent_session do
        %{agent_id: agent_id} when is_binary(agent_id) ->
          text = Prompts.secret_answer_withheld(request.questions)
          GenServer.cast(self(), {:wake, {:root, agent_id}, %{text: text, trigger: "user"}})

        _ ->
          :ok
      end

      {:ok, resolved}
    end
  end

  # A late answer from the personal assistant is posted by the assistant,
  # mentioning the asker; never as the user.
  defp post_late_answer(state, request, answers, opts) do
    by = opts[:by] || "user"
    body = Prompts.answer_message(asker_name(request), request.questions, answers, opts)

    posted =
      case by do
        %{"answered_by" => pa_id} ->
          Messages.post_agent_message(
            state.channel.id,
            pa_id,
            body <> "\n\n(Answered for the user.)"
          )

        _ ->
          Messages.post_user_message(state.channel.id, Users.local().id, body)
      end

    with {:ok, message} <- posted do
      QuestionRequests.resolve(request, {:answered, answers},
        by: by,
        delivered: "message",
        message_id: message.id
      )
    end
  end

  defp deliver_late_permission(_state, %{status: "pending"} = request, :reject),
    do: PermissionRequests.resolve(request, :reject)

  defp deliver_late_permission(state, %{status: "pending"} = request, reply) do
    body = Prompts.approval_message(asker_name(request), request, reply)

    with {:ok, message} <- Messages.post_user_message(state.channel.id, Users.local().id, body) do
      PermissionRequests.resolve(request, reply, delivered: "message", message_id: message.id)
    end
  end

  defp deliver_late_permission(_state, request, _reply), do: {:ok, request}

  defp asker_name(%{agent_session: %{agent: %{name: name}}}), do: name
  defp asker_name(%{agent_session: %{agent_id: id}}), do: agent_name(id)

  # OpenCode sends one list of chosen labels per question; older payloads used a
  # bare string per question.
  defp normalize_answers(answers) when is_list(answers), do: Enum.map(answers, &List.wrap/1)
  defp normalize_answers(_), do: []

  defp record_error(state, agent_id, reason) do
    Logger.warning("channel #{state.channel.name}: #{reason}")

    {:ok, _} =
      Timeline.record(%{
        channel_id: state.channel.id,
        agent_id: agent_id,
        event_type: "agent_error",
        payload: %{"reason" => reason}
      })

    broadcast(state, {:agent_status, agent_id, :error})
    state
  end

  defp broadcast(state, message),
    do: Phoenix.PubSub.broadcast(Canopy.PubSub, Timeline.topic(state.channel.id), message)

  defp broadcast_turn_thread(state, agent_id, thread_id) do
    broadcast(state, {:turn_thread, agent_id, thread_id})
    Canopy.Threads.broadcast_turn(state.channel.id, agent_id, thread_id)
  end

  # Where a turn's lines go: only the thread for a thread turn, else the feed.
  defp thread_scope(nil), do: %{}
  defp thread_scope(thread_id), do: %{thread_id: thread_id, in_channel: false}

  defp reply_atom("once"), do: :once
  defp reply_atom("always"), do: :always
  defp reply_atom(_), do: :reject

  @error_max 300

  defp error_message(%{"data" => %{"message" => m}} = error) when is_binary(m) do
    m
    |> String.split("\n", parts: 2)
    |> hd()
    |> String.trim()
    |> String.slice(0, @error_max)
    |> add_hint(error)
  end

  defp error_message(%{"name" => n}) when is_binary(n), do: n
  defp error_message(other), do: other |> inspect() |> String.slice(0, @error_max)

  defp add_hint(message, %{"name" => "ProviderModelNotFoundError"}),
    do:
      message <>
        " (check the agent's model on the Agents page, or the default model in Settings)"

  defp add_hint(message, _), do: message
end
