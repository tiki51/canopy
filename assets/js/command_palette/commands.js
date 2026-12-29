// The command palette's `>` commands: pages, "new" screens, the theme, and the
// open channel's own actions. Each has a `when(ctx)` so it is listed only
// where it can run, and an `action` the hook carries out:
//
//   {navigate: path}              live navigation
//   {push: event, payload}        an event for the page (the channel's handlers,
//                                 or Nav's resume_engine on any page)
//   {dmPicker: true}              opens the "new direct message" modal
//   {theme: "system"|"light"|"dark"}
//   {notify: true|false}          the desktop notifications master switch
//   {archive: channelId}          Nav's archive_channel, with the Undo toast
//   {sectionStep: true}           asks which section to move the channel to
//   {assistant: true}             opens the assistant's window on a new session
//
// `ctx`: {path, paused, memoryVault (the experimental vault is on), channel: {id, kind, archived, section} | null, repoId,
// repos: [{id, name}], sections: [{id, name}] (the open channel's project),
// playbooks: [{id, name}], notify: "on" | "off" | "blocked" | "unsupported" |
// null}. No DOM here.

const PAGES = [
  ["search", "Search", "/search", "find messages turns files"],
  ["repositories", "Repositories", "/repositories", "folder repos git"],
  ["agents", "Agents", "/agents", "people bots"],
  ["teams", "Teams", "/teams", "groups"],
  ["playbooks", "Playbooks", "/playbooks", "workflows runs"],
  ["threads", "Threads", "/threads", "replies inbox"],
  ["files", "Files", "/files", "documents library uploads"],
  ["costs", "Costs", "/costs", "spend money budget"],
  ["settings", "Settings", "/settings", "preferences appearance engines"],
]

const inChannel = ctx => Boolean(ctx.channel) && !ctx.channel.archived
const inGroupChannel = ctx => inChannel(ctx) && ctx.channel.kind !== "dm"

const STATIC = [
  ...PAGES.map(([id, label, path, keywords]) => ({
    id: `go-${id}`,
    label: `Go to ${label}`,
    keywords: keywords.split(" "),
    when: ctx => ctx.path !== path,
    action: {navigate: path},
  })),
  // the memory vault's page and commands only while it is on (Settings → Memory)
  {id: "go-memory", label: "Go to Memory", keywords: ["notes", "vault", "obsidian", "remember"], when: ctx => ctx.memoryVault && ctx.path !== "/memory", action: {navigate: "/memory"}},
  {id: "ask-assistant", label: "Ask the assistant (⌘J)", keywords: ["pa", "assistant", "chat", "help", "parrot"], action: {assistant: true}},
  {id: "new-channel", label: "New channel", keywords: ["create"], action: {navigate: "/channels/new"}},
  {id: "new-dm", label: "New direct message…", keywords: ["create", "dm", "message"], action: {dmPicker: true}},
  {id: "new-note", label: "Memory: new note", keywords: ["create", "note", "vault", "remember"], when: ctx => ctx.memoryVault, action: {navigate: "/memory?new=1"}},
  {id: "new-agent", label: "New agent", keywords: ["create"], action: {navigate: "/agents/new"}},
  {id: "import-agents", label: "Import agents…", keywords: ["template", "upload", "bundle", "team"], when: ctx => ctx.path !== "/agents/import", action: {navigate: "/agents/import"}},
  {id: "agent-gallery", label: "Agent gallery", keywords: ["templates", "starter", "add"], when: ctx => ctx.path !== "/agents/gallery", action: {navigate: "/agents/gallery"}},
  {id: "new-team", label: "New team", keywords: ["create"], action: {navigate: "/teams/new"}},
  {id: "new-playbook", label: "New playbook", keywords: ["create", "workflow"], action: {navigate: "/playbooks/new"}},
  {id: "theme-system", label: "Theme: System", keywords: ["appearance", "mode", "auto"], action: {theme: "system"}},
  {id: "theme-light", label: "Theme: Light", keywords: ["appearance", "mode"], action: {theme: "light"}},
  {id: "theme-dark", label: "Theme: Dark", keywords: ["appearance", "mode", "night"], action: {theme: "dark"}},
  // the wording follows the switch in this browser; blocked still offers "on",
  // which explains itself in Settings
  {
    id: "notify-off",
    label: "Turn desktop notifications off",
    keywords: ["notifications", "alerts", "mute", "quiet", "disable"],
    when: ctx => ctx.notify === "on",
    action: {notify: false},
  },
  {
    id: "notify-on",
    label: "Turn desktop notifications on",
    keywords: ["notifications", "alerts", "unmute", "enable"],
    when: ctx => ctx.notify === "off" || ctx.notify === "blocked",
    action: {notify: true},
  },
  {
    id: "resume-engines",
    label: "Resume paused engines",
    keywords: ["billing", "usage", "limit", "release", "unpause", "hold"],
    when: ctx => ctx.paused,
    action: {push: "resume_engine"},
  },
  // the open channel's header buttons, and its Details panel
  {
    id: "details-show",
    label: "Show channel details",
    keywords: ["panel", "info", "sidebar", "members", "locks"],
    when: ctx => Boolean(ctx.channel),
    action: {push: "toggle_details", payload: {open: true}},
  },
  {
    id: "details-hide",
    label: "Hide channel details",
    keywords: ["panel", "info", "sidebar", "close"],
    when: ctx => Boolean(ctx.channel),
    action: {push: "toggle_details", payload: {open: false}},
  },
  {
    id: "stop-all",
    label: "Stop all agents here",
    keywords: ["abort", "halt", "stop"],
    when: inChannel,
    action: {push: "stop_all"},
  },
  {id: "members", label: "Channel: members", keywords: ["add", "remove", "agents"], when: inGroupChannel, action: {push: "toggle_members"}},
  {id: "task", label: "Channel: task", keywords: ["goal", "edit"], when: inChannel, action: {push: "toggle_task_form"}},
  {id: "brief", label: "Channel: brief", keywords: ["context", "edit", "instructions"], when: inChannel, action: {push: "toggle_brief_form"}},
  {id: "playbook", label: "Channel: run a playbook", keywords: ["start", "workflow"], when: inGroupChannel, action: {push: "toggle_playbook"}},
  {id: "schedules", label: "Channel: scheduled tasks", keywords: ["later", "cron", "schedule"], when: inChannel, action: {push: "toggle_schedules"}},
  {id: "budget", label: "Channel: budget", keywords: ["spend", "limit", "cost"], when: inChannel, action: {push: "toggle_budget"}},
  {
    id: "activity",
    label: "Channel: show or hide routine activity",
    keywords: ["compact", "timeline", "toggle"],
    when: ctx => Boolean(ctx.channel),
    action: {push: "toggle_activity"},
  },
  {id: "changes", label: "Channel: show changes", keywords: ["diff", "git", "files"], when: ctx => Boolean(ctx.channel), action: {push: "open_changes"}},
  {
    id: "check-in",
    label: "Channel: check in",
    keywords: ["status", "progress", "unstick", "nudge", "owner"],
    when: inChannel,
    action: {push: "check_in"},
  },
  // the check-in cadence, after Check in: "check in" is Check in's whole
  // phrase, which outranks the others (and a recent one), so Enter still runs
  // Check in. The palette doesn't know the cadence; a pick that changes
  // nothing flashes.
  ...[["5m", "every 5 minutes"], ["15m", "every 15 minutes"], ["1h", "every hour"]].map(([every, words]) => ({
    id: `check-in-every-${every}`,
    label: `Channel: check in ${words}`,
    keywords: ["schedule", "cadence", "automatic", "repeat"],
    when: inChannel,
    action: {push: "set_check_in_cadence", payload: {every}},
  })),
  {
    id: "check-in-off",
    label: "Channel: stop checking in",
    keywords: ["schedule", "cadence", "off", "automatic"],
    when: inChannel,
    action: {push: "set_check_in_cadence", payload: {every: "off"}},
  },
  {
    id: "library",
    label: "Channel: attach from the library",
    keywords: ["files", "documents", "share"],
    when: inChannel,
    action: {push: "open_library", payload: {target: "main"}},
  },
]

// Every command that can run here, in catalog order; one "New channel in
// <repo>" per repository (the current one first) and one "Start playbook"
// per enabled playbook.
export function commands(ctx) {
  const listed = STATIC.filter(command => !command.when || command.when(ctx))

  const repos = [...(ctx.repos || [])].sort((a, b) => (b.id === ctx.repoId) - (a.id === ctx.repoId))
  const perRepo = repos.map(repo => ({
    id: `new-channel-in-${repo.id}`,
    label: `New channel in ${repo.name}`,
    keywords: ["create"],
    action: {navigate: `/channels/new?repository_id=${encodeURIComponent(repo.id)}`},
  }))

  const playbooks = (ctx.playbooks || []).map(playbook => ({
    id: `start-playbook-${playbook.id}`,
    label: `Start playbook: ${playbook.name}`,
    keywords: ["run", "workflow"],
    action: {navigate: `/playbooks/${encodeURIComponent(playbook.id)}/start`},
  }))

  // the open channel's place in the sidebar
  const tidy = !inGroupChannel(ctx) ? [] : [
    {
      id: "archive-channel",
      label: "Archive this channel",
      keywords: ["close", "done", "tidy", "hide"],
      action: {archive: ctx.channel.id},
    },
    ...((ctx.sections || []).length === 0 ? [] : [{
      id: "move-to-section",
      label: "Move to section…",
      keywords: ["group", "file", "folder", "organize", "sidebar"],
      action: {sectionStep: true},
    }]),
  ]

  const at = listed.findIndex(command => command.id === "new-dm")
  return [...listed.slice(0, at), ...perRepo, ...listed.slice(at), ...tidy, ...playbooks]
}
