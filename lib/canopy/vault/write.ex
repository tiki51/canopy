defmodule Canopy.Vault.Write do
  @moduledoc """
  The write pipeline, run in the caller under the vault's lock
  (`Canopy.Vault.Mutex`): compare-and-swap against the file's current bytes,
  an atomic write (or a move to `.trash/` for a delete), the index
  transaction, a git commit, and a broadcast.

  A crash between the file write and the index leaves a correct file and a
  stale row; the next sweep repairs it, because the files are the truth.
  """

  import Ecto.Query, warn: false

  alias Canopy.Repo
  alias Canopy.Vault
  alias Canopy.Vault.{File, Git, Index, Indexer, Location, Mutex, Note, Slug}

  @max_body 16 * 1024
  @modes [:create, :replace, :append, :delete]

  def max_body, do: @max_body

  @doc "See `Canopy.Vault.write/4`."
  def run(scope, slug, attrs, opts) do
    dir = Location.writable_dir!()
    mode = Keyword.get(opts, :mode, :append)
    author = Keyword.get(opts, :author, :user)

    cond do
      mode not in @modes ->
        {:error, :invalid_mode}

      Vault.read_only?(dir) ->
        {:error, :read_only}

      true ->
        Mutex.run(dir, fn -> locked(dir, scope, slug, attrs, mode, author, opts) end)
    end
  end

  defp locked(dir, scope, slug, attrs, mode, author, opts) do
    # throttled: files made outside under other names; the target itself is
    # brought up to date below, so a write doesn't lstat the whole scope
    Indexer.sweep(dir, [scope])

    with {:ok, folder} <- folder(scope),
         {:ok, slug} <- slug(slug, mode),
         row = fresh_row(dir, scope, folder, slug),
         {:ok, relpath} <- relpath(row, folder, slug, mode),
         path = Path.join(dir, relpath),
         :ok <- no_symlinked_folder(dir, relpath),
         {:ok, current} <- current(path),
         :ok <- check_mode(mode, row, current, opts, dir),
         {:ok, bytes, parsed} <- build(mode, current, attrs, author),
         :ok <- check_size(parsed, mode, current),
         :ok <- check_pins(scope, relpath, parsed, row) do
      commit(dir, scope, relpath, path, bytes, mode, author, row)
    end
  end

  defp folder(scope) do
    case Location.scope_folder(scope) do
      {:ok, folder} -> {:ok, folder}
      :error -> {:error, :not_found}
    end
  end

  defp slug(slug, :create) do
    case Slug.normalize(slug) do
      nil -> {:error, :invalid_slug}
      slug -> if Slug.valid?(slug), do: {:ok, slug}, else: {:error, :invalid_slug}
    end
  end

  defp slug(slug, _mode) do
    case Slug.normalize(slug) do
      nil -> {:error, :not_found}
      slug -> {:ok, slug}
    end
  end

  # The CAS needs the target's row current: the note's file, and the file a
  # create would make, are reindexed if they changed outside Canopy.
  defp fresh_row(dir, scope, folder, slug) do
    old = row(scope, slug)

    changed =
      [old && old.relpath, "#{folder}/#{slug}.md"]
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> Enum.flat_map(&Indexer.refresh(dir, scope, &1))

    if changed == [] do
      old
    else
      Git.commit_outside(dir, length(changed))
      Vault.broadcast(dir, {:vault, :reindexed, %{changed: changed}})
      row(scope, slug)
    end
  end

  defp row(scope, slug) do
    {kind, owner} = Note.columns(scope)

    Repo.one(
      from n in Note, where: n.scope_kind == ^kind and n.owner_id == ^owner and n.slug == ^slug
    )
  end

  # An existing note writes back to its own file (`My Note.md` stays
  # `My Note.md`); only a create names a new one.
  defp relpath(nil, folder, slug, :create), do: {:ok, "#{folder}/#{slug}.md"}
  defp relpath(nil, _folder, _slug, _mode), do: {:error, :not_found}
  defp relpath(%Note{}, _folder, _slug, :create), do: {:error, :exists}
  defp relpath(%Note{relpath: relpath}, _folder, _slug, _mode), do: {:ok, relpath}

  @doc """
  `:ok` unless a folder on the way from the vault root to `relpath`
  (`agents`, `agents/<name>`, …) is a symlink, which `mkdir_p` and rename
  would follow out of the vault. A folder that doesn't exist yet is fine.
  """
  def no_symlinked_folder(dir, relpath) do
    relpath
    |> Path.dirname()
    |> Path.split()
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.find_value(:ok, fn folder ->
      case Elixir.File.lstat(Path.join(dir, folder)) do
        {:ok, %{type: :symlink}} -> {:error, {:io, :symlink}}
        _ -> nil
      end
    end)
  end

  defp current(path) do
    case Elixir.File.lstat(path) do
      {:ok, %{type: :symlink}} -> {:error, {:io, :symlink}}
      {:ok, %{type: :regular}} -> read(path)
      {:ok, _} -> {:error, {:io, :not_a_file}}
      {:error, :enoent} -> {:ok, nil}
      {:error, reason} -> {:error, {:io, reason}}
    end
  end

  defp read(path) do
    case Elixir.File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, reason} -> {:error, {:io, reason}}
    end
  end

  defp check_mode(:create, _row, nil, _opts, _dir), do: :ok
  defp check_mode(:create, _row, _bytes, _opts, _dir), do: {:error, :exists}
  defp check_mode(:append, _row, _bytes, _opts, _dir), do: :ok

  defp check_mode(mode, row, bytes, opts, dir) when mode in [:replace, :delete] do
    base = Keyword.get(opts, :base_rev)

    cond do
      is_nil(bytes) ->
        {:error, :not_found}

      base != Index.rev(bytes) ->
        current = row |> Repo.reload!() |> Note.hydrate(dir)
        parsed = File.parse(bytes, Path.basename(row.relpath))
        {:error, :conflict, %{current: %{current | body: parsed.body}}}

      mode == :replace and File.parse(bytes, Path.basename(row.relpath)).error != nil ->
        {:error, :frontmatter_unreadable}

      true ->
        :ok
    end
  end

  # -- Building the bytes ----------------------------------------------------------

  defp build(:delete, current, _attrs, _author),
    do: {:ok, current, File.parse(current, "x.md")}

  defp build(:create, nil, attrs, author) do
    body = to_string(Map.get(attrs, :body, ""))
    changes = changes(attrs, author, :create)
    bytes = File.render(changes, body)
    {:ok, bytes, File.parse(bytes, "x.md")}
  end

  defp build(:replace, current, attrs, author) do
    body = Map.get(attrs, :body)
    bytes = File.splice(current, changes(attrs, author, :replace), body && to_string(body))
    {:ok, bytes, File.parse(bytes, "x.md")}
  end

  defp build(:append, current, attrs, author) do
    text = attrs |> Map.get(:body, "") |> to_string() |> String.trim()
    parsed = File.parse(current, "x.md")

    if parsed.error do
      # unreadable frontmatter: the text goes on the end, nothing else is touched
      sep = if String.ends_with?(current, "\n"), do: "\n", else: "\n\n"
      bytes = current <> sep <> text <> "\n"
      {:ok, bytes, File.parse(bytes, "x.md")}
    else
      section =
        if String.starts_with?(text, "#"),
          do: text,
          else: "## #{Date.utc_today()}\n" <> text

      body =
        case String.trim(parsed.body) do
          "" -> section
          old -> old <> "\n\n" <> section
        end

      bytes = File.splice(current, changes(attrs, author, :append), body)
      {:ok, bytes, File.parse(bytes, "x.md")}
    end
  end

  # The owned frontmatter keys this write sets, in Canopy's order. Omitted
  # attrs keep their values; `updated` and `updated_by` always change.
  defp changes(attrs, author, mode) do
    given =
      for key <- [:title, :description, :tags, :pinned, :superseded_by],
          Map.has_key?(attrs, key),
          do: {Atom.to_string(key), value(key, Map.get(attrs, key))}

    defaults =
      if mode == :create do
        given_keys = Enum.map(given, &elem(&1, 0))

        [
          {"title", nil},
          {"description", nil},
          {"tags", []},
          {"pinned", false},
          {"superseded_by", nil}
        ]
        |> Enum.reject(fn {k, _} -> k in given_keys end)
        |> Enum.reject(fn {k, _} -> k in ["title", "description"] end)
      else
        []
      end

    order = File.owned_keys()

    (given ++ defaults)
    |> Enum.sort_by(fn {k, _} -> Enum.find_index(order, &(&1 == k)) end)
    |> Kernel.++([
      {"updated", DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()},
      {"updated_by", author_label(author)}
    ])
  end

  defp value(:tags, tags), do: File.tags(tags)
  defp value(:pinned, pinned), do: pinned in [true, "true"]
  defp value(:superseded_by, nil), do: nil
  defp value(:superseded_by, slug), do: Slug.normalize(to_string(slug))
  defp value(_key, nil), do: nil
  defp value(_key, text), do: to_string(text)

  defp author_label({:agent, id}) do
    case Canopy.Agents.get(id) do
      %{name: name} -> "agent:" <> name
      nil -> "agent"
    end
  end

  defp author_label(:user), do: "user"
  defp author_label(_), do: "outside"

  # -- Checks -------------------------------------------------------------------------

  defp check_size(_parsed, :delete, _current), do: :ok

  defp check_size(parsed, _mode, _current) do
    bytes = byte_size(parsed.body)
    if bytes > @max_body, do: {:error, :too_large, %{bytes: bytes, max: @max_body}}, else: :ok
  end

  # Over the budget (pins set by hand can put it there), a write may still
  # keep or shrink a note that was already pinned; it may not add to the total.
  defp check_pins(scope, relpath, %{pinned: true, body: body}, row) do
    {kind, owner} = Note.columns(scope)
    length = String.length(String.trim(body))

    was =
      case row do
        %Note{pinned: true, pinned_body: pinned} -> String.length(String.trim(pinned || ""))
        _ -> nil
      end

    others =
      Repo.all(
        from n in Note,
          where:
            n.scope_kind == ^kind and n.owner_id == ^owner and n.pinned and
              n.relpath != ^relpath,
          select: n.pinned_body
      )
      |> Enum.map(&String.length(String.trim(&1 || "")))
      |> Enum.sum()

    used = others + length
    max = Index.pinned_chars()

    if used > max and (was == nil or length > was),
      do: {:error, :pin_budget, %{used: used, max: max}},
      else: :ok
  end

  defp check_pins(_scope, _relpath, _parsed, _row), do: :ok

  # -- Commit -----------------------------------------------------------------------

  defp commit(dir, scope, relpath, _path, _bytes, :delete, author, row) do
    with :ok <- trash(dir, relpath) do
      Repo.transaction(fn -> Index.delete(relpath) end)
      git(dir, relpath, :delete, author, row.slug)
      Vault.broadcast(dir, {:vault, :note_deleted, %{scope: scope, slug: row.slug, id: row.id}})
      {:ok, %{note: Note.hydrate(row, dir), similar: [], dangling: []}}
    end
  end

  defp commit(dir, scope, relpath, path, bytes, mode, author, _row) do
    with :ok <- atomic_write(path, bytes),
         {:ok, stat} <- Indexer.stat(path) do
      {:ok, note} =
        Repo.transaction(fn -> Index.upsert(dir, scope, relpath, bytes, stat, author) end)

      action = if mode == :replace and note.superseded_by, do: :supersede, else: mode
      git(dir, relpath, action, author, note.slug)

      Vault.broadcast(
        dir,
        {:vault, :note_changed,
         %{scope: scope, slug: note.slug, id: note.id, rev: note.rev, author: author}}
      )

      similar = if mode == :create, do: Vault.similar(note), else: []
      {:ok, %{note: note, similar: similar, dangling: Vault.dangling(note)}}
    else
      {:error, {:io, _}} = error -> error
      {:error, reason} -> {:error, {:io, reason}}
    end
  end

  defp atomic_write(path, bytes) do
    dir = Path.dirname(path)
    tmp = Path.join(dir, ".#{Path.basename(path)}.tmp-#{System.unique_integer([:positive])}")

    with :ok <- Elixir.File.mkdir_p(dir),
         :ok <- write_synced(tmp, bytes),
         :ok <- Elixir.File.rename(tmp, path) do
      :ok
    else
      {:error, reason} ->
        Elixir.File.rm(tmp)
        {:error, {:io, reason}}
    end
  end

  defp write_synced(path, bytes) do
    case :file.open(String.to_charlist(path), [:write, :binary, :raw]) do
      {:ok, fd} ->
        try do
          with :ok <- :file.write(fd, bytes), do: :file.sync(fd)
        after
          :file.close(fd)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Moves a note file to `.trash/<relpath>` (Obsidian's own convention),
  with the time before `.md` when that name is taken. Never unlinks, and
  refuses when `.trash` is a symlink, which would carry the note out of the
  vault.
  """
  def trash(dir, relpath) do
    with :ok <- trash_dir(dir),
         :ok <- no_symlinked_folder(dir, Path.join(".trash", relpath)) do
      move_to_trash(dir, relpath, Path.join([dir, ".trash", relpath]))
    end
  end

  @doc "`:ok` unless the vault's `.trash` is a symlink."
  def trash_dir(dir) do
    case Elixir.File.lstat(Path.join(dir, ".trash")) do
      {:ok, %{type: :symlink}} -> {:error, {:io, :trash_symlink}}
      _ -> :ok
    end
  end

  defp move_to_trash(dir, relpath, target) do
    target =
      if Elixir.File.exists?(target) do
        stamp = DateTime.utc_now() |> Calendar.strftime("%Y%m%d-%H%M%S")
        Path.rootname(target) <> " #{stamp}-#{System.unique_integer([:positive])}.md"
      else
        target
      end

    with :ok <- Elixir.File.mkdir_p(Path.dirname(target)),
         :ok <- Elixir.File.rename(Path.join(dir, relpath), target) do
      :ok
    else
      {:error, reason} -> {:error, {:io, reason}}
    end
  end

  defp git(dir, relpath, action, author, slug) do
    name =
      case author do
        {:agent, id} -> with(%{name: n} <- Canopy.Agents.get(id), do: n) || "agent"
        :user -> Canopy.Users.local().display_name
        _ -> "outside"
      end

    who = if match?({:agent, _}, author), do: "@#{name}", else: name
    verb = if action == :replace, do: "update", else: Atom.to_string(action)
    message = "#{who}: #{verb} #{slug || Path.basename(relpath)}"
    Git.commit_note(dir, relpath, action, message, Git.author_line(author, name))
  end
end
