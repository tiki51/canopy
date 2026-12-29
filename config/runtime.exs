import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/canopy start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :canopy, CanopyWeb.Endpoint, server: true
end

port =
  case Integer.parse(System.get_env("PORT", "4000")) do
    {port, ""} when port in 1..65_535 -> port
    _ -> raise "environment variable PORT must be an integer from 1 to 65535"
  end

config :canopy, CanopyWeb.Endpoint, http: [port: port]

# Shared documents live next to the database by default (canopy_dev.db →
# canopy_dev_files/). CANOPY_FILES_DIR moves them; CANOPY_MAX_UPLOAD_MB caps a file.
# Never in tests: an agent shell's inherited env must not point a test run at
# the user's files.
if config_env() != :test do
  if dir = System.get_env("CANOPY_FILES_DIR") do
    config :canopy, files_dir: dir
  end

  # The memory vault lives next to the database too (canopy_dev.db →
  # canopy_dev_vault/); CANOPY_VAULT_DIR moves it.
  if dir = System.get_env("CANOPY_VAULT_DIR") do
    config :canopy, vault_dir: dir
  end

  # The vault is experimental and off until turned on in Settings → Memory,
  # which imports the old memories and NOTES.md files the first time.
  # CANOPY_VAULT_MIGRATE=1 turns it on at boot and imports what's pending;
  # CANOPY_MEMORY_VAULT=1 keeps it on whatever the setting says (e2e).
  config :canopy,
    vault_migrate: System.get_env("CANOPY_VAULT_MIGRATE") == "1",
    memory_vault_forced: System.get_env("CANOPY_MEMORY_VAULT") == "1"
end

if mb = System.get_env("CANOPY_MAX_UPLOAD_MB") do
  config :canopy, max_upload_bytes: String.to_integer(mb) * 1024 * 1024
end

if config_env() == :dev do
  # Reload browser tabs when matching files change. CANOPY_LIVE_RELOAD=0 turns
  # it off: the e2e suite sets it, so an edit elsewhere in the checkout can't
  # reload the page under a running test.
  patterns =
    if System.get_env("CANOPY_LIVE_RELOAD") == "0",
      do: [],
      else: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        # Gettext translations
        ~r"priv/gettext/.*\.po$"E,
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/canopy_web/router\.ex$"E,
        ~r"lib/canopy_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]

  config :canopy, CanopyWeb.Endpoint, live_reload: [web_console_logger: true, patterns: patterns]

  # How long a Claude Code turn may print nothing before it is killed (120 s by
  # default). The e2e suite shortens it so a spec can wait past it.
  if ms = System.get_env("CANOPY_CLAUDE_STALL_MS") do
    config :canopy, :claude_code, stall_ms: String.to_integer(ms)
  end

  if ms = System.get_env("CANOPY_CODEX_STALL_MS") do
    config :canopy, :codex, stall_ms: String.to_integer(ms)
  end
end

if config_env() == :prod do
  database_path =
    System.get_env("DATABASE_PATH") ||
      raise """
      environment variable DATABASE_PATH is missing.
      For example: /etc/canopy/canopy.db
      """

  case File.mkdir_p(Path.dirname(database_path)) do
    :ok ->
      :ok

    {:error, reason} ->
      raise "could not create database directory: #{reason |> :file.format_error() |> List.to_string()}"
  end

  config :canopy, Canopy.Repo,
    database: database_path,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "5")

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  public_url = System.get_env("CANOPY_URL", "http://127.0.0.1:#{port}")

  uri =
    case URI.new(public_url) do
      {:ok, uri} -> uri
      {:error, _part} -> raise "environment variable CANOPY_URL must be a valid URL"
    end

  unless uri.scheme in ["http", "https"] and uri.host in ["127.0.0.1", "localhost"] and
           uri.port in 1..65_535 and
           uri.path in [nil, "", "/"] and is_nil(uri.query) and is_nil(uri.fragment) and
           is_nil(uri.userinfo) do
    raise "environment variable CANOPY_URL must be a loopback http or https origin without a path"
  end

  public_url = String.trim_trailing(public_url, "/")
  config :canopy, public_url: public_url

  config :canopy, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :canopy, CanopyWeb.Endpoint,
    url: [host: uri.host, port: uri.port, scheme: uri.scheme],
    check_origin: [public_url, "//127.0.0.1", "//localhost", "//[::1]"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      # Canopy is local-first: never listen beyond loopback in v0.
      ip: {127, 0, 0, 1}
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :canopy, CanopyWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :canopy, CanopyWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
