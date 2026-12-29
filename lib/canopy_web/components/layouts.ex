defmodule CanopyWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use CanopyWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://hexdocs.pm/phoenix/scopes.html)"

  attr :repositories, :list, default: [], doc: "repositories with :channels, from CanopyWeb.Nav"
  attr :dms, :list, default: [], doc: "direct-message channels, from CanopyWeb.Nav"
  attr :agents, :list, default: [], doc: "active agents, from CanopyWeb.Nav"
  attr :unread, :map, default: %{}, doc: "channel_id => %{count, mentions}, from CanopyWeb.Nav"

  attr :threads_unread, :integer,
    default: 0,
    doc: "followed threads with unread replies, from CanopyWeb.Nav"

  attr :attention, :map,
    default: %{},
    doc:
      "channel_id => %{questions, permissions, approvals, playbook} waiting on the user, from CanopyWeb.Nav"

  attr :schedule_counts, :map,
    default: %{},
    doc: "agent_id => active schedules, from CanopyWeb.Nav"

  attr :engine_pauses, :list,
    required: true,
    doc: "paused engines (`Canopy.EnginePauses.list/0`), from CanopyWeb.Nav"

  attr :palette, :map,
    default: %{},
    doc: "teams and enabled playbooks for the command palette, from CanopyWeb.Nav"

  attr :current_path, :string, default: "/"
  attr :current_channel_id, :string, default: nil
  attr :current_repository_id, :string, default: nil, doc: "repository of the open channel"

  attr :agent_statuses, :map,
    default: %{},
    doc: "agent_id => :idle | :queued | :busy | :awaiting_user | :error"

  attr :setup, :string,
    default: nil,
    doc: "the first-run setup step to open the setup modal at, or nil, from CanopyWeb.Nav"

  attr :socket, :any,
    default: nil,
    doc: "the page's socket, which the setup modal (a nested LiveView) needs"

  slot :inner_block, required: true

  # The Canopy shell: a narrow workspace rail, the channels/agents sidebar, and the
  # main column. Every LiveView renders inside it; sidebar data comes from CanopyWeb.Nav.
  def app(assigns) do
    # The assistant lives in its bubble, not in the AGENTS list or the DM picker.
    assigns =
      assign(assigns, :listed_agents, Enum.reject(assigns.agents, &Canopy.Agents.assistant?/1))

    ~H"""
    <%!-- Exactly the viewport; the page itself never scrolls, only the
         columns inside do. Positioned and clipped, so an absolutely
         positioned helper deep inside (an sr-only live region in a scrolled
         feed, whose containing block would otherwise be the page) can't make
         the document taller than the window. --%>
    <%!-- Inert behind the setup modal, so focus, clicks and screen readers
         stay in it. --%>
    <div
      id="app-shell"
      class="relative flex h-dvh overflow-clip bg-base-100 text-base-content"
      inert={@setup != nil and @socket != nil}
    >
      <%!-- Below lg the rail and sidebar slide in over the page; this checkbox
      is their open state, toggled by <.menu_button> and the overlay. Ignored
      by patches, which would uncheck it: the sidebar's own actions refresh
      the nav and must leave the drawer open. Navigation closes it (app.js). --%>
      <input
        id="app-drawer"
        type="checkbox"
        class="peer sr-only"
        aria-hidden="true"
        tabindex="-1"
        phx-update="ignore"
      />
      <label
        for="app-drawer"
        id="app-drawer-overlay"
        class="fixed inset-0 z-30 hidden bg-black/40 peer-checked:block lg:hidden"
        aria-label="Close the menu"
      ></label>
      <div
        id="app-nav"
        class="fixed inset-y-0 left-0 z-40 flex -translate-x-full shadow-xl transition-transform duration-200 peer-checked:translate-x-0 lg:static lg:translate-x-0 lg:shadow-none"
      >
        <nav
          id="rail"
          class="flex w-14 shrink-0 flex-col items-center gap-1 border-r border-base-300/60 bg-neutral py-3 text-neutral-content"
          aria-label="Workspace"
        >
          <.link
            navigate={~p"/"}
            class="mb-3 flex size-9 items-center justify-center rounded-lg shadow-sm transition hover:scale-105"
            title="Canopy"
          >
            <img
              src={~p"/images/canopy-icon-64.png"}
              alt="Canopy"
              width="36"
              height="36"
              class="size-9 rounded-lg"
            />
          </.link>
          <.rail_link
            id="rail-search"
            navigate={~p"/search"}
            icon="hero-magnifying-glass"
            title="Search"
            active={@current_path == "/search"}
          />
          <.rail_link
            navigate={~p"/repositories"}
            icon="hero-folder"
            title="Repositories"
            active={@current_path == "/repositories"}
          />
          <.rail_link
            navigate={~p"/agents"}
            icon="hero-cpu-chip"
            title="Agents"
            active={
              String.starts_with?(@current_path, "/agents") or
                String.starts_with?(@current_path, "/teams")
            }
          />
          <.rail_link
            id="rail-playbooks"
            navigate={~p"/playbooks"}
            icon="hero-book-open"
            title="Playbooks"
            active={String.starts_with?(@current_path, "/playbooks")}
          />
          <.rail_link
            id="rail-threads"
            navigate={~p"/threads"}
            icon="hero-chat-bubble-left-right"
            title={threads_title(@threads_unread)}
            active={@current_path == "/threads"}
            badge={@threads_unread}
          />
          <.rail_link
            navigate={~p"/files"}
            icon="hero-paper-clip"
            title="Files"
            active={@current_path == "/files"}
          />
          <.rail_link
            :if={@palette[:memory_vault] == true}
            id="rail-memory"
            navigate={~p"/memory"}
            icon="hero-light-bulb"
            title="Memory"
            active={@current_path == "/memory"}
          />
          <.rail_link
            navigate={~p"/costs"}
            icon="hero-banknotes"
            title="Costs"
            active={@current_path == "/costs"}
          />
          <.rail_link
            navigate={~p"/settings"}
            icon="hero-cog-6-tooth"
            title="Settings"
            active={@current_path == "/settings"}
          />
          <div class="mt-auto">
            <.theme_toggle />
          </div>
        </nav>

        <aside
          id="sidebar"
          class="relative flex w-64 shrink-0 flex-col overflow-y-auto [overflow-anchor:none] border-r border-base-300 bg-base-200"
          aria-label="Channels and agents"
          phx-hook="SidebarScroll"
        >
          <div class="px-3 pt-3">
            <CanopyWeb.CommandPalette.open_button />
          </div>

          <div class="flex items-center justify-between px-4 pt-3 pb-2">
            <span class="text-[11px] font-semibold uppercase tracking-wider text-base-content/60">
              Channels
            </span>
            <.link
              navigate={~p"/channels/new"}
              class={[
                "flex size-6 items-center justify-center rounded-md text-base-content/60 transition",
                "hover:bg-base-300 hover:text-base-content",
                @current_path == "/channels/new" && "bg-base-300 text-base-content"
              ]}
              title="New channel"
              id="sidebar-new-channel"
            >
              <.icon name="hero-plus" class="size-4" />
            </.link>
          </div>

          <div
            :if={@repositories == []}
            class="mx-3 mb-3 rounded-lg border border-dashed border-base-300 p-3 text-xs text-base-content/60"
          >
            No repositories yet.
            <.link navigate={~p"/repositories"} class="link link-primary">Add one</.link>
            to create channels.
          </div>

          <%!-- Menus, naming in place and drag for the project blocks
               (assets/js/hooks/sidebar_channels.js). On a wrapper because
               #sidebar already carries SidebarScroll. --%>
          <div id="sidebar-projects" phx-hook="SidebarChannels">
            <CanopyWeb.Sidebar.project
              :for={repository <- @repositories}
              repository={repository}
              current_channel_id={@current_channel_id}
              unread={@unread}
              attention={@attention}
            />
          </div>

          <div class="mt-2 flex items-center justify-between px-4 pt-2 pb-2">
            <span class="text-[11px] font-semibold uppercase tracking-wider text-base-content/60">
              Direct messages
            </span>
            <button
              type="button"
              id="sidebar-new-dm"
              class="flex size-6 items-center justify-center rounded-md text-base-content/60 transition hover:bg-base-300 hover:text-base-content"
              title="New direct message"
              phx-click="open_picker"
              phx-target="#dm-picker-component"
            >
              <.icon name="hero-plus" class="size-4" />
            </button>
          </div>
          <ul id="sidebar-dms" class="flex flex-col gap-px px-2 pb-2">
            <li :for={dm <- @dms}>
              <.link
                navigate={~p"/channels/#{dm.id}"}
                id={"sidebar-dm-#{dm.id}"}
                data-active={dm.id == @current_channel_id}
                title={"#{Canopy.Channels.dm_label(dm)} · #{dm.repository.name}"}
                class={[
                  "flex items-center gap-1.5 rounded-md px-2 py-1 text-sm transition",
                  dm.id == @current_channel_id &&
                    "bg-primary/10 dark:bg-primary/15 text-primary font-medium",
                  dm.id != @current_channel_id &&
                    "text-base-content/80 hover:bg-base-300 hover:text-base-content",
                  dm.status == "archived" && "opacity-50"
                ]}
              >
                <.icon name="hero-chat-bubble-left-right-mini" class="size-3.5 shrink-0 opacity-60" />
                <span class={["truncate", unread_class(@unread, dm.id, @current_channel_id)]}>
                  {Canopy.Channels.dm_label(dm)}
                </span>
                <span class="ml-auto flex shrink-0 items-center gap-1">
                  <.attention_mark attention={@attention} channel_id={dm.id} />
                  <.unread_mark
                    unread={@unread}
                    channel_id={dm.id}
                    current_id={@current_channel_id}
                  />
                </span>
              </.link>
            </li>
            <li :if={@dms == []} class="px-2 text-xs text-base-content/60">
              Click an agent below to start one
            </li>
          </ul>

          <div class="flex items-center justify-between px-4 pt-2 pb-2">
            <span class="text-[11px] font-semibold uppercase tracking-wider text-base-content/60">
              Agents
            </span>
            <.link
              navigate={~p"/agents"}
              class="flex size-6 items-center justify-center rounded-md text-base-content/60 transition hover:bg-base-300 hover:text-base-content"
              title="Manage agents"
            >
              <.icon name="hero-adjustments-horizontal" class="size-4" />
            </.link>
          </div>
          <ul class="flex flex-col gap-px px-2 pb-4">
            <%= for {group, agents} <- Canopy.Agents.grouped(@listed_agents) do %>
              <li
                :if={group}
                id={"sidebar-group-#{group_slug(group)}"}
                class="px-2 pb-0.5 pt-2 text-[10px] font-semibold uppercase tracking-wider text-base-content/60 first:pt-0"
              >
                {group}
              </li>
              <li :for={agent <- agents}>
                <.link
                  navigate={~p"/agents/#{agent.id}"}
                  id={"sidebar-agent-#{agent.id}"}
                  data-active={@current_path == "/agents/#{agent.id}"}
                  title={"@#{agent.name}" <> if(agent.role, do: " · " <> agent.role, else: "")}
                  class={[
                    "flex items-center gap-2 rounded-md px-2 py-1 text-sm transition",
                    @current_path == "/agents/#{agent.id}" &&
                      "bg-primary/10 dark:bg-primary/15 text-primary font-medium",
                    @current_path != "/agents/#{agent.id}" &&
                      "text-base-content/80 hover:bg-base-300 hover:text-base-content"
                  ]}
                >
                  <.status_dot status={Map.get(@agent_statuses, agent.id, :idle)} />
                  <span class="shrink-0">@{agent.name}</span>
                  <span
                    :if={agent.role}
                    class={[
                      "min-w-0 truncate text-[11px]",
                      @current_path == "/agents/#{agent.id}" && "text-primary/70",
                      @current_path != "/agents/#{agent.id}" && "text-base-content/60"
                    ]}
                  >
                    {agent.role}
                  </span>
                  <span
                    :if={Map.get(@schedule_counts, agent.id, 0) > 0}
                    id={"schedules-#{agent.id}"}
                    class="ml-auto flex shrink-0 items-center gap-0.5 text-[10px] text-base-content/60"
                    title={"#{Map.get(@schedule_counts, agent.id)} scheduled"}
                  >
                    <.icon name="hero-clock-mini" class="size-3" />
                    {Map.get(@schedule_counts, agent.id)}
                  </span>
                </.link>
              </li>
            <% end %>
            <li :if={@listed_agents == []} class="px-2 text-xs text-base-content/60">no agents</li>
          </ul>
        </aside>
      </div>

      <main id="main" tabindex="-1" class="flex min-w-0 flex-1 flex-col overflow-hidden outline-none">
        <.engine_pause_banner pauses={@engine_pauses} />
        {render_slot(@inner_block)}
      </main>

      <.live_component
        module={CanopyWeb.DmPicker}
        id="dm-picker-component"
        repositories={@repositories}
        agents={@listed_agents}
        current_repository_id={@current_repository_id}
      />

      <%!-- Desktop notifications and the "(n)" title prefix
           (assets/js/hooks/notifier.js): where you are and how much waits
           on you; the "canopy:notify" notes Nav pushes land here. --%>
      <div
        id="canopy-notifier"
        phx-hook="Notifier"
        hidden
        data-channel-id={@current_channel_id}
        data-attention={attention_total(@attention)}
        data-attention-channel={attention_channel(@attention)}
      >
      </div>

      <%!-- Outside #app-nav for the same reason as the DM picker; the dialog
           opens in the top layer anyway. --%>
      <CanopyWeb.CommandPalette.palette
        items={CanopyWeb.CommandPalette.items(@repositories, @dms, @agents, @palette)}
        badges={CanopyWeb.CommandPalette.badges(@unread, @attention)}
        context={
          CanopyWeb.CommandPalette.context(%{
            current_channel_id: @current_channel_id,
            current_repository_id: @current_repository_id,
            current_path: @current_path,
            paused: @engine_pauses != [],
            memory_vault: @palette[:memory_vault] == true,
            sections: CanopyWeb.CommandPalette.sections(@repositories, @current_repository_id)
          })
        }
      />
    </div>

    <%!-- First-run setup (CanopyWeb.OnboardingLive), over the shell. --%>
    {@setup && @socket &&
      live_render(@socket, CanopyWeb.OnboardingLive, id: "setup", session: %{"step" => @setup})}

    <.flash_group flash={@flash} />

    <%!-- The personal assistant's bubble and window (CanopyWeb.AssistantLive),
         outside the shell so the setup modal's inert doesn't reach it. Sticky:
         the same process and DOM through every live navigation. Hidden, never
         removed, behind the setup modal: unrendering it would end it. --%>
    <div :if={@socket} id="pa-root" class={@setup && "hidden"}>
      {live_render(@socket, CanopyWeb.AssistantLive, id: "assistant", sticky: true)}
    </div>

    <%!-- The sidebar's row and section menu (built by SidebarChannels on
         each open; popover="auto" puts it in the top layer) and the Undo
         toast after an archive (UndoToast, on "canopy:channel_archived").
         Both belong to their hooks. --%>
    <div
      id="sidebar-menu"
      popover="auto"
      role="menu"
      phx-update="ignore"
      class="sidebar-menu"
    >
    </div>
    <%!-- The section editor's emoji picker (assets/js/sidebar/emoji_picker.js),
         opened from the icon slot; built by the hook on first open. --%>
    <div
      id="sidebar-emoji-picker"
      popover="auto"
      role="dialog"
      aria-label="Choose a section icon"
      phx-update="ignore"
      class="sidebar-menu emoji-picker"
    >
    </div>
    <div id="sidebar-undo-toast" phx-hook="UndoToast" phx-update="ignore" aria-live="polite"></div>
    """
  end

  # One row per paused engine, red first (no reset time), as
  # `Canopy.EnginePauses.list/0` orders them. Nav handles `resume_engine` on
  # every page.
  attr :pauses, :list, required: true

  defp engine_pause_banner(assigns) do
    ~H"""
    <div
      :if={@pauses != []}
      id="engine-pauses"
      class="shrink-0 divide-y divide-base-300 border-b border-base-300"
    >
      <div
        :for={p <- @pauses}
        id={"engine-pause-#{p.engine}"}
        data-tone={if p.resets_at, do: "warning", else: "error"}
        role="status"
        class={[
          "flex flex-wrap items-center gap-3 px-4 py-2 text-sm",
          if(p.resets_at, do: "bg-warning/10", else: "bg-error/10")
        ]}
      >
        <.icon
          name={if p.resets_at, do: "hero-pause", else: "hero-exclamation-triangle"}
          class={["size-5 shrink-0", if(p.resets_at, do: "text-warning", else: "text-error")]}
        />
        <span class="min-w-0 flex-1" title={p.detail}>
          <span class="font-semibold">{Canopy.Engine.label(p.engine)} is paused: {p.reason}.</span>
          <%= if p.resets_at do %>
            Resets at
            <time datetime={DateTime.to_iso8601(p.resets_at)}>{CanopyWeb.TimelineComponents.reset_text(
              p.resets_at
            )}</time>
            <span class="text-base-content/60">(<CanopyWeb.TimelineComponents.countdown
                id={"engine-pause-#{p.engine}-countdown-#{DateTime.to_unix(p.resets_at)}"}
                until={DateTime.to_unix(p.resets_at, :millisecond)}
              />)</span>.
          <% else %>
            Agents on {Canopy.Engine.label(p.engine)} wait until you release it.
          <% end %>
          {pause_counts(p)}
        </span>
        <button
          type="button"
          id={"resume-engine-#{p.engine}"}
          phx-click="resume_engine"
          phx-value-engine={p.engine}
          class={["btn btn-xs btn-outline", if(p.resets_at, do: "btn-warning", else: "btn-error")]}
          aria-label={"Resume #{Canopy.Engine.label(p.engine)} now"}
        >
          {if p.resets_at, do: "Resume now", else: "Release"}
        </button>
      </div>
    </div>
    """
  end

  # "1 agent waiting, 2 on a fallback.", or "2 agents on a fallback." A zero
  # part is left out; nothing when both are.
  defp pause_counts(%{waiting: waiting, on_fallback: on_fallback}) do
    case {waiting, on_fallback} do
      {0, 0} -> nil
      {w, 0} -> agents(w) <> " waiting."
      {0, f} -> agents(f) <> " on a fallback."
      {w, f} -> "#{agents(w)} waiting, #{f} on a fallback."
    end
  end

  defp agents(1), do: "1 agent"
  defp agents(n), do: "#{n} agents"

  @doc false
  def group_slug(group), do: group |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "-")

  attr :id, :string, default: nil
  attr :navigate, :string, required: true
  attr :icon, :string, required: true
  attr :title, :string, required: true
  attr :active, :boolean, default: false
  attr :badge, :integer, default: 0

  defp rail_link(assigns) do
    ~H"""
    <.link
      id={@id}
      navigate={@navigate}
      title={@title}
      aria-label={@title}
      class={[
        "relative flex size-10 items-center justify-center rounded-lg transition",
        @active && "bg-neutral-content/15 text-neutral-content",
        !@active && "text-neutral-content/60 hover:bg-neutral-content/10 hover:text-neutral-content"
      ]}
    >
      <span
        :if={@active}
        class="absolute -left-2 top-1/2 h-5 w-1 -translate-y-1/2 rounded-r-full bg-primary"
      />
      <.icon name={@icon} class="size-5" />
      <span
        :if={@badge > 0}
        id={@id && "#{@id}-badge"}
        class="absolute -right-1 -top-1 flex h-4 min-w-4 items-center justify-center rounded-full bg-primary px-1 text-[10px] font-bold leading-none text-primary-content shadow-sm"
        data-count={@badge}
      >
        {@badge}
      </span>
    </.link>
    """
  end

  defp threads_title(0), do: "Threads"
  defp threads_title(1), do: "Threads · 1 with new replies"
  defp threads_title(n), do: "Threads · #{n} with new replies"

  attr :status, :atom, default: :idle

  @doc "Opens the rail and sidebar on small screens; hidden from lg up where they are always shown."
  def menu_button(assigns) do
    ~H"""
    <label
      for="app-drawer"
      class="btn btn-ghost btn-sm btn-square -ml-1 shrink-0 lg:hidden"
      aria-label="Open the menu"
      title="Menu"
    >
      <.icon name="hero-bars-3" class="size-5" />
    </label>
    """
  end

  @doc "A small coloured dot for agent status; it pings while the agent is busy."
  def status_dot(%{status: :busy} = assigns) do
    ~H"""
    <span class="relative inline-flex size-2 shrink-0" data-status="busy">
      <span class="absolute inline-flex h-full w-full animate-ping rounded-full bg-success opacity-75 motion-reduce:animate-none" />
      <span class="relative inline-flex size-2 rounded-full bg-success" />
    </span>
    """
  end

  def status_dot(%{status: :awaiting_user} = assigns) do
    ~H"""
    <span
      class="inline-block size-2 shrink-0 rounded-full bg-info ring-2 ring-info/30"
      data-status="awaiting_user"
      title="Waiting on you"
    />
    """
  end

  def status_dot(%{status: :queued} = assigns) do
    ~H"""
    <span
      class="inline-block size-2 shrink-0 rounded-full bg-warning"
      data-status="queued"
      title="Waiting for its turn"
    />
    """
  end

  def status_dot(assigns) do
    ~H"""
    <span
      class={[
        "inline-block size-2 shrink-0 rounded-full",
        @status == :error && "bg-error",
        @status not in [:busy, :error] && "bg-base-content/25"
      ]}
      data-status={@status}
    />
    """
  end

  @doc """
  The standard scrollable page body for the admin screens (settings, repositories,
  agents, new channel): a sticky header with title, optional subtitle and actions,
  and a centred column for the content.
  """
  attr :title, :string, required: true
  attr :subtitle, :string, default: nil
  attr :max_width, :string, default: "max-w-3xl"
  slot :actions
  slot :inner_block, required: true

  def page(assigns) do
    ~H"""
    <header class="flex h-12 shrink-0 items-center justify-between gap-4 border-b border-base-300 px-3 sm:px-6">
      <div class="flex min-w-0 items-center gap-3">
        <.menu_button />
        <%!-- the title never shrinks for the subtitle (a shrinkable title loses a fraction of a pixel
             whenever the subtitle truncates, and shows an ellipsis); it truncates only when it alone
             is wider than the room left beside the menu button and the actions --%>
        <div class="flex min-w-0 items-center gap-3">
          <h1 class="max-w-full shrink-0 truncate text-base font-semibold">{@title}</h1>
          <p :if={@subtitle} class="min-w-0 truncate text-xs text-base-content/60">
            {@subtitle}
          </p>
        </div>
      </div>
      <div :if={@actions != []} class="flex shrink-0 items-center gap-2">
        {render_slot(@actions)}
      </div>
    </header>
    <div class="relative flex-1 overflow-y-auto">
      <div class={["mx-auto flex flex-col gap-6 px-3 py-4 sm:px-6 sm:py-6", @max_width]}>
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  @doc "A bordered section on an admin page, with a heading and optional description."
  attr :id, :string, required: true
  attr :title, :string, required: true
  attr :description, :string, default: nil
  attr :class, :any, default: nil
  slot :subtitle, doc: "a description with markup; replaces `description`"
  slot :actions
  slot :inner_block, required: true

  def panel(assigns) do
    ~H"""
    <section id={@id} class={["rounded-xl border border-base-300 bg-base-200 shadow-xs", @class]}>
      <div class="flex items-start justify-between gap-4 border-b border-base-300 px-5 py-3">
        <div class="min-w-0">
          <h2 class="text-sm font-semibold">{@title}</h2>
          <p :if={@subtitle != []} class="mt-0.5 text-xs text-base-content/60">
            {render_slot(@subtitle)}
          </p>
          <p :if={@description && @subtitle == []} class="mt-0.5 text-xs text-base-content/60">
            {@description}
          </p>
        </div>
        <div :if={@actions != []} class="flex shrink-0 items-center gap-2">
          {render_slot(@actions)}
        </div>
      </div>
      <div class="px-5 py-4">
        {render_slot(@inner_block)}
      </div>
    </section>
    """
  end

  @doc "A friendly empty-state block."
  attr :icon, :string, default: "hero-inbox"
  attr :title, :string, required: true
  attr :id, :string, default: nil
  slot :inner_block

  def empty_state(assigns) do
    ~H"""
    <div
      id={@id}
      class="flex flex-col items-center gap-2 rounded-lg border border-dashed border-base-300 px-4 py-8 text-center"
    >
      <.icon name={@icon} class="size-8 text-base-content/30" />
      <p class="text-sm font-medium">{@title}</p>
      <div :if={@inner_block != []} class="text-xs text-base-content/60">
        {render_slot(@inner_block)}
      </div>
    </div>
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="flex flex-col items-center gap-0.5 rounded-lg bg-neutral-content/10 p-1">
      <button
        class="flex size-7 cursor-pointer items-center justify-center rounded-md transition [[data-theme-source=system]_&]:bg-neutral-content/20"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
        title="System theme"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex size-7 cursor-pointer items-center justify-center rounded-md transition [[data-theme=light][data-theme-source=user]_&]:bg-neutral-content/20"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
        title="Light theme"
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex size-7 cursor-pointer items-center justify-center rounded-md transition [[data-theme=dark][data-theme-source=user]_&]:bg-neutral-content/20"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
        title="Dark theme"
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end

  # -- Unread marks -------------------------------------------------------------
  #
  # An unread channel gets a bold name and a dot; one that mentions the user
  # gets a filled count badge instead. The open channel never shows either.

  attr :unread, :map, required: true
  attr :channel_id, :string, required: true
  attr :current_id, :string, default: nil

  @doc false
  def unread_mark(assigns) do
    assigns =
      assign(
        assigns,
        :state,
        unread_state(assigns.unread, assigns.channel_id, assigns.current_id)
      )

    ~H"""
    <span
      :if={@state}
      id={"unread-#{@channel_id}"}
      data-unread={@state.count}
      data-mentions={@state.mentions}
      class={[
        "ml-auto flex shrink-0 items-center justify-center",
        @state.mentions > 0 &&
          "h-4 min-w-4 rounded-full bg-primary px-1 text-[10px] font-bold leading-none text-primary-content",
        @state.mentions == 0 && "size-2 rounded-full bg-secondary"
      ]}
      title={unread_title(@state)}
    >
      {if @state.mentions > 0, do: @state.mentions}
    </span>
    """
  end

  # Everything waiting on the user, across channels, for the title prefix.
  defp attention_total(attention),
    do: attention |> Map.values() |> Enum.map(&Canopy.Attention.total/1) |> Enum.sum()

  # The first channel with something waiting, where a collapsed "more
  # updates" notification goes.
  defp attention_channel(attention) do
    attention
    |> Enum.filter(fn {_id, entry} -> Canopy.Attention.total(entry) > 0 end)
    |> Enum.map(fn {id, _entry} -> id end)
    |> Enum.min(fn -> nil end)
  end

  # A channel with question or permission cards, or a playbook sign-off,
  # waiting on the user gets a
  # "needs you" badge, open or not: it is a state to act on, not unread news.
  attr :attention, :map, required: true
  attr :channel_id, :string, required: true

  @doc false
  def attention_mark(assigns) do
    assigns =
      assign(
        assigns,
        :total,
        Canopy.Attention.total(Map.get(assigns.attention, assigns.channel_id))
      )

    ~H"""
    <span
      :if={@total > 0}
      id={"attention-#{@channel_id}"}
      data-attention={@total}
      class="flex h-4 shrink-0 items-center gap-0.5 rounded-full bg-info px-1.5 text-[10px] font-bold leading-none text-info-content"
      title={"#{@total} #{if @total == 1, do: "thing", else: "things"} waiting on you (cards or sign-offs)"}
    >
      <.icon name="hero-question-mark-circle-micro" class="size-3" />{@total}
    </span>
    """
  end

  defp unread_state(unread, channel_id, current_id) when channel_id != current_id,
    do: Map.get(unread, channel_id)

  defp unread_state(_unread, _channel_id, _current_id), do: nil

  defp unread_class(unread, channel_id, current_id) do
    if unread_state(unread, channel_id, current_id), do: "font-semibold text-base-content"
  end

  defp unread_title(%{count: count, mentions: 0}),
    do: "#{count} unread #{if count == 1, do: "message", else: "messages"}"

  defp unread_title(%{count: count, mentions: mentions}),
    do: "#{mentions} #{if mentions == 1, do: "mention", else: "mentions"} · #{count} unread"
end
