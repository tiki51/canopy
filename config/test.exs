import Config

# Configure your database
#
# Each partition of `mix test --partitions N` (MIX_TEST_PARTITION=1..N, see
# scripts/test-partitioned.sh) gets its own database and files directory:
# SQLite has a single writer, so partitions can't share one.
config :canopy, Canopy.Repo,
  database: Path.expand("../canopy_test#{System.get_env("MIX_TEST_PARTITION")}.db", __DIR__),
  pool_size: 5,
  pool: Ecto.Adapters.SQL.Sandbox

# Document bytes for tests go under _build so they never mix with dev files.
config :canopy,
  files_dir:
    Path.expand("../_build/test/tmp/files#{System.get_env("MIX_TEST_PARTITION")}", __DIR__)

# The memory vault (Canopy.Vault): each test that touches it owns a dir of its
# own under this one (`setup :vault`, Canopy.VaultHelpers); a test that owns
# none reads an empty vault and may not write. Git, the boot index, the
# cross-instance lock and migration are off; sweeps aren't throttled.
config :canopy,
  vault_dir:
    Path.expand("../_build/test/tmp/vault#{System.get_env("MIX_TEST_PARTITION")}", __DIR__),
  vault_dir_guard: Path.expand("../_build/test", __DIR__),
  vault_owned_writes_only: true,
  vault_git: false,
  vault_sweep_ms: 0,
  vault_boot_index: false,
  vault_lock: false,
  vault_migrate: false

# A reset's backup is a stub file under _build: VACUUM INTO can't run inside the
# sandbox's transaction (Canopy.Environment.Backup has its own unboxed test).
config :canopy, :environment_backup, Canopy.Environment.FakeBackup

# Settings → Memory's "Reveal in Finder" opens nothing in tests; the stub
# tells the test process instead.
config :canopy, :reveal, CanopyWeb.RevealStub

# The Memory page reloads on every vault broadcast instead of coalescing a
# burst for 150 ms, so a render right after a write sees it.
config :canopy, :memory_refresh_ms, 0

# Tests index documents themselves (Canopy.Search.Backfill.run/0); the boot task
# would race the sandbox.
config :canopy, :search_backfill, false

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :canopy, CanopyWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "/MtOdacxgtug40rj9U5jDzZJdMgmDMIhQqUl60dOgK/3QdtQ5uwxw+UrYw6Ug1Vn",
  server: false

# Phoenix.ConnTest addresses every request to www.example.com.
config :canopy, extra_hosts: ["www.example.com"]

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# The runtime talks to a Mox double in tests; the real client is exercised with Req.Test.
config :canopy, Oban, testing: :manual

# Claude Code turns spawn a script that prints canned stream-json (see test/support/fake_claude.sh).
# Transcripts are read from fixtures, never the real ~/.claude (tests that read one
# point `config_dir` at test/support/claude_code_fixtures/transcripts).
config :canopy, :claude_code,
  binary: Path.expand("../test/support/fake_claude.sh", __DIR__),
  default_config_dir: Path.expand("../test/support/claude_code_fixtures/none", __DIR__)

# Codex turns spawn a script that speaks canned JSON-RPC (see test/support/fake_codex.sh).
# Its config dir is a fixture, never the real ~/.codex; the model list is never cached,
# so no test sees another's.
config :canopy, :codex,
  binary: Path.expand("../test/support/fake_codex.sh", __DIR__),
  default_config_dir: Path.expand("../test/support/codex_fixtures/home", __DIR__),
  models_cache_ms: 0,
  rename_ack_ms: 1_000

# The repository page's MCP inventory reads config files from fixtures, never
# the real home (see Canopy.MCP.Inventory).
config :canopy, :mcp_inventory,
  home: Path.expand("../test/support/mcp_fixtures/claude/home", __DIR__),
  managed_path: Path.expand("../test/support/mcp_fixtures/none/managed-mcp.json", __DIR__),
  config_home: Path.expand("../test/support/mcp_fixtures/opencode/global", __DIR__),
  opencode_config: nil

# First-run setup prefills the display name from `git config --global user.name`;
# tests answer for git instead of shelling out (see CanopyWeb.OnboardingLive).
config :canopy, :git_user_name, ""

config :canopy, :opencode,
  base_url: "http://opencode.test",
  client: Canopy.OpenCode.ClientMock,
  req_options: [plug: {Req.Test, Canopy.OpenCode.Client}],
  start_streams: false

# GitHub watches talk to a Mox double; Canopy.GitHub.CLI's own tests run the
# fake `gh` (test/support/fake_gh.sh), never the real one.
config :canopy, :github,
  client: Canopy.GitHub.Mock,
  binary: Path.expand("../test/support/fake_gh.sh", __DIR__)

# Playbook sharing reads an in-memory repository
# (test/support/fake_remote.ex), never gh; the Refresher doesn't tick.
config :canopy, :playbook_sharing,
  remote: Canopy.Playbooks.Sharing.FakeRemote,
  tick: false

# A channel that goes quiet says so at once (Canopy.Runtime.ChannelServer's
# quiet check), so tests assert on the signal without waiting.
config :canopy, :quiet_ms, 0

# MCP tests stand a turn's trigger in for the personal assistant's turn gate
# (Canopy.Runtime.turn_trigger/2, app env :turn_trigger_hook).
config :canopy, :turn_trigger_hook?, true
