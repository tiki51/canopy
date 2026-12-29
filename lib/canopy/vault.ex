defmodule Canopy.Vault do
  @moduledoc """
  Memory as a vault of Markdown notes, in a folder Obsidian can open:

      <vault>/agents/<agent name>/<slug>.md     an agent's own notes
      <vault>/repos/<vault_folder>/<slug>.md    notes about one repository
      <vault>/team/<slug>.md                    notes for every agent

  The files are the truth. SQLite holds an index (`vault_notes`,
  `vault_links`, the `memory` search source) that can always be rebuilt
  from them, and a sweep before every read keeps it current with edits
  made outside Canopy. Writes go through `write/4`: compare-and-swap on the
  file's `rev`, an atomic write, the index, a git commit, a broadcast.

  This is the only API LiveViews and MCP tools call.
  """

  import Ecto.Query, warn: false

  alias Canopy.Repo
  alias Canopy.Search.Query
  alias Canopy.Vault.{File, Git, Index, Indexer, Link, Location, Mutex, Note, Slug, Write}

  require Logger

  @type scope :: Note.scope()

  # -- On or off -------------------------------------------------------------------

  @doc """
  Whether the vault is on. It's experimental and off by default; off,
  agents use the old memory and NOTES.md (`Canopy.Vault.Runtime`).
  """
  defdelegate enabled?, to: Canopy.Vault.Runtime

  @doc """
  Turns the vault on (the lock, the index, and the first time an import of
  the old memory) or off: `{:ok, setting}` or `{:error, reason}`, a binary
  when it's for the user. Broadcasts `{:memory_vault, enabled?}`
  (`subscribe_enabled/0`).
  """
  def set_enabled(on?) when is_boolean(on?), do: Canopy.Vault.Runtime.set_enabled(on?)

  @doc """
  `set_enabled(true)`, with what the import did: `{:ok, setting, {:ok,
  %{notes: n}}}`, `{:ok, setting, {:error, reason}}` when the vault is on but
  the old memory wasn't imported (`:read_only`: another Canopy holds the
  vault; `{:io, message}`), or `{:error, reason}` when it couldn't be turned
  on. A failed import is tried again at the next turn-on.
  """
  defdelegate enable, to: Canopy.Vault.Runtime

  @doc "Whether `CANOPY_MEMORY_VAULT=1` keeps the vault on (Settings can't turn it off)."
  defdelegate forced?, to: Canopy.Vault.Runtime

  @doc "Subscribes to `{:memory_vault, enabled?}` on the topic \"vault:enabled\"."
  defdelegate subscribe_enabled, to: Canopy.Vault.Runtime, as: :subscribe

  # -- Where ---------------------------------------------------------------------

  @doc "The vault's absolute dir."
  def dir, do: Location.dir()

  @doc "The most body bytes a note written through Canopy may hold."
  def max_note_bytes, do: Write.max_body()

  @doc "`obsidian://open?path=…` for a note, or for the vault root with nil."
  def obsidian_url(nil), do: "obsidian://open?path=" <> encode(dir())

  def obsidian_url(%Note{} = note),
    do: "obsidian://open?path=" <> encode(note.path || Path.join(dir(), note.relpath))

  defp encode(path), do: URI.encode(path, &URI.char_unreserved?/1)

  @doc "Creates the ETS tables the vault uses. Called once at boot."
  def init_tables do
    for table <- [:vault_sweeps, :vault_reads, :vault_recalls] do
      if :ets.whereis(table) == :undefined,
        do: :ets.new(table, [:named_table, :public, :set, write_concurrency: true])
    end

    Location.create_owner_table()
  end

  # -- PubSub ----------------------------------------------------------------------

  @doc """
  Subscribes to this vault's changes: `{:vault, :note_changed, %{scope, slug,
  id, rev, author}}`, `{:vault, :note_deleted, %{scope, slug, id}}` and
  `{:vault, :reindexed, %{changed}}`. One topic per vault dir.
  """
  def subscribe, do: Phoenix.PubSub.subscribe(Canopy.PubSub, topic(dir()))

  @doc false
  def broadcast(dir, message), do: Phoenix.PubSub.broadcast(Canopy.PubSub, topic(dir), message)

  defp topic(dir),
    do:
      "vault:" <>
        (:crypto.hash(:sha256, dir) |> Base.encode16(case: :lower) |> binary_part(0, 12))

  @doc "True when another Canopy holds this vault (`Canopy.Vault.Lock`)."
  def read_only?(dir \\ dir()), do: Canopy.Vault.Lock.read_only?(dir)

  # -- Scopes and authorisation ------------------------------------------------------

  @doc "Every scope the vault can hold now."
  def all_scopes, do: Indexer.all_scopes()

  defp scopes(:all), do: all_scopes()
  defp scopes(list) when is_list(list), do: list

  @doc """
  Whether `who` may read or write `scope`: the user everywhere; an agent its
  own notes, its repository's and the team's. This governs the tools and the
  UI only: agents have shells, and the vault is a plain folder.
  """
  def authorize(:user, _scope, _op), do: :ok

  def authorize(%{agent: agent} = ctx, scope, _op) do
    repo_id = with %{repository: %{id: id}} <- ctx, do: id

    case scope do
      :team -> :ok
      {:agent, id} when id == agent.id -> :ok
      {:repo, id} when id == repo_id -> :ok
      _ -> {:error, :forbidden}
    end
  end

  @doc "The scopes an agent reads: its own, its repository's (if any), the team's."
  def readable_scopes(%{agent: agent} = ctx) do
    repo = with %{repository: %{id: id}} <- ctx, do: [{:repo, id}]
    [{:agent, agent.id}] ++ List.wrap(repo) ++ [:team]
  end

  # -- Reading -------------------------------------------------------------------------

  @doc """
  Notes in `scopes`: `%{notes, total, bytes}`, where `total` and `bytes`
  (body bytes) cover the whole filtered set, not just this page.

  Options: `:tag`, `:include_superseded` (false), `:sort` (`:pinned_recent`
  or `:slug`), `:limit` (100), `:offset` (0).
  """
  def list(scopes, opts \\ []) do
    scopes = scopes(scopes)
    dir = dir()
    Indexer.sweep(dir, scopes)
    base = filtered(scopes, opts)

    %{total: total, bytes: bytes} =
      Repo.one(from n in base, select: %{total: count(n.id), bytes: coalesce(sum(n.bytes), 0)})

    notes =
      base
      |> sort(Keyword.get(opts, :sort, :pinned_recent))
      |> limit(^Keyword.get(opts, :limit, 100))
      |> offset(^Keyword.get(opts, :offset, 0))
      |> Repo.all()
      |> Enum.map(&Note.hydrate(&1, dir))

    %{notes: notes, total: total, bytes: bytes}
  end

  defp filtered(scopes, opts) do
    from(n in Note, where: ^scope_filter(scopes))
    |> filter_tag(Keyword.get(opts, :tag))
    |> filter_superseded(Keyword.get(opts, :include_superseded, false))
  end

  defp scope_filter(scopes) do
    Enum.reduce(scopes, dynamic(false), fn scope, acc ->
      {kind, owner} = Note.columns(scope)
      dynamic([n], ^acc or (n.scope_kind == ^kind and n.owner_id == ^owner))
    end)
  end

  defp filter_tag(query, tag) when tag in [nil, ""], do: query

  defp filter_tag(query, tag) do
    tag = tag |> File.tags() |> List.first()

    where(
      query,
      [n],
      fragment("EXISTS (SELECT 1 FROM json_each(?) WHERE value = ?)", n.tags, ^tag)
    )
  end

  defp filter_superseded(query, true), do: query
  defp filter_superseded(query, _), do: where(query, [n], is_nil(n.superseded_by))

  defp sort(query, :slug), do: order_by(query, [n], asc: n.slug, asc: n.relpath)

  defp sort(query, _pinned_recent),
    do: order_by(query, [n], desc: n.pinned, desc: n.updated_at, asc: n.relpath)

  @doc """
  Ranked full-text search over notes: `%{results: [%{note, snippet, rank}],
  total}`. Options: `:scopes` (`:all`), `:tag`, `:limit` (30),
  `:prefix_last`, `:include_superseded`, `:any` (OR the terms).
  """
  def search(text, opts \\ []) do
    scopes = scopes(Keyword.get(opts, :scopes, :all))
    dir = dir()
    Indexer.sweep(dir, scopes)

    fts =
      Query.to_fts(text,
        prefix_last: Keyword.get(opts, :prefix_last, false),
        any: Keyword.get(opts, :any, false)
      )

    if fts == "" or scopes == [] do
      %{results: [], total: 0}
    else
      base =
        from(e in Canopy.Search.Entry,
          join: f in "search_fts",
          on: f.rowid == e.id,
          join: n in Note,
          on: n.id == e.ref_id,
          where: e.source == "memory" and fragment("? MATCH ?", f.search_fts, ^fts),
          where: ^scope_filter_on(scopes),
          select: n
        )
        |> filter_tag_on(Keyword.get(opts, :tag))
        |> filter_superseded_on(Keyword.get(opts, :include_superseded, false))
        |> exclude_ids(Keyword.get(opts, :exclude, []))

      total = Repo.one(from([e, f, n] in exclude(base, :select), select: count(e.id)))

      {open, close} = Keyword.get(opts, :marks, Canopy.Search.marks())

      results =
        from([e, f, n] in exclude(base, :select),
          order_by: [asc: f.rank, desc: n.updated_at],
          limit: ^Keyword.get(opts, :limit, 30),
          select: %{
            note: n,
            rank: f.rank,
            snippet: fragment("snippet(?, 1, ?, ?, '…', 16)", f.search_fts, ^open, ^close)
          }
        )
        |> Repo.all()
        |> Enum.map(&%{&1 | note: Note.hydrate(&1.note, dir)})

      %{results: results, total: total}
    end
  end

  defp scope_filter_on(scopes) do
    Enum.reduce(scopes, dynamic(false), fn scope, acc ->
      {kind, owner} = Note.columns(scope)
      dynamic([_e, _f, n], ^acc or (n.scope_kind == ^kind and n.owner_id == ^owner))
    end)
  end

  defp filter_tag_on(query, tag) when tag in [nil, ""], do: query

  defp filter_tag_on(query, tag) do
    tag = tag |> File.tags() |> List.first()

    where(
      query,
      [_e, _f, n],
      fragment("EXISTS (SELECT 1 FROM json_each(?) WHERE value = ?)", n.tags, ^tag)
    )
  end

  defp filter_superseded_on(query, true), do: query
  defp filter_superseded_on(query, _), do: where(query, [_e, _f, n], is_nil(n.superseded_by))

  defp exclude_ids(query, []), do: query
  defp exclude_ids(query, ids), do: where(query, [_e, _f, n], n.id not in ^ids)

  @doc """
  `[[` autocomplete and ⌘K: notes whose slug starts with, or title contains,
  `prefix`. Each row carries `link`, the text to put inside `[[ ]]` for a
  note in scope `from:` (path form without one). Options: `:scopes`
  (`:all`), `:limit` (8), `:from`.
  """
  def complete(prefix, opts \\ []) do
    scopes = scopes(Keyword.get(opts, :scopes, :all))
    from_scope = Keyword.get(opts, :from)
    dir = dir()
    Indexer.sweep(dir, scopes)
    text = prefix |> to_string() |> String.trim()
    slug = Slug.normalize(text) || ""
    like = "%" <> escape_like(String.downcase(text)) <> "%"
    starts = escape_like(slug) <> "%"

    from(n in Note,
      where: ^scope_filter(scopes),
      where: not is_nil(n.slug) and is_nil(n.superseded_by),
      where:
        ^(text == "") or like(n.slug, ^starts) or
          fragment("lower(?) LIKE ? ESCAPE '\\'", n.title, ^like),
      order_by: [
        desc: fragment("? LIKE ? ESCAPE '\\'", n.slug, ^starts),
        desc: n.updated_at
      ],
      limit: ^Keyword.get(opts, :limit, 8)
    )
    |> Repo.all()
    |> Enum.map(fn note ->
      note = Note.hydrate(note, dir)

      %{
        scope: note.scope,
        slug: note.slug,
        title: note.title,
        description: note.description,
        link: link_text(from_scope, note)
      }
    end)
  end

  defp escape_like(text), do: String.replace(text, ~r/([\\%_])/, "\\\\\\1")

  @doc """
  The text inside `[[ ]]` for `note` from a note in scope `from`: the bare
  name when that resolves to this note from there, else Obsidian path form
  (`team/x`, `repos/<folder>/x`, `agents/<name>/x`). The name is the file's
  stem when it isn't the slug (`My Note`), so Obsidian resolves it too.
  With `from` nil, always path form.
  """
  def link_text(from, %{scope: scope, slug: slug} = note) do
    name = link_name(note)

    bare? =
      from != nil and
        case Index.target(name, from) do
          {:ok, ^scope, ^slug, _} -> true
          _ -> false
        end

    if bare? do
      name
    else
      case Location.scope_folder(scope) do
        {:ok, folder} -> folder <> "/" <> name
        :error -> name
      end
    end
  end

  defp link_name(%{relpath: relpath, slug: slug}) when is_binary(relpath) do
    stem = relpath |> Path.basename() |> Path.rootname()
    if Slug.normalize(stem) == slug, do: stem, else: slug
  end

  defp link_name(%{scope: scope, slug: slug}) do
    {kind, owner} = Note.columns(scope)

    case Repo.one(
           from n in Note,
             where: n.scope_kind == ^kind and n.owner_id == ^owner and n.slug == ^slug,
             select: n.relpath
         ) do
      nil -> slug
      relpath -> link_name(%{relpath: relpath, slug: slug})
    end
  end

  @doc "Tags in `scopes` with how many notes carry each, most used first."
  def tags(scopes \\ :all) do
    scopes = scopes(scopes)

    from(n in Note,
      join: t in fragment("json_each(?)", n.tags),
      on: true,
      where: ^scope_filter(scopes),
      where: is_nil(n.superseded_by),
      group_by: t.value,
      select: {t.value, count(n.id)},
      order_by: [desc: count(n.id), asc: t.value]
    )
    |> Repo.all()
  end

  @doc "The slug `write/4` would give `text` on create, or nil."
  def slug(text), do: Slug.normalize(text)

  @doc "An unthrottled sweep of `scopes`: `%{changed: [{scope, slug}]}`."
  def sweep(scopes \\ :all) do
    %{changed: Indexer.sweep(dir(), scopes(scopes), force: true)}
  end

  @doc """
  One note with its links: `{:ok, %{note, links, backlinks, neighbours}}`
  (`note.body` set), or `{:error, :not_found, suggestions}`.
  """
  def get(scope, slug) do
    dir = dir()
    {kind, owner} = Note.columns(scope)
    slug = Slug.normalize(slug)

    find = fn ->
      row =
        slug &&
          Repo.one(
            from n in Note,
              where: n.scope_kind == ^kind and n.owner_id == ^owner and n.slug == ^slug
          )

      row && load(row, dir)
    end

    case swept_or_forced(dir, scope, find) do
      {:ok, result} -> {:ok, result}
      _ -> {:error, :not_found, suggestions(slug || "", [scope, :team])}
    end
  end

  @doc "Any indexed note by its path relative to the vault (how `slug: nil` notes are reached)."
  def get_by_path(relpath) do
    dir = dir()

    find = fn ->
      with %Note{} = row <- Repo.get_by(Note, relpath: relpath), do: load(row, dir)
    end

    with true <- Location.safe_relpath?(relpath),
         {:ok, scope, _file} <- Location.classify(relpath),
         {:ok, result} <- swept_or_forced(dir, scope, find) do
      {:ok, result}
    else
      _ -> {:error, :not_found, []}
    end
  end

  # A throttled sweep first; a miss sweeps again, forced, so a note just
  # made in Obsidian opens from a link straight away.
  defp swept_or_forced(dir, scope, find) do
    Indexer.sweep(dir, [scope])

    with {:ok, _} = found <- find.() do
      found
    else
      _ ->
        Indexer.sweep(dir, [scope], force: true)
        find.()
    end
  end

  defp load(row, dir) do
    case Indexer.read(Path.join(dir, row.relpath)) do
      {:ok, bytes} ->
        parsed = File.parse(bytes, Path.basename(row.relpath))
        note = row |> Note.hydrate(dir) |> Map.put(:body, parsed.body)
        links = links_of(note)

        {:ok,
         %{
           note: note,
           links: links,
           backlinks: backlinks(note),
           neighbours: Enum.filter(links, & &1.exists?)
         }}

      :error ->
        :error
    end
  end

  defp links_of(%Note{id: id}) do
    from(l in Link,
      left_join: n in Note,
      on: n.id == l.to_id,
      where: l.from_id == ^id,
      select: {l, n}
    )
    |> Repo.all()
    |> Enum.uniq_by(fn {l, _} -> {l.to_scope_kind, l.to_owner_id, l.to_slug} end)
    |> Enum.map(fn {l, n} ->
      scope = Note.scope(%Note{scope_kind: l.to_scope_kind, owner_id: l.to_owner_id})

      %{
        scope: scope,
        slug: l.to_slug,
        title: n && n.title,
        description: n && n.description,
        exists?: n != nil
      }
    end)
  end

  defp backlinks(%Note{id: id}) do
    from(n in Note,
      join: l in Link,
      on: l.from_id == n.id,
      where: l.to_id == ^id,
      distinct: true,
      order_by: n.slug
    )
    |> Repo.all()
    |> Enum.map(&link_map/1)
  end

  defp link_map(%Note{} = n),
    do: %{
      scope: Note.scope(n),
      slug: n.slug,
      title: n.title,
      description: n.description,
      exists?: true
    }

  @doc "Up to 3 slugs close to `slug` in `scopes`, for a not-found reply."
  def suggestions(slug, scopes) do
    starts = complete(slug, scopes: scopes, limit: 3) |> Enum.map(& &1.slug)

    close =
      from(n in Note, where: ^scope_filter(scopes), where: not is_nil(n.slug), select: n.slug)
      |> Repo.all()
      |> Enum.map(&{&1, String.jaro_distance(&1, slug)})
      |> Enum.filter(fn {_, d} -> d >= 0.8 end)
      |> Enum.sort_by(fn {_, d} -> -d end)
      |> Enum.map(&elem(&1, 0))

    (starts ++ close) |> Enum.uniq() |> Enum.reject(&(&1 == slug)) |> Enum.take(3)
  end

  @doc """
  Resolves a `[[note]]` chip: a bare name (slug or file stem) tries the
  agent's scope, then the repository's, then the team's; path form
  resolves directly. `{:ok, link}` or `:error`.
  """
  def resolve(ref, ctx) when is_binary(ref) do
    ctx = Map.new(ctx)

    case Location.parse_ref(ref) do
      {:bare, x} ->
        with slug when is_binary(slug) <- Slug.normalize(x) do
          [
            ctx[:agent_id] && {:agent, ctx[:agent_id]},
            ctx[:repository_id] && {:repo, ctx[:repository_id]},
            :team
          ]
          |> Enum.reject(&(&1 in [nil, false]))
          |> Enum.find_value(:error, &find_link(&1, slug))
        else
          _ -> :error
        end

      {:path, scope, x} ->
        case Slug.normalize(x) do
          nil -> :error
          slug -> find_link(scope, slug) || :error
        end

      :error ->
        :error
    end
  end

  def resolve(_, _), do: :error

  defp find_link(scope, slug) do
    {kind, owner} = Note.columns(scope)

    case Repo.one(
           from n in Note,
             where: n.scope_kind == ^kind and n.owner_id == ^owner and n.slug == ^slug
         ) do
      nil -> nil
      note -> {:ok, link_map(note)}
    end
  end

  # -- Writing --------------------------------------------------------------------------

  @doc """
  Writes a note. `attrs`: any of `:body, :title, :description, :tags,
  :pinned, :superseded_by`; omitted attrs keep their values. Options:
  `mode: :create | :replace | :append | :delete` (`:delete` moves the file
  to `.trash/`), `base_rev:` (required for `:replace` and `:delete`),
  `author: {:agent, id} | :user`, and `ctx:` (an MCP context, checked with
  `authorize/3`).
  """
  def write(scope, slug, attrs, opts \\ []) do
    auth =
      case Keyword.get(opts, :ctx) do
        nil -> :ok
        ctx -> authorize(ctx, scope, :write)
      end

    with :ok <- auth do
      Write.run(scope, slug, Map.new(attrs), opts)
    end
  end

  @doc "Notes similar to a new note, for the create reply: top 3 by bm25 above the recall threshold."
  def similar(%Note{} = note) do
    text = note.title <> " " <> String.slice(note.body || "", 0, 300)
    threshold = Application.get_env(:canopy, :vault_recall_threshold, -2.0)

    search(text, scopes: [note.scope, :team], any: true, limit: 3, exclude: [note.id])
    |> Map.fetch!(:results)
    |> Enum.filter(&(&1.rank <= threshold))
    |> Enum.map(&link_map(&1.note))
  end

  @doc "Stamps a note as read by an agent just now."
  def touch_read(%Note{id: id}) do
    Repo.update_all(from(n in Note, where: n.id == ^id), set: [last_read_at: DateTime.utc_now()])
    :ok
  end

  @doc "The link targets in a note that don't exist yet."
  def dangling(%Note{id: id}) do
    Repo.all(
      from l in Link,
        where: l.from_id == ^id and is_nil(l.to_id),
        select: l.to_slug,
        distinct: true
    )
  end

  @doc """
  Whether a rename while the vault is off should move the agent's folder:
  it exists, nothing is in the way, and no other Canopy holds the vault.
  Left behind, the notes would drop out of the agent's memory at the next
  turn-on, and its old memory be imported again as new.
  """
  def agent_folder_movable?(old, new) when is_binary(old) and is_binary(new) do
    dir = Location.dir()

    Elixir.File.dir?(Path.join([dir, "agents", old])) and
      not Elixir.File.exists?(Path.join([dir, "agents", new])) and
      not Canopy.Vault.Lock.held_elsewhere?(dir)
  end

  @doc """
  After a rename while the vault was off that didn't move `agents/<old>/`
  (`agent_folder_movable?/2` said no): a warning in the log when the folder
  is still there, so the orphan leaves a trace.
  """
  def warn_agent_folder_left(old, new) when is_binary(old) and is_binary(new) do
    dir = Location.dir()

    if Elixir.File.dir?(Path.join([dir, "agents", old])) do
      Logger.warning(
        "vault: @#{old} was renamed to @#{new} while the memory vault was off, but agents/#{old}/ " <>
          "stayed in #{dir}: agents/#{new}/ is already there or another Canopy holds the vault. " <>
          "Move the notes into agents/#{new}/ by hand, or they won't be @#{new}'s when the vault is on."
      )
    end

    :ok
  end

  @doc """
  Moves an agent's folder for a rename, before the agent row changes:
  `{:error, :exists}` when `agents/<new>/` is already there. The rows keep
  their ids; only their paths change. `:ok` when there is nothing to move.
  """
  def rename_agent_folder(old, new) when is_binary(old) and is_binary(new) do
    dir = Location.dir()
    from_dir = Path.join([dir, "agents", old])
    to_dir = Path.join([dir, "agents", new])

    Mutex.run(dir, fn ->
      # the target first: an orphan `agents/<new>/` (another agent's old
      # notes) is never adopted, even by an agent with no notes of its own
      cond do
        old == new ->
          :ok

        Elixir.File.exists?(to_dir) ->
          {:error, :exists}

        not Elixir.File.dir?(from_dir) ->
          :ok

        read_only?(dir) ->
          {:error, :read_only}

        true ->
          case Elixir.File.rename(from_dir, to_dir) do
            :ok ->
              move_rows("agents/#{old}/", "agents/#{new}/")
              Mutex.run(dir, fn -> Git.commit_all(dir, "rename: @#{old} → @#{new}") end)
              :ok

            {:error, reason} ->
              {:error, {:io, reason}}
          end
      end
    end)
  end

  @doc "Moves the folder back when the rename failed after it moved."
  def undo_rename_agent_folder(old, new) do
    dir = Location.dir()

    Mutex.run(dir, fn ->
      from_dir = Path.join([dir, "agents", new])
      to_dir = Path.join([dir, "agents", old])

      if Elixir.File.dir?(from_dir) and not Elixir.File.exists?(to_dir) do
        with :ok <- Elixir.File.rename(from_dir, to_dir),
             do: move_rows("agents/#{new}/", "agents/#{old}/")
      end

      :ok
    end)
  end

  defp move_rows(from_prefix, to_prefix) do
    Repo.query!(
      "UPDATE vault_notes SET relpath = ? || substr(relpath, ?) WHERE substr(relpath, 1, ?) = ?",
      [to_prefix, String.length(from_prefix) + 1, String.length(from_prefix), from_prefix]
    )

    # the search entry carries the path too
    from(n in Note,
      where: fragment("substr(?, 1, ?) = ?", n.relpath, ^String.length(to_prefix), ^to_prefix)
    )
    |> Repo.all()
    |> Enum.each(fn note ->
      case Indexer.read(Path.join(dir(), note.relpath)) do
        {:ok, bytes} ->
          Index.reindex_search(note, File.parse(bytes, Path.basename(note.relpath)).body)

        :error ->
          :ok
      end
    end)

    :ok
  end

  @doc "Runs `fun` holding the vault's write lock (re-entrant)."
  def with_lock(fun), do: Mutex.run(Location.dir(), fun)

  # -- History ---------------------------------------------------------------------------

  @doc "A note's git history, newest first, or `{:error, :no_git}`."
  def history(scope, slug, opts \\ []) do
    case row(scope, slug) do
      nil -> if Git.enabled?(dir()), do: {:ok, []}, else: {:error, :no_git}
      row -> Git.log(dir(), row.relpath, Keyword.get(opts, :limit, 20))
    end
  end

  @doc "One commit's change to a note, as a unified diff."
  def diff(scope, slug, sha) do
    case row(scope, slug) do
      nil -> if Git.enabled?(dir()), do: {:error, :not_found}, else: {:error, :no_git}
      row -> Git.show(dir(), sha, row.relpath)
    end
  end

  defp row(scope, slug), do: find(scope, slug)

  @doc "The index row for a note (no body, no sweep), or nil."
  def find(scope, slug) do
    {kind, owner} = Note.columns(scope)
    slug = Slug.normalize(slug)

    if slug do
      case Repo.one(
             from n in Note,
               where: n.scope_kind == ^kind and n.owner_id == ^owner and n.slug == ^slug
           ) do
        nil -> nil
        note -> Note.hydrate(note, dir())
      end
    end
  end

  # -- Stats ------------------------------------------------------------------------------

  @doc """
  The vault at a glance: counts and sizes, overall and per scope, the dir,
  whether history is on, and ready-to-show warnings.
  """
  def stats do
    dir = dir()

    by_scope =
      from(n in Note,
        group_by: [n.scope_kind, n.owner_id],
        select: {n.scope_kind, n.owner_id, count(n.id), coalesce(sum(n.bytes), 0)}
      )
      |> Repo.all()
      |> Map.new(fn {kind, owner, n, bytes} ->
        {Note.scope(%Note{scope_kind: kind, owner_id: owner}), %{notes: n, bytes: bytes}}
      end)

    migrate = Canopy.Vault.Migrate.status(dir)

    %{
      notes: by_scope |> Map.values() |> Enum.map(& &1.notes) |> Enum.sum(),
      bytes: by_scope |> Map.values() |> Enum.map(& &1.bytes) |> Enum.sum(),
      by_scope: by_scope,
      dir: dir,
      git?: Git.enabled?(dir),
      indexed_at: :persistent_term.get({__MODULE__, :indexed_at}, nil),
      pending_import?: migrate.pending?,
      warnings: warnings(dir) ++ migrate.warnings
    }
  end

  @doc false
  def mark_indexed, do: :persistent_term.put({__MODULE__, :indexed_at}, DateTime.utc_now())

  defp warnings(dir) do
    [
      place_warning(dir),
      Canopy.Vault.Lock.warning(dir),
      if(Git.broken?(dir),
        do:
          "The vault's .git isn't a repository, so history is off. Move it aside and restart to start a new one."
      ),
      orphan_warning(dir),
      symlink_warning(dir),
      trash_warning(dir),
      duplicate_warning()
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp place_warning(dir) do
    home = System.user_home() || ""

    synced =
      Enum.find(
        [
          {"Library/Mobile Documents", "iCloud Drive"},
          {"Library/CloudStorage", "a cloud-synced folder"},
          {"Dropbox", "Dropbox"},
          {"Documents", "Documents"},
          {"Desktop", "Desktop"}
        ],
        fn {sub, _} -> String.starts_with?(dir, Path.join(home, sub) <> "/") end
      )

    with {_, label} <- synced do
      "The vault is in #{label}. Keep it in a plain local folder: macOS protects or syncs that one, which can block Canopy or copy notes behind its back."
    end
  end

  defp orphan_warning(dir) do
    names = Location.names()

    orphans =
      case Elixir.File.ls(Path.join(dir, "agents")) do
        {:ok, folders} ->
          Enum.filter(folders, fn f ->
            not String.starts_with?(f, ".") and not Map.has_key?(names.agents, f) and
              Elixir.File.dir?(Path.join([dir, "agents", f]))
          end)

        _ ->
          []
      end

    if orphans != [],
      do:
        "Notes folders with no agent: " <>
          Enum.map_join(orphans, ", ", &"agents/#{&1}/") <>
          ". They're kept but no agent reads them."
  end

  defp symlink_warning(dir) do
    case Indexer.symlinks(dir) do
      [] -> nil
      links -> "Skipped symlinks in the vault: " <> Enum.join(Enum.take(links, 5), ", ") <> "."
    end
  end

  defp trash_warning(dir) do
    if Canopy.Vault.Write.trash_dir(dir) != :ok,
      do: "The vault's .trash is a symlink, so notes can't be deleted. Make it a plain folder."
  end

  defp duplicate_warning do
    n =
      Repo.one(
        from n in Note,
          where: is_nil(n.slug) and like(n.frontmatter_error, "same name as%"),
          select: count(n.id)
      )

    case n do
      0 ->
        nil

      1 ->
        "1 note file shares a name with another in the same folder; rename it in Obsidian."

      n ->
        "#{n} note files share a name with others in the same folder; rename them in Obsidian."
    end
  end

  # -- Legacy memory -----------------------------------------------------------------

  @doc """
  Imports the old memories and `NOTES.md` files into this vault now (the
  Settings button): `{:ok, %{notes: n}}` or `{:error, :read_only}`.
  """
  def import_legacy do
    dir = Location.writable_dir!()

    if read_only?(dir),
      do: {:error, :read_only},
      else: Canopy.Vault.Migrate.run(dir, force: true)
  end
end
