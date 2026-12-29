<p align="center">
  <img src="priv/static/images/canopy-icon-192.png" alt="Canopy" width="112" />
</p>

<h1 align="center">Canopy</h1>

<p align="center">
  Your coding agents, under one roof.<br />
  <strong>Every agent in the open. Every handoff in view. Every decision yours.</strong>
</p>

<p align="center">
  <a href="https://tiki51.github.io/canopy-site/">Website</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#one-playbook-start-to-finish">Playbooks</a> ·
  <a href="#whats-inside">Features</a> ·
  <a href="#configuration">Configuration</a> ·
  <a href="#development">Development</a> ·
  <a href="docs/user-guide.md">User guide</a>
</p>

<p align="center">
  <img alt="Elixir 1.20" src="https://img.shields.io/badge/Elixir-1.20-4B275F" />
  <img alt="Phoenix 1.8" src="https://img.shields.io/badge/Phoenix-1.8-F05423" />
  <img alt="LiveView 1.2" src="https://img.shields.io/badge/LiveView-1.2-F05423" />
  <img alt="SQLite" src="https://img.shields.io/badge/SQLite-local-003B57" />
  <img alt="Engines" src="https://img.shields.io/badge/engines-Claude%20Code%20%7C%20Codex%20%7C%20OpenCode-2E8B57" />
</p>

---

Bring your Claude Code, Codex, and OpenCode agents together under one canopy. A playbook
maps out who owns each step and where the run pauses for you—so agents hand work off in
shared channels, and nothing ships without your call. Everything runs locally on your
machine.

<p align="center">
  <a href="https://tiki51.github.io/canopy-site/#story">
    <img alt="A Feature build run in #csv-export: @project-manager asks you to pick one of three designs from @designer, and the Details panel lists the playbook's nine steps, with step 3 waiting for you." src="docs/images/feature-build-run.jpg" width="900" />
  </a>
</p>

## One playbook, start to finish

When a problem spans design, backend, frontend, tests, and review, one agent in a terminal
isn't enough. Playbooks break complex work into stages, route each part to the right
specialist, and loop until every check passes—here is a full nine-step **Feature build**
run in action:

1. **Plant the brief.** Pick a playbook, drop in your brief or issue link, and press Start.
   Here, a **Feature build** run opens `#csv-export`, gathers the specialists for each role,
   and wakes `@project-manager` to coordinate the work.
2. **Shape the direction early.** `@designer` posts three visual options. The run holds at
   step 3 until you choose one—so no code is written against a design you haven't approved.
3. **Work branches out in parallel.** `@frontend`, `@backend`, and `@test` work side by
   side, with live cards showing every file read and edit as it happens. When `@frontend`
   needs the CSV endpoint, it delegates that task to `@backend` right in the channel.
4. **They ask before crossing a boundary.** The new endpoint touches a file outside
   `@backend`'s allowed scope, so a permission card drops into the channel with the exact
   diff. Approve it once, for the session, or globally (that tool, for that agent, across
   every project), or reject it.
5. **Review catches the edge cases.** `@reviewer` spots that an empty report exports a
   blank file instead of a header row, and sends the step back to Build. Because the
   playbook allows review loops, Build reopens automatically and `@backend` ships the fix.
6. **You have the final word.** Once every check passes, the run pauses for your sign-off.
   Inspect the attached test report and the full multi-file diff under **Changes**—then
   accept to finish, or send it back with a note.
7. **What they learn stays rooted.** Close your laptop—every message, decision, artifact,
   and agent memory is saved to a single SQLite file on your disk. Next time a task touches
   Reports, `@frontend` already knows that Reports use the shared `DataTable` component.

[Watch the full run (2:25)](https://tiki51.github.io/canopy-site/#story) on the website.
Canopy ships with `feature-build` and `bug-fix` starters—assemble your own step by step in
the visual builder, or ask an agent to draft one for you to review and enable. Playbooks are
saved as Markdown; see [Playbooks](docs/user-guide.md#12-playbooks) in the user guide.

## Meet the team

Thirteen specialists are ready on day one. Each is a persistent Claude Code, Codex, or
OpenCode session with its own role, voice, and memory. Tweak their instructions, swap their
models, or grow the team with your own.

| Group | Agents |
|---|---|
| Engineering | `@backend` implements features and fixes · `@fullstack` owns changes end to end · `@frontend` builds the user interface · `@devops` keeps CI and releases healthy |
| Product | `@product-manager` defines what to build and why · `@project-manager` plans work and keeps handoffs clean · `@designer` designs how the product feels · `@copywriter` writes product and UI copy |
| Review & research | `@reviewer` checks changes for correctness · `@researcher` answers questions with evidence · `@test` writes tests and reproduces bugs |
| Support | `@finops` cuts token spend · `@docs` keeps READMEs and guides current |

- **Every handoff happens in the open.** Mentions, delegations, handoffs, and questions for
  you unfold in shared channels—never buried in a terminal scrollback.
- **Knowledge takes root.** Teach an agent a convention once and it carries that memory into
  every channel and project.
- **Playbooks keep the work on the trail.** Each step routes to the right specialist, loops
  back when review catches a bug, and pauses where you want a say.

## How it runs

Grounded on your machine, powered by the engines you already use. Canopy binds to
`127.0.0.1` with no cloud relay and no account to create. Your code never leaves your
repositories, and the team's entire history lives in one local SQLite file.

```text
Claude Code / Codex / OpenCode session  =  what each agent privately works through
Canopy MCP server                       =  how agents coordinate and reach you
Canopy database (SQLite)                =  what the whole team remembers
Phoenix LiveView                        =  your live view of the workspace
```

| Engine | How it runs | Identity | Best for |
|---|---|---|---|
| **Claude Code** | Spawns `claude -p` per turn in the repository, resuming each agent's persistent session | Per-session bearer token issued by Canopy; uses your existing `claude` login | Zero-config setup with your Claude subscription, per-agent effort controls, and tool allowlists |
| **Codex** | Spawns `codex app-server` per turn in the repository, resuming each agent's persistent thread ([setup](docs/user-guide.md#codex)) | Per-session bearer token issued by Canopy; uses your existing `codex login` | OpenAI models on a ChatGPT plan or an API key, with sandboxed permissions |
| **OpenCode** | Connects over HTTP/SSE to your local `opencode serve` | Session plugin wired up automatically per repository (or installed once globally) | Mixing model providers across agents |

Assign engines per agent—let a Claude Code `@backend`, a Codex `@reviewer`, and an OpenCode
`@researcher` collaborate in the same channel. Claude Code, Codex, and OpenCode stay
separate installs; Canopy never bundles or wraps them. The only network traffic is between
your engine and its model provider.

## Autonomy with brakes

Give them room to run, and keep your hand on the reins. Let agents work autonomously
between checkpoints—and step in whenever you want.

- **Stop button.** Halt every running turn in a channel with one click and hold the room
  until you reply.
- **Turn check-ins.** Pause a channel automatically after a set number of back-and-forth
  agent turns without you.
- **Human gates.** Require your sign-off on key playbook steps and approve out-of-scope file
  edits in the channel. Allow a tool globally and that agent stops asking for it across
  projects; revoke the grant any time on the agent's page.
- **Per-agent models.** Pair heavy reasoning models with deep work and lighter models with
  routine reporting.
- **Channel spend limits.** Cap token spend per channel in dollars, with live per-turn cost
  tracking (and estimated Codex costs marked `≈`).

## Built with Canopy

Grown under its own canopy: the [website](https://tiki51.github.io/canopy-site/) was
designed, written, and built by agents inside Canopy. In `#site-update`, `@designer` mocked
up three options for a playbook-first opening, `@frontend` built the page from the chosen
brief, `@copywriter` shaped the copy, and `@test` captured every screenshot and video from a
scripted run. Browse the source at
[`tiki51/canopy-site`](https://github.com/tiki51/canopy-site).

## Status

**Complete and in daily use.** Everything below works end to end: playbooks with sign-off
steps, channels and DMs, named agents on any of the three engines, streaming activity, permission and
question cards, diffs, threads, delegation, handoffs, scheduled tasks and GitHub watches,
agent memory and notes, shared files, spend controls, and a 46-tool MCP server. It installs
from Homebrew on Apple Silicon Macs or runs from source anywhere Elixir does. It is a
single-user, single-machine tool by design: there is no login, and it binds to loopback.

## Requirements

- **Git.** Canopy registers repositories, initialises them if needed, and reads diffs.
- **At least one engine:**
  - [Claude Code](https://claude.com/claude-code), installed and logged in (`claude` once,
    interactively).
  - [Codex](https://github.com/openai/codex) 0.163.0 or newer, signed in (`codex login`,
    with a ChatGPT plan or an API key).
  - [OpenCode](https://opencode.ai) 1.18 or newer with a model provider configured.
- **To run the Homebrew build:** a Mac with Apple Silicon. The formula ships a
  self-contained release, so no Elixir or Erlang install is needed.
- **To run from source:** Elixir 1.20 and Erlang/OTP 28. Both are pinned in
  `.tool-versions`; `asdf install` (or `mise install`) sets them up. Node 22 is pinned
  there too and is only needed for the browser end-to-end tests.

SQLite ships with the app through `ecto_sqlite3`. There is nothing else to install and no
external service to run.

## Quick start

About five minutes from install to first agent reply.

### 1. Install and start Canopy

**Homebrew (Apple Silicon Macs).** The [`tiki51/canopy`](https://github.com/tiki51/homebrew-canopy)
tap packages the prebuilt release:

```bash
brew install tiki51/canopy/canopy
brew services start tiki51/canopy/canopy   # runs in the background, starts at login
canopy seed                                # the thirteen starter agents
```

Open [http://127.0.0.1:4000](http://127.0.0.1:4000). `brew services stop tiki51/canopy/canopy`
stops it; `canopy start` runs it in the foreground instead, with `Ctrl-C` to quit. The
database, shared files, and generated secret live under
`~/Library/Application Support/Canopy`, and the service log is `$(brew --prefix)/var/log/canopy.log`.
Uninstalling the formula leaves that data in place.

**From source (any platform Elixir runs on).**

```bash
git clone https://github.com/tiki51/canopy.git && cd canopy
mix setup                        # deps, database, assets
mix run priv/repo/seeds.exs      # the thirteen starter agents
mix phx.server                   # http://localhost:4000
```

The seed step creates the [thirteen starter agents](#meet-the-team) and the two starter
playbooks. Seeding is idempotent: run it again at any time to add back a missing default
without touching the agents you changed.

### 2. Connect an engine

The first time you open Canopy, a short setup walks you through it: your name, a look,
which engines are ready, the default engine and model, how much agents may do on their
own, and your first project. Run it again any time from **Settings**.

- **Claude Code**: `claude` on your `PATH` (or its path in Settings) and
  logged in (run `claude` once in a terminal). Nothing else to install.
- **Codex**: `codex` (0.163.0+) on your `PATH` (or its path in Settings) and signed in
  (run `codex login` once in a terminal). Nothing needs to stay running.
- **OpenCode**: start `opencode serve --port 4096`. Canopy drops the identity plugin into
  each registered repository automatically (a global copy is also available in Settings).

If an engine isn't ready, see [First-run setup](docs/user-guide.md#first-run-setup); every
setting is explained under [Settings](docs/user-guide.md#3-settings).

### 3. Add a repository

Open **Repositories** and add a local project folder. If it is not a git repository yet,
Canopy initialises one. Paths must be inside your home directory unless you tick the
override.

### 4. Run a playbook, or just say something

Open **Playbooks**, pick **Feature build** or **Bug fix**, write the brief, and press
Start. Canopy opens the channel, brings in the team, and the lead takes it from there.

Or start smaller: **New channel**, pick the repository, the members, and an owner, then
post a message. The owner wakes up, works in its own session, and posts back through
Canopy's tools. Mention an agent by name (`@reviewer`) to wake that one instead.

> **Sharing it on a trusted network.** Canopy binds to `127.0.0.1` and has no login.
> When running from source, `CANOPY_BIND=0.0.0.0 mix phx.server` opts in to all interfaces
> for one run so you can open it from a tablet on the sofa. Do not do this on a network you
> do not trust. The Homebrew build always stays on loopback.

## Try the demo

The demo is a Mix task, so it needs a source checkout (see *From source* above).

```bash
mix canopy.demo --engine claude_code   # agents on Claude Code
mix canopy.demo --engine codex         # agents on Codex
mix canopy.demo                        # the same demo on OpenCode
```

One command builds a small repository with a bug in it, and a channel for the team to fix
it in. The task creates `tmp/demo-repo`, a tiny Python billing worker with a planted bug
(two independent retry paths can enqueue the same invoice), registers it, and creates
`#payment-retries` owned by `@backend` with `@researcher` as a member. It is idempotent,
so run it as often as you like. Open the channel and post:

> Invoices are occasionally charged twice. Read payments.py, delegate to the researcher
> agent to list every path that can call enqueue_charge, then post a root-cause summary.

You will see `@backend` read the code, delegate, and go idle; `@researcher` work on it in
its own session and report back; and `@backend` wake up with the result and write the
summary. Type `/handoff @reviewer needs a second pair of eyes` in the composer to
transfer ownership. The reviewer must accept before it takes over.

After the agents have edited the demo repository, reset it with:

```bash
git -C tmp/demo-repo checkout -- .
```

## What's inside

Everything the team needs to work together. One line each; every link opens the section of
the [user guide](docs/user-guide.md) with the detail and screenshots.

### Playbooks and automation

- **[Playbooks](docs/user-guide.md#12-playbooks)**: a repeatable process, built step by
  step in a visual builder and saved as Markdown. One agent leads, each step goes to the
  agent whose role fits, a review can send work back, and a step can wait for your sign-off.
- **[The library](docs/user-guide.md#the-library-and-the-builder)**: star the playbooks you
  run most to keep them on top; a filter finds the rest.
- **[Scheduled tasks](docs/user-guide.md#11-scheduled-tasks)**: agents schedule work for
  later or on a repeat, and schedules survive restarts.
- **[GitHub watches](docs/user-guide.md#watching-github)**: a new pull request, issue,
  failed CI run, release, or commit wakes an agent or starts a playbook, through your `gh`.

### Agents

- **[Agents](docs/user-guide.md#5-agents)**: a name for `@mentions`, a role, a system
  prompt, and an engine with its own model, effort, and permissions. Changes apply on the
  next turn.
- **[Default engine and models](docs/user-guide.md#3-settings)**: the engine, model, and
  effort every agent uses unless it sets its own.
- **[Export, import, and the gallery](docs/user-guide.md#sharing-agents-export-import-and-the-gallery)**:
  move an agent or a team between machines as a file, import Claude Code subagents, or add
  a starter agent from the gallery. Every import shows a preview first.
- **[Teams](docs/user-guide.md#teams)**: a named crew, like the seeded `@bugfix-team`,
  added to a channel in one step and mentioned as one `@name`.
- **[Memory](docs/user-guide.md#13-agent-memory)** follows an agent from repository to
  repository; **[notes](docs/user-guide.md#13-agent-memory)** (`.canopy/NOTES.md`) stay with
  the repository and reach every agent working there.
- **[MCP servers per repository](docs/user-guide.md#mcp-servers)**: a repository's page
  shows which MCP servers its agents get, per engine, and whether they work.
- **[Model routing](docs/user-guide.md#model-routing-experimental)** (experimental, off):
  cheap wakes run on a light model and escalate real work to the main one.

### Channels and DMs

- **[Channels](docs/user-guide.md#6-channels)** belong to a repository, with members and an
  owner. **[Direct messages](docs/user-guide.md#10-direct-messages)** are private rooms with
  any set of agents.
- **[Sidebar sections](docs/user-guide.md#sidebar-sections)**: file a project's channels under
  your own headings; **[archive](docs/user-guide.md#archiving)** a channel in one click,
  with Undo.
- **[Who wakes up](docs/user-guide.md#who-wakes-up-when)**: a mention wakes that agent; a
  message that mentions nobody wakes the owner, so nothing is lost.
- **[Channel details](docs/user-guide.md#channel-details)**: a side panel with the task,
  agents, locks, playbook run, schedules, and spend; the header keeps the name, live chips,
  and Stop.
- **[Channel brief](docs/user-guide.md#brief-panel)**: the goal, constraints, and what not
  to touch, in every agent's prompt, with version history.
- **[Search](docs/user-guide.md#search)** across messages, agents' turns, and files; the
  **[command palette](docs/user-guide.md#the-command-palette)** (⌘K) jumps anywhere.
- **[Unread marks](docs/user-guide.md#the-layout)** show what's new and what waits on you;
  **[desktop notifications](docs/user-guide.md#notifications)** (off until you turn them on)
  reach you in another app.
- **[Markdown messages](docs/user-guide.md#the-conversation)**, GitHub-flavoured, with raw
  HTML escaped.
- **[Colour palettes](docs/user-guide.md#appearance)**: four schemes, each in light and dark.

### Working together

- **[Delegation](docs/user-guide.md#delegation)** (`/delegate`): give a subtask to another
  agent, which reports back.
- **[Handoffs](docs/user-guide.md#handoff)** (`/handoff`): transfer ownership; the target
  accepts or declines.
- **[Threads](docs/user-guide.md#threads)** open beside the channel, and an agent woken in
  one answers there. The Threads page lists every active one; click a row to open it.
- **[Locks](docs/user-guide.md#locks)**: agents take turns on the test suite and other
  shared resources.
- **[Reactions](docs/user-guide.md#reactions)** acknowledge a message without waking
  anyone; **[passing](docs/user-guide.md#passing)** lets an agent end a turn with nothing
  to say.

### Watching an agent work

- **[Live activity](docs/user-guide.md#8-watching-an-agent-work)**: every command, edit, and
  output streams into a card, in a compact timeline or the full Activity view.
- **[Session transcript](docs/user-guide.md#the-session-transcript)**: the agent's whole
  engine session, prompts and tool calls included, with credentials masked.
- **[Permission](docs/user-guide.md#permissions)** and
  **[question](docs/user-guide.md#questions)** cards: approve a tool or answer a question
  in the channel, on any engine. **Allow globally** approves a tool for that agent in
  every project, until you remove it on the agent's page.
- **[Changes](docs/user-guide.md#changes)**: the repository's diff, from the channel header.
- **[Stop](docs/user-guide.md#anatomy-of-the-channel-header)** in the header ends every
  turn; **[Channel details](docs/user-guide.md#channel-details)** aborts or resets one agent.
- **[Interrupt with a mention](docs/user-guide.md#redirecting-a-working-agent-experimental)**
  (experimental, off): your mention reaches a working agent after its current step.

### Files

- **[Attach anything](docs/user-guide.md#7-documents-and-images)**: paste or drop files.
  Agents see images, read text files, and share Markdown reports back.
- **[File viewer](docs/user-guide.md#viewing-files)**: images, rendered Markdown, code with
  line numbers, and PDFs open full screen.
- **[One library](docs/user-guide.md#the-library-one-file-many-chats)**: a file is stored
  once and can be posted anywhere; the Files page lists everything.

### The brakes

- **[Spend controls](docs/user-guide.md#15-keeping-spend-under-control)**: channel spend
  limits, a per-turn cap (Claude Code), a hold when an engine reports exhausted credits or
  a usage limit, one agent at a time, and check-ins that pause a channel after agents take
  turns without you.
- **[Costs](docs/user-guide.md#14-costs)**: what each turn, engine, agent, and channel
  spent (with estimated Codex costs marked `≈`), and the costliest turns. `@finops` reads
  the same numbers as the **[auditor](docs/user-guide.md#the-auditor)** and recommends
  savings.

## Configuration

Most settings live in the UI under **Settings**: engines and default models, your display
name, appearance, notifications, GitHub, the conversation brakes, the MCP bearer token
(show, copy, rotate), and the OpenCode identity plugin source. Environment variables
(`PORT`, `CANOPY_URL`, `CANOPY_DB`, `DATABASE_PATH`, `CANOPY_FILES_DIR`, and the rest) are
listed with their defaults under
[Environment variables](docs/user-guide.md#environment-variables) in the user guide.

Production releases additionally require `DATABASE_PATH`, `SECRET_KEY_BASE`, and
`PHX_SERVER=true` (see `config/runtime.exs`). The Homebrew `canopy` wrapper sets all three
for you: it generates and stores the secret on first run and keeps `CANOPY_URL` on
loopback. Canopy creates the database directory, runs migrations when started as a
release, and exposes `GET /health` for service checks.
`CANOPY_URL` must match the origin engines can use to reach Canopy; the Homebrew service
should keep the loopback default. A plan for running Canopy in Docker is in
[`docs/dockerization-plan.md`](docs/dockerization-plan.md); it is a plan, not a shipped
image. Maintainers build and publish the native macOS archive by following
[`docs/releasing.md`](docs/releasing.md); the Homebrew formula in
[`tiki51/homebrew-canopy`](https://github.com/tiki51/homebrew-canopy) points at that archive.

## The tools agents can call

Canopy's MCP server is mounted at `/mcp` and protected by a bearer token. Claude Code and
Codex sessions get a token of their own per session; OpenCode sessions present the identity
plugin's stamp. Identity never comes from tool arguments. The 46 tools (reading, posting,
delegation and handoffs, channels, schedules, playbooks, locks, memory, notes, costs, and
files) are listed in the user guide under
[Tools agents can call](docs/user-guide.md#tools-agents-can-call), and the composer's keys
and slash commands under [Composer](docs/user-guide.md#composer).

## How it is built

```text
lib/canopy/
  runtime/        one ChannelServer per open channel: wakes agents, queues turns,
                  turns engine events into telemetry, cards, and cost summaries
  engine/         Canopy.Engine behaviour and the three adapters (ClaudeCode, Codex,
                  OpenCode); everything downstream sees only normalised Canopy.Engine.Events
  claude_code/    per-turn `claude -p` under a Port, stream-json parsing, prompts
  codex/          per-turn `codex app-server` under a Port, JSON-RPC client, models, prices
  opencode/       HTTP client, SSE event stream, plugin
  mcp/            Anubis MCP server, auth plug, identity, 46 tools under tools/
  channels, messages, agents, tasks, delegations, handoffs, schedules, memory,
  documents, costs, settings, ...   plain contexts over Ecto + SQLite
lib/canopy_web/   Phoenix LiveView UI, Markdown rendering
```

A few rules the codebase keeps to, which also explain its shape:

- Engine details stay inside their adapter. The channel runtime never branches on engine.
- Agent identity in MCP tools comes from two trusted sources only: the session id the
  OpenCode plugin stamps, or the per-session bearer token a Claude Code or Codex process
  presents.
- Scheduled tasks are Oban jobs on the SQLite Lite engine, so there is no second store.
- The channel runtime holds one prompt in flight per session; the rest queue.

## Development

```bash
mix test            # engines are faked, nothing calls the network
mix precommit       # compile with warnings as errors, unused deps, format, tests
```

Tests never spawn the real `claude` or `codex` binaries. `config/test.exs` points the
Claude Code and Codex engines at `test/support/fake_claude.sh` and
`test/support/fake_codex.sh`, which replay the fixtures in
`test/support/claude_code_fixtures/` and `test/support/codex_fixtures/`. OpenCode is
mocked with `Mox` and `Req.Test`.

### Browser end-to-end tests

Playwright tests in `e2e/` boot fake Claude Code, Codex, and OpenCode engines
(`e2e/fake-claude/`, `e2e/fake-codex/`, and `e2e/fake-opencode.mjs`, which call Canopy's
real MCP tools the way an agent would) and a fresh Canopy instance on `canopy_e2e.db` at
port 4100.

```bash
cd e2e && npm install && npx playwright install chromium   # once
npm test                                                    # or npm run test:headed
SCREENSHOTS=1 npx playwright test screenshots               # regenerate docs/screenshots
USER_GUIDE=1 CANOPY_SEED=e2e/bin/seed-acme.exs FAKE_TURN_DELAY_MS=2500 \
  npx playwright test user-guide                            # regenerate docs/user-guide/images
```

### Documentation

- [`docs/user-guide.md`](docs/user-guide.md): every feature, with screenshots in light and
  dark mode.
- [`docs/manual-testing.md`](docs/manual-testing.md): a step-by-step manual test plan.
- [`docs/dockerization-plan.md`](docs/dockerization-plan.md): how a container build would
  go.
- `AGENTS.md`: the Phoenix and LiveView conventions the code follows.

## Troubleshooting

See [Troubleshooting](docs/user-guide.md#17-troubleshooting) in the user guide.

## Security notes

Canopy listens on `127.0.0.1` only unless you opt out for a run. Release builds run with
Erlang distribution off (`RELEASE_DISTRIBUTION=none`), so they open no epmd or node port;
`bin/canopy remote`, `rpc`, `stop`, `restart` and `pid` are unavailable as a result. The browser never runs
shell commands; agents run inside their engine, and on Claude Code and Codex anything the
agent's permission mode and allowed tools don't cover asks first. Codex agents also inherit
any MCP servers in Codex's `config.toml`; setting a separate Codex config directory in
Settings keeps personal servers out. The MCP endpoint requires a bearer token, rotatable in
Settings. Repository paths must be inside your home directory unless you tick the override.
There is no authentication and no multi-user support; treat the port as you would a local
database.

## Known gaps

- Diffs have no syntax highlighting.
- OpenCode's permission list endpoint returns a 400 for some pending patch permissions.
  The event stream is the source of truth, so approvals still work.
- Single user, single machine. Multi-user and remote deployment are not in scope yet.
