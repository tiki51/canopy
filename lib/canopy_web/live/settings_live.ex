defmodule CanopyWeb.SettingsLive do
  @moduledoc """
  Settings: the default engine agents without one of their own run on (with
  which engines are ready and how many agents follow it), the Claude Code and
  Codex binaries (with a version and login check), the OpenCode server URL
  (with a connection check), the `gh` binary GitHub watches use (with the same
  check), each engine's default model (and Claude Code's and Codex's default
  effort) with how many agents use it, each engine's
  light model for model routing (experimental), the local user's display name,
  appearance (light/dark mode and colour palette, kept in the browser), the
  collaboration preamble every agent is given, and the MCP section (identity
  plugin source, endpoint URL, token), and the Environment section: rerun the
  seeder, or reset Canopy from scratch (`Canopy.Environment`, rendered by
  `CanopyWeb.EnvironmentComponents`).

  Environment broadcasts reach this page through `CanopyWeb.Nav`, the only
  subscriber: it reloads every tab onto `/settings?reset=<id>` when a reset
  deleted something, and passes the step and "nothing was deleted" messages
  on to this page alone. `?reset=<id>` shows that reset's banner while it is
  still `Canopy.Environment.last_reset/0`.
  """
  use CanopyWeb, :live_view

  alias Canopy.{Agents, Environment, MCP}
  alias Canopy.Agents.Agent
  alias Canopy.OpenCode.{Client, Providers}
  alias Canopy.Runtime.Prompts
  alias Canopy.Playbooks.Sharing
  alias Canopy.Settings
  alias Canopy.Settings.Presets

  alias CanopyWeb.{
    AppearanceComponents,
    AssistantScreen,
    CodexOptions,
    EngineComponents,
    EnvironmentComponents,
    FallbackOptions,
    NotifyComponents,
    PlaybookSharing,
    PlaybookSharingComponents,
    PresetComponents
  }

  @opencode_default_fields {:opencode_default_provider, :opencode_default_model}
  @opencode_light_fields {:opencode_light_provider, :opencode_light_model}

  @impl true
  def mount(_params, _session, socket) do
    setting = Settings.get()

    if connected?(socket) do
      Settings.subscribe()
      Canopy.Vault.subscribe()
    end

    {:ok,
     socket
     |> assign(:page_title, "Settings")
     |> assign(:providers, [])
     |> assign(:providers_state, :loading)
     |> then(&if(connected?(&1), do: load_providers(&1), else: &1))
     |> assign_usage()
     |> assign(:setting, setting)
     |> assign(:opencode_form, to_form(Settings.change(setting), id: "opencode-form"))
     |> assign(:claude_form, to_form(Settings.change(setting), id: "claude-form"))
     |> assign(:claude_check, nil)
     |> assign(:claude_found, Canopy.Engine.available?("claude_code"))
     |> assign(:codex_form, to_form(Settings.change(setting), id: "codex-form"))
     |> assign(:codex_check, nil)
     |> assign(:codex_found, Canopy.Engine.available?("codex"))
     |> assign(:codex_models, [])
     |> assign(:codex_models_state, :loading)
     |> then(&if(connected?(&1), do: load_codex_models(&1), else: &1))
     |> assign(:gh_form, to_form(Settings.change(setting), id: "gh-form"))
     |> assign(:gh_check, nil)
     |> assign(:sharing_form, sharing_form(%{}, nil))
     |> assign(:sharing_on?, Sharing.config() != :not_set_up)
     |> assign(:sharing_check, nil)
     |> assign(:profile_form, to_form(Settings.change(setting), id: "profile-form"))
     |> assign(:chatter_form, to_form(Settings.change(setting), id: "chatter-form"))
     |> assign(:prompt_form, prompt_form(setting))
     |> assign(:draft_url, setting.opencode_url)
     |> assign(:health, nil)
     |> assign(:token_visible, false)
     |> assign(:plugin_path, MCP.global_plugin_path())
     |> assign(:plugin_source, MCP.plugin_source())
     |> assign(:mcp_url, MCP.url())
     |> assign(:mcp_name, MCP.registration_name())
     |> assign(:files_dir, Canopy.Documents.Store.dir())
     |> assign(:files_limit, Canopy.Documents.max_bytes())
     |> assign(:files_count, Canopy.Documents.count())
     |> assign(:files_bytes, Canopy.Documents.total_bytes())
     |> assign(:memory_form, memory_form(setting))
     |> assign(:vault_error, nil)
     |> assign(:vault_attempt, 0)
     |> assign(:vault_refresh?, false)
     |> assign_vault_switch()
     |> assign(:seed, nil)
     |> assign(:reset_result, nil)
     # Nav subscribed this process before this mount, so a step broadcast
     # after this status/0 still arrives: a tab opened mid-reset is locked too.
     |> assign(:reset, nil)
     |> lock_if_running(Environment.status())}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, assign(socket, :reset_result, reset_result(params["reset"]))}
  end

  # The banner of the reset just done, while it is the last one and deleted
  # something (a reset that failed first never reloads the tabs).
  defp reset_result(id) when is_binary(id) do
    case Environment.last_reset() do
      %{id: ^id, status: :done} = result -> result
      %{id: ^id, status: :failed, deleted?: true} = failure -> failure
      _ -> nil
    end
  end

  defp reset_result(_id), do: nil

  defp memory_form(setting), do: to_form(Settings.change(setting), id: "memory-settings-form")

  defp vault_error(reason) when is_binary(reason), do: reason
  defp vault_error(reason), do: "Couldn't switch the memory vault: #{inspect(reason)}"

  @import_retry "Turning the vault off and on again retries the import."

  defp import_error(:read_only),
    do:
      "The vault is on, but the old memory wasn't imported: another Canopy is using the vault folder. " <>
        @import_retry

  defp import_error({:io, message}),
    do: "The vault is on, but the old memory wasn't imported: #{message}. " <> @import_retry

  defp import_error(reason) when is_binary(reason),
    do: "The vault is on, but the old memory wasn't imported: #{reason}. " <> @import_retry

  defp import_error(reason),
    do:
      "The vault is on, but the old memory wasn't imported: #{inspect(reason)}. " <> @import_retry

  defp switch_vault(socket, true) do
    case Canopy.Vault.enable() do
      {:ok, setting, {:ok, _imported}} -> vault_switched(socket, setting, nil)
      {:ok, setting, {:error, reason}} -> vault_switched(socket, setting, import_error(reason))
      {:error, reason} -> vault_refused(socket, reason)
    end
  end

  defp switch_vault(socket, false) do
    case Canopy.Vault.set_enabled(false) do
      {:ok, setting} -> vault_switched(socket, setting, nil)
      {:error, reason} -> vault_refused(socket, reason)
    end
  end

  defp vault_switched(socket, setting, error) do
    socket
    |> assign(:setting, setting)
    |> assign(:memory_form, memory_form(setting))
    |> assign(:vault_error, error)
    |> assign_vault_switch()
  end

  # Forced on, the line under the switch already says why; the box going
  # back is the whole answer.
  defp vault_refused(socket, reason) do
    error = if Canopy.Vault.forced?(), do: nil, else: vault_error(reason)
    socket |> assign(:vault_error, error) |> assign_vault_switch()
  end

  # The switch shows whether the vault is on (`Vault.enabled?/0`, which
  # `CANOPY_MEMORY_VAULT=1` forces), not what the settings row says.
  defp assign_vault_switch(socket) do
    on? = Canopy.Vault.enabled?()

    socket
    |> assign(:memory_vault?, on?)
    |> assign(:vault_forced?, Canopy.Vault.forced?())
    |> assign(
      :vault_form,
      to_form(%{"memory_vault" => on?}, as: :setting, id: "memory-vault-form")
    )
    |> assign_vault()
  end

  # Off, the panel shows only the switch, so the vault isn't read at all.
  defp assign_vault(%{assigns: %{memory_vault?: false}} = socket) do
    socket
    |> assign(:vault_dir, Canopy.Vault.dir())
    |> assign(:vault_stats, nil)
    |> assign(:vault_import?, false)
    |> assign(:vault_read_only?, false)
  end

  defp assign_vault(socket) do
    stats = Canopy.Vault.stats()

    socket
    |> assign(:vault_dir, stats.dir)
    |> assign(:vault_stats, stats)
    |> assign(:vault_import?, stats.pending_import?)
    |> assign(:vault_read_only?, Canopy.Vault.Lock.read_only?(stats.dir))
  end

  # "agents 160 · repos 48 · team 6"
  defp vault_breakdown(by_scope) do
    by_kind =
      Enum.reduce(by_scope, %{}, fn
        {{kind, _id}, %{notes: n}}, acc -> Map.update(acc, kind, n, &(&1 + n))
        {:team, %{notes: n}}, acc -> Map.update(acc, :team, n, &(&1 + n))
        _other, acc -> acc
      end)

    [agent: "agents", repo: "repos", team: "team"]
    |> Enum.filter(fn {kind, _} -> Map.get(by_kind, kind, 0) > 0 end)
    |> Enum.map_join(" · ", fn {kind, label} -> "#{label} #{by_kind[kind]}" end)
  end

  # A vault warning, its `backticked` parts (a command, an env var) as code.
  defp warning_html(text) do
    code = ~r/`[^`\n]+`/

    code
    |> Regex.split(text, include_captures: true)
    |> Enum.map(fn part ->
      if Regex.match?(~r/\A`[^`\n]+`\z/, part),
        do: ["<code>", escape(String.slice(part, 1..-2//1)), "</code>"],
        else: escape(part)
    end)
    |> IO.iodata_to_binary()
    |> Phoenix.HTML.raw()
  end

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

  @impl true
  # The section on screen (the .SettingsSection hook), for the assistant: in
  # `extra` and in the title its chip and prompt show.
  def handle_event("pa_section", %{"section" => section}, socket) when is_binary(section) do
    section = String.slice(section, 0, 60)

    {:noreply,
     AssistantScreen.put(socket, %{
       "title" => "Settings › " <> section,
       "extra" => %{"section" => section}
     })}
  end

  def handle_event("validate_opencode", %{"setting" => params}, socket) do
    changeset =
      socket.assigns.setting
      |> Settings.change(opencode_attrs(params))
      |> validate_default(socket.assigns.providers)
      |> Map.put(:action, :validate)

    url = String.trim(params["opencode_url"] || "")

    {:noreply,
     socket
     |> assign(:opencode_form, to_form(changeset, id: "opencode-form"))
     |> assign(:draft_url, url)
     |> assign(:health, if(url == socket.assigns.draft_url, do: socket.assigns.health))}
  end

  # The default model is checked against the provider list; while OpenCode is
  # away its selects are disabled, so they are not submitted and keep their value.
  def handle_event("save_opencode", %{"setting" => params}, socket) do
    attrs = opencode_attrs(params)

    checked =
      socket.assigns.setting
      |> Settings.change(attrs)
      |> validate_default(socket.assigns.providers)

    result =
      if checked.errors == [],
        do: Settings.update(attrs),
        else: {:error, Map.put(checked, :action, :update)}

    case result do
      {:ok, setting} ->
        url_changed? = setting.opencode_url != socket.assigns.setting.opencode_url

        socket =
          socket
          |> assign(:setting, setting)
          |> assign(:draft_url, setting.opencode_url)
          |> assign(:opencode_form, to_form(Settings.change(setting), id: "opencode-form"))
          |> assign_usage()
          |> put_flash(:info, opencode_saved(checked))

        {:noreply, if(url_changed?, do: load_providers(socket), else: socket)}

      {:error, changeset} ->
        {:noreply, assign(socket, :opencode_form, to_form(changeset, id: "opencode-form"))}
    end
  end

  # Agents on the default start a fresh session on the new engine at their
  # next wake in each channel (the channel compares the session's engine).
  def handle_event("pick_default_engine", %{"engine" => engine}, socket) do
    before = Settings.default_engine(socket.assigns.setting)

    case Settings.put_default_engine(engine) do
      {:ok, setting} ->
        socket = socket |> assign(:setting, setting) |> assign_usage()

        message =
          if engine == before,
            do: "#{Canopy.Engine.label(engine)} is the default engine.",
            else: default_engine_saved(engine, socket.assigns.engine_usage.default)

        {:noreply, put_flash(socket, :info, message)}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Could not change the default engine.")}
    end
  end

  # Clears every active agent's own engine, after the confirmation on the button.
  def handle_event("inherit_default_engine", _params, socket) do
    {:ok, count} = Agents.inherit_default_engine()

    message =
      if count == 1,
        do: "1 agent now uses the default engine.",
        else: "#{count} agents now use the default engine."

    {:noreply, socket |> assign_usage() |> put_flash(:info, message)}
  end

  # Clears every active agent's own model (or effort) on that engine, after
  # the confirmation on the button.
  def handle_event("inherit_default", %{"engine" => engine, "kind" => kind}, socket)
      when kind in ["model", "effort"] do
    if engine in Canopy.Engine.names(),
      do: inherit_default(socket, engine, kind),
      else: {:noreply, socket}
  end

  @codex_fields [
    "codex_binary",
    "codex_config_dir",
    "codex_default_model",
    "codex_default_effort",
    "codex_light_model",
    "codex_light_effort",
    "codex_fallback"
  ]

  def handle_event("validate_codex", %{"setting" => params}, socket) do
    changeset =
      socket.assigns.setting
      |> Settings.change(Map.take(params, @codex_fields))
      |> validate_codex_models(socket.assigns.codex_models)
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:codex_form, to_form(changeset, id: "codex-form"))
     |> assign(:codex_check, nil)}
  end

  # A model or effort Codex doesn't offer is refused, as OpenCode's defaults
  # are; while the model list is away the selects are disabled, so they are
  # not submitted and keep their value.
  def handle_event("save_codex", %{"setting" => params}, socket) do
    attrs = Map.take(params, @codex_fields)

    checked =
      socket.assigns.setting
      |> Settings.change(attrs)
      |> validate_codex_models(socket.assigns.codex_models)

    result =
      if checked.errors == [],
        do: Settings.update(attrs),
        else: {:error, Map.put(checked, :action, :update)}

    case result do
      {:ok, setting} ->
        {:noreply,
         socket
         |> assign(:setting, setting)
         |> assign(:codex_form, to_form(Settings.change(setting), id: "codex-form"))
         |> assign_usage()
         |> put_flash(:info, codex_saved(checked))
         |> load_codex_models()}

      {:error, changeset} ->
        {:noreply, assign(socket, :codex_form, to_form(changeset, id: "codex-form"))}
    end
  end

  # Runs the binary named in the form (saved or not): version and login
  # state, then (once the check is back, so one app-server at a time) the
  # model list of that binary and config directory.
  def handle_event("check_codex", _params, socket) do
    binary = socket.assigns.codex_form[:codex_binary].value |> to_string() |> String.trim()
    config_dir = socket.assigns.codex_form[:codex_config_dir].value

    if binary == "" do
      {:noreply, assign(socket, :codex_check, {:error, "enter the binary first"})}
    else
      {:noreply,
       socket
       |> assign(:codex_check, :checking)
       |> assign(:codex_models_state, :loading)
       |> assign(:codex_target,
         binary: binary,
         config_dir: Canopy.Settings.Setting.normalize_config_dir(config_dir)
       )
       |> start_async(:codex_check, fn -> Canopy.Engine.Codex.check(binary, config_dir) end)}
    end
  end

  @claude_fields [
    "claude_binary",
    "claude_config_dir",
    "claude_max_budget_usd",
    "claude_default_model",
    "claude_default_effort",
    "claude_light_model",
    "claude_light_effort",
    "claude_fallback"
  ]

  def handle_event("validate_claude", %{"setting" => params}, socket) do
    changeset =
      socket.assigns.setting
      |> Settings.change(Map.take(params, @claude_fields))
      |> Map.put(:action, :validate)

    {:noreply,
     socket
     |> assign(:claude_form, to_form(changeset, id: "claude-form"))
     |> assign(:claude_check, nil)}
  end

  def handle_event("save_claude", %{"setting" => params}, socket) do
    attrs = Map.take(params, @claude_fields)
    changeset = Settings.change(socket.assigns.setting, attrs)

    case Settings.update(attrs) do
      {:ok, setting} ->
        {:noreply,
         socket
         |> assign(:setting, setting)
         |> assign(:claude_form, to_form(Settings.change(setting), id: "claude-form"))
         |> assign_usage()
         |> put_flash(:info, claude_saved(changeset))}

      {:error, changeset} ->
        {:noreply, assign(socket, :claude_form, to_form(changeset, id: "claude-form"))}
    end
  end

  # Runs the binary named in the form (saved or not): version and login state.
  def handle_event("check_claude", _params, socket) do
    binary = socket.assigns.claude_form[:claude_binary].value |> to_string() |> String.trim()
    config_dir = socket.assigns.claude_form[:claude_config_dir].value

    if binary == "" do
      {:noreply, assign(socket, :claude_check, {:error, "enter the binary first"})}
    else
      {:noreply,
       socket
       |> assign(:claude_check, :checking)
       |> start_async(:claude_check, fn -> Canopy.Engine.ClaudeCode.check(binary, config_dir) end)}
    end
  end

  def handle_event("validate_gh", %{"setting" => params}, socket) do
    changeset =
      socket.assigns.setting
      |> Settings.change(Map.take(params, ["gh_binary"]))
      |> Map.put(:action, :validate)

    {:noreply,
     socket |> assign(:gh_form, to_form(changeset, id: "gh-form")) |> assign(:gh_check, nil)}
  end

  def handle_event("save_gh", %{"setting" => params}, socket) do
    case Settings.update(Map.take(params, ["gh_binary"])) do
      {:ok, setting} ->
        {:noreply,
         socket
         |> assign(:setting, setting)
         |> assign(:gh_form, to_form(Settings.change(setting), id: "gh-form"))
         |> put_flash(:info, "Saved the gh binary; watches use it from their next check.")}

      {:error, changeset} ->
        {:noreply, assign(socket, :gh_form, to_form(changeset, id: "gh-form"))}
    end
  end

  # Playbook sharing: the repository, branch and folder playbooks are
  # shared through (`Canopy.Playbooks.Sharing`). A pasted github.com address
  # fills all three; editing clears the last check.
  def handle_event("validate_sharing", %{"sharing" => params}, socket) do
    params = PlaybookSharing.fill_from_url(params)

    {:noreply,
     socket
     |> assign(:sharing_form, sharing_form(params, :validate))
     |> cancel_async(:sharing_check)
     |> assign(:sharing_check, nil)}
  end

  def handle_event("save_sharing", %{"sharing" => params}, socket) do
    # a URL still in Repository (submitted before its change event) is parsed too
    params = PlaybookSharing.fill_from_url(params)

    case Sharing.save_config(Map.take(params, ["repo", "branch", "folder"])) do
      {:ok, _config} ->
        {:noreply,
         socket
         |> assign(:setting, Settings.get())
         |> assign(:sharing_form, sharing_form(%{}, nil))
         |> assign(:sharing_on?, true)
         |> put_flash(:info, "Saved playbook sharing.")}

      # a blank repository turns sharing off
      :not_set_up ->
        {:noreply,
         socket
         |> assign(:setting, Settings.get())
         |> assign(:sharing_form, sharing_form(%{}, nil))
         |> assign(:sharing_on?, false)
         |> assign(:sharing_check, nil)
         |> put_flash(:info, "Stopped sharing playbooks through GitHub.")}

      {:error, changeset} ->
        {:noreply,
         assign(socket, :sharing_form, to_form(changeset, as: :sharing, id: "sharing-form"))}
    end
  end

  # the form's unsaved values, so a repo can be checked before it's saved
  def handle_event("check_sharing", _params, socket) do
    form = socket.assigns.sharing_form

    config =
      PlaybookSharing.check_config(%{
        "repo" => form[:repo].value,
        "branch" => form[:branch].value,
        "folder" => form[:folder].value
      })

    {:noreply,
     socket
     |> assign(:sharing_check, :checking)
     |> start_async(:sharing_check, fn -> Sharing.check(config) end)}
  end

  # Runs the saved binary: version and login state.
  def handle_event("check_gh", _params, socket) do
    {:noreply,
     socket
     |> assign(:gh_check, :checking)
     |> start_async(:gh_check, fn -> Canopy.GitHub.status() end)}
  end

  def handle_event("check_connection", _params, socket) do
    url = socket.assigns.draft_url

    if url == "" do
      {:noreply, assign(socket, :health, {:error, "enter a server URL first"})}
    else
      {:noreply,
       socket
       |> assign(:health, :checking)
       |> start_async(:health, fn -> Client.impl().health(base_url: url) end)}
    end
  end

  def handle_event("validate_profile", %{"setting" => params}, socket) do
    changeset =
      socket.assigns.setting
      |> Settings.change(Map.take(params, ["user_display_name"]))
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :profile_form, to_form(changeset, id: "profile-form"))}
  end

  def handle_event("save_profile", %{"setting" => params}, socket) do
    case Settings.update(Map.take(params, ["user_display_name"])) do
      {:ok, setting} ->
        {:noreply,
         socket
         |> assign(:setting, setting)
         |> assign(:profile_form, to_form(Settings.change(setting), id: "profile-form"))
         |> put_flash(:info, "Display name saved.")}

      {:error, changeset} ->
        {:noreply, assign(socket, :profile_form, to_form(changeset, id: "profile-form"))}
    end
  end

  @chatter_fields [
    "chatter_pause",
    "chatter_limit",
    "serialize_turns",
    "interrupt_on_mention",
    "question_wait_minutes",
    "lock_hold_minutes"
  ]

  def handle_event("validate_chatter", %{"setting" => params}, socket) do
    changeset =
      socket.assigns.setting
      |> Settings.change(Map.take(params, @chatter_fields))
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :chatter_form, to_form(changeset, id: "chatter-form"))}
  end

  def handle_event("save_chatter", %{"setting" => params}, socket) do
    case Settings.update(Map.take(params, @chatter_fields)) do
      {:ok, setting} ->
        {:noreply,
         socket
         |> assign(:setting, setting)
         |> assign(:chatter_form, to_form(Settings.change(setting), id: "chatter-form"))
         |> put_flash(:info, chatter_saved(setting))}

      {:error, changeset} ->
        {:noreply, assign(socket, :chatter_form, to_form(changeset, id: "chatter-form"))}
    end
  end

  # A preset card saves its brakes at once.
  def handle_event("apply_preset", %{"preset" => id}, socket) do
    case Presets.get(id) do
      nil ->
        {:noreply, socket}

      preset ->
        case Settings.update(preset.attrs) do
          {:ok, setting} ->
            {:noreply,
             socket
             |> assign(:setting, setting)
             |> assign(:chatter_form, to_form(Settings.change(setting), id: "chatter-form"))
             |> put_flash(:info, "#{preset.name} preset saved. #{chatter_saved(setting)}")}

          {:error, _changeset} ->
            {:noreply, put_flash(socket, :error, "Could not apply the #{preset.name} preset.")}
        end
    end
  end

  def handle_event("validate_prompt", %{"setting" => params}, socket) do
    changeset =
      socket.assigns.setting
      |> Settings.change(prompt_attrs(params))
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, :prompt_form, to_form(changeset, id: "prompt-form"))}
  end

  def handle_event("save_prompt", %{"setting" => params}, socket) do
    case Settings.update(prompt_attrs(params)) do
      {:ok, setting} ->
        {:noreply,
         socket
         |> assign(:setting, setting)
         |> assign(:prompt_form, prompt_form(setting))
         |> put_flash(:info, prompt_saved(setting))}

      {:error, changeset} ->
        {:noreply, assign(socket, :prompt_form, to_form(changeset, id: "prompt-form"))}
    end
  end

  def handle_event("reset_prompt", _params, socket) do
    case Settings.update(%{"collaboration_prompt" => nil}) do
      {:ok, setting} ->
        {:noreply,
         socket
         |> assign(:setting, setting)
         |> assign(:prompt_form, prompt_form(setting))
         |> put_flash(:info, "Collaboration prompt reset to the one Canopy ships.")}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Could not reset the prompt.")}
    end
  end

  def handle_event("toggle_token", _params, socket) do
    {:noreply, update(socket, :token_visible, &(!&1))}
  end

  def handle_event("rotate_token", _params, socket) do
    case Settings.rotate_mcp_token() do
      {:ok, setting} ->
        {:noreply,
         socket
         |> assign(:setting, setting)
         |> put_flash(
           :info,
           "MCP token rotated. OpenCode is re-registered automatically the next time an agent is prompted."
         )}

      {:error, _changeset} ->
        {:noreply, put_flash(socket, :error, "Could not rotate the MCP token.")}
    end
  end

  # -- Memory ------------------------------------------------------------------

  # Settings → Memory → "Memory vault (experimental)". Turning it on imports
  # the old memory, so a failed import is said beside the switch, as is a
  # refusal. `vault_attempt` changes the checkbox on every flip, so a refused
  # one is patched back to the vault's real state rather than left as clicked.
  def handle_event("toggle_memory_vault", %{"setting" => %{"memory_vault" => value}}, socket) do
    {:noreply, socket |> switch_vault(value == "true") |> update(:vault_attempt, &(&1 + 1))}
  end

  # Settings → Memory: the two switches save as they're flipped.
  def handle_event("save_memory_settings", %{"setting" => params}, socket) do
    case Settings.update(Map.take(params, ~w(memory_recall show_obsidian_links))) do
      {:ok, setting} ->
        {:noreply,
         socket
         |> assign(:setting, setting)
         |> assign(:memory_form, memory_form(setting))
         |> put_flash(:info, "Saved.")}

      {:error, changeset} ->
        {:noreply, assign(socket, :memory_form, to_form(changeset, id: "memory-settings-form"))}
    end
  end

  def handle_event("reveal_vault", _params, socket) do
    case CanopyWeb.Reveal.reveal(socket.assigns.vault_dir) do
      :ok ->
        {:noreply, socket}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Couldn't open the Finder: #{inspect(reason)}")}
    end
  end

  # Old agent memories and NOTES.md files into this vault, now.
  def handle_event("import_memories", _params, socket) do
    case Canopy.Vault.import_legacy() do
      {:ok, %{notes: n}} ->
        {:noreply,
         socket
         |> assign_vault()
         |> put_flash(:info, "Imported #{n} #{if n == 1, do: "note", else: "notes"}.")}

      {:error, :read_only} ->
        {:noreply, put_flash(socket, :error, CanopyWeb.MemoryLive.read_only_text())}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, "Couldn't import: #{inspect(reason)}")}
    end
  end

  # -- Environment -------------------------------------------------------------

  # The seed runs in a task, so the button stays "Seeding…" for the whole
  # call; while a reset runs it is disabled and refused here too.
  def handle_event("rerun_seeder", _params, socket) do
    if seeding?(socket) or EnvironmentComponents.running?(socket.assigns.reset) do
      {:noreply, socket}
    else
      {:noreply,
       socket
       |> assign(:seed, {:running})
       |> start_async(:seed, &Environment.seed/0)}
    end
  end

  def handle_event("open_reset", _params, socket) do
    status = Environment.status()

    cond do
      socket.assigns.reset != nil or seeding?(socket) ->
        {:noreply, socket}

      match?({:running, _}, status) ->
        {:noreply, lock_if_running(socket, status)}

      true ->
        {:noreply,
         assign(socket, :reset, %{
           state: :confirm,
           preview: Environment.preview(),
           phrase_ok?: false,
           progress: nil,
           failure: nil,
           origin?: false
         })}
    end
  end

  def handle_event("reset_phrase", %{"phrase" => phrase}, socket) do
    case socket.assigns.reset do
      %{state: :confirm} = reset ->
        {:noreply, assign(socket, :reset, %{reset | phrase_ok?: phrase_ok?(phrase)})}

      _ ->
        {:noreply, socket}
    end
  end

  # The button is disabled until the phrase matches; a forged submit is
  # checked again here, and a second one finds the modal already running.
  def handle_event("start_reset", %{"phrase" => phrase}, socket) do
    case socket.assigns.reset do
      %{state: :confirm} ->
        if phrase_ok?(phrase), do: begin_reset(socket), else: {:noreply, socket}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("start_reset", _params, socket), do: {:noreply, socket}

  # The user confirmed this already, and the failure box says what happens.
  def handle_event("retry_reset", _params, socket) do
    case socket.assigns.reset do
      %{state: :failed} -> begin_reset(socket)
      _ -> {:noreply, socket}
    end
  end

  # A running reset can't be dismissed, whatever sends the event.
  def handle_event("close_reset", _params, socket) do
    case socket.assigns.reset do
      %{state: state} when state in [:confirm, :failed] -> {:noreply, assign(socket, :reset, nil)}
      _ -> {:noreply, socket}
    end
  end

  defp begin_reset(socket) do
    case Environment.reset() do
      {:ok, id} ->
        progress = %{id: id, step: :stopping, index: 1, total: 4}
        {:noreply, update(socket, :reset, &running(&1, progress, true))}

      {:error, :already_running} ->
        {:noreply, lock_if_running(socket, Environment.status())}
    end
  end

  defp seeding?(socket), do: socket.assigns.seed == {:running}

  defp phrase_ok?(phrase), do: String.downcase(String.trim(to_string(phrase))) == "reset"

  # A reset that is running (this tab's, another tab's, or one this tab
  # mounted into) locks the modal; one that already ended leaves the page be.
  defp lock_if_running(socket, {:running, progress}),
    do: update(socket, :reset, &running(&1, progress, false))

  defp lock_if_running(socket, _idle), do: socket

  # Already running keeps whose reset it is; anything else is another tab's,
  # unless this tab just started it.
  defp running(%{state: :running} = reset, progress, _origin?), do: %{reset | progress: progress}

  defp running(reset, progress, origin?) do
    Map.merge(reset || %{preview: nil, phrase_ok?: false}, %{
      state: :running,
      progress: progress,
      failure: nil,
      origin?: origin?
    })
  end

  @impl true
  def handle_info({:settings, :default_models_changed}, socket) do
    {:noreply, socket |> assign(:setting, Settings.get()) |> assign_usage()}
  end

  # Passed on by CanopyWeb.Nav to this page only; Nav itself reloads every
  # tab on :reset_done and on a failure after something was deleted.
  def handle_info({:environment, {:reset_step, progress}}, socket),
    do: {:noreply, update(socket, :reset, &running(&1, progress, false))}

  def handle_info({:environment, {:reset_failed, %{deleted?: false} = failure}}, socket) do
    case socket.assigns.reset do
      %{state: :running} = reset ->
        {:noreply, assign(socket, :reset, %{reset | state: :failed, failure: failure})}

      _ ->
        {:noreply, put_flash(socket, :error, EnvironmentComponents.failed_sentence(failure))}
    end
  end

  # The vault was switched on or off, here or in another tab.
  def handle_info({:memory_vault, _on?}, socket) do
    setting = Settings.get()

    {:noreply,
     socket
     |> assign(:setting, setting)
     |> assign(:memory_form, memory_form(setting))
     |> assign_vault_switch()}
  end

  # The Memory panel's counts and warnings follow the vault, read once for a
  # burst of changes (stats reads every NOTES.md and scans for symlinks).
  def handle_info({:vault, _change, _payload}, socket) do
    case Application.get_env(:canopy, :memory_refresh_ms, 150) do
      0 ->
        {:noreply, assign_vault(socket)}

      _wait when socket.assigns.vault_refresh? ->
        {:noreply, socket}

      wait ->
        Process.send_after(self(), :refresh_vault, wait)
        {:noreply, assign(socket, :vault_refresh?, true)}
    end
  end

  def handle_info(:refresh_vault, socket),
    do: {:noreply, socket |> assign(:vault_refresh?, false) |> assign_vault()}

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def handle_async(:seed, {:ok, {:ok, report}}, socket),
    do: {:noreply, assign(socket, :seed, {:ok, report, DateTime.utc_now()})}

  # A reset started between the click and the seed: the modal locks on it,
  # unless it already ended, when nothing would be left to unlock it.
  def handle_async(:seed, {:ok, {:error, :resetting}}, socket) do
    socket = assign(socket, :seed, nil)

    case Environment.status() do
      {:running, _} = status ->
        {:noreply, lock_if_running(socket, status)}

      _idle ->
        {:noreply, put_flash(socket, :error, "Canopy just finished resetting. Try again.")}
    end
  end

  def handle_async(:seed, {:ok, {:error, reason, partial}}, socket),
    do: {:noreply, assign(socket, :seed, {:error, reason, partial, DateTime.utc_now()})}

  def handle_async(:seed, {:exit, reason}, socket),
    do:
      {:noreply,
       assign(socket, :seed, {:error, "crashed (#{inspect(reason)})", nil, DateTime.utc_now()})}

  # A server that just answered may have been started since the page loaded:
  # its models make the default selects usable.
  def handle_async(:health, {:ok, result}, socket) do
    health = normalize_health(result)

    socket =
      if match?({:ok, _}, health) and socket.assigns.providers_state != :ok and
           socket.assigns.draft_url == socket.assigns.setting.opencode_url,
         do: load_providers(socket),
         else: socket

    {:noreply, assign(socket, :health, health)}
  end

  def handle_async(:providers, {:ok, {:ok, %{providers: [_ | _] = providers}}}, socket),
    do: {:noreply, socket |> assign(:providers, providers) |> assign(:providers_state, :ok)}

  def handle_async(:providers, _other, socket),
    do: {:noreply, socket |> assign(:providers, []) |> assign(:providers_state, :error)}

  def handle_async(:claude_check, {:ok, result}, socket),
    do: {:noreply, assign(socket, :claude_check, result)}

  # A check that got through has just read the model list into the cache.
  def handle_async(:codex_check, {:ok, result}, socket) do
    refresh = if match?({:ok, _}, result), do: [], else: [refresh: true]

    {:noreply,
     socket
     |> assign(:codex_check, result)
     |> load_codex_models(checked_target(socket) ++ refresh)}
  end

  def handle_async(:codex_check, {:exit, reason}, socket) do
    {:noreply,
     socket
     |> assign(:codex_check, {:error, "check crashed: #{inspect(reason)}"})
     |> load_codex_models(checked_target(socket) ++ [refresh: true])}
  end

  def handle_async(:codex_models, {:ok, {:ok, models}}, socket),
    do: {:noreply, socket |> assign(:codex_models, models) |> assign(:codex_models_state, :ok)}

  def handle_async(:codex_models, {:ok, {:error, reason}}, socket),
    do: {:noreply, codex_models_failed(socket, describe_error(reason))}

  def handle_async(:codex_models, {:exit, reason}, socket),
    do: {:noreply, codex_models_failed(socket, "crashed: #{inspect(reason)}")}

  def handle_async(:gh_check, {:ok, result}, socket),
    do: {:noreply, assign(socket, :gh_check, result)}

  def handle_async(:sharing_check, {:ok, result}, socket),
    do: {:noreply, assign(socket, :sharing_check, result)}

  def handle_async(:sharing_check, {:exit, {:shutdown, :cancel}}, socket),
    do: {:noreply, socket}

  def handle_async(:sharing_check, {:exit, reason}, socket),
    do: {:noreply, assign(socket, :sharing_check, {:error, {:gh_failed, inspect(reason)}})}

  def handle_async(:gh_check, {:exit, reason}, socket),
    do: {:noreply, assign(socket, :gh_check, {:error, "check crashed: #{inspect(reason)}"})}

  def handle_async(:claude_check, {:exit, reason}, socket),
    do: {:noreply, assign(socket, :claude_check, {:error, "check crashed: #{inspect(reason)}"})}

  def handle_async(:health, {:exit, reason}, socket) do
    {:noreply, assign(socket, :health, {:error, "check crashed: #{inspect(reason)}"})}
  end

  defp inherit_default(socket, engine, kind) do
    {:ok, count} =
      if kind == "model",
        do: Agents.inherit_default_model(engine),
        else: Agents.inherit_default_effort(engine)

    message =
      if count == 1,
        do: "1 #{Canopy.Engine.label(engine)} agent now uses the default #{kind}.",
        else: "#{count} #{Canopy.Engine.label(engine)} agents now use the default #{kind}."

    {:noreply, socket |> assign_usage() |> put_flash(:info, message)}
  end

  defp normalize_health({:ok, %{} = body}) do
    healthy = Map.get(body, "healthy", true)
    version = Map.get(body, "version")

    if healthy,
      do: {:ok, version},
      else: {:error, "server reports unhealthy" <> if(version, do: " (#{version})", else: "")}
  end

  defp normalize_health({:ok, _other}), do: {:ok, nil}
  defp normalize_health({:error, reason}), do: {:error, describe_error(reason)}

  defp describe_error({:transport, %{reason: :econnrefused}}),
    do: "connection refused. Is `opencode serve` running?"

  defp describe_error({:transport, %{reason: :nxdomain}}), do: "host not found"
  defp describe_error({:transport, %{reason: :timeout}}), do: "timed out"

  defp describe_error({:transport, %{reason: reason}}),
    do: "connection failed (#{inspect(reason)})"

  defp describe_error({:transport, reason}), do: "connection failed (#{inspect(reason)})"
  defp describe_error({:http, status, _body}), do: "server answered HTTP #{status}"
  defp describe_error(reason) when is_binary(reason), do: reason
  defp describe_error(reason), do: inspect(reason)

  # The URL, plus the default model when its selects were submitted. No
  # provider means OpenCode's own default, whatever the (disabled, so maybe
  # unsubmitted) model select still holds.
  defp opencode_attrs(params) do
    params
    |> Map.take([
      "opencode_url",
      "opencode_default_provider",
      "opencode_default_model",
      "opencode_light_provider",
      "opencode_light_model",
      "opencode_fallback"
    ])
    |> pair_model("opencode_default_provider", "opencode_default_model")
    |> pair_model("opencode_light_provider", "opencode_light_model")
  end

  defp pair_model(attrs, provider_key, model_key) do
    case Map.fetch(attrs, provider_key) do
      {:ok, provider} when provider in [nil, ""] -> Map.put(attrs, model_key, nil)
      {:ok, _provider} -> Map.put_new(attrs, model_key, nil)
      :error -> attrs
    end
  end

  # Only a default being changed is checked against OpenCode's list: one that
  # stopped working shows "(not configured)" but must not block saving the URL.
  defp validate_default(changeset, providers) do
    Enum.reduce([@opencode_default_fields, @opencode_light_fields], changeset, fn {p, m} =
                                                                                    fields,
                                                                                  acc ->
      if Ecto.Changeset.changed?(acc, p) or Ecto.Changeset.changed?(acc, m),
        do: Providers.validate(acc, providers, fields),
        else: acc
    end)
  end

  # From the saved server URL.
  defp load_providers(socket) do
    socket
    |> assign(:providers_state, :loading)
    |> start_async(:providers, fn -> Providers.list() end)
  end

  # From the saved binary and config directory, or the ones Check Codex ran.
  defp load_codex_models(socket, opts \\ []) do
    socket
    |> assign(:codex_models_state, :loading)
    |> start_async(:codex_models, fn -> Canopy.Codex.Models.list(opts) end)
  end

  defp codex_models_failed(socket, reason) do
    socket |> assign(:codex_models, []) |> assign(:codex_models_state, {:error, reason})
  end

  defp checked_target(socket), do: Map.get(socket.assigns, :codex_target, [])

  defp validate_codex_models(changeset, models) do
    changeset
    |> Canopy.Codex.Models.validate(models, {:codex_default_model, :codex_default_effort})
    |> Canopy.Codex.Models.validate(models, {:codex_light_model, :codex_light_effort})
  end

  # Model usage for every engine; effort usage for those with a default effort.
  defp assign_usage(socket) do
    usage =
      Map.new(Canopy.Engine.names(), fn engine ->
        usage = %{model: Agents.model_usage(engine)}

        usage =
          if Settings.effort?(engine),
            do: Map.put(usage, :effort, Agents.effort_usage(engine)),
            else: usage

        {engine, usage}
      end)

    socket
    |> assign(:engine_usage, Agents.engine_usage())
    |> assign(:usage, usage)
  end

  defp engine_usage_text(%{default: default, own: own}) do
    "#{default} #{agents_word(default)} #{if default == 1, do: "uses", else: "use"} the default · " <>
      "#{own} #{if own == 1, do: "has its", else: "have their"} own"
  end

  defp default_engine_saved(engine, n) do
    who =
      if n == 1,
        do: "1 agent on the default starts",
        else: "#{n} agents on the default start"

    "#{Canopy.Engine.label(engine)} is the default engine. #{who} a fresh #{Canopy.Engine.label(engine)} session at their next turn in each channel; memory and channel history carry over."
  end

  # Whether each engine is ready, for the default engine cards: the last
  # check when there was one, else what the page knows without asking
  # (OpenCode's model list; whether the `claude` binary is on PATH, which
  # says nothing about the login, so it reads "Installed").
  defp engine_readiness(assigns) do
    claude =
      case assigns.claude_check do
        {:ok, %{logged_in: true}} -> :ready
        {:ok, _} -> :not_ready
        {:error, _} -> :not_ready
        :checking -> :checking
        nil -> if assigns.claude_found, do: :installed, else: :not_ready
      end

    opencode =
      case {assigns.health, assigns.providers_state} do
        {{:ok, _}, _} -> :ready
        {{:error, _}, _} -> :not_ready
        {_, :ok} -> :ready
        {_, :loading} -> :checking
        {_, _} -> :not_ready
      end

    %{"claude_code" => claude, "codex" => codex_readiness(assigns), "opencode" => opencode}
  end

  defp codex_readiness(%{codex_check: :checking}), do: :checking
  defp codex_readiness(%{codex_check: nil, codex_found: true}), do: :installed
  defp codex_readiness(%{codex_check: nil}), do: :not_ready
  defp codex_readiness(%{codex_check: {:error, "enter the binary first"}}), do: :not_ready

  defp codex_readiness(%{codex_check: check}),
    do: if(Canopy.Engine.Codex.readiness(check) == :ready, do: :ready, else: :not_ready)

  # What the Codex card says when it is not ready (`Canopy.Engine.Codex.readiness/1`).
  defp codex_not_ready(nil), do: "Not found"
  defp codex_not_ready(:checking), do: "Not found"
  defp codex_not_ready({:error, "enter the binary first"}), do: "Not set"

  defp codex_not_ready(check) do
    case Canopy.Engine.Codex.readiness(check) do
      :signed_out -> "Not signed in"
      :not_found -> "Not found"
      _ -> "Check failed"
    end
  end

  defp engine_not_ready(assigns) do
    claude =
      case assigns.claude_check do
        {:ok, _} -> "Not logged in"
        {:error, "enter the binary first"} -> "Not set"
        {:error, reason} when is_binary(reason) -> "Not ready"
        _ -> "Not found"
      end

    %{
      "claude_code" => claude,
      "codex" => codex_not_ready(assigns.codex_check),
      "opencode" => "Not running"
    }
  end

  defp engine_titles(assigns) do
    if codex_not_ready(assigns.codex_check) == "Not signed in" and
         codex_readiness(assigns) == :not_ready,
       do: %{"codex" => "Run codex login in a terminal"},
       else: %{}
  end

  defp opencode_saved(changeset) do
    if Ecto.Changeset.changed?(changeset, :opencode_default_provider) or
         Ecto.Changeset.changed?(changeset, :opencode_default_model),
       do: default_saved("opencode", "model"),
       else: "OpenCode settings saved."
  end

  defp claude_saved(changeset) do
    cond do
      Ecto.Changeset.changed?(changeset, :claude_default_model) ->
        default_saved("claude_code", "model")

      Ecto.Changeset.changed?(changeset, :claude_default_effort) ->
        default_saved("claude_code", "effort")

      Ecto.Changeset.changed?(changeset, :claude_light_model) or
          Ecto.Changeset.changed?(changeset, :claude_light_effort) ->
        "Saved. Routed agents without a light model of their own use it from their next light turn."

      true ->
        "Claude Code settings saved."
    end
  end

  defp codex_saved(changeset) do
    cond do
      Ecto.Changeset.changed?(changeset, :codex_default_model) ->
        default_saved("codex", "model")

      Ecto.Changeset.changed?(changeset, :codex_default_effort) ->
        default_saved("codex", "effort")

      Ecto.Changeset.changed?(changeset, :codex_light_model) or
          Ecto.Changeset.changed?(changeset, :codex_light_effort) ->
        "Saved. Routed agents without a light model of their own use it from their next light turn."

      true ->
        "Codex settings saved."
    end
  end

  defp default_saved(engine, kind) do
    usage = if kind == "model", do: Agents.model_usage(engine), else: Agents.effort_usage(engine)
    n = usage.default

    if n == 1,
      do: "Saved. 1 agent uses the default #{kind} from its next turn.",
      else: "Saved. #{n} agents use the default #{kind} from their next turn."
  end

  defp agents_word(1), do: "agent"
  defp agents_word(_), do: "agents"

  # The last 4 characters only, as everywhere a masked token shows.
  defp mask_token(token), do: Canopy.MCP.Redact.token(token)

  @impl true
  def render(assigns) do
    assigns = assign(assigns, :fallback_sources, FallbackOptions.sources(assigns))

    ~H"""
    <Layouts.app
      flash={@flash}
      repositories={@repositories}
      agents={@agents}
      dms={@dms}
      unread={@unread}
      threads_unread={@threads_unread}
      attention={@attention}
      schedule_counts={@schedule_counts}
      engine_pauses={@engine_pauses}
      current_path={@current_path}
      current_channel_id={@current_channel_id}
      current_repository_id={@current_repository_id}
      palette={@palette}
      setup={@setup}
      socket={@socket}
    >
      <Layouts.page
        title="Settings"
        subtitle="Engines, your name, appearance, notifications, and the MCP bridge"
      >
        <%!-- Tells the assistant which section is on screen (its chip). --%>
        <div id="settings-section-watch" phx-hook=".SettingsSection" hidden></div>
        <script :type={Phoenix.LiveView.ColocatedHook} name=".SettingsSection">
          // The topmost panel still showing in the scrolled page body is
          // "the section you're in"; sent once it has settled, and only when
          // it changes.
          export default {
            mounted() {
              this.visible = new Map()
              this.sent = null
              const panels = () => document.querySelectorAll("section[id$='-panel']")
              this.observer = new IntersectionObserver(entries => {
                for (const e of entries) {
                  if (e.isIntersecting) this.visible.set(e.target, e.boundingClientRect.top)
                  else this.visible.delete(e.target)
                }
                clearTimeout(this.timer)
                this.timer = setTimeout(() => this.report(), 300)
              }, {threshold: [0, 0.25]})
              panels().forEach(p => this.observer.observe(p))
            },
            report() {
              // the last panel whose top has passed the reading line, else
              // the first one showing
              const shown = [...this.visible.keys()]
                .map(el => [el, el.getBoundingClientRect().top])
                .sort((a, b) => a[1] - b[1])
              const passed = shown.filter(([, y]) => y <= 160)
              const top = passed.length ? passed[passed.length - 1] : shown[0]
              const title = top && top[0].querySelector("h2")?.textContent.trim()
              if (title && title !== this.sent) {
                this.sent = title
                this.pushEvent("pa_section", {section: title})
              }
            },
            destroyed() {
              clearTimeout(this.timer)
              this.observer?.disconnect()
            }
          }
        </script>
        <:actions>
          <%!-- Opens the setup modal over this page (CanopyWeb.Nav). --%>
          <button
            type="button"
            id="run-setup"
            class="btn btn-soft btn-sm"
            phx-click="open_setup"
            data-setup-return
          >
            <.icon name="hero-sparkles" class="size-4" /> Run setup again
          </button>
        </:actions>
        <Layouts.panel
          id="engine-panel"
          title="Default engine"
          description="Agents without an engine of their own run on this; set one per agent on its edit form to override. Changing it starts those agents on a fresh session on the new engine at their next turn in each channel."
        >
          <div class="flex flex-col gap-3">
            <EngineComponents.default_engine_choice
              id="default-engine-choice"
              selected={Settings.default_engine(@setting)}
              readiness={engine_readiness(assigns)}
              not_ready={engine_not_ready(assigns)}
              titles={engine_titles(assigns)}
            />
            <div
              id="engine-usage"
              class="flex flex-wrap items-center gap-x-2 text-xs text-base-content/60"
            >
              <span>{engine_usage_text(@engine_usage)}</span>
              <button
                :if={@engine_usage.own > 0}
                type="button"
                id="engine-usage-inherit"
                class="btn btn-ghost btn-xs text-primary"
                phx-click="inherit_default_engine"
                data-canopy-confirm={"Clear the engine set on #{@engine_usage.own} #{agents_word(@engine_usage.own)}, so they run on the default (#{Canopy.Engine.label(Settings.default_engine(@setting))})? An agent that changes engine this way also drops its own model, and starts a fresh session at its next turn."}
                data-canopy-confirm-title="Use the default engine for all?"
                data-canopy-confirm-label="Use the default"
              >
                Use the default for all
              </button>
            </div>
          </div>
        </Layouts.panel>

        <Layouts.panel
          id="claude-panel"
          title="Claude Code"
        >
          <:subtitle>
            Agents on the Claude Code engine run <code>claude -p</code>
            on this machine, one process per turn, using your Claude login.
          </:subtitle>
          <.form
            for={@claude_form}
            id="claude-form"
            phx-change="validate_claude"
            phx-submit="save_claude"
            class="flex flex-col gap-3"
          >
            <div class="grid gap-3 sm:grid-cols-3">
              <.input
                field={@claude_form[:claude_binary]}
                type="text"
                label="Binary (name on PATH or a path)"
                placeholder="claude"
                autocomplete="off"
                spellcheck="false"
              />
              <.input
                field={@claude_form[:claude_config_dir]}
                type="text"
                label="Config directory (optional)"
                placeholder="~/.claude (your own login)"
                autocomplete="off"
                spellcheck="false"
              />
              <.input
                field={@claude_form[:claude_max_budget_usd]}
                type="number"
                step="0.01"
                min="0"
                label="Spend cap per turn, USD (optional)"
                placeholder="none"
              />
            </div>
            <div class="grid gap-3 sm:grid-cols-3">
              <.input
                field={@claude_form[:claude_default_model]}
                type="select"
                id="claude-default-model"
                label="Default model"
                prompt="Claude Code's own default"
                options={Agent.claude_models()}
              />
              <.input
                field={@claude_form[:claude_default_effort]}
                type="select"
                id="claude-default-effort"
                label="Default effort"
                prompt="Claude Code's own default"
                options={Agent.efforts()}
              />
            </div>
            <div id="claude-light" class="grid gap-3 sm:grid-cols-3">
              <.input
                field={@claude_form[:claude_light_model]}
                type="select"
                id="claude-light-model"
                label="Light model (routing, experimental)"
                prompt="No light model"
                options={Agent.claude_models()}
              />
              <.input
                field={@claude_form[:claude_light_effort]}
                type="select"
                id="claude-light-effort"
                label="Light effort"
                prompt="Claude Code picks"
                options={Agent.efforts()}
              />
            </div>
            <.fallback_row
              field={@claude_form[:claude_fallback]}
              id="claude-fallback"
              engine="claude_code"
              sources={@fallback_sources}
              primary_model={@claude_form[:claude_default_model].value}
            />
            <div class="flex flex-col gap-1">
              <.default_usage
                id="claude-model-usage"
                engine="claude_code"
                kind="model"
                usage={@usage["claude_code"].model}
              />
              <.default_usage
                id="claude-effort-usage"
                engine="claude_code"
                kind="effort"
                usage={@usage["claude_code"].effort}
              />
            </div>
            <div class="flex items-center gap-2">
              <.button type="submit" variant="primary" id="save-claude">Save</.button>
              <button type="button" id="check-claude" class="btn btn-soft" phx-click="check_claude">
                Check Claude Code
              </button>
              <.claude_check_result check={@claude_check} />
            </div>
            <div id="claude-help" class="text-sm text-base-content/70">
              <p>
                Agents without a model or effort of their own use these defaults from their next turn.
              </p>
              <.more id="claude-help-more">
                <p>Set a model or effort per agent on its edit form to override them.</p>
                <p id="claude-light-experimental">
                  The light model is used only by agents with model routing turned on, and every
                  agent starts with it off. Experimental: not yet checked against the real engines.
                </p>
                <p>
                  Leave the config directory empty to use your own Claude Code login and settings
                  (your personal MCP servers are still kept out of agent sessions; the
                  repository's <code class="font-mono">.mcp.json</code>
                  servers are loaded). Point it at a directory of its own to isolate agents; run
                  <code class="font-mono">claude</code>
                  once with <code class="font-mono">CLAUDE_CONFIG_DIR</code>
                  set to log in there.
                </p>
              </.more>
            </div>
          </.form>
        </Layouts.panel>

        <Layouts.panel id="codex-panel" title="Codex">
          <:subtitle>
            Agents on the Codex engine run <code>codex app-server</code>
            on this machine, one process per turn, using your Codex login (ChatGPT plan or API key).
          </:subtitle>
          <.form
            for={@codex_form}
            id="codex-form"
            phx-change="validate_codex"
            phx-submit="save_codex"
            class="flex flex-col gap-3"
          >
            <div class="grid gap-3 sm:grid-cols-3">
              <.input
                field={@codex_form[:codex_binary]}
                type="text"
                label="Binary (name on PATH or a path)"
                placeholder="codex"
                autocomplete="off"
                spellcheck="false"
              />
              <.input
                field={@codex_form[:codex_config_dir]}
                type="text"
                label="Config directory (optional)"
                placeholder="~/.codex (your own login)"
                autocomplete="off"
                spellcheck="false"
              />
            </div>
            <div class="grid gap-3 sm:grid-cols-3">
              <.codex_model_select
                field={@codex_form[:codex_default_model]}
                id="codex-default-model"
                label="Default model"
                prompt="Codex's own default"
                models={@codex_models}
                state={@codex_models_state}
                saved={@setting.codex_default_model}
              />
              <.codex_effort_select
                field={@codex_form[:codex_default_effort]}
                id="codex-default-effort"
                label="Default effort"
                prompt={
                  CodexOptions.effort_prompt(
                    @codex_models,
                    @codex_form[:codex_default_model].value,
                    nil,
                    "Codex's own default"
                  )
                }
                models={@codex_models}
                state={@codex_models_state}
                model={@codex_form[:codex_default_model].value}
                saved={@setting.codex_default_effort}
              />
            </div>
            <div id="codex-light" class="grid gap-3 sm:grid-cols-3">
              <.codex_model_select
                field={@codex_form[:codex_light_model]}
                id="codex-light-model"
                label="Light model (routing, experimental)"
                prompt="No light model"
                models={@codex_models}
                state={@codex_models_state}
                saved={@setting.codex_light_model}
              />
              <.codex_effort_select
                field={@codex_form[:codex_light_effort]}
                id="codex-light-effort"
                label="Light effort"
                prompt="Codex picks"
                models={@codex_models}
                state={@codex_models_state}
                model={@codex_form[:codex_light_model].value}
                saved={@setting.codex_light_effort}
              />
            </div>
            <.fallback_row
              field={@codex_form[:codex_fallback]}
              id="codex-fallback"
              engine="codex"
              sources={@fallback_sources}
              primary_model={@codex_form[:codex_default_model].value}
            />
            <p
              :if={match?({:error, _}, @codex_models_state)}
              id="codex-models-unavailable"
              class="-mt-1 text-xs text-warning"
            >
              Couldn't read Codex's models: {elem(@codex_models_state, 1)}. Check Codex, then try again.
            </p>
            <div class="flex flex-col gap-1">
              <.default_usage
                id="codex-model-usage"
                engine="codex"
                kind="model"
                usage={@usage["codex"].model}
              />
              <.default_usage
                :if={@usage["codex"][:effort]}
                id="codex-effort-usage"
                engine="codex"
                kind="effort"
                usage={@usage["codex"].effort}
              />
            </div>
            <div class="flex items-center gap-2">
              <.button type="submit" variant="primary" id="save-codex">Save</.button>
              <button type="button" id="check-codex" class="btn btn-soft" phx-click="check_codex">
                Check Codex
              </button>
              <.codex_check_result check={@codex_check} />
            </div>
            <div id="codex-help" class="text-sm text-base-content/70">
              <p>
                Agents without a model or effort of their own use these defaults from their next turn.
              </p>
              <.more id="codex-help-more">
                <p>Set a model or effort per agent on its edit form to override them.</p>
                <p id="codex-light-experimental">
                  The light model is used only by agents with model routing turned on, and every
                  agent starts with it off. Experimental: not yet checked against the real engines.
                </p>
                <p>
                  Leave the config directory empty to use your own Codex login and settings in <code class="font-mono">~/.codex</code>. Point it at a directory of its own to
                  isolate agents; run <code class="font-mono">codex login</code>
                  once with <code class="font-mono">CODEX_HOME</code>
                  set to log in there.
                </p>
                <p id="codex-mcp-note">
                  Agents also get the MCP servers in this directory's
                  <code class="font-mono">config.toml</code>
                  and, when Codex trusts the repository, its <code class="font-mono">.codex/config.toml</code>, next to Canopy's tools. Use a config directory of its own to keep personal servers away from agents.
                </p>
              </.more>
            </div>
          </.form>
        </Layouts.panel>

        <Layouts.panel
          id="opencode-panel"
          title="OpenCode server"
          description="Canopy talks to one opencode serve instance and passes each repository as the directory. Agents without a model of their own run on the default model, from their next turn."
        >
          <.form
            for={@opencode_form}
            id="opencode-form"
            phx-change="validate_opencode"
            phx-submit="save_opencode"
            class="flex flex-col gap-3"
          >
            <.input
              field={@opencode_form[:opencode_url]}
              type="url"
              label="Server URL"
              placeholder="http://127.0.0.1:4096"
              autocomplete="off"
            />
            <div id="opencode-default" class="grid gap-3 sm:grid-cols-2">
              <%= if @providers != [] do %>
                <.input
                  field={@opencode_form[:opencode_default_provider]}
                  type="select"
                  id="opencode-default-provider"
                  label="Default provider"
                  prompt="OpenCode's own default"
                  options={
                    Providers.provider_options(
                      @providers,
                      @opencode_form[:opencode_default_provider].value
                    )
                  }
                />
                <.input
                  field={@opencode_form[:opencode_default_model]}
                  type="select"
                  id="opencode-default-model"
                  label="Default model"
                  prompt={
                    if blank?(@opencode_form[:opencode_default_provider].value),
                      do: "Pick a provider first",
                      else: "Pick a model"
                  }
                  options={
                    Providers.model_options(
                      @providers,
                      @opencode_form[:opencode_default_provider].value,
                      @opencode_form[:opencode_default_model].value
                    )
                  }
                  disabled={blank?(@opencode_form[:opencode_default_provider].value)}
                />
              <% else %>
                <%!-- No free text: a default OpenCode cannot run would fail every
                     inheriting agent, so it is chosen from the server's list. --%>
                <.input
                  field={@opencode_form[:opencode_default_provider]}
                  type="select"
                  id="opencode-default-provider"
                  label="Default provider"
                  prompt={unavailable_prompt(@providers_state)}
                  options={List.wrap(@setting.opencode_default_provider)}
                  disabled
                />
                <.input
                  field={@opencode_form[:opencode_default_model]}
                  type="select"
                  id="opencode-default-model"
                  label="Default model"
                  prompt={unavailable_prompt(@providers_state)}
                  options={List.wrap(@setting.opencode_default_model)}
                  disabled
                />
              <% end %>
            </div>
            <div id="opencode-light" class="grid gap-3 sm:grid-cols-2">
              <%= if @providers != [] do %>
                <.input
                  field={@opencode_form[:opencode_light_provider]}
                  type="select"
                  id="opencode-light-provider"
                  label="Light provider (routing, experimental)"
                  prompt="No light model"
                  options={
                    Providers.provider_options(
                      @providers,
                      @opencode_form[:opencode_light_provider].value
                    )
                  }
                />
                <.input
                  field={@opencode_form[:opencode_light_model]}
                  type="select"
                  id="opencode-light-model"
                  label="Light model"
                  prompt={
                    if blank?(@opencode_form[:opencode_light_provider].value),
                      do: "Pick a provider first",
                      else: "Pick a model"
                  }
                  options={
                    Providers.model_options(
                      @providers,
                      @opencode_form[:opencode_light_provider].value,
                      @opencode_form[:opencode_light_model].value
                    )
                  }
                  disabled={blank?(@opencode_form[:opencode_light_provider].value)}
                />
              <% else %>
                <.input
                  field={@opencode_form[:opencode_light_provider]}
                  type="select"
                  id="opencode-light-provider"
                  label="Light provider (routing, experimental)"
                  prompt={unavailable_prompt(@providers_state)}
                  options={List.wrap(@setting.opencode_light_provider)}
                  disabled
                />
                <.input
                  field={@opencode_form[:opencode_light_model]}
                  type="select"
                  id="opencode-light-model"
                  label="Light model"
                  prompt={unavailable_prompt(@providers_state)}
                  options={List.wrap(@setting.opencode_light_model)}
                  disabled
                />
              <% end %>
            </div>
            <.fallback_row
              field={@opencode_form[:opencode_fallback]}
              id="opencode-fallback"
              engine="opencode"
              sources={@fallback_sources}
              primary_model={opencode_default(@opencode_form)}
            />
            <p
              :if={@providers == [] and @providers_state == :error}
              id="opencode-default-unavailable"
              class="-mt-1 text-xs text-warning"
            >
              Start OpenCode to choose a model: run <code class="font-mono">opencode serve</code>, then
              press <em>Check connection</em>.
            </p>
            <p
              :if={opencode_default_price(@setting, @providers)}
              id="opencode-default-price"
              class="-mt-1 text-xs text-base-content/60"
            >
              {opencode_default_price(@setting, @providers)}
            </p>
            <.default_usage
              id="opencode-model-usage"
              engine="opencode"
              kind="model"
              usage={@usage["opencode"].model}
            />
            <div class="flex items-center gap-2">
              <.button type="submit" variant="primary" id="save-opencode">Save</.button>
              <button
                type="button"
                id="check-connection"
                class="btn btn-soft"
                phx-click="check_connection"
                disabled={@health == :checking}
              >
                <.icon
                  :if={@health == :checking}
                  name="hero-arrow-path"
                  class="size-4 motion-safe:animate-spin"
                />
                <.icon :if={@health != :checking} name="hero-signal" class="size-4" />
                Check connection
              </button>
              <.health_result health={@health} />
            </div>
          </.form>
        </Layouts.panel>

        <Layouts.panel id="gh-panel" title="GitHub">
          <:subtitle>
            GitHub watches (agents create them with <code>canopy_watch_create</code>) read GitHub
            through your <code>gh</code> CLI and its login; Canopy stores no token.
          </:subtitle>
          <.form
            for={@gh_form}
            id="gh-form"
            phx-change="validate_gh"
            phx-submit="save_gh"
            class="flex flex-col gap-3"
          >
            <div class="grid gap-3 sm:grid-cols-3">
              <.input
                field={@gh_form[:gh_binary]}
                type="text"
                label="gh binary (name on PATH or a path)"
                placeholder="gh"
                autocomplete="off"
                spellcheck="false"
              />
            </div>
            <div class="flex items-center gap-2">
              <.button type="submit" variant="primary" id="save-gh">Save</.button>
              <button type="button" id="check-gh" class="btn btn-soft" phx-click="check_gh">
                Check gh
              </button>
              <.gh_check_result check={@gh_check} />
            </div>
            <p class="text-xs text-base-content/60">
              Checks use conditional requests, so a check that finds nothing new costs no GitHub
              rate limit and no tokens. Install the GitHub CLI and run
              <code class="font-mono">gh auth login</code>
              once; the check uses the saved binary.
            </p>
          </.form>
        </Layouts.panel>

        <Layouts.panel id="playbook-sharing-panel" title="Playbook sharing">
          <:subtitle>
            Share playbooks through a GitHub repository. Canopy uses your <code>gh</code>
            login; exports open a pull request.
          </:subtitle>
          <.form
            for={@sharing_form}
            id="sharing-form"
            phx-change="validate_sharing"
            phx-submit="save_sharing"
            class="flex flex-col gap-3"
          >
            <PlaybookSharingComponents.setup_fields
              form={@sharing_form}
              repo_help={
                if @sharing_on?,
                  do: "owner/name, or paste the repo URL. Leave blank to stop sharing.",
                  else: "owner/name, or paste the repo URL"
              }
            />
            <div class="flex flex-wrap items-center gap-2">
              <.button
                type="submit"
                variant="primary"
                id="save-sharing"
                disabled={blank?(@sharing_form[:repo].value) and !@sharing_on?}
              >
                Save
              </.button>
              <button
                type="button"
                id="check-sharing"
                class="btn btn-soft"
                phx-click="check_sharing"
                disabled={
                  @sharing_check == :checking or
                    !PlaybookSharingComponents.valid_repo?(@sharing_form)
                }
              >
                <.icon
                  :if={@sharing_check == :checking}
                  name="hero-arrow-path"
                  class="size-4 motion-safe:animate-spin"
                />
                <.icon :if={@sharing_check != :checking} name="hero-signal" class="size-4" />
                Check connection
              </button>
            </div>
            <div id="sharing-check-result" role="status">
              <PlaybookSharingComponents.check_result
                :if={@sharing_check != :checking}
                check={@sharing_check}
                repo={@sharing_form[:repo].value}
                check_label="Check connection"
              />
            </div>
          </.form>
        </Layouts.panel>

        <Layouts.panel
          id="profile-panel"
          title="You"
          description="How your messages are attributed in channels."
        >
          <.form
            for={@profile_form}
            id="profile-form"
            phx-change="validate_profile"
            phx-submit="save_profile"
            class="flex flex-col gap-3"
          >
            <.input
              field={@profile_form[:user_display_name]}
              type="text"
              label="Display name"
              autocomplete="off"
            />
            <div>
              <.button type="submit" variant="primary" id="save-profile">Save</.button>
            </div>
          </.form>
        </Layouts.panel>

        <.appearance_panel setup={@setup} />

        <.notifications_panel setup={@setup} />

        <Layouts.panel
          id="chatter-panel"
          title="Conversation"
          description="Agents wake each other by mentioning and by replying to the owner. This is the brake."
        >
          <:actions>
            <span
              :if={Presets.match(@setting) == :custom}
              id="chatter-custom"
              class="rounded-full bg-base-300/70 px-2 py-0.5 text-[11px] font-medium text-base-content/70"
            >
              custom
            </span>
          </:actions>
          <PresetComponents.preset_cards
            id="chatter-presets"
            selected={Presets.match(@setting)}
            event="apply_preset"
          />
          <p class="mt-2 mb-4 text-xs text-base-content/60">
            A preset sets the controls below at once; change them one by one for anything in between.
          </p>
          <.form
            for={@chatter_form}
            id="chatter-form"
            phx-change="validate_chatter"
            phx-submit="save_chatter"
            class="flex flex-col gap-3"
          >
            <.input
              field={@chatter_form[:serialize_turns]}
              type="checkbox"
              label="One agent at a time per channel (others wait their turn)"
            >
              <:help>Off, agents woken together all run at once and every one spends tokens.</:help>
              <:more>
                <p>
                  They get in each other's way; keep this on unless you want the swarm. An agent
                  waiting on your answer to a question or permission card does not hold the
                  channel: the next one starts, and when you answer, the waiting agent carries on
                  alongside it.
                </p>
                <p>
                  What agents really contend for (the test suite, e2e ports, screenshot runs) is
                  guarded by locks either way: they take turns on those, whatever this says.
                </p>
              </:more>
            </.input>
            <.input
              field={@chatter_form[:interrupt_on_mention]}
              type="checkbox"
              id="chatter-interrupt"
              label="Mentioning a working agent interrupts it (experimental)"
            >
              <:help>
                A working agent you @mention reads your message after its current step, not after its turn.
              </:help>
              <:more>
                <p>
                  A running command is allowed to finish. Alt+Enter, or the menu beside Send, sends
                  one message without interrupting. Off, your message waits until the agent's turn
                  ends.
                </p>
                <p id="interrupt-experimental">
                  Experimental: not yet checked against the real engines. Off by default.
                </p>
              </:more>
            </.input>
            <.input
              field={@chatter_form[:question_wait_minutes]}
              type="number"
              min="1"
              max={Canopy.Settings.Setting.max_question_wait_minutes()}
              label="Minutes a Claude Code question waits for you"
              class="input w-24"
              suffix="min"
            >
              <:help>
                After that the agent ends its turn; your answer still reaches it as a message.
              </:help>
              <:more>
                <p>
                  The card stays open, and your answer reaches the agent whenever you give it. At
                  most {Canopy.Settings.Setting.max_question_wait_minutes()} minutes: Claude Code
                  gives up on a waiting tool call after 30.
                </p>
              </:more>
            </.input>
            <.input
              field={@chatter_form[:lock_hold_minutes]}
              type="number"
              min="1"
              max={Canopy.Settings.Setting.max_lock_hold_minutes()}
              label="Minutes an agent may keep a lock across turns"
              class="input w-24"
              suffix="min"
            >
              <:help>After this long Canopy frees a kept lock and wakes the next in line.</:help>
              <:more>
                <p>
                  A lock is released when its holder's turn ends. An agent can ask to keep one
                  across turns; this is the longest it may.
                </p>
              </:more>
            </.input>
            <.input
              field={@chatter_form[:chatter_pause]}
              type="checkbox"
              label="Pause a channel after agents have taken turns without me"
            >
              <:help>A paused channel holds further wakeups and shows a Continue button.</:help>
              <:more>
                <p>
                  Your next message also resets it. Turn this off for long-running work you want to
                  leave alone, and watch the cost.
                </p>
              </:more>
            </.input>
            <div class={[
              "ml-7 transition",
              !Phoenix.HTML.Form.normalize_value("checkbox", @chatter_form[:chatter_pause].value) &&
                "opacity-50"
            ]}>
              <.input
                field={@chatter_form[:chatter_limit]}
                type="number"
                min="1"
                max="1000"
                label="Turns before pausing"
                class="input w-24"
                suffix="turns"
              />
            </div>
            <div>
              <.button type="submit" variant="primary" id="save-chatter">Save</.button>
            </div>
          </.form>
        </Layouts.panel>

        <Layouts.panel
          id="prompt-panel"
          title="Collaboration prompt"
          description="The instructions every agent is given, above its own role prompt. Canopy fills in the {{variables}} per agent."
        >
          <:actions>
            <span
              :if={customised(@setting)}
              id="prompt-customised"
              class="rounded-full bg-warning/15 px-2 py-0.5 text-[11px] font-medium text-warning"
            >
              customised
            </span>
            <.button
              :if={customised(@setting)}
              type="button"
              id="reset-prompt"
              phx-click="reset_prompt"
              data-canopy-confirm="Discard your collaboration prompt and go back to the one Canopy ships?"
            >
              Reset to default
            </.button>
          </:actions>
          <.form
            for={@prompt_form}
            id="prompt-form"
            phx-change="validate_prompt"
            phx-submit="save_prompt"
            class="flex flex-col gap-3"
          >
            <.input
              field={@prompt_form[:collaboration_prompt]}
              type="textarea"
              rows="18"
              label="Instructions"
              class="textarea textarea-bordered w-full font-mono text-xs leading-relaxed"
            />
            <div class="text-xs text-base-content/60">
              <p class="mb-1">Available variables:</p>
              <p class="flex flex-wrap gap-1">
                <code
                  :for={name <- Prompts.preamble_variables()}
                  class="rounded bg-base-300/60 px-1 font-mono text-[11px]"
                >{"{{#{name}}}"}</code>
              </p>
              <p id="prompt-brief-note" class="mt-1">
                <code class="font-mono">{"{{channel_brief}}"}</code>
                is the channel's brief, empty when it has none. A prompt that leaves it out gets
                the brief added after it, so every agent still sees it.
              </p>
            </div>
            <p class="text-xs text-base-content/60">
              This is also where agents learn the <code class="font-mono">canopy_</code>
              tools exist. Strip that out and they lose the ability to post, delegate, or
              hand off — keep the tool list unless you mean to. Changes reach each agent on
              its next turn; sessions already running keep the text they started with.
            </p>
            <div>
              <.button type="submit" variant="primary" id="save-prompt">Save</.button>
            </div>
          </.form>
        </Layouts.panel>

        <Layouts.panel
          id="mcp-panel"
          title="MCP bridge"
          description="Agents reach Canopy through an MCP server that Canopy registers with OpenCode on demand."
        >
          <div class="flex flex-col gap-5">
            <div class="alert alert-soft alert-info text-xs" id="mcp-transport-note">
              <.icon name="hero-information-circle" class="size-4 shrink-0" />
              <span>
                The MCP endpoint is served only while Canopy runs under
                <code class="font-mono">mix phx.server</code>
                (or with <code class="font-mono">PHX_SERVER=true</code>).
              </span>
            </div>

            <div>
              <div class="mb-1 text-xs font-semibold uppercase tracking-wide text-base-content/60">
                Endpoint URL
              </div>
              <div class="flex items-center gap-2">
                <code
                  id="mcp-url"
                  class="flex-1 truncate rounded-md border border-base-300 bg-base-200 px-3 py-1.5 font-mono text-sm"
                >
                  {@mcp_url}
                </code>
                <.copy_button id="copy-mcp-url" target="#mcp-url" />
              </div>
              <p class="mt-1 text-xs text-base-content/60">
                Registered with OpenCode under the name <code class="font-mono">{@mcp_name}</code>, so tools appear as <code class="font-mono">{@mcp_name}_*</code>.
              </p>
              <p id="mcp-per-repository" class="mt-1 text-xs text-base-content/60">
                Per-repository MCP servers: open a repository from
                <.link navigate={~p"/repositories"} class="link">Repositories</.link>
                and choose MCP.
              </p>
            </div>

            <div>
              <div class="mb-1 text-xs font-semibold uppercase tracking-wide text-base-content/60">
                Bearer token
              </div>
              <div class="flex items-center gap-2">
                <code
                  id="mcp-token"
                  class="flex-1 truncate rounded-md border border-base-300 bg-base-200 px-3 py-1.5 font-mono text-sm"
                >
                  {if @token_visible, do: @setting.mcp_token, else: mask_token(@setting.mcp_token)}
                </code>
                <button
                  type="button"
                  id="toggle-token"
                  class="btn btn-soft btn-sm"
                  phx-click="toggle_token"
                  title={if @token_visible, do: "Hide token", else: "Reveal token"}
                >
                  <.icon
                    name={if @token_visible, do: "hero-eye-slash", else: "hero-eye"}
                    class="size-4"
                  />
                </button>
                <button
                  type="button"
                  id="rotate-token"
                  class="btn btn-soft btn-warning btn-sm"
                  phx-click="rotate_token"
                  data-canopy-confirm="Rotate the MCP token? Running OpenCode sessions lose access until Canopy re-registers the MCP server, which happens automatically the next time an agent is prompted."
                >
                  <.icon name="hero-arrow-path-rounded-square" class="size-4" /> Rotate token
                </button>
              </div>
              <p class="mt-1 flex items-center gap-1 text-xs text-warning">
                <.icon name="hero-exclamation-triangle-mini" class="size-3.5" />
                Rotating invalidates the current registration. OpenCode must be re-registered;
                the runtime does this automatically when it next prompts an agent.
              </p>
            </div>

            <div>
              <div class="mb-1 flex items-center justify-between">
                <div class="text-xs font-semibold uppercase tracking-wide text-base-content/60">
                  Identity plugin
                </div>
                <.copy_button id="copy-plugin" target="#plugin-source" label="Copy plugin" />
              </div>
              <p class="mb-2 text-xs text-base-content/60">
                Canopy installs this into every registered repository at
                <code class="font-mono">.opencode/plugins/canopy.js</code>
                (kept out of git) before an agent's first turn there. To cover repositories you open with OpenCode directly, install it once at
                <code class="font-mono" id="plugin-path">{@plugin_path}</code>
                and restart <code class="font-mono">opencode serve</code>. It stamps the real
                OpenCode session id into every Canopy tool call so agents cannot impersonate each other.
              </p>
              <pre
                id="plugin-source"
                class="max-h-72 overflow-auto rounded-md border border-base-300 bg-base-200 p-3 font-mono text-xs leading-relaxed"
              >{@plugin_source}</pre>
            </div>
          </div>
        </Layouts.panel>

        <Layouts.panel
          id="files-panel"
          title="Shared files"
          description="Documents attached in chats are stored once, next to the database, and served from /files/. Manage them on the Files page."
        >
          <dl class="grid grid-cols-[auto_1fr] gap-x-6 gap-y-2 text-sm">
            <dt class="text-base-content/60">Storage directory</dt>
            <dd class="min-w-0 truncate font-mono text-xs" id="files-dir" title={@files_dir}>
              {@files_dir}
            </dd>
            <dt class="text-base-content/60">Size limit per file</dt>
            <dd id="files-limit">
              {Canopy.Documents.size_label(@files_limit)}
              <span class="text-xs text-base-content/60">(CANOPY_MAX_UPLOAD_MB)</span>
            </dd>
            <dt class="text-base-content/60">Stored</dt>
            <dd id="files-stored">
              {@files_count} file(s), {Canopy.Documents.size_label(@files_bytes)} ·
              <.link navigate={~p"/files"} class="link link-primary">Files page</.link>
            </dd>
          </dl>
        </Layouts.panel>

        <Layouts.panel
          id="memory-panel"
          title="Memory"
          description="What agents remember across channels and repositories."
        >
          <div class="flex flex-col gap-4">
            <.form
              for={@vault_form}
              id="memory-vault-form"
              phx-change="toggle_memory_vault"
              class="phx-change-loading:pointer-events-none"
            >
              <.input
                field={@vault_form[:memory_vault]}
                type="checkbox"
                id="memory-vault"
                label="Memory vault (experimental)"
                disabled={@vault_forced?}
                data-attempt={@vault_attempt}
              >
                <:help>
                  Notes become Markdown files you can open in Obsidian, with search and no total size limit. Turning it on imports your current memory and notes; turning it off goes back to them as they were.
                </:help>
                <:more>
                  <p>
                    Notes written while it's on stay in the vault folder when you turn it off; they
                    don't copy back into the old memory.
                  </p>
                  <p id="memory-vault-experimental">Experimental. Off by default.</p>
                </:more>
              </.input>
              <p
                :if={!@memory_vault?}
                id="memory-vault-turning-on"
                role="status"
                class="ml-6 hidden text-xs text-base-content/60 phx-change-loading:block"
              >
                Turning on… importing your current memory and notes.
              </p>
              <p
                :if={@vault_forced?}
                id="memory-vault-forced"
                class="ml-6 text-xs text-base-content/60"
              >
                <.icon name="hero-lock-closed" class="size-3.5 align-[-0.2em]" />
                <code>CANOPY_MEMORY_VAULT=1</code>
                keeps the vault on; unset it and restart Canopy to use this switch.
              </p>
              <p
                :if={@vault_error}
                id="memory-vault-error"
                role="alert"
                class="ml-6 text-xs text-error"
              >
                {@vault_error}
              </p>
            </.form>

            <div :if={@memory_vault?} id="vault-settings" class="flex flex-col gap-4">
              <dl class="grid grid-cols-[auto_minmax(0,1fr)] gap-x-6 gap-y-2 text-sm">
                <dt class="text-base-content/60">Vault folder</dt>
                <dd class="flex min-w-0 flex-col gap-1">
                  <span class="flex min-w-0 flex-col items-start gap-1 sm:flex-row sm:items-center sm:gap-2">
                    <span
                      id="vault-dir"
                      class="min-w-0 break-all font-mono text-xs sm:truncate sm:break-normal"
                      title={@vault_dir}
                    >
                      {@vault_dir}
                    </span>
                    <button
                      type="button"
                      id="reveal-vault"
                      class="btn btn-soft btn-xs shrink-0"
                      phx-click="reveal_vault"
                    >
                      <.icon name="hero-folder-open-mini" class="size-3.5" /> Reveal in Finder
                    </button>
                  </span>
                  <span class="text-xs text-base-content/60">
                    <code>agents/</code>, <code>repos/</code> and <code>team/</code> inside.
                    Keep it a local folder: not iCloud Drive, Dropbox, Documents or Desktop.
                  </span>
                </dd>
                <dt class="text-base-content/60">Notes</dt>
                <dd id="vault-stored">
                  {CanopyWeb.MemoryComponents.count_label(@vault_stats.notes, @vault_stats.bytes)
                  |> String.replace(" · ", ", ")}
                  <span
                    :if={vault_breakdown(@vault_stats.by_scope) != ""}
                    class="text-xs text-base-content/60"
                  >
                    ({vault_breakdown(@vault_stats.by_scope)})
                  </span>
                  · <.link navigate={~p"/memory"} class="link link-primary">Memory page</.link>
                </dd>
              </dl>
              <p :if={!@vault_stats.git?} id="vault-no-git" class="text-xs text-base-content/60">
                History is off: install the Xcode Command Line Tools.
              </p>

              <.form
                for={@memory_form}
                id="memory-settings-form"
                phx-change="save_memory_settings"
                class="flex flex-col gap-3"
              >
                <.input
                  field={@memory_form[:memory_recall]}
                  type="checkbox"
                  id="memory-recall"
                  label="Suggest relevant notes when an agent wakes"
                >
                  <:help>
                    Up to 3 matching notes go into the wake prompt; pinned notes are always there.
                  </:help>
                </.input>
                <.input
                  field={@memory_form[:show_obsidian_links]}
                  type="checkbox"
                  id="memory-obsidian-links"
                  label="Show “Open in Obsidian” links"
                >
                  <:help>
                    Open this folder as a vault in Obsidian once. Sync to your phone with Obsidian Sync.
                  </:help>
                </.input>
              </.form>

              <ul :if={@vault_stats.warnings != []} id="vault-warnings" class="flex flex-col gap-2">
                <li
                  :for={{warning, i} <- Enum.with_index(@vault_stats.warnings)}
                  id={"vault-warning-#{i}"}
                  role="alert"
                  class="alert alert-warning alert-soft py-2 text-sm"
                >
                  <.icon name="hero-exclamation-triangle" class="size-4" />
                  <span>{warning_html(warning)}</span>
                </li>
              </ul>
              <div :if={@vault_import?}>
                <button
                  type="button"
                  id="import-memories"
                  class="btn btn-primary btn-sm"
                  phx-click="import_memories"
                  phx-disable-with="Importing…"
                  disabled={@vault_read_only?}
                  title={@vault_read_only? && "Another Canopy is using this vault"}
                >
                  Import old memories and NOTES.md
                </button>
              </div>
            </div>
          </div>
        </Layouts.panel>

        <Layouts.panel
          id="environment-panel"
          title="Environment"
          description="Restore Canopy's starter agents, teams and playbooks, or start over with an empty workspace."
        >
          <div class="flex flex-col gap-4">
            <EnvironmentComponents.reset_result
              :if={@reset_result}
              result={@reset_result}
              files_dir={@files_dir}
            >
              <:copy>
                <.copy_button id="copy-backup-path" target="#reset-backup-path" label="Copy path" />
              </:copy>
            </EnvironmentComponents.reset_result>

            <div>
              <div class="flex items-start gap-4">
                <div class="min-w-0 flex-1">
                  <h3 class="text-sm font-medium">Rerun the seeder</h3>
                  <p class="mt-0.5 text-xs text-base-content/60">
                    Adds any starter agents, teams and playbooks that are missing, and assigns the cost auditor. It never changes or removes what you already have.
                  </p>
                </div>
                <button
                  type="button"
                  id="rerun-seeder"
                  class="btn btn-soft btn-sm shrink-0"
                  phx-click="rerun_seeder"
                  disabled={@seed == {:running} or EnvironmentComponents.running?(@reset)}
                >
                  <%= if @seed == {:running} do %>
                    <span class="loading loading-spinner loading-xs" aria-hidden="true"></span>
                    Seeding…
                  <% else %>
                    <.icon name="hero-arrow-path" class="size-4" /> Rerun seeder
                  <% end %>
                </button>
              </div>
              <EnvironmentComponents.seed_result :if={@seed not in [nil, {:running}]} seed={@seed} />
            </div>

            <EnvironmentComponents.reset_row disabled={
              @seed == {:running} or EnvironmentComponents.running?(@reset)
            } />
          </div>
        </Layouts.panel>
        <EnvironmentComponents.reset_modal :if={@reset} reset={@reset} engine_pauses={@engine_pauses} />
      </Layouts.page>
    </Layouts.app>
    """
  end

  attr :id, :string, required: true
  attr :engine, :string, required: true
  attr :kind, :string, required: true, doc: "\"model\" or \"effort\""
  attr :usage, :map, required: true, doc: "`%{default: n, own: n}` from `Canopy.Agents`"

  # How many active agents inherit the default, and the bulk switch for the rest.
  defp default_usage(assigns) do
    ~H"""
    <div id={@id} class="flex flex-wrap items-center gap-x-2 text-xs text-base-content/60">
      <span>
        {@usage.default} {agents_word(@usage.default)} {if @usage.default == 1,
          do: "uses",
          else: "use"} the default {@kind} · {@usage.own} {if @usage.own == 1,
          do: "has its",
          else: "have their"} own
      </span>
      <button
        :if={@usage.own > 0}
        type="button"
        id={"#{@id}-inherit"}
        class="btn btn-ghost btn-xs text-primary"
        phx-click="inherit_default"
        phx-value-engine={@engine}
        phx-value-kind={@kind}
        data-canopy-confirm={"Clear the #{@kind} set on #{@usage.own} #{Canopy.Engine.label(@engine)} #{agents_word(@usage.own)}, so they use the default from their next turn? You can set one per agent again on the Agents page."}
        data-canopy-confirm-title={"Use the default #{@kind} for all?"}
        data-canopy-confirm-label="Use the default"
      >
        Use the default for all
      </button>
    </div>
    """
  end

  defp unavailable_prompt(:loading), do: "Loading OpenCode's models…"
  defp unavailable_prompt(_state), do: "Start OpenCode to choose a model"

  defp opencode_default_price(
         %{opencode_default_provider: p, opencode_default_model: m},
         providers
       )
       when is_binary(p) and is_binary(m) and providers != [] do
    case Providers.pricing(providers, p, m) do
      nil -> nil
      pricing -> "#{p}/#{m}: #{Providers.price_text(pricing, providers, p)}"
    end
  end

  defp opencode_default_price(_setting, _providers), do: nil

  defp blank?(value), do: value in [nil, ""]

  defp sharing_form(params, action) do
    params
    |> Sharing.change_config()
    |> Map.put(:action, action)
    |> to_form(as: :sharing, id: "sharing-form")
  end

  attr :health, :any, required: true

  defp health_result(assigns) do
    ~H"""
    <span id="health-result" class="flex items-center gap-1.5 text-sm" role="status">
      <%= case @health do %>
        <% nil -> %>
        <% :checking -> %>
          <span class="text-base-content/60">Checking…</span>
        <% {:ok, version} -> %>
          <.icon name="hero-check-circle-mini" class="size-4 text-success" />
          <span class="text-success">
            Connected{if version, do: " · OpenCode #{version}", else: ""}
          </span>
        <% {:error, reason} -> %>
          <.icon name="hero-x-circle-mini" class="size-4 text-error" />
          <span class="text-error">{reason}</span>
      <% end %>
    </span>
    """
  end

  attr :check, :any, default: nil

  defp gh_check_result(assigns) do
    ~H"""
    <span id="gh-check-result" class="flex items-center gap-1.5 text-sm" role="status">
      <%= case @check do %>
        <% nil -> %>
        <% :checking -> %>
          <span class="text-base-content/60">Checking…</span>
        <% {:ok, info} -> %>
          <.icon
            name={
              if info.logged_in? and not info.too_old?,
                do: "hero-check-circle-mini",
                else: "hero-exclamation-circle-mini"
            }
            class={[
              "size-4",
              if(info.logged_in? and not info.too_old?, do: "text-success", else: "text-warning")
            ]}
          />
          <span>
            gh {info.version}{if info.too_old?, do: " (too old: watches need gh 2.0 or later)"} · {cond do
              info.logged_in? and info.account -> "logged in as #{info.account}"
              info.logged_in? -> "logged in"
              true -> "not logged in: run gh auth login"
            end}
          </span>
        <% {:error, reason} -> %>
          <.icon name="hero-x-circle-mini" class="size-4 text-error" />
          <span class="text-error">{reason}</span>
      <% end %>
    </span>
    """
  end

  attr :check, :any, required: true

  defp codex_check_result(assigns) do
    ~H"""
    <span id="codex-check-result" class="flex items-center gap-1.5 text-sm" role="status">
      <%= case @check do %>
        <% nil -> %>
        <% :checking -> %>
          <span class="text-base-content/60">Checking…</span>
        <% {:ok, %{logged_in: true} = info} -> %>
          <.icon name="hero-check-circle-mini" class="size-4 text-success" />
          <span class="text-success">
            Codex {info.version} at <code class="font-mono">{info.path}</code>
            · {codex_signed_in(info)}
          </span>
        <% {:ok, info} -> %>
          <.icon name="hero-exclamation-circle-mini" class="size-4 text-warning" />
          <span class="text-warning">
            Codex {info.version} at <code class="font-mono">{info.path}</code>
            · not signed in: run <code class="font-mono">codex login</code>
          </span>
        <% {:error, reason} -> %>
          <.icon name="hero-x-circle-mini" class="size-4 text-error" />
          <span class="text-error">{reason}</span>
      <% end %>
    </span>
    """
  end

  defp codex_signed_in(%{auth_method: "api_key"}), do: "signed in with an API key"

  defp codex_signed_in(%{auth_method: "chatgpt"} = info),
    do: "signed in with ChatGPT" <> if(info[:plan], do: " (#{info.plan})", else: "")

  defp codex_signed_in(_info), do: "signed in"

  attr :field, Phoenix.HTML.FormField, required: true
  attr :id, :string, required: true
  attr :engine, :string, required: true
  attr :sources, :map, required: true, doc: "`CanopyWeb.FallbackOptions.sources/1`"
  attr :primary_model, :string, default: nil, doc: "the engine's default model, left out"

  # The engine's fallback at a usage limit. Never disabled: a saved value
  # stays an option while its engine's list is away, so it is submitted as is.
  defp fallback_row(assigns) do
    ~H"""
    <div id={"#{@id}-row"} class="flex flex-col gap-1">
      <div class="grid gap-3 sm:grid-cols-3">
        <div class="sm:col-span-2">
          <.input
            field={@field}
            type="select"
            id={@id}
            label="Fallback at a usage limit"
            prompt="No fallback"
            options={FallbackOptions.options(@engine, @sources, @field.value, @primary_model)}
          />
        </div>
      </div>
      <p id={"#{@id}-help"} class="-mt-1 text-xs text-base-content/60">
        Agents on {Canopy.Engine.label(@engine)} carry on here until the limit resets, then go back to their own model. On another engine they start a new session. Each agent can choose its own or None on its edit form.
      </p>
    </div>
    """
  end

  # The OpenCode default as a fallback value names it: "provider/model".
  defp opencode_default(form) do
    provider = form[:opencode_default_provider].value
    model = form[:opencode_default_model].value
    if blank?(provider) or blank?(model), do: nil, else: "#{provider}/#{model}"
  end

  attr :field, Phoenix.HTML.FormField, required: true
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :prompt, :string, required: true
  attr :models, :list, required: true
  attr :state, :any, required: true, doc: ":loading, :ok or {:error, reason}"
  attr :saved, :string, default: nil

  # A Codex model select: Codex's list once it is in, else the saved value
  # only, disabled (so it is not submitted and keeps its value).
  defp codex_model_select(assigns) do
    ~H"""
    <%= if @state == :ok do %>
      <.input
        field={@field}
        type="select"
        id={@id}
        label={@label}
        prompt={@prompt}
        options={CodexOptions.model_options(@models, @field.value)}
      />
    <% else %>
      <.input
        field={@field}
        type="select"
        id={@id}
        label={@label}
        prompt={if @state == :loading, do: "Loading models…", else: @prompt}
        options={List.wrap(@saved)}
        disabled
      />
    <% end %>
    """
  end

  attr :field, Phoenix.HTML.FormField, required: true
  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :prompt, :string, required: true
  attr :models, :list, required: true
  attr :state, :any, required: true
  attr :model, :any, default: nil, doc: "the model chosen next to it"
  attr :fallback, :any, default: nil, doc: "the model in effect when none is chosen"
  attr :saved, :string, default: nil

  # Its options are the efforts of the model chosen beside it.
  defp codex_effort_select(assigns) do
    ~H"""
    <%= if @state == :ok do %>
      <.input
        field={@field}
        type="select"
        id={@id}
        label={@label}
        prompt={@prompt}
        options={CodexOptions.effort_options(@models, @model, @fallback, @field.value)}
      />
    <% else %>
      <.input
        field={@field}
        type="select"
        id={@id}
        label={@label}
        prompt={if @state == :loading, do: "Loading models…", else: @prompt}
        options={List.wrap(@saved)}
        disabled
      />
    <% end %>
    """
  end

  attr :check, :any, required: true

  defp claude_check_result(assigns) do
    ~H"""
    <span id="claude-check-result" class="flex items-center gap-1.5 text-sm" role="status">
      <%= case @check do %>
        <% nil -> %>
        <% :checking -> %>
          <span class="text-base-content/60">Checking…</span>
        <% {:ok, info} -> %>
          <.icon
            name={
              if info.logged_in, do: "hero-check-circle-mini", else: "hero-exclamation-circle-mini"
            }
            class={["size-4", if(info.logged_in, do: "text-success", else: "text-warning")]}
          />
          <span class={if info.logged_in, do: "text-success", else: "text-warning"}>
            Claude Code {info.version} at <code class="font-mono">{info.path}</code>{if info.logged_in,
              do:
                " · logged in" <>
                  if(info.subscription, do: " (#{info.subscription})", else: "") <>
                  if(info.email, do: " as #{info.email}", else: ""),
              else: " · not logged in: run `claude` once to log in"}
          </span>
        <% {:error, reason} -> %>
          <.icon name="hero-x-circle-mini" class="size-4 text-error" />
          <span class="text-error">{reason}</span>
      <% end %>
    </span>
    """
  end

  # Mode and palette live in this browser's localStorage, so the panel holds no
  # server state (see `CanopyWeb.AppearanceComponents`).
  #
  # While the setup modal is open over this page it has the same picker (and
  # notification controls), with the same ids, so these step aside until it
  # closes; closing mounts the page again with what was chosen there.
  attr :setup, :string, default: nil

  defp appearance_panel(assigns) do
    ~H"""
    <Layouts.panel
      id="appearance-panel"
      title="Appearance"
      description="How Canopy looks in this browser. The rail's sun/moon switch changes the same setting."
    >
      <div class="flex flex-col gap-5">
        <%= if @setup do %>
          <p id="appearance-in-setup" class="text-sm text-base-content/60">In setup, above.</p>
        <% else %>
          <AppearanceComponents.appearance_picker />
        <% end %>

        <p class="text-xs text-base-content/60">
          Agent colours are set per agent on the Agents page and look the same in every palette.
        </p>
      </div>
    </Layouts.panel>
    """
  end

  # Desktop notifications belong to this browser (permission is per browser
  # and origin), so the panel holds no server state (see
  # `CanopyWeb.NotifyComponents`).
  attr :setup, :string, default: nil

  defp notifications_panel(assigns) do
    ~H"""
    <Layouts.panel
      id="notifications-panel"
      title="Notifications"
      description="Desktop notifications from this browser when an agent needs you while you look elsewhere. Nothing leaves this machine."
    >
      <%= if @setup do %>
        <p id="notifications-in-setup" class="text-sm text-base-content/60">In setup, above.</p>
      <% else %>
        <NotifyComponents.notify_prefs />
      <% end %>
    </Layouts.panel>
    """
  end

  attr :id, :string, required: true
  attr :target, :string, required: true, doc: "CSS selector of the element whose text is copied"
  attr :label, :string, default: "Copy"

  defp copy_button(assigns) do
    ~H"""
    <button
      type="button"
      id={@id}
      class="btn btn-soft btn-sm"
      phx-hook=".CopyText"
      data-copy-target={@target}
      title={@label}
    >
      <.icon name="hero-clipboard-document" class="size-4" />
      <span data-copy-label>{@label}</span>
    </button>
    <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyText">
      export default {
        mounted() {
          this.el.addEventListener("click", () => {
            const target = document.querySelector(this.el.dataset.copyTarget)
            if (!target) return
            const text = target.textContent.trim()
            const label = this.el.querySelector("[data-copy-label]")
            const original = label ? label.textContent : null
            navigator.clipboard.writeText(text).then(() => {
              if (label) {
                label.textContent = "Copied"
                setTimeout(() => { label.textContent = original }, 1500)
              }
            })
          })
        }
      }
    </script>
    """
  end

  # The textarea always shows the text in force, so a fresh install can be
  # edited from the shipped wording rather than an empty box. Saving it back
  # unchanged means "still the default", so later Canopy updates keep applying.
  defp prompt_form(setting) do
    effective = customised(setting) || Prompts.default_preamble()

    Settings.change(%{setting | collaboration_prompt: effective})
    |> to_form(id: "prompt-form")
  end

  defp prompt_attrs(params) do
    text = params |> Map.get("collaboration_prompt", "") |> to_string()

    if String.trim(text) == String.trim(Prompts.default_preamble()),
      do: %{"collaboration_prompt" => nil},
      else: %{"collaboration_prompt" => text}
  end

  defp customised(%{collaboration_prompt: text}) when is_binary(text) and text != "", do: text
  defp customised(_setting), do: nil

  defp prompt_saved(setting) do
    if customised(setting),
      do: "Collaboration prompt saved. Agents get it on their next turn.",
      else: "That matches the prompt Canopy ships, so the default is back in use."
  end

  defp chatter_saved(%{chatter_pause: false}),
    do: "Pausing is off: agents may keep talking until you step in."

  defp chatter_saved(%{chatter_limit: n}),
    do: "Channels pause after #{n} agent #{if n == 1, do: "turn", else: "turns"} without you."
end
