defmodule Canopy.Vault.Index do
  @moduledoc """
  Writes the index from a note file's bytes: the `vault_notes` row, its
  `vault_links`, the inbound link counts, and its search entry. Used by
  writes (`Canopy.Vault.Write`) and by the indexer's sweeps, inside one
  transaction each.
  """

  import Ecto.Query, warn: false

  alias Canopy.Repo
  alias Canopy.Search
  alias Canopy.Vault.{File, Link, Links, Location, Note, Slug}

  @pinned_chars 1_500

  @doc "The pinned-body budget per scope, in characters."
  def pinned_chars, do: @pinned_chars

  @doc """
  Upserts the row for the file at `relpath` in `scope` from `bytes`, with
  `stat` (`%{mtime, size}`) and `author` (`{:agent, id} | :user | :outside`).
  Returns the row.
  """
  def upsert(dir, scope, relpath, bytes, stat, author, opts \\ []) do
    filename = Path.basename(relpath)
    parsed = File.parse(bytes, filename)
    {kind, owner} = Note.columns(scope)
    existing = Repo.get_by(Note, relpath: relpath)
    {slug, dup_error} = assign_slug(kind, owner, relpath, existing)
    now = DateTime.utc_now()

    updated_at =
      case Keyword.get(opts, :updated_at) do
        %DateTime{} = at -> at
        nil -> if author == :outside, do: from_posix(stat.mtime), else: now
      end

    attrs = %{
      scope_kind: kind,
      owner_id: owner,
      slug: slug,
      relpath: relpath,
      title: parsed.title |> String.slice(0, 200),
      description: parsed.description |> String.slice(0, 300),
      tags: parsed.tags,
      pinned: parsed.pinned,
      pinned_body: if(parsed.pinned, do: parsed.body),
      superseded_by: parsed.superseded_by && Slug.normalize(parsed.superseded_by),
      bytes: byte_size(String.trim_trailing(parsed.body)),
      rev: rev(bytes),
      mtime: stat.mtime,
      size: stat.size,
      indexed_s: System.os_time(:second),
      indexed_at: now,
      stored_updated_by: Note.store_author(author),
      frontmatter_error: parsed.error || dup_error,
      updated_at: updated_at
    }

    note =
      case existing do
        nil ->
          Repo.insert!(struct(Note, Map.put(attrs, :inserted_at, now)))

        %Note{} = row ->
          row |> Ecto.Changeset.change(attrs) |> Repo.update!()
      end

    old_targets = target_ids(note.id)
    put_links(note, parsed.body)
    if slug, do: repoint_dangling(note)
    recount(old_targets ++ target_ids(note.id) ++ [note.id])
    index_search(note, parsed.body)

    note |> Repo.reload!() |> Note.hydrate(dir) |> Map.put(:body, parsed.body)
  end

  @doc "Drops the row for `relpath` (the file is gone): links to it dangle again."
  def delete(relpath) do
    case Repo.get_by(Note, relpath: relpath) do
      nil ->
        nil

      note ->
        targets = target_ids(note.id)
        Repo.delete_all(from l in Link, where: l.from_id == ^note.id)
        Repo.update_all(from(l in Link, where: l.to_id == ^note.id), set: [to_id: nil])
        Search.unindex_note(note.id)
        Repo.delete!(note)
        recount(targets)
        promote_duplicate(note)
        note
    end
  end

  @doc "The first 12 hex characters of the bytes' sha256: the compare-and-swap token."
  def rev(bytes),
    do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower) |> binary_part(0, 12)

  defp from_posix(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, dt} -> DateTime.add(dt, 0, :microsecond)
      _ -> DateTime.utc_now()
    end
  end

  # -- Slugs ---------------------------------------------------------------------

  # The slug a file gets in its scope, and the error for a duplicate. When two
  # files normalise to one slug, the exact `<slug>.md` owns it, otherwise the
  # lexicographically first path; the other gets no slug.
  defp assign_slug(kind, owner, relpath, _existing) do
    stem = relpath |> Path.basename() |> Path.rootname()

    case Slug.normalize(stem) do
      nil ->
        {nil, "name has no letters or digits Canopy can link to"}

      base ->
        holder =
          Repo.one(
            from n in Note,
              where:
                n.scope_kind == ^kind and n.owner_id == ^owner and n.slug == ^base and
                  n.relpath != ^relpath
          )

        case holder do
          nil ->
            {base, nil}

          holder ->
            if wins?(relpath, holder.relpath, base) do
              holder
              |> Ecto.Changeset.change(slug: nil, frontmatter_error: duplicate(base))
              |> Repo.update!()

              {base, nil}
            else
              {nil, duplicate(base)}
            end
        end
    end
  end

  defp duplicate(base), do: "same name as [[#{base}]]"

  defp wins?(relpath, other, base) do
    exact = base <> ".md"

    cond do
      Path.basename(relpath) == exact -> true
      Path.basename(other) == exact -> false
      true -> relpath < other
    end
  end

  # A deleted note's duplicate (if any) takes its slug.
  defp promote_duplicate(%Note{slug: nil}), do: :ok

  defp promote_duplicate(%Note{slug: slug} = gone) do
    candidates =
      Repo.all(
        from n in Note,
          where:
            n.scope_kind == ^gone.scope_kind and n.owner_id == ^gone.owner_id and is_nil(n.slug),
          order_by: n.relpath
      )
      |> Enum.filter(fn n ->
        Slug.normalize(n.relpath |> Path.basename() |> Path.rootname()) == slug
      end)

    case Enum.sort_by(candidates, &{Path.basename(&1.relpath) != slug <> ".md", &1.relpath}) do
      [winner | _] ->
        error =
          if winner.frontmatter_error == duplicate(slug), do: nil, else: winner.frontmatter_error

        winner
        |> Ecto.Changeset.change(slug: slug, frontmatter_error: error)
        |> Repo.update!()
        |> repoint_dangling()

      [] ->
        :ok
    end
  end

  # -- Links ---------------------------------------------------------------------

  defp put_links(%Note{} = note, body) do
    Repo.delete_all(from l in Link, where: l.from_id == ^note.id)
    scope = Note.scope(note)
    names = Location.names()

    rows =
      body
      |> Links.extract()
      |> Enum.flat_map(fn link ->
        case target(link.target, scope, names) do
          {:ok, to_scope, slug, to_id} ->
            {kind, owner} = Note.columns(to_scope)

            [
              %{
                from_id: note.id,
                to_scope_kind: kind,
                to_owner_id: owner,
                to_slug: slug,
                heading: link.heading,
                to_id: to_id
              }
            ]

          :error ->
            []
        end
      end)
      |> Enum.uniq_by(&{&1.to_scope_kind, &1.to_owner_id, &1.to_slug, &1.heading})

    if rows != [], do: Repo.insert_all(Link, rows)
    :ok
  end

  @doc """
  Where a link target points from a note in `scope`: `{:ok, scope, slug,
  note_id | nil}`. A bare name looks in the note's own scope, then `team/`;
  a link to nothing yet dangles in the own scope.
  """
  def target(ref, scope, names \\ nil) do
    case Location.parse_ref(ref, names) do
      {:bare, x} ->
        case Slug.normalize(x) do
          nil ->
            :error

          slug ->
            case find_id(scope, slug) || (scope != :team && find_id(:team, slug)) do
              {id, found_scope} -> {:ok, found_scope, slug, id}
              _ -> {:ok, scope, slug, nil}
            end
        end

      {:path, to_scope, x} ->
        case Slug.normalize(x) do
          nil ->
            :error

          slug ->
            case find_id(to_scope, slug) do
              {id, _} -> {:ok, to_scope, slug, id}
              nil -> {:ok, to_scope, slug, nil}
            end
        end

      :error ->
        :error
    end
  end

  defp find_id(scope, slug) do
    {kind, owner} = Note.columns(scope)

    case Repo.one(
           from n in Note,
             where: n.scope_kind == ^kind and n.owner_id == ^owner and n.slug == ^slug,
             select: n.id
         ) do
      nil -> nil
      id -> {id, scope}
    end
  end

  # Dangling links that a new note now satisfies: links to its scope and
  # slug, and (for a team note) bare links that found nothing in their own
  # scope.
  defp repoint_dangling(%Note{slug: nil}), do: :ok

  defp repoint_dangling(%Note{} = note) do
    team? = note.scope_kind == "team"

    {n, _} =
      Repo.update_all(
        from(l in Link,
          where:
            is_nil(l.to_id) and l.to_slug == ^note.slug and
              ((l.to_scope_kind == ^note.scope_kind and l.to_owner_id == ^note.owner_id) or
                 (^team? and
                    fragment(
                      "EXISTS (SELECT 1 FROM vault_notes f WHERE f.id = ? AND f.scope_kind = ? AND f.owner_id = ?)",
                      l.from_id,
                      l.to_scope_kind,
                      l.to_owner_id
                    )))
        ),
        set: [to_id: note.id]
      )

    if n > 0, do: recount([note.id])
    :ok
  end

  defp target_ids(note_id) do
    Repo.all(
      from l in Link, where: l.from_id == ^note_id and not is_nil(l.to_id), select: l.to_id
    )
  end

  defp recount([]), do: :ok

  defp recount(ids) do
    ids = Enum.uniq(ids)

    Repo.query!(
      """
      UPDATE vault_notes SET link_count =
        (SELECT count(DISTINCT from_id) FROM vault_links WHERE to_id = vault_notes.id)
      WHERE id IN (SELECT value FROM json_each(?))
      """,
      [Jason.encode!(ids)]
    )

    :ok
  end

  # -- Search ---------------------------------------------------------------------

  @doc "Rewrites a note's search entry (after its path moved)."
  def reindex_search(%Note{} = note, body), do: index_search(note, body)

  defp index_search(%Note{} = note, body) do
    tags = Enum.map_join(note.tags, " ", &("#" <> &1))

    Search.index_note(%{
      id: note.id,
      agent_id: if(note.scope_kind == "agent", do: note.owner_id),
      inserted_at: note.updated_at,
      title: note.title <> "\n" <> note.description,
      body: body,
      paths: Enum.join(Enum.reject([note.slug, tags, note.relpath], &(&1 in [nil, ""])), "\n")
    })
  end
end
