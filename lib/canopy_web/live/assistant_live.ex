defmodule CanopyWeb.AssistantLive do
  @moduledoc """
  The personal assistant's bubble and chat window, on every page.

  A sticky LiveView rendered once by `CanopyWeb.Layouts.app/1`: it keeps its
  process and DOM through every live navigation, so the open window, its
  scroll position and the draft survive moving between pages. It never sees
  the page's assigns; the page's screen arrives through the browser
  (`CanopyWeb.AssistantScreen`, the `AssistantWindow` hook).

  A chat session is a `kind: "pa"` channel (`Canopy.Assistant`). The window
  shows the session's messages, confirm cards, receipts, and the question and
  permission cards a turn can still raise; everything else in the channel's
  timeline is left out. A new session is created on the first send.

  Open state across full page loads comes back through the socket's connect
  params (`"pa" => %{"open", "session_id"}`, kept in sessionStorage by the hook).
  """

  use CanopyWeb, :live_view

  import CanopyWeb.TimelineComponents,
    only: [
      message_text: 1,
      question_card: 1,
      permission_card: 1,
      question_answers: 2,
      elapsed: 1
    ]

  import CanopyWeb.AssistantComponents

  alias Canopy.{
    Agents,
    Assistant,
    Channels,
    PermissionRequests,
    QuestionRequests,
    Runtime,
    Timeline,
    Unread,
    Users
  }

  alias Canopy.Assistant.Screen
  alias Canopy.Engine.Event
  alias Canopy.Runtime.Activity
  alias Canopy.Schedules.When

  # The events the window draws; the rest of a session's timeline (turn
  # cards, tool activity) stays out of the chat.
  @lines ~w(agent_error agent_interrupted spend_limit_reached engine_paused engine_wake_dropped
            question_resolved permission_resolved)
  @types ~w(message assistant_confirm_requested assistant_confirm_resolved assistant_change) ++
           @lines
  @page 50

  @impl true
  def mount(_params, _session, socket) do
    restored = if connected?(socket), do: get_connect_params(socket)["pa"], else: nil

    socket =
      socket
      |> assign(
        open?: false,
        session: nil,
        sessions: [],
        switcher?: false,
        switcher_q: "",
        screen: nil,
        described: nil,
        chip?: true,
        bubble: %{working: false, unread: 0, held: 0},
        events: [],
        more?: false,
        pending_questions: [],
        pending_permissions: [],
        question_drafts: %{},
        card: nil,
        notice: nil,
        pa_name: "pa",
        pa_id: nil,
        names: %{},
        suggestions: %{agents: [], channels: []}
      )

    socket =
      if connected?(socket) do
        :ok = Assistant.subscribe()
        # a renamed assistant, and the composer's @ and # lists
        :ok = Agents.subscribe()
        :ok = Channels.subscribe()

        socket
        |> load_pa()
        |> assign(:bubble, Assistant.bubble())
        |> restore(restored)
      else
        socket
      end

    {:ok, socket, layout: false}
  end

  # The window as it was before a reload: open on the same session.
  defp restore(socket, %{"open" => open} = state) do
    socket = if open == true, do: open_window(socket), else: socket

    case state["session_id"] do
      id when is_binary(id) -> switch_session(socket, Assistant.get_session(id))
      _ -> socket
    end
  end

  defp restore(socket, _state), do: socket

  defp load_pa(socket) do
    case Assistant.get() do
      %{} = pa -> assign(socket, pa_id: pa.id, pa_name: pa.name, names: %{pa.id => pa.name})
      _ -> socket
    end
  end

  # -- Events --------------------------------------------------------------------

  @impl true
  def handle_event("toggle", params, socket) do
    open? =
      case params do
        %{"open" => open} -> open in [true, "true"]
        _ -> not socket.assigns.open?
      end

    {:noreply, if(open?, do: open_window(socket), else: close_window(socket))}
  end

  def handle_event("escape", _params, socket) do
    cond do
      socket.assigns.switcher? -> {:noreply, assign(socket, :switcher?, false)}
      socket.assigns.open? -> {:noreply, close_window(socket)}
      true -> {:noreply, socket}
    end
  end

  def handle_event("screen", %{} = params, socket) do
    screen = Screen.normalize(params)
    described = screen && Screen.describe(screen)
    {:noreply, assign(socket, screen: screen, described: described, chip?: true)}
  end

  def handle_event("drop_chip", _params, socket), do: {:noreply, assign(socket, :chip?, false)}

  def handle_event("send", %{"body" => body}, socket) do
    case String.trim(body || "") do
      "" -> {:noreply, socket}
      text -> {:noreply, send_body(socket, text)}
    end
  end

  def handle_event("new_session", _params, socket) do
    {:noreply,
     socket
     |> switch_session(nil)
     |> assign(:switcher?, false)
     |> open_window()}
  end

  def handle_event("toggle_switcher", _params, socket) do
    if socket.assigns.switcher? do
      {:noreply, assign(socket, :switcher?, false)}
    else
      {:noreply,
       socket
       |> assign(switcher?: true, switcher_q: "")
       |> load_sessions()
       |> push_event("pa:focus", %{to: "pa-switcher-q"})}
    end
  end

  # Any click outside the open switcher closes it, the title's included: the
  # title only opens it, so that click doesn't close and reopen it.
  def handle_event("close_switcher", _params, socket),
    do: {:noreply, assign(socket, :switcher?, false)}

  def handle_event("switcher_search", %{"q" => q}, socket) do
    {:noreply, socket |> assign(:switcher_q, q) |> load_sessions()}
  end

  def handle_event("pick_session", %{"id" => id}, socket) do
    {:noreply,
     socket
     |> switch_session(Assistant.get_session(id))
     |> assign(:switcher?, false)
     |> push_event("pa:focus", %{to: "pa-input"})}
  end

  # ⌘K, Search, "Ask the assistant", and `?pa=` links: open on that session,
  # or on a new one.
  def handle_event("open_session", params, socket) do
    session =
      case params do
        %{"id" => id} when is_binary(id) -> Assistant.get_session(id)
        _ -> nil
      end

    {:noreply, socket |> switch_session(session) |> assign(:switcher?, false) |> open_window()}
  end

  def handle_event("answer_confirm", %{"confirm_id" => id, "verdict" => verdict}, socket) do
    result =
      case verdict do
        "confirm" -> Assistant.confirm(id)
        _ -> Assistant.cancel(id)
      end

    # The resolved event arrives on the session's timeline and swaps the
    # buttons; `:not_pending` means another press already did.
    case result do
      {:ok, _} -> {:noreply, socket}
      {:error, :not_pending} -> {:noreply, socket}
      {:error, _} -> {:noreply, assign(socket, :notice, "That couldn't be done.")}
    end
  end

  def handle_event("load_earlier", _params, socket) do
    case {socket.assigns.session, socket.assigns.events} do
      {%{id: id}, [first | _] = events} ->
        older = Timeline.list(id, limit: @page, before: first.id, types: @types)
        {:noreply, assign(socket, events: older ++ events, more?: length(older) == @page)}

      _ ->
        {:noreply, socket}
    end
  end

  # The cards a turn of the assistant's can raise, answered as in a channel.
  # "Allow globally" works as in a channel: the tool is allowed for the
  # assistant everywhere (Settings › Permissions lists it).
  def handle_event("respond_permission", %{"id" => id, "reply" => reply}, socket)
      when reply in ~w(once always reject global) do
    with %{id: sid} <- socket.assigns.session,
         {:ok, _} <- Runtime.respond_permission(sid, id, String.to_existing_atom(reply)) do
      {:noreply, refresh_cards(socket)}
    else
      {:error, :not_grantable} ->
        {:noreply,
         socket
         |> assign(:notice, "That tool can't be allowed globally. Allow it once or always.")
         |> refresh_cards()}

      _ ->
        {:noreply,
         socket |> assign(:notice, "That permission couldn't be answered.") |> refresh_cards()}
    end
  end

  def handle_event("respond_permission", _params, socket), do: {:noreply, socket}

  def handle_event("answer_question", %{"request_id" => id} = params, socket) do
    request = Enum.find(socket.assigns.pending_questions, &(&1.id == id))

    case request && question_answers(request, params) do
      nil ->
        {:noreply, socket}

      :incomplete ->
        {:noreply, assign(socket, :notice, "Answer every question before sending.")}

      answers ->
        case Runtime.respond_question(socket.assigns.session.id, id, {:answered, answers}) do
          {:ok, _} ->
            {:noreply, refresh_cards(socket)}

          {:error, _} ->
            {:noreply, assign(socket, :notice, "That question couldn't be answered.")}
        end
    end
  end

  def handle_event("question_draft", %{"request_id" => id} = params, socket) do
    draft = Map.take(params, ["answers", "custom"])

    {:noreply,
     assign(socket, :question_drafts, Map.put(socket.assigns.question_drafts, id, draft))}
  end

  def handle_event("reject_question", %{"id" => id}, socket) do
    case socket.assigns.session &&
           Runtime.respond_question(socket.assigns.session.id, id, :rejected) do
      {:ok, _} -> {:noreply, refresh_cards(socket)}
      _ -> {:noreply, assign(socket, :notice, "That question couldn't be dismissed.")}
    end
  end

  def handle_event("dismiss_notice", _params, socket),
    do: {:noreply, assign(socket, :notice, nil)}

  # -- Messages ------------------------------------------------------------------

  @impl true
  def handle_info({:timeline, %Timeline.Event{channel_id: cid} = event}, socket) do
    case socket.assigns.session do
      %{id: ^cid} -> {:noreply, add_event(socket, event)}
      _ -> {:noreply, socket}
    end
  end

  def handle_info({:assistant, :sessions_changed}, socket) do
    socket =
      socket
      |> assign(:bubble, Assistant.bubble())
      |> refresh_session()

    socket = if socket.assigns.switcher?, do: load_sessions(socket), else: socket
    {:noreply, socket}
  end

  # Any other message on the topic (status, a decision, held_changed): the
  # bubble's state is re-read, so a new message needs no new clause here.
  def handle_info({:assistant, _message}, socket) do
    {:noreply, socket |> assign(:bubble, Assistant.bubble()) |> maybe_drop_card()}
  end

  def handle_info({:telemetry, agent_id, %Event{} = event}, socket) do
    if agent_id == socket.assigns.pa_id do
      card = Activity.fold(event, socket.assigns.card || Activity.new(now_ms()))
      {:noreply, assign(socket, :card, card)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:agent_status, agent_id, status}, socket) do
    if agent_id == socket.assigns.pa_id and status not in [:busy, :awaiting_user] do
      {:noreply, assign(socket, :card, nil)}
    else
      {:noreply, socket}
    end
  end

  # The channel process says more on the session's topic (turn threads,
  # steers, reactions…) than the window shows.
  def handle_info({:agents, :changed}, socket),
    do: {:noreply, socket |> load_pa() |> refresh_suggestions()}

  def handle_info({:channels, :changed}, socket), do: {:noreply, refresh_suggestions(socket)}

  def handle_info(_message, socket), do: {:noreply, socket}

  # The lists are read while the window is open; a closed one reads them when
  # it opens.
  defp refresh_suggestions(%{assigns: %{open?: true}} = socket),
    do: assign(socket, :suggestions, suggestions())

  defp refresh_suggestions(socket), do: socket

  # -- State -----------------------------------------------------------------------

  defp open_window(socket) do
    socket
    |> assign(:open?, true)
    |> assign(:suggestions, suggestions())
    |> mark_read()
    |> push_event("pa:focus", %{to: "pa-input"})
  end

  defp close_window(socket) do
    socket
    |> assign(open?: false, switcher?: false)
    |> push_event("pa:focus", %{to: "pa-bubble"})
  end

  # Moves the window to a session (nil: a new, empty one), following only its
  # timeline.
  defp switch_session(socket, session) do
    case socket.assigns.session do
      %{id: old} -> Timeline.unsubscribe(old)
      _ -> :ok
    end

    case session do
      %{id: id} ->
        :ok = Timeline.subscribe(id)
        events = Timeline.list(id, limit: @page, types: @types)

        socket
        |> assign(
          session: session,
          events: events,
          more?: length(events) == @page,
          notice: nil,
          question_drafts: %{}
        )
        |> seed_card()
        |> refresh_cards()
        |> mark_read()
        |> push_event("pa:bottom", %{})

      nil ->
        assign(socket,
          session: nil,
          events: [],
          more?: false,
          card: nil,
          notice: nil,
          pending_questions: [],
          pending_permissions: []
        )
    end
  end

  # A turn already running when the window lands on the session: its activity
  # so far, as ChannelLive seeds a working agent's card.
  defp seed_card(%{assigns: %{pa_id: nil}} = socket), do: assign(socket, :card, nil)

  defp seed_card(socket) do
    sid = socket.assigns.session.id

    case Map.get(Runtime.status(sid), socket.assigns.pa_id) do
      status when status in [:busy, :awaiting_user] ->
        card = Runtime.telemetry(sid, socket.assigns.pa_id)
        assign(socket, :card, %{card | started_at: card.started_at || now_ms()})

      _ ->
        assign(socket, :card, nil)
    end
  end

  defp maybe_drop_card(%{assigns: %{bubble: %{working: false}}} = socket),
    do: assign(socket, :card, nil)

  defp maybe_drop_card(socket), do: socket

  defp refresh_cards(%{assigns: %{session: %{id: id}}} = socket) do
    assign(socket,
      pending_questions: QuestionRequests.pending_for_channel(id),
      pending_permissions: PermissionRequests.pending_for_channel(id)
    )
  end

  defp refresh_cards(socket), do: socket

  defp refresh_session(%{assigns: %{session: %{id: id}}} = socket) do
    case Assistant.get_session(id) do
      nil -> switch_session(socket, nil)
      session -> assign(socket, :session, session)
    end
  end

  defp refresh_session(socket), do: socket

  defp add_event(socket, %{event_type: type} = event) do
    socket =
      if type in @types and not Enum.any?(socket.assigns.events, &(&1.id == event.id)),
        do: assign(socket, :events, socket.assigns.events ++ [event]),
        else: socket

    socket =
      if String.starts_with?(type, "question_") or String.starts_with?(type, "permission_"),
        do: refresh_cards(socket),
        else: socket

    if type == "message", do: mark_read(socket), else: socket
  end

  # While the window shows a session, its replies are read.
  defp mark_read(%{assigns: %{open?: true, session: %{id: id}}} = socket) do
    :ok = Unread.mark_read(id, Users.local())
    assign(socket, :bubble, Assistant.bubble())
  end

  defp mark_read(socket), do: socket

  defp load_sessions(socket) do
    q = String.trim(socket.assigns.switcher_q)
    opts = if q == "", do: [], else: [search: q]
    assign(socket, :sessions, Assistant.list_sessions(opts))
  end

  # A send that fails after the first send made the chat keeps that chat (and
  # its subscription) in the window, so a retry goes to it rather than making
  # another empty one.
  defp send_body(socket, text) do
    screen = if socket.assigns.chip?, do: socket.assigns.screen

    case ensure_session(socket) do
      {:ok, socket} ->
        socket.assigns.session.id
        |> Assistant.send_message(text, screen: screen)
        |> sent(socket)

      {:error, :no_repository} ->
        assign(socket, :notice, :no_repository)

      {:error, _reason} ->
        assign(socket, :notice, "That message couldn't be sent.")
    end
  end

  defp sent({:ok, _message}, socket) do
    socket
    |> assign(chip?: true, notice: nil)
    |> push_event("composer:clear", %{id: "pa-input"})
    |> push_event("pa:bottom", %{})
  end

  defp sent({:error, :not_found}, socket) do
    socket
    |> switch_session(nil)
    |> assign(:notice, "That chat is gone. Send it again to start a new one.")
  end

  defp sent({:error, message}, socket) when is_binary(message),
    do: assign(socket, :notice, message)

  defp sent({:error, _reason}, socket),
    do: assign(socket, :notice, "That message couldn't be sent.")

  # The session to send to, created on the first send. The window follows its
  # timeline before the message goes, so the first reply can't be missed.
  defp ensure_session(%{assigns: %{session: %{}}} = socket), do: {:ok, socket}

  defp ensure_session(socket) do
    opts =
      case socket.assigns.screen do
        %{"extra" => %{"repository_id" => repo}} when is_binary(repo) -> [repository_id: repo]
        _ -> []
      end

    case Assistant.create_session(opts) do
      # the first session can be what created the assistant: read it again
      {:ok, session} -> {:ok, socket |> load_pa() |> switch_session(session)}
      {:error, _} = error -> error
    end
  end

  # The composer's @ and # lists: agents (not the assistant itself) and
  # channels, read when the window opens.
  defp suggestions do
    %{
      agents: Agents.list_active() |> Enum.reject(&Agents.assistant?/1) |> Enum.map(& &1.name),
      channels:
        Canopy.Repositories.list_with_channels()
        |> Enum.flat_map(& &1.channels)
        |> Enum.reject(&Channels.dm?/1)
        |> Enum.map(& &1.name)
        |> Enum.uniq()
    }
  end

  defp now_ms, do: System.system_time(:millisecond)

  # -- Rendering -------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:items, items(assigns.events))
      |> assign(:now, DateTime.utc_now())

    ~H"""
    <div id="pa-shell" phx-hook="AssistantWindow">
      <div
        id="pa-state"
        hidden
        data-open={to_string(@open?)}
        data-session={@session && @session.id}
      >
      </div>

      <section
        :if={@open?}
        id="pa-window"
        role="dialog"
        aria-modal="false"
        aria-labelledby="pa-title"
        class="fixed bottom-20 right-4 z-[35] flex h-[640px] max-h-[calc(100dvh-6rem)] w-[400px] max-w-[calc(100vw-2rem)] flex-col overflow-hidden rounded-2xl border border-base-300 bg-base-100 text-base-content shadow-2xl max-sm:inset-0 max-sm:h-dvh max-sm:max-h-none max-sm:w-full max-sm:max-w-none max-sm:rounded-none max-sm:border-0"
      >
        <header class="relative flex shrink-0 items-center gap-2 border-b border-base-300 px-3 py-2">
          <.pa_mark size={28} />
          <button
            type="button"
            id="pa-title"
            class="flex min-w-0 flex-1 items-center gap-1 rounded-md px-1 py-0.5 text-left text-sm font-semibold hover:bg-base-200"
            phx-click={!@switcher? && "toggle_switcher"}
            aria-haspopup="listbox"
            aria-expanded={to_string(@switcher?)}
            aria-controls="pa-switcher"
          >
            <span class="truncate">{session_title(@session, @events)}</span>
            <.icon name="hero-chevron-down-mini" class="size-4 shrink-0 text-base-content/50" />
          </button>
          <button
            type="button"
            id="pa-new"
            class="btn btn-ghost btn-sm btn-square"
            phx-click="new_session"
            title="New session"
            aria-label="New session"
          >
            <.icon name="hero-pencil-square-mini" class="size-4" />
          </button>
          <div class="dropdown dropdown-end">
            <button
              type="button"
              tabindex="0"
              id="pa-menu"
              class="btn btn-ghost btn-sm btn-square"
              title="More"
              aria-label="More"
            >
              <.icon name="hero-ellipsis-horizontal-mini" class="size-4" />
            </button>
            <ul
              tabindex="0"
              class="dropdown-content menu z-10 mt-1 w-56 rounded-lg border border-base-300 bg-base-100 p-1 text-sm shadow-lg"
            >
              <li>
                <button type="button" id="pa-tuck" phx-click={JS.dispatch("canopy:pa-tuck")}>
                  Tuck the bubble away
                </button>
              </li>
              <li :if={@pa_id}>
                <.link navigate={~p"/agents/#{@pa_id}"} id="pa-settings">
                  Assistant settings
                </.link>
              </li>
            </ul>
          </div>
          <button
            type="button"
            id="pa-close"
            class="btn btn-ghost btn-sm btn-square"
            phx-click="toggle"
            phx-value-open="false"
            title="Close (Esc)"
            aria-label="Close the assistant"
          >
            <.icon name="hero-minus-mini" class="size-4" />
          </button>

          <.switcher :if={@switcher?} sessions={@sessions} q={@switcher_q} current={@session} />
        </header>

        <div id="pa-scroll" class="min-h-0 flex-1 overflow-y-auto">
          <div id="pa-stream" class="flex flex-col gap-3 px-3 py-3">
            <div :if={@more?} class="flex justify-center">
              <button
                type="button"
                id="pa-load-earlier"
                class="btn btn-ghost btn-xs text-base-content/60"
                phx-click="load_earlier"
              >
                Load earlier
              </button>
            </div>

            <.empty_state :if={@items == []} described={@described} screen={@screen} />

            <.item
              :for={item <- @items}
              :key={item_key(item)}
              item={item}
              names={@names}
              pa_name={@pa_name}
              now={@now}
            />

            <.permission_card :for={request <- @pending_permissions} request={request} names={@names} />
            <.question_card
              :for={request <- @pending_questions}
              request={request}
              names={@names}
              draft={Map.get(@question_drafts, request.id, %{})}
            />

            <div
              :if={@card}
              id="pa-activity"
              class="flex items-center gap-2 text-xs text-base-content/60"
            >
              <.pa_mark size={20} />
              <span class="loading loading-dots loading-xs text-success"></span>
              <span class="min-w-0 truncate">
                @{@pa_name} is {doing(@card)}
              </span>
              <.elapsed
                :if={@card.started_at}
                id={"pa-elapsed-#{@card.started_at}"}
                started_at={@card.started_at}
                class="ml-auto shrink-0 tabular-nums"
              />
            </div>
          </div>
        </div>

        <footer class="shrink-0 border-t border-base-300 px-3 pt-2 pb-3">
          <.notice notice={@notice} />
          <div
            :if={@described && @chip?}
            id="pa-chip"
            class="mb-2 flex min-w-0 items-center gap-1.5 rounded-full bg-secondary/10 py-0.5 pr-1 pl-2 text-xs text-secondary"
            title="Sent with your next message"
          >
            <.icon name="hero-map-pin-mini" class="size-3.5 shrink-0" />
            <span class="min-w-0 truncate">
              <b class="font-semibold">{@described.title}</b>
              <span :if={@described.attached not in [nil, ""]}> · {@described.attached}</span>
            </span>
            <button
              type="button"
              id="pa-chip-drop"
              class="ml-auto flex size-5 shrink-0 items-center justify-center rounded-full hover:bg-secondary/20"
              phx-click="drop_chip"
              aria-label="Don't send the screen with this message"
              title="Don't send the screen with this message"
            >
              <.icon name="hero-x-mark-mini" class="size-3.5" />
            </button>
          </div>
          <.composer suggestions={@suggestions} />
        </footer>
      </section>

      <button
        type="button"
        id="pa-bubble"
        phx-click="toggle"
        data-working={to_string(@bubble.working)}
        class={
          [
            "pa-bubble fixed right-4 bottom-4 z-[35] flex size-[52px] items-center justify-center rounded-full shadow-xl transition",
            "focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary",
            # a light ring so the navy disc stands off the page, dark theme included
            (@open? or !@bubble.working) && "ring-2 ring-white dark:ring-white/80",
            @open? && "bg-[#12244A] text-white max-sm:hidden",
            !@open? && @bubble.working && "ring-[3px] ring-success",
            !@open? && !@bubble.working && "hover:scale-105"
          ]
        }
        aria-label={bubble_label(@open?, @bubble, @pa_name)}
        aria-expanded={to_string(@open?)}
        aria-controls="pa-window"
      >
        <%= if @open? do %>
          <.icon name="hero-chevron-down" class="size-6" />
        <% else %>
          <.pa_mark size={52} class="pa-bubble-mark" />
          <span class="pa-tuck-label hidden text-xs font-semibold text-white">
            <span class="pa-key-mac">⌘J</span><span class="pa-key-other">Ctrl+J</span>
          </span>
          <span
            :if={@bubble.held > 0}
            id="pa-held"
            class="absolute -top-0.5 -right-0.5 flex size-5 items-center justify-center rounded-full bg-warning text-[11px] font-bold text-warning-content ring-2 ring-base-100"
            title={"#{@bubble.held} left for you"}
          >
            !
          </span>
          <span
            :if={@bubble.held == 0 and @bubble.unread > 0}
            id="pa-unread"
            class="absolute -top-0.5 -right-0.5 flex h-5 min-w-5 items-center justify-center rounded-full bg-info px-1 text-[11px] font-bold text-info-content ring-2 ring-base-100"
          >
            {@bubble.unread}
          </span>
        <% end %>
      </button>
    </div>
    """
  end

  attr :sessions, :list, required: true
  attr :q, :string, required: true
  attr :current, :any, required: true

  defp switcher(assigns) do
    assigns = assign(assigns, :groups, group_sessions(assigns.sessions))

    ~H"""
    <div
      id="pa-switcher"
      class="absolute inset-x-2 top-full z-20 mt-1 flex max-h-96 flex-col overflow-hidden rounded-xl border border-base-300 bg-base-100 shadow-xl"
      phx-click-away="close_switcher"
    >
      <div class="flex items-center gap-2 border-b border-base-300 p-2">
        <form
          id="pa-switcher-form"
          phx-change="switcher_search"
          phx-submit="switcher_search"
          class="min-w-0 flex-1"
        >
          <label class="input input-sm flex w-full items-center gap-1.5">
            <.icon name="hero-magnifying-glass-mini" class="size-4 text-base-content/50" />
            <input
              type="search"
              id="pa-switcher-q"
              name="q"
              value={@q}
              placeholder="Find a session"
              phx-debounce="150"
              autocomplete="off"
              class="grow"
            />
          </label>
        </form>
        <button
          type="button"
          id="pa-switcher-new"
          class="btn btn-primary btn-sm"
          phx-click="new_session"
        >
          <.icon name="hero-plus-mini" class="size-4" /> New
        </button>
      </div>
      <div id="pa-sessions" role="listbox" aria-label="Sessions" class="overflow-y-auto p-1">
        <p :if={@sessions == []} class="px-2 py-3 text-center text-xs text-base-content/60">
          {if @q == "", do: "No sessions yet.", else: "No session matches."}
        </p>
        <div :for={{label, sessions} <- @groups}>
          <p class="px-2 pt-2 pb-1 text-[10px] font-semibold uppercase tracking-wider text-base-content/50">
            {label}
          </p>
          <button
            :for={s <- sessions}
            type="button"
            id={"pa-session-#{s.id}"}
            role="option"
            aria-selected={to_string(@current && @current.id == s.id)}
            phx-click="pick_session"
            phx-value-id={s.id}
            class={[
              "flex w-full items-start gap-2 rounded-lg px-2 py-1.5 text-left hover:bg-base-200",
              @current && @current.id == s.id && "bg-primary/10"
            ]}
          >
            <span class="mt-1 flex size-3.5 shrink-0 items-center justify-center">
              <span :if={s.waiting?} class="size-2 rounded-full bg-warning" title="Waiting for you"></span>
              <.icon
                :if={(!s.waiting? and @current) && @current.id == s.id}
                name="hero-check-mini"
                class="size-3.5 text-primary"
              />
            </span>
            <span class="min-w-0 flex-1">
              <span class="flex items-baseline gap-2">
                <span class="min-w-0 flex-1 truncate text-sm font-medium">{s.title}</span>
                <CanopyWeb.TimelineComponents.stamp
                  :if={s.updated_at}
                  at={s.updated_at}
                  class="shrink-0 text-[11px] text-base-content/50"
                />
              </span>
              <span :if={s.last_line} class="block truncate text-xs text-base-content/60">
                {CanopyWeb.Markdown.plain(s.last_line)}
              </span>
            </span>
          </button>
        </div>
      </div>
    </div>
    """
  end

  attr :described, :any, required: true
  attr :screen, :any, required: true

  defp empty_state(assigns) do
    assigns = assign(assigns, :prompts, prompts(assigns.screen))

    ~H"""
    <div id="pa-empty" class="flex flex-col items-center gap-3 px-2 pt-6 text-center">
      <.pa_mark size={52} />
      <p class="text-sm font-medium">What can I do for you?</p>
      <p class="text-xs text-base-content/60">
        I can look things up across Canopy and change things for you. I'll ask before anything that's hard to undo.
      </p>
      <div :if={@prompts != []} class="flex w-full flex-col gap-1.5 pt-1">
        <button
          :for={{text, i} <- Enum.with_index(@prompts)}
          type="button"
          id={"pa-prompt-#{i}"}
          class="rounded-lg border border-base-300 px-3 py-1.5 text-left text-xs hover:border-primary/40 hover:bg-primary/5"
          phx-click="send"
          phx-value-body={text}
        >
          {text}
        </button>
      </div>
    </div>
    """
  end

  attr :item, :any, required: true
  attr :names, :map, required: true
  attr :pa_name, :string, required: true
  attr :now, :any, required: true

  defp item(%{item: {:message, event}} = assigns) do
    assigns = assign(assigns, :event, event)

    ~H"""
    <div
      :if={is_nil(@event.message.agent_id)}
      id={"pa-msg-#{@event.ref_id}"}
      data-from="user"
      class="ml-10 self-end rounded-2xl rounded-br-md bg-primary/10 px-3 py-2 text-sm"
    >
      <.message_text body={@event.message.body || ""} />
    </div>
    <div
      :if={@event.message.agent_id}
      id={"pa-msg-#{@event.ref_id}"}
      data-from="pa"
      class="flex gap-2"
    >
      <.pa_mark size={20} class="mt-0.5" label={"@" <> @pa_name} />
      <div class="min-w-0 flex-1 text-sm">
        <.message_text body={@event.message.body || ""} />
      </div>
    </div>
    """
  end

  defp item(%{item: {:confirm, event, resolved}} = assigns) do
    assigns = assign(assigns, event: event, resolved: resolved)

    ~H"""
    <.confirm_card event={@event} resolved={@resolved} now={@now} />
    """
  end

  defp item(%{item: {:receipt, [first | _] = events}} = assigns) do
    assigns = assign(assigns, events: events, first: first)

    ~H"""
    <.receipt id={"pa-receipt-#{@first.id}"} events={@events} />
    """
  end

  defp item(%{item: {:line, event}} = assigns) do
    assigns = assign(assigns, :event, event)

    ~H"""
    <CanopyWeb.TimelineComponents.timeline_item
      id={"pa-line-#{@event.id}"}
      event={@event}
      names={@names}
      user_name="You"
    />
    """
  end

  attr :suggestions, :map, required: true

  defp composer(assigns) do
    ~H"""
    <form
      id="pa-form"
      phx-submit="send"
      data-agents={Jason.encode!(@suggestions.agents)}
      data-teams="[]"
      data-channels={Jason.encode!(@suggestions.channels)}
      class="relative"
    >
      <div
        id="pa-suggestions"
        phx-update="ignore"
        class="absolute bottom-full left-0 z-10 mb-1 hidden w-72 max-w-full overflow-hidden rounded-lg border border-base-300 bg-base-200 shadow-lg"
      >
      </div>
      <div class="flex items-end gap-2 rounded-xl border border-base-300 bg-base-200 p-2 transition focus-within:border-primary focus-within:ring-2 focus-within:ring-primary/20">
        <div id="pa-input-wrap" phx-update="ignore" class="relative min-w-0 flex-1">
          <div id="pa-highlight" aria-hidden="true" class="composer-text composer-highlight"></div>
          <textarea
            id="pa-input"
            name="body"
            phx-hook="Composer"
            data-suggestions="#pa-suggestions"
            data-highlight="#pa-highlight"
            data-upload="off"
            rows="1"
            placeholder="Ask your assistant…"
            aria-label="Message your assistant"
            class="composer-text relative max-h-40 w-full resize-none bg-transparent outline-none focus:outline-none"
            autocomplete="off"
          ></textarea>
        </div>
        <button
          type="submit"
          id="pa-send"
          class="btn btn-primary btn-sm btn-square"
          title="Send (Enter)"
        >
          <.icon name="hero-paper-airplane-mini" class="size-4" />
        </button>
      </div>
    </form>
    """
  end

  attr :notice, :any, required: true

  defp notice(%{notice: nil} = assigns), do: ~H""

  defp notice(%{notice: :no_repository} = assigns) do
    ~H"""
    <p id="pa-notice" role="status" class="mb-2 rounded-lg bg-warning/10 px-2.5 py-1.5 text-xs">
      Add a project first, so the assistant has somewhere to work.
      <.link navigate={~p"/repositories"} class="link link-primary">Add one</.link>
    </p>
    """
  end

  defp notice(assigns) do
    ~H"""
    <p
      id="pa-notice"
      role="status"
      class="mb-2 flex items-start gap-2 rounded-lg bg-error/10 px-2.5 py-1.5 text-xs text-error"
    >
      <span class="min-w-0 flex-1">{@notice}</span>
      <button type="button" phx-click="dismiss_notice" aria-label="Dismiss" class="shrink-0">
        <.icon name="hero-x-mark-mini" class="size-3.5" />
      </button>
    </p>
    """
  end

  # The session's events as the chat shows them: messages, confirm cards with
  # their outcome folded in, consecutive receipts as one box, and a few lines.
  @doc false
  def items(events) do
    resolved =
      for %{event_type: "assistant_confirm_resolved", payload: p} <- events,
          into: %{},
          do: {p["confirm_id"], p}

    events
    |> Enum.reduce([], fn event, acc ->
      case {event.event_type, acc} do
        {"message", _} ->
          if event.message, do: [{:message, event} | acc], else: acc

        {"assistant_confirm_requested", _} ->
          [{:confirm, event, Map.get(resolved, event.payload["confirm_id"])} | acc]

        {"assistant_confirm_resolved", _} ->
          acc

        {"assistant_change", [{:receipt, group} | rest]} ->
          [{:receipt, group ++ [event]} | rest]

        {"assistant_change", _} ->
          [{:receipt, [event]} | acc]

        {_line, _} ->
          [{:line, event} | acc]
      end
    end)
    |> Enum.reverse()
  end

  defp item_key({:message, e}), do: e.id
  defp item_key({:confirm, e, _}), do: e.id
  defp item_key({:receipt, [e | _]}), do: e.id
  defp item_key({:line, e}), do: e.id

  # The assistant names a session after its first exchange (`topic`); until
  # then, the first thing you asked, as the switcher lists it.
  defp session_title(nil, _events), do: "New session"
  defp session_title(%{topic: topic}, _events) when is_binary(topic) and topic != "", do: topic

  defp session_title(_session, events) do
    case Enum.find(
           events,
           &((&1.event_type == "message" and &1.message) && is_nil(&1.message.agent_id))
         ) do
      %{message: %{body: body}} when is_binary(body) -> String.slice(body, 0, 60)
      _ -> "New session"
    end
  end

  # What the activity line says: a plain phrase for the running tool
  # ("reading messages"), never its raw id, else the card's verb.
  defp doing(card) do
    with %{tool: tool} when is_binary(tool) <- Activity.current(card),
         phrase when is_binary(phrase) <- tool_phrase(tool) do
      phrase
    else
      _ -> Activity.verb(card)
    end
  end

  @tool_phrases %{
    "messages_read" => "reading messages",
    "message_get" => "reading a message",
    "messages_search" => "searching messages",
    "channel_get" => "looking at a channel",
    "channels_list" => "looking through channels",
    "agents_list" => "looking through agents",
    "task_get" => "checking a task",
    "documents_list" => "looking through files",
    "document_get" => "reading a file",
    "schedules_list" => "checking schedules",
    "playbooks_list" => "looking through playbooks",
    "playbook_get" => "reading a playbook",
    "message_send" => "writing",
    "thread_reply" => "writing",
    "react" => "reacting",
    "session_title" => "naming this chat",
    "channel_create" => "creating a channel",
    "channel_rename" => "renaming a channel",
    "channel_move" => "moving a channel",
    "channel_archive" => "archiving a channel",
    "channel_reopen" => "reopening a channel",
    "channel_add_members" => "adding members",
    "channel_remove_members" => "removing members",
    "channel_brief_set" => "updating a brief",
    "section_create" => "creating a section",
    "section_rename" => "renaming a section",
    "section_delete" => "deleting a section",
    "agent_update" => "updating an agent",
    "playbook_update" => "updating a playbook",
    "playbook_delete" => "deleting a playbook",
    "playbook_start" => "starting a playbook",
    "assistant_decide" => "deciding",
    "memory_search" => "remembering",
    "memory_get" => "remembering",
    "memory_note_write" => "remembering",
    "memory_read" => "remembering",
    "memory_write" => "remembering",
    "notes_read" => "reading notes",
    "notes_write" => "writing notes",
    "read" => "reading a file",
    "glob" => "looking for files",
    "grep" => "searching files",
    "ls" => "looking for files",
    "webfetch" => "reading a web page",
    "websearch" => "searching the web"
  }

  @doc false
  def tool_phrase(tool) do
    name =
      tool
      |> String.downcase()
      |> String.replace_prefix("mcp__canopy__", "")
      |> String.replace_prefix("canopy_", "")

    Map.get(@tool_phrases, name)
  end

  defp bubble_label(true, _bubble, _name), do: "Close the assistant"

  defp bubble_label(false, bubble, name) do
    extra =
      cond do
        bubble.held > 0 -> ", #{bubble.held} left for you"
        bubble.unread > 0 -> ", #{bubble.unread} unread"
        bubble.working -> ", working"
        true -> ""
      end

    "Open @#{name}, your assistant" <> extra
  end

  defp group_sessions(sessions) do
    today = local_date(DateTime.utc_now())

    sessions
    |> Enum.group_by(fn s ->
      case s.updated_at && Date.diff(today, local_date(s.updated_at)) do
        0 -> "Today"
        1 -> "Yesterday"
        _ -> "Earlier"
      end
    end)
    |> then(fn groups ->
      for label <- ["Today", "Yesterday", "Earlier"],
          Map.has_key?(groups, label),
          do: {label, groups[label]}
    end)
  end

  defp local_date(%DateTime{} = at), do: at |> When.to_local_naive() |> NaiveDateTime.to_date()

  defp local_date(%NaiveDateTime{} = at),
    do: at |> DateTime.from_naive!("Etc/UTC") |> local_date()

  # Starting points for a new session, by screen.
  defp prompts(%{"screen" => "channel", "title" => title}),
    do: ["What's happening in #{title}?", "Summarise the last hour here", "Who's waiting on me?"]

  defp prompts(%{"screen" => "agent", "title" => title}),
    do: ["Change #{title}'s model", "Rewrite #{title}'s description"]

  defp prompts(%{"screen" => "playbook" <> _}),
    do: ["Explain this playbook step by step", "Start this playbook in a new channel"]

  defp prompts(%{"screen" => "agents"}), do: ["Which agents are working right now?"]
  defp prompts(_screen), do: ["Which channels need me?", "What changed today?"]
end
