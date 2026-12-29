defmodule CanopyWeb.MemoryLive do
  @moduledoc """
  The memory vault (`/memory`): the agents' and the team's notes, as
  Markdown files in `Canopy.Vault.dir/0` that Obsidian can open too.

  Two panes: the list (pinned, then recently updated; ranked results while
  searching) and the open note, its editor, or the new-note form. Below `lg`
  only one shows, with a back chip on the note.

  Everything lives in the URL (`q`, `scope`, `agent`, `repo`, `tag`,
  `superseded=1`, `vault` + `note` for the open note, `path` for a note with
  no slug, `edit=1`, `new=1` (+ `title`), `rev` for a history diff), parsed
  without making atoms. Notes are addressed by scope + slug (`vault=team`,
  `agent:<id>`, `repo:<id>`), which survive a reindex and an agent rename;
  a duplicate or an unnamed file (`slug: nil`) opens by its `relpath`.

  The page follows the vault's broadcasts (`Canopy.Vault.subscribe/0`),
  coalesced, and rescans the files when the tab regains focus (the
  `.VaultFocus` hook pushes `rescan`, at most every 5 s), so edits made in
  Obsidian show up. Writes are compare-and-swap on the note's `rev`: an edit
  that lost a race keeps the typed text and says who changed the note.
  """

  use CanopyWeb, :live_view

  alias Canopy.{Settings, Users, Vault}
  alias CanopyWeb.{Highlight, Markdown, SearchLive}

  import CanopyWeb.MemoryComponents

  @page 50
  @scopes ~w(agent repo team)
  @history 5
  @history_more 30

  # -- Paths -------------------------------------------------------------------

  @doc "The page with `scope`'s note `slug` open."
  def note_path(scope, slug), do: query_path(vault: vault_param(scope), note: slug)

  @doc "The page with a note open by its vault-relative path (a note with no slug)."
  def relpath_path(relpath), do: query_path(path: relpath)

  @doc "Where a note opens: by scope and slug, or by path when it has no slug."
  def link_to(%{slug: slug, scope: scope}) when is_binary(slug), do: note_path(scope, slug)
  def link_to(%{relpath: relpath}), do: relpath_path(relpath)

  @doc "The new-note form, its title filled in."
  def new_path(title) when is_binary(title) and title != "",
    do: query_path(new: "1", title: title)

  def new_path(_title), do: ~p"/memory?new=1"

  @doc "A scope as the URL's `vault` value."
  def vault_param(:team), do: "team"
  def vault_param({:agent, id}), do: "agent:" <> id
  def vault_param({:repo, id}), do: "repo:" <> id

  @doc """
  The scope a `vault` value names, or nil. Agent and repository ids are
  checked against `labels` (`CanopyWeb.MemoryComponents.labels/0`).
  """
  def parse_vault(value, labels)
  def parse_vault("team", _labels), do: :team

  def parse_vault("agent:" <> id, labels),
    do: if(Map.has_key?(labels, {:agent, id}), do: {:agent, id})

  def parse_vault("repo:" <> id, labels),
    do: if(Map.has_key?(labels, {:repo, id}), do: {:repo, id})

  def parse_vault(_value, _labels), do: nil

  # -- Mount -------------------------------------------------------------------

  @off_flash "The memory vault is off. Turn it on in Settings → Memory."
  @off_editing "The memory vault was turned off, so this note can't be saved. Copy anything you want to keep, then Cancel."

  @impl true
  # The vault is experimental and off by default (Settings → Memory): while
  # it is off there is no Memory page, only the way to turn it on.
  def mount(_params, _session, %{assigns: %{memory_vault?: false}} = socket),
    do: {:ok, socket |> put_flash(:info, @off_flash) |> push_navigate(to: settings_memory())}

  def mount(_params, _session, socket) do
    if connected?(socket), do: Vault.subscribe()

    {:ok,
     socket
     |> assign(:page_title, "Memory")
     |> assign(:user_name, Users.local().display_name || "You")
     |> assign(:limit, @page)
     |> assign(:history_limit, @history)
     |> assign(:refresh?, false)
     |> assign(:editing, nil)
     |> assign(:form, nil)
     |> assign(:conflict, nil)
     |> assign(:deleted_edit?, false)
     |> assign(:form_error, nil)
     |> assign(:read_only, nil)
     |> assign(:saved, nil)
     |> load_directory()}
  end

  # Agents, repositories and the Obsidian switch: read once, and again on a
  # reindex (an agent rename moves a folder).
  defp load_directory(socket) do
    agents = Canopy.Agents.list()
    repos = Canopy.Repositories.list()

    socket
    |> assign(:all_agents, agents)
    |> assign(:all_repos, repos)
    |> assign(:labels, labels())
    |> assign(:obsidian?, Settings.get().show_obsidian_links != false)
  end

  @impl true
  def handle_params(_params, _uri, %{assigns: %{memory_vault?: false}} = socket),
    do: {:noreply, leave(socket)}

  def handle_params(params, _uri, socket) do
    state = parse(params, socket.assigns.labels)
    previous = socket.assigns[:state]

    socket =
      if previous && list_key(previous) != list_key(state),
        do: assign(socket, :limit, @page),
        else: socket

    socket =
      if previous && open_key(previous) != open_key(state),
        do: assign(socket, history_limit: @history, saved: keep_saved(socket, state)),
        else: socket

    {:noreply,
     socket
     |> assign(:state, state)
     |> assign(:search_form, to_form(%{"q" => state.q}, id: "memory-search"))
     |> assign(:filters, filters_form(state))
     |> load_list()
     |> load_open()
     |> load_editor()
     |> load_diff()}
  end

  # -- URL state -----------------------------------------------------------------

  defp parse(params, labels) do
    scope = if params["scope"] in @scopes, do: params["scope"]
    agent = params["agent"]
    repo = params["repo"]

    %{
      q: params |> Map.get("q", "") |> to_string(),
      scope: scope,
      agent: if(scope == "agent" and Map.has_key?(labels, {:agent, agent}), do: agent),
      repo: if(scope == "repo" and Map.has_key?(labels, {:repo, repo}), do: repo),
      tag: present(params["tag"]),
      superseded: params["superseded"] == "1",
      vault: parse_vault(params["vault"], labels),
      vault_given?: present(params["vault"]) != nil,
      note: present(params["note"]),
      path: present(params["path"]),
      edit: params["edit"] == "1",
      new: params["new"] == "1",
      title: present(params["title"]),
      rev: present(params["rev"])
    }
  end

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil

  defp list_key(state), do: Map.take(state, [:q, :scope, :agent, :repo, :tag, :superseded])
  defp open_key(state), do: Map.take(state, [:vault, :note, :path, :new])

  @doc false
  def memory_path(state, changes \\ %{}) do
    state = Map.merge(state, changes)

    query =
      [
        q: state.q,
        scope: state.scope,
        agent: state.scope == "agent" && state.agent,
        repo: state.scope == "repo" && state.repo,
        tag: state.tag,
        superseded: state.superseded && "1",
        vault: state.vault && state.note && vault_param(state.vault),
        note: state.vault && state.note,
        path: state.path,
        edit: state.edit && "1",
        new: state.new && "1",
        title: state.new && state.title,
        rev: state.rev
      ]
      |> Enum.reject(fn {_key, value} -> value in [nil, false, ""] end)

    query_path(query)
  end

  # `/memory` with the query in the order given (vault before note), which
  # `~p` doesn't keep.
  defp query_path([]), do: ~p"/memory"
  defp query_path(query), do: ~p"/memory" <> "?" <> URI.encode_query(query)

  # The list with no note open (the back chip, a delete).
  defp list_path(state),
    do: memory_path(state, %{vault: nil, note: nil, path: nil, edit: false, new: false, rev: nil})

  defp open_path(state, scope, slug),
    do:
      memory_path(state, %{
        vault: scope,
        note: slug,
        path: nil,
        edit: false,
        new: false,
        title: nil,
        rev: nil
      })

  defp filters_form(state) do
    to_form(
      %{
        "scope" => state.scope || "",
        "agent" => state.agent || "",
        "repo" => state.repo || "",
        "tag" => state.tag || "",
        "superseded" => state.superseded
      },
      as: :filters,
      id: "memory-filters"
    )
  end

  # The scopes the filters cover: every agent's (or repository's) when
  # Agent (or Repo) has no owner picked.
  defp list_scopes(%{scope: nil}, _socket), do: :all
  defp list_scopes(%{scope: "team"}, _socket), do: [:team]
  defp list_scopes(%{scope: "agent", agent: id}, _socket) when is_binary(id), do: [{:agent, id}]
  defp list_scopes(%{scope: "repo", repo: id}, _socket) when is_binary(id), do: [{:repo, id}]

  defp list_scopes(%{scope: "agent"}, socket),
    do: Enum.map(socket.assigns.all_agents, &{:agent, &1.id})

  defp list_scopes(%{scope: "repo"}, socket),
    do: Enum.map(socket.assigns.all_repos, &{:repo, &1.id})

  defp searchable?(q), do: Canopy.Search.Query.searchable_length(q) >= 2

  # -- Loading -------------------------------------------------------------------

  defp load_list(socket) do
    state = socket.assigns.state
    scopes = list_scopes(state, socket)

    filter =
      Enum.reject([tag: state.tag, include_superseded: state.superseded], &(elem(&1, 1) == nil))

    socket =
      if searchable?(state.q) do
        %{results: results, total: total} =
          Vault.search(state.q, [scopes: scopes, limit: 30, prefix_last: true] ++ filter)

        socket
        |> assign(:rows, Enum.map(results, &{&1.note, SearchLive.snippet(&1.snippet)}))
        |> assign(:searching?, true)
        |> assign(:total, total)
        |> assign(:bytes, nil)
      else
        %{notes: notes, total: total, bytes: bytes} =
          Vault.list(scopes, [sort: :pinned_recent, limit: socket.assigns.limit] ++ filter)

        socket
        |> assign(:rows, Enum.map(notes, &{&1, nil}))
        |> assign(:searching?, false)
        |> assign(:total, total)
        |> assign(:bytes, bytes)
      end

    assign(socket, :tags, Vault.tags(scopes))
  end

  defp load_open(socket) do
    state = socket.assigns.state

    result =
      cond do
        state.new -> nil
        state.path -> Vault.get_by_path(state.path)
        state.vault && state.note -> Vault.get(state.vault, state.note)
        state.note || state.vault_given? -> {:error, :not_found, []}
        true -> nil
      end

    case result do
      {:ok, open} ->
        socket
        |> assign(:open, open)
        |> assign(:not_found, nil)
        |> load_history()

      {:error, :not_found, suggestions} ->
        socket
        |> assign(:open, nil)
        |> assign(:not_found, %{target: state.note || state.path, suggestions: suggestions})
        |> assign(:history, nil)

      nil ->
        socket |> assign(open: nil, not_found: nil, history: nil)
    end
  end

  # History needs git (slice 4): `:no_git` hides the section.
  defp load_history(%{assigns: %{open: %{note: %{slug: slug, scope: scope}}}} = socket)
       when is_binary(slug) do
    case Vault.history(scope, slug, limit: socket.assigns.history_limit + 1) do
      {:ok, rows} -> assign(socket, :history, rows)
      {:error, _} -> assign(socket, :history, nil)
    end
  end

  defp load_history(socket), do: assign(socket, :history, nil)

  # The editor keeps what was typed across patches of the same note; it is
  # rebuilt only when it opens (or opens on another note).
  defp load_editor(socket) do
    state = socket.assigns.state

    key =
      cond do
        state.new -> :new
        state.edit && editable(socket.assigns.open) -> editable(socket.assigns.open)
        true -> nil
      end

    cond do
      key == nil ->
        assign(socket,
          editing: nil,
          form: nil,
          conflict: nil,
          deleted_edit?: false,
          form_error: nil
        )

      key == socket.assigns.editing ->
        socket

      key == :new ->
        params = %{
          "title" => state.title || "",
          "where" => vault_param(default_where(state)),
          "description" => "",
          "tags" => "",
          "pinned" => "false",
          "body" => ""
        }

        socket
        |> assign(editing: :new, conflict: nil, deleted_edit?: false, form_error: nil)
        |> assign(:read_only, read_only_warning())
        |> assign(:original, params)
        |> assign(:form, note_form(params))

      true ->
        note = socket.assigns.open.note
        params = note_params(note)

        socket
        |> assign(editing: key, conflict: nil, deleted_edit?: false, form_error: nil)
        |> assign(:read_only, read_only_warning())
        |> assign(:original, params)
        |> assign(:form, note_form(params))
    end
  end

  # Only a note with a slug can be written (a duplicate opens read-only).
  defp editable(%{note: %{slug: slug, scope: scope}}) when is_binary(slug), do: {scope, slug}
  defp editable(_open), do: nil

  # `superseded_by: "[[x]]"`, the way Obsidian writes a link in frontmatter.
  defp unbracket(ref),
    do: ref |> String.trim() |> String.trim_leading("[[") |> String.trim_trailing("]]")

  defp default_where(%{scope: "agent", agent: id}) when is_binary(id), do: {:agent, id}
  defp default_where(%{scope: "repo", repo: id}) when is_binary(id), do: {:repo, id}
  defp default_where(_state), do: :team

  defp note_params(note) do
    %{
      "title" => note.title || "",
      "description" => note.description || "",
      "tags" => Enum.join(note.tags || [], ", "),
      "pinned" => to_string(note.pinned == true),
      "body" => note.body || "",
      "base_rev" => note.rev
    }
  end

  defp note_form(params, errors \\ []),
    do: to_form(params, as: :note, id: "note-form", errors: errors)

  defp load_diff(socket) do
    with sha when is_binary(sha) <- socket.assigns.state.rev,
         %{note: %{slug: slug, scope: scope}} when is_binary(slug) <- socket.assigns.open,
         {:ok, text} <- Vault.diff(scope, slug, sha) do
      row = Enum.find(socket.assigns.history || [], &(&1.sha == sha))
      assign(socket, :diff, %{sha: sha, text: text, row: row})
    else
      _ -> assign(socket, :diff, nil)
    end
  end

  # "Saved", similar notes and dangling links show under the note just saved,
  # and go once another note opens.
  defp keep_saved(%{assigns: %{saved: %{key: {scope, slug}} = saved}}, state) do
    if state.vault == scope and state.note == slug, do: saved
  end

  defp keep_saved(_socket, _state), do: nil

  # -- Events --------------------------------------------------------------------

  @impl true
  # Turned off with unsaved text open (`handle_info({:memory_vault, false}, …)`):
  # the text can still be copied, but nothing reaches the vault.
  def handle_event("validate", %{"note" => params}, %{assigns: %{memory_vault?: false}} = socket),
    do: {:noreply, assign(socket, :form, note_form(params))}

  def handle_event(_event, _params, %{assigns: %{memory_vault?: false}} = socket),
    do: {:noreply, socket}

  def handle_event("search", %{"q" => q}, socket) do
    {:noreply, push_patch(socket, to: memory_path(socket.assigns.state, %{q: q}), replace: true)}
  end

  def handle_event("filter", %{"filters" => params}, socket) do
    scope = if params["scope"] in @scopes, do: params["scope"]

    changes = %{
      scope: scope,
      agent: if(scope == "agent", do: present(params["agent"])),
      repo: if(scope == "repo", do: present(params["repo"])),
      tag: present(params["tag"]),
      superseded: params["superseded"] == "true"
    }

    {:noreply, push_patch(socket, to: memory_path(socket.assigns.state, changes))}
  end

  def handle_event("more", _params, socket) do
    {:noreply, socket |> update(:limit, &(&1 + @page)) |> load_list()}
  end

  def handle_event("more_history", _params, socket) do
    {:noreply, socket |> assign(:history_limit, @history_more) |> load_history()}
  end

  def handle_event("rescan", _params, socket) do
    Vault.sweep(:all)
    {:noreply, refresh(socket)}
  end

  def handle_event("pin", %{"pinned" => pinned}, socket) do
    with_open_note(socket, fn note ->
      Vault.write(note.scope, note.slug, %{pinned: pinned == "true"},
        mode: :replace,
        base_rev: note.rev,
        author: :user
      )
      |> case do
        {:ok, _} ->
          socket
          |> put_flash(:info, if(pinned == "true", do: "Pinned.", else: "Unpinned."))
          |> load_open()

        error ->
          menu_error(socket, error)
      end
    end)
  end

  def handle_event("delete", _params, socket) do
    with_open_note(socket, fn note ->
      Vault.write(note.scope, note.slug, %{}, mode: :delete, base_rev: note.rev, author: :user)
      |> case do
        {:ok, _} ->
          socket
          |> put_flash(:info, "Moved to the vault's trash.")
          |> push_patch(to: list_path(socket.assigns.state))

        error ->
          menu_error(socket, error)
      end
    end)
  end

  # Typing also re-checks the vault lock, so Save comes back once the other
  # Canopy lets go.
  def handle_event("validate", %{"note" => params}, socket) do
    {:noreply,
     socket |> assign(:form, note_form(params)) |> assign(:read_only, read_only_warning())}
  end

  def handle_event("save", %{"note" => params}, socket) do
    {:noreply, save(socket, params, params["base_rev"])}
  end

  # The conflict alert's "Save mine anyway": over the version now on disk.
  def handle_event("save_anyway", _params, socket) do
    case socket.assigns.conflict do
      %{rev: rev} -> {:noreply, save(socket, socket.assigns.form.params, rev)}
      _ -> {:noreply, socket}
    end
  end

  # The note was deleted while it was being edited: save the text as a new note.
  def handle_event("restore", _params, socket) do
    case socket.assigns.editing do
      {scope, slug} -> {:noreply, create(socket, scope, slug, socket.assigns.form.params)}
      _ -> {:noreply, socket}
    end
  end

  def handle_event("close_diff", _params, socket) do
    {:noreply, push_patch(socket, to: memory_path(socket.assigns.state, %{rev: nil}))}
  end

  # `[[` in the editor: the notes whose title or name starts with `q`, each
  # with the text to insert from the note being written (`complete`'s `link`).
  def handle_event("note_complete", %{"q" => q} = params, socket) when is_binary(q) do
    labels = socket.assigns.labels

    notes =
      q
      |> Vault.complete(scopes: :all, limit: 8, from: editor_scope(socket))
      |> Enum.map(fn row ->
        %{
          insert: row.link,
          title: row.title,
          description: row.description,
          scope_label: scope_label(row.scope, labels)
        }
      end)

    {:reply, %{seq: params["seq"], notes: notes}, socket}
  end

  def handle_event("note_complete", params, socket),
    do: {:reply, %{seq: params["seq"], notes: []}, socket}

  defp with_open_note(socket, fun) do
    case socket.assigns.open do
      %{note: %{slug: slug} = note} when is_binary(slug) -> {:noreply, fun.(note)}
      _ -> {:noreply, socket}
    end
  end

  # Pin, Unpin and Delete from the ⋯ menu.
  defp menu_error(socket, {:error, :conflict, %{current: current}}) do
    socket
    |> put_flash(
      :error,
      "This note changed (#{changed_by(current, socket.assigns)}). Check it and try again."
    )
    |> load_open()
  end

  defp menu_error(socket, {:error, :not_found}) do
    socket
    |> put_flash(:error, "This note was deleted.")
    |> push_patch(to: list_path(socket.assigns.state))
  end

  defp menu_error(socket, {:error, :pin_budget, %{used: used, max: max}}),
    do: put_flash(socket, :error, pin_budget_text(used, max))

  defp menu_error(socket, {:error, :frontmatter_unreadable}),
    do: put_flash(socket, :error, frontmatter_text())

  defp menu_error(socket, {:error, :read_only}), do: put_flash(socket, :error, read_only_text())
  defp menu_error(socket, error), do: put_flash(socket, :error, io_text(error))

  defp editor_scope(socket) do
    case socket.assigns.editing do
      {scope, _slug} -> scope
      :new -> where(socket.assigns.form.params, socket.assigns.labels)
      nil -> nil
    end
  end

  defp where(params, labels), do: parse_vault(params["where"], labels) || :team

  # -- Saving ----------------------------------------------------------------------

  defp save(socket, params, base_rev) do
    case socket.assigns.editing do
      :new ->
        scope = where(params, socket.assigns.labels)

        case Vault.slug(params["title"] || "") do
          nil -> form_errors(socket, params, title: "Add letters or digits to the title")
          slug -> create(socket, scope, slug, params)
        end

      {scope, slug} ->
        scope
        |> Vault.write(slug, edited_attrs(params, socket.assigns.original),
          mode: :replace,
          base_rev: base_rev,
          author: :user
        )
        |> saved(socket, params)

      nil ->
        socket
    end
  end

  defp create(socket, scope, slug, params) do
    scope
    |> Vault.write(slug, attrs(params), mode: :create, author: :user)
    |> saved(socket, params)
  end

  # The author is always set here, never taken from the form.
  defp attrs(params) do
    %{
      title: String.trim(params["title"] || ""),
      description: String.trim(params["description"] || ""),
      tags: tags(params["tags"]),
      pinned: params["pinned"] == "true",
      body: params["body"] || ""
    }
  end

  # An edit sends the title and description only when they were changed: a note
  # without them in its frontmatter shows the file name and its first line,
  # which would otherwise be written in and stop following the body.
  defp edited_attrs(params, original) do
    Enum.reduce([{"title", :title}, {"description", :description}], attrs(params), fn
      {field, key}, attrs ->
        if String.trim(params[field] || "") == String.trim(original[field] || ""),
          do: Map.delete(attrs, key),
          else: attrs
    end)
  end

  defp tags(text) when is_binary(text) do
    text
    |> String.split(",")
    |> Enum.map(&(&1 |> String.trim() |> String.trim_leading("#")))
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp tags(_text), do: []

  defp saved({:ok, %{note: note} = result}, socket, _params) do
    socket
    |> assign(:saved, %{
      key: {note.scope, note.slug},
      similar: Map.get(result, :similar, []),
      dangling: Map.get(result, :dangling, [])
    })
    |> assign(editing: nil, form: nil, conflict: nil, deleted_edit?: false, form_error: nil)
    |> put_flash(:info, "Saved.")
    |> push_patch(to: open_path(socket.assigns.state, note.scope, note.slug))
  end

  defp saved({:error, :conflict, %{current: current}}, socket, params) do
    socket
    |> assign(:form, note_form(params))
    |> assign(:conflict, conflict(current, :conflict, socket.assigns))
  end

  defp saved({:error, :too_large, %{bytes: bytes, max: max}}, socket, params) do
    form_errors(socket, params,
      body:
        "This note would be #{kb(bytes)}; a note holds #{kb(max)}. Write the new part as its own note and link it."
    )
  end

  defp saved({:error, :pin_budget, %{used: used, max: max}}, socket, params),
    do: form_errors(socket, params, pinned: pin_budget_text(used, max))

  defp saved({:error, :exists}, socket, params) do
    slug = Vault.slug(params["title"] || "")
    form_errors(socket, params, title: "A note with this name already exists: [[#{slug}]]")
  end

  defp saved({:error, :invalid_slug}, socket, params),
    do: form_errors(socket, params, title: "Add letters or digits to the title")

  defp saved({:error, :not_found}, socket, params),
    do: socket |> assign(:form, note_form(params)) |> assign(:deleted_edit?, true)

  defp saved({:error, :frontmatter_unreadable}, socket, params),
    do: socket |> assign(:form, note_form(params)) |> assign(:form_error, frontmatter_text())

  defp saved({:error, :read_only}, socket, params) do
    socket
    |> assign(:form, note_form(params))
    |> assign(:read_only, read_only_text())
    |> put_flash(:error, read_only_text())
  end

  defp saved(error, socket, params),
    do: socket |> assign(:form, note_form(params)) |> put_flash(:error, io_text(error))

  defp form_errors(socket, params, errors) do
    errors = Enum.map(errors, fn {field, message} -> {field, {message, []}} end)
    assign(socket, :form, note_form(params, errors))
  end

  defp conflict(current, kind, assigns) do
    %{
      kind: kind,
      rev: current.rev,
      body: current.body,
      by: changed_by(current, assigns)
    }
  end

  # "outside Canopy, 2m ago"
  defp changed_by(note, assigns) do
    who = who(note.updated_by, assigns.labels, assigns.user_name)
    if note.updated_at, do: "#{who}, #{Canopy.Schedules.relative(note.updated_at)}", else: who
  end

  # 17.2 KB, rounded up so one byte over the limit reads 16.1 KB; a whole
  # number drops its ".0" (16 KB)
  defp kb(bytes) when rem(bytes, 1024) == 0, do: "#{div(bytes, 1024)} KB"
  defp kb(bytes), do: :erlang.float_to_binary(Float.ceil(bytes / 1024, 1), decimals: 1) <> " KB"

  defp pin_budget_text(used, max),
    do:
      "Pinned notes in this vault would use #{number(used)} of #{number(max)} characters. Unpin one first."

  defp number(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end

  defp number(n), do: to_string(n)

  @doc false
  def frontmatter_text,
    do:
      "This note's frontmatter can't be read. Fix it in Obsidian or a text editor, then try again."

  @doc false
  def read_only_text,
    do: read_only_warning() || "Another Canopy is using this vault, so notes are read-only here."

  defp read_only_warning, do: Canopy.Vault.Lock.warning(Vault.dir())

  # The editor's read-only reason, with the env var it names as code.
  defp read_only_html(text) do
    text
    |> Phoenix.HTML.html_escape()
    |> Phoenix.HTML.safe_to_string()
    |> String.replace("CANOPY_VAULT_DIR", "<code>CANOPY_VAULT_DIR</code>")
    |> raw()
  end

  defp io_text({:error, {:io, :symlink}}),
    do: "This note is a symlink, and Canopy doesn't write through symlinks."

  defp io_text({:error, {:io, reason}}),
    do: "Couldn't write the note file (#{inspect(reason)})."

  defp io_text(error), do: "Couldn't save the note (#{inspect(error)})."

  # -- Live updates ------------------------------------------------------------------

  @impl true
  def handle_info({:vault, :note_changed, %{scope: scope, slug: slug} = change}, socket) do
    {:noreply,
     socket
     |> changed({scope, slug}, change[:rev])
     |> redirectory(scope)
     |> schedule_refresh()}
  end

  def handle_info({:vault, :note_deleted, %{scope: scope, slug: slug}}, socket) do
    key = {scope, slug}

    socket =
      cond do
        socket.assigns.editing == key ->
          assign(socket, :deleted_edit?, true)

        editable(socket.assigns.open) == key ->
          socket
          |> put_flash(:info, "This note was deleted.")
          |> push_patch(to: list_path(socket.assigns.state))

        true ->
          socket
      end

    {:noreply, schedule_refresh(socket)}
  end

  def handle_info({:vault, :reindexed, %{changed: changed}}, socket) do
    socket = Enum.reduce(changed, socket, fn key, acc -> changed(acc, key, nil) end)
    {:noreply, socket |> assign(:redirectory?, true) |> schedule_refresh()}
  end

  def handle_info(:refresh, socket) do
    socket = assign(socket, :refresh?, false)

    socket =
      if socket.assigns[:redirectory?],
        do: socket |> assign(:redirectory?, false) |> load_directory(),
        else: socket

    {:noreply, refresh(socket)}
  end

  # The vault was switched off (Settings → Memory, perhaps in another tab). An
  # editor with unsaved text stays, with Save off, so the text can be copied;
  # Cancel then leaves. Switched back on first, Save comes back with typing.
  def handle_info({:memory_vault, false}, socket) do
    if dirty?(socket.assigns),
      do:
        {:noreply, socket |> assign(:read_only, @off_editing) |> put_flash(:error, @off_editing)},
      else: {:noreply, leave(socket)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp settings_memory, do: ~p"/settings#memory-panel"

  defp leave(socket),
    do: socket |> put_flash(:info, @off_flash) |> push_navigate(to: settings_memory())

  # A note in a vault the page doesn't know yet (a new agent's or repository's
  # first note): read the agents and repositories again with the refresh.
  defp redirectory(socket, scope) do
    if Map.has_key?(socket.assigns.labels, scope),
      do: socket,
      else: assign(socket, :redirectory?, true)
  end

  # A change to the note in the editor: the alert says so before Save would.
  # A Save that already hit the conflict keeps its wording (the broadcast of
  # the same change lands after it).
  defp changed(%{assigns: %{conflict: %{kind: :conflict, rev: seen}}} = socket, _key, rev)
       when is_nil(rev) or rev == seen,
       do: socket

  defp changed(socket, key, rev) do
    with ^key <- socket.assigns.editing,
         base when rev == nil or rev != base <- socket.assigns.form.params["base_rev"],
         {scope, slug} = key,
         {:ok, %{note: current}} <- Vault.get(scope, slug),
         true <- current.rev != base do
      assign(socket, :conflict, conflict(current, :stale, socket.assigns))
    else
      _ -> socket
    end
  end

  # A burst of agent writes is one reload, 150 ms after the first. Tests set
  # `:memory_refresh_ms` to 0: every broadcast reloads at once, so a render
  # right after a write sees it.
  defp schedule_refresh(%{assigns: %{refresh?: true}} = socket), do: socket

  defp schedule_refresh(socket) do
    case Application.get_env(:canopy, :memory_refresh_ms, 150) do
      0 ->
        {:noreply, socket} = handle_info(:refresh, assign(socket, :refresh?, true))
        socket

      wait ->
        Process.send_after(self(), :refresh, wait)
        assign(socket, :refresh?, true)
    end
  end

  defp refresh(socket) do
    socket = load_list(socket)
    if socket.assigns.editing, do: socket, else: socket |> load_open() |> load_diff()
  end

  # -- Render --------------------------------------------------------------------------

  @impl true
  def render(assigns) do
    assigns =
      assigns
      |> assign(:pane?, assigns.state.new or assigns.open != nil or assigns.not_found != nil)
      |> assign(:dirty?, dirty?(assigns))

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
      <Layouts.page title="Memory" max_width="max-w-6xl">
        <:actions>
          <a
            :if={@obsidian?}
            id="open-vault-obsidian"
            href={Vault.obsidian_url(nil)}
            class="btn btn-ghost btn-sm"
            title="Opens the vault folder in Obsidian (open it as a vault there once)"
          >
            <.icon name="hero-arrow-top-right-on-square" class="size-4" />
            <span class="max-sm:hidden">Open vault in Obsidian</span>
          </a>
        </:actions>

        <div id="memory-page" phx-hook=".VaultFocus" class="flex flex-col gap-4">
          <script :type={Phoenix.LiveView.ColocatedHook} name=".VaultFocus">
            // Obsidian (or a shell) edits the files with no watcher here: when
            // the tab comes back, the page asks for a rescan, at most every 5 s.
            // "/" focuses the search box when nothing else takes keys.
            export default {
              mounted() {
                this.last = Date.now()
                this.onVisible = () => { if (document.visibilityState === "visible") this.rescan() }
                this.onFocus = () => this.rescan()
                this.onKey = e => {
                  if (e.key !== "/" || e.metaKey || e.ctrlKey || e.altKey || e.isComposing) return
                  const t = e.target
                  if (t && t.closest && t.closest("input, textarea, select, [contenteditable], dialog[open]")) return
                  const box = document.getElementById("memory-q")
                  if (!box) return
                  e.preventDefault()
                  box.focus()
                }
                document.addEventListener("visibilitychange", this.onVisible)
                window.addEventListener("focus", this.onFocus)
                document.addEventListener("keydown", this.onKey)
              },
              rescan() {
                const now = Date.now()
                if (now - this.last < 5000) return
                this.last = now
                this.pushEvent("rescan", {})
              },
              destroyed() {
                document.removeEventListener("visibilitychange", this.onVisible)
                window.removeEventListener("focus", this.onFocus)
                document.removeEventListener("keydown", this.onKey)
              },
            }
          </script>
          <div class="flex flex-wrap items-end gap-2">
            <.form
              for={@search_form}
              id="memory-search"
              phx-change="search"
              phx-submit="search"
              class="relative w-full sm:w-72"
            >
              <.icon
                name="hero-magnifying-glass"
                class="pointer-events-none absolute left-2.5 top-1/2 z-10 size-4 -translate-y-1/2 text-base-content/40"
              />
              <input
                type="search"
                id="memory-q"
                name="q"
                value={@search_form[:q].value}
                placeholder="Search notes…"
                autocomplete="off"
                spellcheck="false"
                phx-debounce="200"
                aria-label="Search notes"
                class="input input-sm w-full pl-8 pr-8 focus:outline-none focus:ring-2 focus:ring-primary/40 focus:border-primary"
              />
              <kbd class="kbd kbd-xs pointer-events-none absolute right-2 top-1/2 -translate-y-1/2 max-sm:hidden">
                /
              </kbd>
            </.form>

            <.form
              for={@filters}
              id="memory-filters"
              phx-change="filter"
              class="flex flex-wrap items-center gap-2"
            >
              <div class="join" role="radiogroup" aria-label="Scope">
                <label
                  :for={
                    {value, label} <- [
                      {"", "All"},
                      {"agent", "Agent"},
                      {"repo", "Repo"},
                      {"team", "Team"}
                    ]
                  }
                  class={[
                    "join-item btn btn-sm transition-none border-base-300",
                    @filters[:scope].value == value && "btn-active",
                    @filters[:scope].value != value && "bg-base-100"
                  ]}
                >
                  <input
                    type="radio"
                    name="filters[scope]"
                    value={value}
                    id={"memory-scope-#{if value == "", do: "all", else: value}"}
                    checked={@filters[:scope].value == value}
                    class="sr-only"
                  />
                  {label}
                </label>
              </div>
              <select
                :if={@state.scope == "agent"}
                id="memory-agent"
                name="filters[agent]"
                aria-label="Agent"
                class="select select-sm w-auto"
              >
                <option value="">Every agent</option>
                <option
                  :for={agent <- @all_agents}
                  value={agent.id}
                  selected={@state.agent == agent.id}
                >
                  @{agent.name}
                </option>
              </select>
              <select
                :if={@state.scope == "repo"}
                id="memory-repo"
                name="filters[repo]"
                aria-label="Repository"
                class="select select-sm w-auto"
              >
                <option value="">Every repository</option>
                <option :for={repo <- @all_repos} value={repo.id} selected={@state.repo == repo.id}>
                  {repo.name}
                </option>
              </select>
              <select
                :if={@tags != [] or @state.tag}
                id="memory-tag"
                name="filters[tag]"
                aria-label="Tag"
                class="select select-sm w-auto"
              >
                <option value="">Any tag</option>
                <option :for={{tag, count} <- @tags} value={tag} selected={@state.tag == tag}>
                  #{tag} ({count})
                </option>
                <option
                  :if={@state.tag && !Enum.any?(@tags, &(elem(&1, 0) == @state.tag))}
                  value={@state.tag}
                  selected
                >
                  #{@state.tag}
                </option>
              </select>
              <label class="flex cursor-pointer items-center gap-1.5 text-xs text-base-content/70">
                <input type="hidden" name="filters[superseded]" value="false" />
                <input
                  type="checkbox"
                  id="memory-superseded"
                  name="filters[superseded]"
                  value="true"
                  checked={@state.superseded}
                  class="checkbox checkbox-xs"
                /> Show superseded
              </label>
            </.form>

            <.link
              id="new-note"
              patch={
                memory_path(@state, %{
                  new: true,
                  title: nil,
                  vault: nil,
                  note: nil,
                  path: nil,
                  edit: false,
                  rev: nil
                })
              }
              class="btn btn-primary btn-sm ml-auto"
            >
              <.icon name="hero-plus-mini" class="size-4" /> New
            </.link>
          </div>

          <div class="grid gap-4 lg:grid-cols-[20rem_minmax(0,1fr)]">
            <section
              id="memory-list"
              aria-label="Notes"
              class={["flex min-w-0 flex-col gap-1", @pane? && "max-lg:hidden"]}
            >
              <.note_list
                rows={@rows}
                searching?={@searching?}
                state={@state}
                labels={@labels}
                open={@open}
              />
              <button
                :if={!@searching? and length(@rows) < @total}
                type="button"
                id="memory-more"
                class="btn btn-ghost btn-sm self-start"
                phx-click="more"
              >
                Show more
              </button>
              <p id="memory-footer" class="px-2.5 pt-2 text-xs text-base-content/50">
                <%= if @searching? do %>
                  {@total} {if @total == 1, do: "result", else: "results"}
                <% else %>
                  {count_label(@total, @bytes)}
                <% end %>
              </p>
            </section>

            <section
              id="memory-pane"
              aria-label="Note"
              class={["min-w-0", !@pane? && "max-lg:hidden"]}
            >
              <.link
                :if={@pane?}
                id="memory-back"
                patch={list_path(@state)}
                class="link link-hover mb-3 inline-flex items-center gap-1 text-sm lg:hidden"
              >
                <.icon name="hero-chevron-left-mini" class="size-4" /> Notes
              </.link>

              <%= cond do %>
                <% @editing -> %>
                  <.editor
                    form={@form}
                    editing={@editing}
                    open={@open}
                    state={@state}
                    labels={@labels}
                    all_agents={@all_agents}
                    all_repos={@all_repos}
                    conflict={@conflict}
                    deleted_edit?={@deleted_edit?}
                    form_error={@form_error}
                    read_only={@read_only}
                    dirty?={@dirty?}
                  />
                <% @open -> %>
                  <.note_view
                    open={@open}
                    state={@state}
                    labels={@labels}
                    user_name={@user_name}
                    history={@history}
                    history_limit={@history_limit}
                    obsidian?={@obsidian?}
                    saved={@saved}
                  />
                <% @not_found -> %>
                  <.not_found not_found={@not_found} state={@state} />
                <% true -> %>
                  <div class="max-lg:hidden">
                    <Layouts.empty_state
                      id="memory-pick"
                      icon="hero-light-bulb"
                      title="Pick a note, or start one with + New"
                    >
                      Notes are Markdown files in the vault folder: agents keep them as they work.
                    </Layouts.empty_state>
                  </div>
              <% end %>
            </section>
          </div>
        </div>

        <.diff_modal :if={@diff} diff={@diff} labels={@labels} user_name={@user_name} />
      </Layouts.page>
    </Layouts.app>
    """
  end

  defp dirty?(%{editing: nil}), do: false

  defp dirty?(%{form: form, original: original}) do
    Enum.any?(~w(title description tags pinned body where), fn key ->
      Map.get(form.params, key) != Map.get(original, key)
    end)
  end

  defp dirty?(_assigns), do: false

  # -- The list ------------------------------------------------------------------------

  attr :rows, :list, required: true
  attr :searching?, :boolean, required: true
  attr :state, :map, required: true
  attr :labels, :map, required: true
  attr :open, :map, default: nil

  defp note_list(%{rows: [], searching?: false} = assigns) do
    ~H"""
    <Layouts.empty_state id="memory-empty" icon="hero-light-bulb" title="No notes yet.">
      Agents add them as they work, or start one with + New.
    </Layouts.empty_state>
    """
  end

  defp note_list(%{rows: [], searching?: true} = assigns) do
    ~H"""
    <Layouts.empty_state
      id="memory-none"
      icon="hero-magnifying-glass"
      title={"No notes match “#{@state.q}”"}
    >
      <.link id="memory-create-q" patch={new_path(@state.q)} class="link link-primary">
        Create note “{@state.q}”
      </.link>
    </Layouts.empty_state>
    """
  end

  defp note_list(%{searching?: true} = assigns) do
    ~H"""
    <ul id="memory-results" class="flex flex-col">
      <li :for={{note, snippet} <- @rows}>
        <.note_row
          id={"note-row-#{note.id}"}
          note={note}
          labels={@labels}
          snippet={snippet}
          patch={row_patch(@state, note)}
          current={current?(@open, note)}
        />
      </li>
    </ul>
    """
  end

  defp note_list(assigns) do
    {pinned, recent} = Enum.split_with(assigns.rows, fn {note, _} -> note.pinned end)
    assigns = assign(assigns, pinned: pinned, recent: recent)

    ~H"""
    <h3
      :if={@pinned != []}
      class="px-2.5 pt-1 text-[10px] font-semibold uppercase tracking-wider text-base-content/50"
    >
      Pinned
    </h3>
    <ul :if={@pinned != []} id="memory-pinned" class="flex flex-col">
      <li :for={{note, _} <- @pinned}>
        <.note_row
          id={"note-row-#{note.id}"}
          note={note}
          labels={@labels}
          patch={row_patch(@state, note)}
          current={current?(@open, note)}
        />
      </li>
    </ul>
    <h3
      :if={@recent != []}
      class="px-2.5 pt-2 text-[10px] font-semibold uppercase tracking-wider text-base-content/50"
    >
      Recently updated
    </h3>
    <ul :if={@recent != []} id="memory-recent" class="flex flex-col">
      <li :for={{note, _} <- @recent}>
        <.note_row
          id={"note-row-#{note.id}"}
          note={note}
          labels={@labels}
          patch={row_patch(@state, note)}
          current={current?(@open, note)}
        />
      </li>
    </ul>
    """
  end

  # A row keeps the list's filters and opens its note.
  defp row_patch(state, %{slug: slug} = note) when is_binary(slug),
    do: open_path(state, note.scope, slug)

  defp row_patch(state, note),
    do:
      memory_path(state, %{
        vault: nil,
        note: nil,
        path: note.relpath,
        edit: false,
        new: false,
        rev: nil
      })

  defp current?(%{note: %{id: id}}, %{id: id}), do: true
  defp current?(_open, _note), do: false

  # -- The note --------------------------------------------------------------------------

  attr :open, :map, required: true
  attr :state, :map, required: true
  attr :labels, :map, required: true
  attr :user_name, :string, required: true
  attr :history, :list, default: nil
  attr :history_limit, :integer, required: true
  attr :obsidian?, :boolean, required: true
  attr :saved, :map, default: nil

  defp note_view(assigns) do
    note = assigns.open.note

    assigns =
      assigns
      |> assign(:note, note)
      |> assign(:writable?, is_binary(note.slug))
      |> assign(:html, body_html(note))
      |> assign(
        :saved,
        assigns.saved && assigns.saved.key == {note.scope, note.slug} && assigns.saved
      )

    ~H"""
    <article id="note-view" data-path={@note.path} class="flex flex-col gap-4">
      <header class="flex flex-col gap-1.5">
        <div class="flex items-start gap-2">
          <h2 id="note-title" class="min-w-0 flex-1 break-words text-lg font-semibold">
            {@note.title}
          </h2>
          <div class="flex shrink-0 items-center gap-1">
            <.link
              :if={@writable?}
              id="edit-note"
              patch={memory_path(@state, %{edit: true, rev: nil})}
              class="btn btn-ghost btn-sm"
            >
              <.icon name="hero-pencil-square" class="size-4" /> Edit
            </.link>
            <a
              :if={@obsidian?}
              id="note-obsidian"
              href={Vault.obsidian_url(@note)}
              class="btn btn-ghost btn-sm"
              title="Opens the vault folder in Obsidian (open it as a vault there once)"
            >
              <.icon name="hero-arrow-top-right-on-square" class="size-4" />
              <span class="max-sm:hidden">Open in Obsidian</span>
            </a>
            <.row_menu :if={@writable?} id="note-menu" size="sm" label="Note actions">
              <.row_menu_item
                id="note-copy-link"
                icon="hero-link"
                phx-click={JS.dispatch("canopy:copy", to: "#note-link-text")}
                title="Copies [[link]] text for a message or another note"
              >
                Copy link
              </.row_menu_item>
              <.row_menu_item
                :if={!@note.pinned}
                id="note-pin"
                icon="hero-bookmark"
                phx-click={JS.push("pin", value: %{pinned: "true"})}
              >
                Pin
              </.row_menu_item>
              <.row_menu_item
                :if={@note.pinned}
                id="note-unpin"
                icon="hero-bookmark-slash"
                phx-click={JS.push("pin", value: %{pinned: "false"})}
              >
                Unpin
              </.row_menu_item>
              <.row_menu_item
                id="note-delete"
                icon="hero-trash"
                danger
                phx-click="delete"
                data-confirm="Move this note to the vault's trash?"
              >
                Delete note…
              </.row_menu_item>
            </.row_menu>
          </div>
        </div>
        <span
          :if={@writable?}
          id="note-link-text"
          class="hidden"
          data-copy={"[[" <> Vault.link_text(nil, @note) <> "]]"}
        />
        <p
          id="note-meta"
          class="flex flex-wrap items-center gap-x-1.5 gap-y-0.5 text-xs text-base-content/60"
        >
          <span>{scope_label(@note.scope, @labels)}</span>
          <span :for={tag <- @note.tags || []}>
            · <.link patch={memory_path(@state, %{tag: tag})} class="link link-hover">#{tag}</.link>
          </span>
          <span>· {who(@note.updated_by, @labels, @user_name)}</span>
          <span :if={@note.updated_at}>
            ·
            <time title={DateTime.to_iso8601(@note.updated_at)}>
              {Canopy.Schedules.relative(@note.updated_at)}
            </time>
          </span>
          <span>· {size(@note.bytes)}</span>
          <span
            :if={@note.pinned}
            class="badge badge-xs badge-soft badge-warning ml-1"
            title="Pinned notes ride in every prompt in full"
          >
            pinned
          </span>
        </p>
        <div :if={@note.frontmatter_error} class="flex">
          <span
            id="note-frontmatter-error"
            class="badge badge-warning badge-sm"
            title={@note.frontmatter_error}
          >
            <%= if @writable? do %>
              frontmatter unreadable
            <% else %>
              {@note.frontmatter_error}
            <% end %>
          </span>
        </div>
        <p :if={!@writable?} id="note-read-only" class="text-xs text-base-content/60">
          Canopy can't link to this file by name. Rename it in Obsidian (or the Finder) to edit it here.
        </p>
        <div
          :if={@note.superseded_by}
          id="note-superseded"
          role="note"
          class="alert alert-soft alert-warning py-2 text-sm"
        >
          <.icon name="hero-arrow-uturn-right" class="size-4" />
          <span>
            Superseded by
            <span class="[&_a]:no-underline">
              {raw(
                Markdown.to_html("[[#{unbracket(@note.superseded_by)}]]",
                  notes: resolver(@note),
                  note_missing: :new
                )
                |> String.replace(~r{</?p>}, "")
              )}
            </span>
          </span>
        </div>
      </header>

      <div
        :if={@saved && @saved.similar != []}
        id="note-similar"
        class="alert alert-info alert-soft py-2 text-sm"
      >
        <.icon name="hero-light-bulb" class="size-4" />
        <span>
          Similar notes exist:
          <span :for={{link, i} <- Enum.with_index(@saved.similar)}>
            {if i > 0, do: " · "}<.note_link id={"similar-#{i}"} link={link} />
          </span>
        </span>
      </div>
      <p :if={@saved && @saved.dangling != []} id="note-dangling" class="text-xs text-base-content/60">
        Links to notes that don't exist yet:
        <span :for={{slug, i} <- Enum.with_index(@saved.dangling)}>
          {if i > 0, do: ", "}<.link patch={new_path(slug)} class="link">{slug}</.link>
        </span>
      </p>

      <div
        id="note-body"
        class="doc-body prose prose-sm max-w-none break-words rounded-xl border border-base-300 bg-base-100 px-5 py-4"
      >
        {raw(@html)}
      </div>

      <section id="note-backlinks" class="flex flex-col gap-1 text-sm">
        <h3 class="text-xs font-semibold text-base-content/60">Linked from</h3>
        <p :if={@open.backlinks == []} class="text-xs text-base-content/50">
          No notes link here yet.
        </p>
        <div :if={@open.backlinks != []} class="flex flex-wrap items-center gap-1.5">
          <.note_link
            :for={{link, i} <- Enum.with_index(Enum.take(@open.backlinks, 8))}
            id={"backlink-#{i}"}
            link={link}
          />
          <details :if={length(@open.backlinks) > 8} id="backlinks-more" class="contents">
            <summary class="cursor-pointer text-xs text-base-content/60">
              +{length(@open.backlinks) - 8}
            </summary>
            <.note_link
              :for={{link, i} <- Enum.with_index(Enum.drop(@open.backlinks, 8))}
              id={"backlink-more-#{i}"}
              link={link}
            />
          </details>
        </div>
      </section>

      <section :if={@open.neighbours != []} id="note-neighbours" class="flex flex-col gap-1 text-sm">
        <h3 class="text-xs font-semibold text-base-content/60">Links to</h3>
        <ul class="flex flex-col gap-1">
          <li :for={{link, i} <- Enum.with_index(@open.neighbours)} class="flex min-w-0 gap-2">
            <.note_link id={"neighbour-#{i}"} link={link} />
            <span :if={link.description} class="truncate text-xs text-base-content/60">
              {link.description}
            </span>
          </li>
        </ul>
      </section>

      <section :if={@history} id="note-history" class="flex flex-col gap-1 text-sm">
        <h3 class="text-xs font-semibold text-base-content/60">History</h3>
        <ul class="flex flex-col">
          <li :for={row <- Enum.take(@history, @history_limit)}>
            <.link
              id={"history-#{row.sha}"}
              patch={memory_path(@state, %{rev: row.sha})}
              class="flex items-center gap-2 rounded px-1.5 py-0.5 text-xs hover:bg-base-300/60"
            >
              <span class="font-medium">{who(row.author, @labels, @user_name)}</span>
              <time class="text-base-content/60" title={DateTime.to_iso8601(row.at)}>
                {Canopy.Schedules.relative(row.at)}
              </time>
              <span class="ml-auto font-mono text-success">+{row.added}</span>
              <span class="font-mono text-error">−{row.removed}</span>
            </.link>
          </li>
        </ul>
        <button
          :if={length(@history) > @history_limit}
          type="button"
          id="history-more"
          class="link link-hover self-start text-xs"
          phx-click="more_history"
        >
          More history
        </button>
      </section>
    </article>
    """
  end

  # Frontmatter that didn't parse stays in the body; it shows as the raw block
  # in a code fence (all of the file when no --- line closes it), not as
  # Markdown, and the rest renders under it.
  defp body_html(%{body: body, frontmatter_error: error} = note)
       when is_binary(body) and is_binary(error) do
    case raw_frontmatter(body) do
      nil -> body_html(%{note | frontmatter_error: nil})
      {header, ""} -> fence(header)
      {header, rest} -> fence(header) <> body_html(%{note | body: rest, frontmatter_error: nil})
    end
  end

  defp body_html(%{body: body} = note) when is_binary(body),
    do: Markdown.document_html(body, notes: resolver(note), note_missing: :new)

  defp body_html(_note), do: ""

  defp raw_frontmatter(body) do
    [first | rest] = String.split(body, ~r/(?<=\n)/)

    if first |> String.trim_leading("﻿") |> String.trim() == "---" do
      case Enum.find_index(rest, &(String.trim_trailing(&1) == "---")) do
        nil ->
          {body, ""}

        i ->
          {header, tail} = Enum.split(rest, i + 1)
          {first <> Enum.join(header), tail |> Enum.join() |> String.trim_leading("\n")}
      end
    end
  end

  defp fence(text),
    do:
      ~s(<pre id="note-raw-frontmatter" class="doc-fence not-prose mb-3 overflow-x-auto rounded-lg bg-base-200 p-3 text-xs">) <>
        Highlight.code(text, nil) <> "</pre>"

  # Links in a note resolve from its own scope, then team (Vault.resolve/2).
  defp resolver(%{scope: scope}) do
    context =
      case scope do
        {:agent, id} -> %{agent_id: id, repository_id: nil}
        {:repo, id} -> %{agent_id: nil, repository_id: id}
        _team -> %{agent_id: nil, repository_id: nil}
      end

    &Vault.resolve(&1, context)
  end

  attr :not_found, :map, required: true
  attr :state, :map, required: true

  defp not_found(assigns) do
    ~H"""
    <div id="note-not-found" class="flex flex-col items-start gap-3 text-sm">
      <p>No note <code>[[{@not_found.target}]]</code> here.</p>
      <p :if={@not_found.suggestions != []} class="flex flex-wrap items-center gap-1.5">
        Did you mean
        <.link
          :for={{slug, i} <- Enum.with_index(@not_found.suggestions)}
          id={"suggestion-#{i}"}
          patch={open_path(@state, @state.vault || :team, slug)}
          class="note-chip rounded bg-info/10 px-1 font-medium text-info no-underline"
        >
          {slug}
        </.link>
      </p>
      <.link
        :if={@state.note}
        id="not-found-create"
        patch={new_path(@state.note)}
        class="btn btn-sm"
      >
        Create it
      </.link>
    </div>
    """
  end

  # -- The editor -------------------------------------------------------------------------

  attr :form, :any, required: true
  attr :editing, :any, required: true
  attr :open, :map, default: nil
  attr :state, :map, required: true
  attr :labels, :map, required: true
  attr :all_agents, :list, required: true
  attr :all_repos, :list, required: true
  attr :conflict, :map, default: nil
  attr :deleted_edit?, :boolean, default: false
  attr :form_error, :string, default: nil
  attr :read_only, :string, default: nil, doc: "why Save is off: another Canopy holds the vault"
  attr :dirty?, :boolean, default: false

  defp editor(assigns) do
    scope =
      case assigns.editing do
        {scope, _} -> scope
        :new -> parse_vault(assigns.form.params["where"], assigns.labels) || :team
      end

    slug = if assigns.editing == :new, do: Vault.slug(assigns.form.params["title"] || "")

    assigns =
      assigns
      |> assign(:scope, scope)
      |> assign(:slug, slug)
      |> assign(:cancel, cancel_path(assigns))

    ~H"""
    <div id="note-editor" class="flex flex-col gap-3">
      <h2 class="text-lg font-semibold">
        {if @editing == :new, do: "New note", else: "Edit note"}
      </h2>

      <div
        :if={@conflict}
        id="note-conflict"
        role="alert"
        class="alert alert-warning alert-soft flex flex-col items-start gap-2 text-sm"
      >
        <p class="font-medium">
          <%= if @conflict.kind == :conflict do %>
            This note changed while you were editing ({@conflict.by}).
          <% else %>
            This note changed since you opened it ({@conflict.by}).
          <% end %>
        </p>
        <details id="note-conflict-theirs" class="w-full">
          <summary class="cursor-pointer text-xs">Show their version</summary>
          <pre class="mt-1 max-h-64 overflow-y-auto whitespace-pre-wrap rounded-lg bg-base-100 p-2 font-mono text-xs">{@conflict.body}</pre>
        </details>
        <div class="flex gap-2">
          <button
            type="button"
            id="save-anyway"
            class="btn btn-sm btn-warning"
            phx-click="save_anyway"
          >
            Save mine anyway
          </button>
          <.link id="discard-mine" patch={@cancel} class="btn btn-sm btn-ghost">Discard mine</.link>
        </div>
      </div>

      <div
        :if={@deleted_edit?}
        id="note-deleted"
        role="alert"
        class="alert alert-error alert-soft flex flex-wrap items-center gap-2 text-sm"
      >
        <span>This note was deleted.</span>
        <button type="button" id="restore-note" class="btn btn-sm" phx-click="restore">
          Restore from my text
        </button>
      </div>

      <p
        :if={@form_error}
        id="note-form-error"
        role="alert"
        class="alert alert-error alert-soft py-2 text-sm"
      >
        {@form_error}
      </p>

      <.form
        for={@form}
        id="note-form"
        phx-change="validate"
        phx-submit="save"
        class="flex flex-col gap-3"
      >
        <input
          :if={@form.params["base_rev"]}
          type="hidden"
          name="note[base_rev]"
          value={@form.params["base_rev"]}
        />
        <div>
          <.input
            field={@form[:title]}
            type="text"
            label="Title"
            required
            autocomplete="off"
            phx-debounce="300"
          />
          <p :if={@editing == :new} id="note-slug-preview" class="-mt-1 text-xs text-base-content/60">
            <%= if @slug do %>
              Saved as <code>[[{@slug}]]</code> in {scope_label(@scope, @labels)}
            <% else %>
              Add letters or digits to the title
            <% end %>
          </p>
        </div>
        <.input
          :if={@editing == :new}
          field={@form[:where]}
          type="select"
          label="Where"
          options={where_options(@all_agents, @all_repos)}
        />
        <p :if={@editing != :new} class="text-xs text-base-content/60">
          In {scope_label(@scope, @labels)}
        </p>
        <.input
          field={@form[:description]}
          type="text"
          label="Description"
          maxlength="160"
          autocomplete="off"
          phx-debounce="300"
        >
          <:help>Shown in every prompt's index.</:help>
        </.input>
        <.input
          field={@form[:tags]}
          type="text"
          label="Tags"
          placeholder="e2e, tests"
          autocomplete="off"
          phx-debounce="300"
        />
        <.input field={@form[:pinned]} type="checkbox" label="Pinned">
          <:help>Pinned notes ride in every prompt in full (1,500 characters per vault).</:help>
        </.input>

        <div class="flex flex-col gap-1">
          <label for="note-body-input" class="text-sm font-medium">Body</label>
          <div class="relative">
            <textarea
              id="note-body-input"
              name="note[body]"
              rows="20"
              phx-debounce="300"
              phx-hook=".NoteEditor"
              data-max={Vault.max_note_bytes()}
              spellcheck="false"
              role="combobox"
              aria-autocomplete="list"
              aria-controls="note-complete"
              aria-expanded="false"
              class={[
                "textarea w-full font-mono text-sm leading-relaxed max-h-[70vh]",
                @form[:body].errors != [] && "textarea-error"
              ]}
            >{Phoenix.HTML.Form.normalize_value("textarea", @form[:body].value)}</textarea>
            <div id="note-complete-box" phx-update="ignore">
              <ul
                id="note-complete"
                role="listbox"
                aria-label="Notes to link"
                class="absolute z-20 hidden max-h-64 w-80 max-w-full overflow-y-auto rounded-lg border border-base-300 bg-base-100 p-1 text-sm shadow-lg"
              >
              </ul>
            </div>
          </div>
          <div class="flex items-start justify-between gap-2">
            <p
              :for={{message, _} <- @form[:body].errors}
              id="note-body-error"
              class="text-xs text-error"
            >
              {message}
            </p>
            <div id="note-meter-box" phx-update="ignore" class="ml-auto">
              <span id="note-meter" class="hidden text-xs tabular-nums text-base-content/60"></span>
            </div>
          </div>
          <p class="text-xs text-base-content/50">
            Type <code>[[</code> to link another note.
          </p>
        </div>

        <p :if={@read_only} id="note-form-read-only" class="text-xs text-warning">
          {read_only_html(@read_only)}
        </p>
        <div class="flex items-center justify-end gap-2">
          <.link
            id="cancel-note"
            patch={@cancel}
            class="btn btn-ghost btn-sm"
            data-confirm={@dirty? && "Discard your changes?"}
          >
            Cancel
          </.link>
          <.button type="submit" variant="primary" id="save-note" disabled={@read_only != nil}>
            Save
          </.button>
        </div>
      </.form>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".NoteEditor">
        // The note body: grows with its text, shows the 16 KB meter (body
        // bytes, as the server counts them), and completes [[links]] from the
        // server ("note_complete", replies a later keystroke overtook are
        // dropped). The listbox and the meter are JS-owned children of
        // phx-update="ignore" boxes, so patches leave them alone.
        export default {
          mounted() {
            this.max = Number(this.el.dataset.max) || 16384
            this.list = document.getElementById("note-complete")
            this.meter = document.getElementById("note-meter")
            this.seq = 0
            this.items = []
            this.active = 0
            this.hit = null
            this.el.addEventListener("input", () => { this.grow(); this.measure(); this.complete() })
            this.el.addEventListener("keydown", e => this.onKey(e))
            this.el.addEventListener("blur", () => setTimeout(() => this.close(), 150))
            this.el.addEventListener("click", () => this.complete())
            this.list.addEventListener("mousedown", e => {
              e.preventDefault()
              const option = e.target.closest("[role=option]")
              if (!option) return
              this.active = Number(option.dataset.index)
              this.pick()
            })
            this.grow()
            this.measure()
          },
          updated() { this.grow(); this.measure() },
          grow() {
            this.el.style.height = "auto"
            this.el.style.height = Math.min(this.el.scrollHeight + 2, window.innerHeight * 0.7) + "px"
          },
          measure() {
            const bytes = new TextEncoder().encode(this.el.value).length
            const share = bytes / this.max
            const m = this.meter
            m.classList.toggle("hidden", share < 0.75)
            m.classList.toggle("text-warning", share >= 0.9 && share <= 1)
            m.classList.toggle("text-error", share > 1)
            m.classList.toggle("text-base-content/60", share < 0.9)
            m.textContent = `${(bytes / 1024).toFixed(1)} / ${Math.round(this.max / 1024)} KB`
          },
          query() {
            const at = this.el.selectionStart
            if (at !== this.el.selectionEnd) return null
            const before = this.el.value.slice(0, at)
            const m = before.match(/\[\[([^\[\]\n|#]*)$/)
            return m ? {q: m[1], start: at - m[1].length - 2, end: at} : null
          },
          complete() {
            const hit = this.query()
            if (!hit) return this.close()
            this.hit = hit
            const seq = ++this.seq
            this.pushEvent("note_complete", {q: hit.q, seq}, reply => {
              if (!reply || reply.seq !== seq || document.activeElement !== this.el) return
              this.items = reply.notes || []
              this.active = 0
              this.render()
            })
          },
          render() {
            if (this.items.length === 0) return this.close()
            const options = this.items.map((item, i) => {
              const li = document.createElement("li")
              li.id = `note-complete-${i}`
              li.dataset.index = i
              li.setAttribute("role", "option")
              li.setAttribute("aria-selected", String(i === this.active))
              li.className = "flex cursor-pointer flex-col rounded-md px-2 py-1 aria-selected:bg-primary/10"
              const top = document.createElement("span")
              top.className = "flex min-w-0 items-baseline gap-2"
              const title = document.createElement("span")
              title.className = "min-w-0 truncate font-medium"
              title.textContent = item.title
              const scope = document.createElement("span")
              scope.className = "ml-auto shrink-0 text-xs text-base-content/50"
              scope.textContent = item.scope_label
              top.append(title, scope)
              li.appendChild(top)
              if (item.description) {
                const sub = document.createElement("span")
                sub.className = "truncate text-xs text-base-content/60"
                sub.textContent = item.description
                li.appendChild(sub)
              }
              return li
            })
            this.list.replaceChildren(...options)
            this.place()
            this.list.classList.remove("hidden")
            this.el.setAttribute("aria-expanded", "true")
            this.el.setAttribute("aria-activedescendant", `note-complete-${this.active}`)
          },
          // Under the caret's line: a mirror of the textarea up to the caret.
          place() {
            const style = getComputedStyle(this.el)
            const mirror = document.createElement("div")
            for (const p of ["fontFamily", "fontSize", "lineHeight", "paddingTop", "paddingLeft", "paddingRight", "borderTopWidth", "borderLeftWidth", "letterSpacing", "whiteSpace", "wordWrap", "tabSize"]) mirror.style[p] = style[p]
            mirror.style.position = "absolute"
            mirror.style.visibility = "hidden"
            mirror.style.whiteSpace = "pre-wrap"
            mirror.style.width = this.el.clientWidth + "px"
            mirror.textContent = this.el.value.slice(0, this.hit ? this.hit.start : this.el.selectionStart)
            const mark = document.createElement("span")
            mark.textContent = "[["
            mirror.appendChild(mark)
            document.body.appendChild(mirror)
            const top = mark.offsetTop + mark.offsetHeight - this.el.scrollTop
            const left = Math.min(mark.offsetLeft, Math.max(this.el.clientWidth - 320, 0))
            mirror.remove()
            this.list.style.top = `${Math.min(top + 4, this.el.clientHeight)}px`
            this.list.style.left = `${left}px`
          },
          close() {
            this.items = []
            this.list.classList.add("hidden")
            this.list.replaceChildren()
            this.el.setAttribute("aria-expanded", "false")
            this.el.removeAttribute("aria-activedescendant")
          },
          open() { return !this.list.classList.contains("hidden") },
          onKey(e) {
            if (!this.open() || e.isComposing) return
            if (e.key === "ArrowDown" || e.key === "ArrowUp") {
              e.preventDefault()
              const step = e.key === "ArrowDown" ? 1 : -1
              this.active = (this.active + step + this.items.length) % this.items.length
              this.render()
              document.getElementById(`note-complete-${this.active}`)?.scrollIntoView({block: "nearest"})
            } else if (e.key === "Enter" || e.key === "Tab") {
              e.preventDefault()
              this.pick()
            } else if (e.key === "Escape") {
              e.preventDefault()
              e.stopPropagation()
              this.close()
            }
          },
          // Replaces the typed "[[q" (and a "]]" already after the caret).
          pick() {
            const item = this.items[this.active]
            const hit = this.query() || this.hit
            if (!item || !hit) return this.close()
            const value = this.el.value
            const end = value.slice(hit.end, hit.end + 2) === "]]" ? hit.end + 2 : hit.end
            const text = `[[${item.insert}]]`
            this.el.value = value.slice(0, hit.start) + text + value.slice(end)
            const caret = hit.start + text.length
            this.el.setSelectionRange(caret, caret)
            this.close()
            this.el.dispatchEvent(new Event("input", {bubbles: true}))
            this.close()
          },
        }
      </script>
    </div>
    """
  end

  defp cancel_path(%{editing: :new, state: state}), do: list_path(state)
  defp cancel_path(%{state: state}), do: memory_path(state, %{edit: false})

  defp where_options(agents, repos) do
    [
      {"Team", [{"Team", "team"}]},
      {"Repositories", Enum.map(repos, &{&1.name, "repo:" <> &1.id})},
      {"Agents", Enum.map(agents, &{"@" <> &1.name, "agent:" <> &1.id})}
    ]
    |> Enum.reject(fn {_group, options} -> options == [] end)
  end

  # -- The diff modal -----------------------------------------------------------------------

  attr :diff, :map, required: true
  attr :labels, :map, required: true
  attr :user_name, :string, required: true

  defp diff_modal(assigns) do
    ~H"""
    <div
      id="diff-modal"
      class="fixed inset-0 z-50 flex items-center justify-center p-4"
      phx-window-keydown="close_diff"
      phx-key="Escape"
    >
      <div
        class="absolute inset-0 bg-neutral/30 backdrop-blur-[2px] dark:bg-black/50"
        aria-hidden="true"
      >
      </div>
      <.focus_wrap id="diff-focus" class="relative flex max-h-full w-full max-w-3xl">
        <div
          id="diff-dialog"
          role="dialog"
          aria-modal="true"
          aria-labelledby="diff-title"
          tabindex="-1"
          phx-click-away="close_diff"
          class="flex w-full flex-col gap-3 overflow-hidden rounded-2xl bg-base-100 p-5 text-base-content shadow-2xl outline-none ring-1 ring-base-content/10"
        >
          <div class="flex items-center gap-2">
            <h2 id="diff-title" class="text-base font-semibold">
              <%= if @diff.row do %>
                {who(@diff.row.author, @labels, @user_name)} · {Canopy.Schedules.relative(
                  @diff.row.at
                )}
              <% else %>
                Change {String.slice(@diff.sha, 0, 7)}
              <% end %>
            </h2>
            <button
              type="button"
              id="close-diff"
              class="btn btn-ghost btn-sm btn-square ml-auto"
              phx-click="close_diff"
              aria-label="Close"
            >
              <.icon name="hero-x-mark" class="size-4" />
            </button>
          </div>
          <pre
            id="diff-text"
            class="doc-fence min-h-0 flex-1 overflow-auto rounded-lg bg-base-200 p-3 text-xs"
          >{raw(diff_html(@diff.text))}</pre>
        </div>
      </.focus_wrap>
    </div>
    """
  end

  # Lumis has no diff grammar: each line is marked here by its first
  # character, inside the l-line span (app.css colours l-diff-plus and
  # l-diff-minus, as it does for Lumis' own classes). No whitespace between
  # the line spans: in the <pre> it would show as blank lines.
  defp diff_html(text) do
    lines =
      text
      |> String.replace_suffix("\n", "")
      |> String.split("\n")
      |> Enum.with_index(1)
      |> Enum.map_join(fn {line, n} ->
        escaped = line |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()

        inner =
          case diff_class(line) do
            nil -> escaped
            class -> ~s(<span class="#{class}">#{escaped}</span>)
          end

        ~s(<span class="l-line" data-line="#{n}">#{inner}</span>)
      end)

    ~s(<code class="language-diff">) <> lines <> "</code>"
  end

  # file headers only: a removed line "-- x" reads "--- x" too
  defp diff_class(line)
       when binary_part(line, 0, min(byte_size(line), 6)) in ["--- a/", "+++ b/"],
       do: "l-markup-heading"

  defp diff_class(line) when line in ["--- /dev/null", "+++ /dev/null"], do: "l-markup-heading"
  defp diff_class("diff --git " <> _), do: "l-markup-heading"
  defp diff_class("+" <> _), do: "l-diff-plus"
  defp diff_class("-" <> _), do: "l-diff-minus"
  defp diff_class("@@" <> _), do: "l-comment"
  defp diff_class(_line), do: nil
end
