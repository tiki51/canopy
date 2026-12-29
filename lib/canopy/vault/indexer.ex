defmodule Canopy.Vault.Indexer do
  @moduledoc """
  Keeps the index in step with the files.

  `sweep/3` stats one scope folder at a time and reindexes what changed.
  Erlang file stats have whole seconds only, so a same-size edit within the
  second a file was hashed would look unchanged; git's "racy" rule covers
  it: a file whose mtime is not older than the second it was last hashed is
  hashed again. A file with no row is added, a row with no file dropped.
  Changes found this way are edits made outside Canopy: they are committed
  as such and broadcast once as `{:vault, :reindexed, %{changed}}`.

  Sweeps run before every read path, throttled per scope (`:vault_sweep_ms`,
  2 s by default, 0 in tests; `interval:` overrides it); `force: true`
  skips the throttle. `boot/0` is
  the start-up task: migration, `git init`, and a sweep of every scope.
  """

  import Ecto.Query, warn: false

  require Logger

  alias Canopy.Repo
  alias Canopy.Vault
  alias Canopy.Vault.{Git, Index, Location, Mutex, Note}

  @sweeps :vault_sweeps

  @doc "While the vault is on (`Canopy.Vault.Runtime`): git, a full reindex. Best effort; off in tests."
  def boot do
    if Application.get_env(:canopy, :vault_boot_index, true) do
      dir = Location.configured()

      try do
        File.mkdir_p!(dir)
        Mutex.run(dir, fn -> Git.init(dir) end)
        changed = reindex_all(dir)
        Vault.mark_indexed()
        Logger.info("vault #{dir}: indexed, #{length(changed)} changed")
      rescue
        e -> Logger.error("vault boot index failed: #{Exception.message(e)}")
      end
    end

    :ok
  end

  @doc "Sweeps every scope and drops rows whose files are gone. Returns what changed."
  def reindex_all(dir) do
    changed = sweep(dir, all_scopes(), force: true)

    gone =
      Repo.all(from n in Note, select: n.relpath)
      |> Enum.reject(&File.regular?(Path.join(dir, &1)))

    if gone != [] do
      Mutex.run(dir, fn ->
        Repo.transaction(fn -> Enum.each(gone, &Index.delete/1) end)
      end)
    end

    changed
  end

  @doc "Every scope the vault can hold now: each agent, each repository, the team."
  def all_scopes do
    agents = Repo.all(from a in Canopy.Agents.Agent, select: a.id) |> Enum.map(&{:agent, &1})

    repos =
      Repo.all(from r in Canopy.Repositories.Repository, select: r.id) |> Enum.map(&{:repo, &1})

    [:team | agents ++ repos]
  end

  @doc """
  Reindexes what changed in `scopes` of the vault at `dir`; returns
  `[{scope, slug}]`. Throttled per scope unless `force: true`.
  """
  def sweep(dir, scopes, opts \\ []) do
    force? = Keyword.get(opts, :force, false)

    interval =
      Keyword.get_lazy(opts, :interval, fn ->
        Application.get_env(:canopy, :vault_sweep_ms, 2_000)
      end)

    scopes
    |> Enum.uniq()
    |> Enum.filter(&(force? or due?(dir, &1, interval)))
    |> Enum.flat_map(&sweep_scope(dir, &1))
    |> tap(fn changed ->
      if changed != [] do
        unless Vault.read_only?(dir) do
          Mutex.run(dir, fn -> Git.commit_outside(dir, length(changed)) end)
        end

        Vault.broadcast(dir, {:vault, :reindexed, %{changed: changed}})
      end
    end)
  end

  defp due?(dir, scope, interval) do
    now = System.monotonic_time(:millisecond)
    key = {dir, scope}

    cond do
      interval <= 0 ->
        true

      :ets.whereis(@sweeps) == :undefined ->
        true

      true ->
        case :ets.lookup(@sweeps, key) do
          [{_, at}] when now - at < interval ->
            false

          _ ->
            :ets.insert(@sweeps, {key, now})
            true
        end
    end
  end

  defp sweep_scope(dir, scope) do
    case Location.scope_folder(scope) do
      {:ok, folder} -> sweep_folder(dir, scope, folder)
      :error -> []
    end
  end

  defp sweep_folder(dir, scope, folder) do
    {kind, owner} = Note.columns(scope)

    # only what the comparison needs: this runs before every read
    rows =
      Repo.all(
        from n in Note,
          where: n.scope_kind == ^kind and n.owner_id == ^owner,
          select: %{
            relpath: n.relpath,
            slug: n.slug,
            mtime: n.mtime,
            size: n.size,
            indexed_s: n.indexed_s
          }
      )

    by_relpath = Map.new(rows, &{&1.relpath, &1})
    files = files(dir, folder)
    present = MapSet.new(files, &elem(&1, 0))

    candidates =
      Enum.filter(files, fn {relpath, stat} ->
        case Map.get(by_relpath, relpath) do
          nil -> true
          row -> stat.mtime != row.mtime or stat.size != row.size or stat.mtime >= row.indexed_s
        end
      end)

    missing = Enum.reject(rows, &MapSet.member?(present, &1.relpath))

    if candidates == [] and missing == [] do
      []
    else
      Mutex.run(dir, fn ->
        Repo.transaction(fn ->
          dropped =
            Enum.flat_map(missing, fn row ->
              # re-checked under the lock: a write may have just made it
              if File.regular?(Path.join(dir, row.relpath)) do
                []
              else
                Index.delete(row.relpath)
                if row.slug, do: [{scope, row.slug}], else: []
              end
            end)

          reindexed = Enum.flat_map(candidates, &reindex(dir, scope, &1))
          dropped ++ reindexed
        end)
      end)
      |> case do
        {:ok, changed} -> changed
        _ -> []
      end
    end
  end

  @doc """
  One file of `scope`, as a sweep would see it: reindexed when it changed on
  disk, its row dropped when it's gone. Returns `[{scope, slug}]`; commits
  and broadcasts nothing (the caller does). Run under the Mutex.
  """
  def refresh(dir, scope, relpath) do
    row = Repo.get_by(Note, relpath: relpath)

    with :ok <- Canopy.Vault.Write.no_symlinked_folder(dir, relpath) do
      case stat(Path.join(dir, relpath)) do
        {:ok, stat} ->
          if row == nil or stat.mtime != row.mtime or stat.size != row.size or
               stat.mtime >= row.indexed_s do
            {:ok, changed} = Repo.transaction(fn -> reindex(dir, scope, {relpath, stat}) end)
            changed
          else
            []
          end

        {:error, :enoent} when row != nil ->
          Repo.transaction(fn -> Index.delete(relpath) end)
          if row.slug, do: [{scope, row.slug}], else: []

        _ ->
          []
      end
    else
      _ -> []
    end
  end

  # One candidate file: hashed, and reindexed when its rev moved. A file
  # whose rev is unchanged just stops being racy.
  defp reindex(dir, scope, {relpath, stat}) do
    path = Path.join(dir, relpath)
    row = Repo.get_by(Note, relpath: relpath)

    case read(path) do
      {:ok, bytes} ->
        if row && Index.rev(bytes) == row.rev do
          # update_all: no timestamps, so an unchanged note keeps its updated_at
          Repo.update_all(from(n in Note, where: n.id == ^row.id),
            set: [mtime: stat.mtime, size: stat.size, indexed_s: System.os_time(:second)]
          )

          []
        else
          note = Index.upsert(dir, scope, relpath, bytes, stat, :outside)
          if note.slug, do: [{scope, note.slug}], else: []
        end

      :error ->
        []
    end
  end

  @doc "Reads a note file without following a symlink."
  def read(path) do
    case File.lstat(path) do
      {:ok, %{type: :regular}} ->
        case File.read(path) do
          {:ok, bytes} -> {:ok, bytes}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  @doc "The `%{mtime, size}` of a file, without following a symlink."
  def stat(path) do
    case File.lstat(path, time: :posix) do
      {:ok, %{type: :regular, mtime: mtime, size: size}} -> {:ok, %{mtime: mtime, size: size}}
      {:ok, %{type: :symlink}} -> {:error, :symlink}
      {:ok, _} -> {:error, :not_regular}
      {:error, reason} -> {:error, reason}
    end
  end

  # The note files directly inside a scope folder: regular files only, never
  # through a symlink (a symlinked folder or file is skipped).
  defp files(dir, folder) do
    abs = Path.join(dir, folder)

    with :ok <- Canopy.Vault.Write.no_symlinked_folder(dir, folder <> "/x.md"),
         {:ok, %{type: :directory}} <- File.lstat(abs),
         {:ok, names} <- File.ls(abs) do
      for name <- names,
          Location.note_file?(name),
          relpath = folder <> "/" <> name,
          {:ok, stat} <- [stat(Path.join(dir, relpath))],
          do: {relpath, stat}
    else
      _ -> []
    end
  end

  @doc "Symlinks in scope folders (and symlinked scope folders), for stats warnings."
  def symlinks(dir) do
    for top <- ~w(agents repos team), found <- top_symlinks(dir, top), do: found
  end

  defp top_symlinks(dir, top) do
    path = Path.join(dir, top)

    case File.lstat(path) do
      {:ok, %{type: :symlink}} ->
        [top]

      _ ->
        case ls_types(path) do
          {:ok, entries} -> Enum.flat_map(entries, fn {n, t} -> symlinks_in(dir, top, n, t) end)
          :error -> []
        end
    end
  end

  defp symlinks_in(_dir, top, name, :symlink), do: [top <> "/" <> name]

  defp symlinks_in(_dir, "team", _name, _type), do: []

  defp symlinks_in(dir, top, name, :directory) do
    case ls_types(Path.join([dir, top, name])) do
      {:ok, entries} -> for {n, :symlink} <- entries, do: "#{top}/#{name}/#{n}"
      _ -> []
    end
  end

  defp symlinks_in(_dir, _top, _name, _type), do: []

  defp ls_types(path) do
    with {:ok, %{type: :directory}} <- File.lstat(path),
         {:ok, names} <- File.ls(path) do
      {:ok,
       Enum.map(names, fn n ->
         case File.lstat(Path.join(path, n)) do
           {:ok, %{type: type}} -> {n, type}
           _ -> {n, :other}
         end
       end)}
    else
      _ -> :error
    end
  end
end
