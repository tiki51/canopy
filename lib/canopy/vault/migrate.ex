defmodule Canopy.Vault.Migrate do
  @moduledoc """
  Moves today's memory into the vault: each agent's `agent_memories` text
  and each repository's `.canopy/NOTES.md`, split into notes (`split/1`).

  Every marker lives in the vault (`agents/<name>/.migrated`,
  `repos/<folder>/.migrated`) and records the hash and length of what was
  imported, so each Canopy instance (Homebrew, a stable worktree, dev, e2e)
  imports into its own vault independently. Both sources are copied, never
  changed: with the vault off (it's experimental, `Canopy.Vault.Runtime`)
  agents keep using them. Text added to the end of either since is imported
  on the next run; a source edited otherwise is named in the warnings.

  Runs when the vault is turned on (`Canopy.Vault.Runtime`), at boot with
  `CANOPY_VAULT_MIGRATE=1`, never in tests unless forced, and never on a
  read-only vault. `mix canopy.vault.migrate` prints the plan; `--apply`
  runs it. The Settings "Import" button forces it.
  """

  import Ecto.Query, warn: false

  require Logger

  alias Canopy.Memory.AgentMemory
  alias Canopy.Repo
  alias Canopy.Repositories.Repository
  alias Canopy.Vault
  alias Canopy.Vault.{File, Git, Index, Indexer, Location, Mutex, Note, Slug, Write}

  @marker ".migrated"
  # what an earlier build put above NOTES.md's original text; read past, never written
  @pointer_comment "<!-- canopy-vault: original below, kept so other Canopy installs can import it -->"
  @max_body 16 * 1024
  @shared_header """
  # Shared notes

  Facts every agent working here should know: conventions, how to run things,
  decisions that stuck. Short, current, dated. Delete what is no longer true.
  """

  @doc """
  Imports what this vault hasn't yet: `{:ok, %{notes: n}}`. Options:
  `force: true` runs it whatever the config says.
  """
  def run(dir, opts \\ []) do
    cond do
      not (Keyword.get(opts, :force, false) or Application.get_env(:canopy, :vault_migrate, false)) ->
        {:ok, %{notes: 0}}

      Vault.read_only?(dir) ->
        {:error, :read_only}

      true ->
        Mutex.run(dir, fn ->
          Elixir.File.mkdir_p!(dir)
          n = Enum.sum(Enum.map(plan(dir), &apply_item(dir, &1)))
          if n > 0, do: Indexer.sweep(dir, Indexer.all_scopes(), force: true)
          {:ok, %{notes: n}}
        end)
    end
  rescue
    e ->
      Logger.error("vault migration failed: #{Exception.message(e)}")
      {:error, {:io, Exception.message(e)}}
  end

  @doc """
  What `run/2` would import: `[%{kind: :memory | :notes, scope, label,
  source, mode, marker, ...}]` (`source` is the text to split into notes),
  plus nothing for what's done. Writes nothing: a repository with no vault
  folder yet is planned under the one it would get.
  """
  def plan(dir) do
    memory_items(dir) ++ notes_items(dir)
  end

  @doc """
  For `Canopy.Vault.stats/0`, from one plan: `%{pending?: bool, warnings:
  [line]}`. `pending?` is true when `run/2` has something to import (what
  Settings' Import button is for); the warnings say what, and name sources
  that changed in a way an import can't follow.
  """
  def status(dir) do
    pending = safe_plan(dir)
    %{pending?: pending != [], warnings: warnings(dir, pending)}
  end

  defp safe_plan(dir) do
    plan(dir)
  rescue
    _ -> []
  end

  # Shown in Settings → Memory, above its Import button; Settings renders the
  # backticked parts as code.
  @how_to_import "Your agents don't see it until it's imported: use the button below, run `mix canopy.vault.migrate --apply`, or restart with `CANOPY_VAULT_MIGRATE=1`."

  @doc "The warnings of `status/1`."
  def warnings(dir, pending \\ nil) do
    pending = pending || safe_plan(dir)

    memories = Enum.count(pending, &(&1.kind == :memory and &1.mode == :full))
    notes = Enum.count(pending, &(&1.kind == :notes and &1.mode == :full))
    tails = Enum.filter(pending, &(&1.mode == :tail))

    pending_line =
      if memories + notes > 0 do
        parts =
          [
            memories > 0 && plural(memories, "agent memory", "agent memories"),
            notes > 0 && plural(notes, "NOTES.md file", "NOTES.md files")
          ]
          |> Enum.filter(& &1)
          |> Enum.join(" and ")

        "Old memory that hasn't been imported into this vault yet: #{parts}. " <> @how_to_import
      end

    tail_lines =
      Enum.map(
        tails,
        fn
          %{kind: :memory} = item ->
            "#{item.label}'s old memory has new text since it was imported. " <> @how_to_import

          item ->
            "NOTES.md for #{item.label} has new text since it was imported. " <> @how_to_import
        end
      )

    changed =
      try do
        changed_warnings(dir)
      rescue
        _ -> []
      end

    Enum.reject([pending_line | tail_lines], &is_nil/1) ++ changed
  end

  defp plural(1, one, _many), do: "1 #{one}"
  defp plural(n, _one, many), do: "#{n} #{many}"

  # -- Agent memory ---------------------------------------------------------------

  defp memory_items(dir) do
    from(m in AgentMemory,
      join: a in Canopy.Agents.Agent,
      on: a.id == m.agent_id,
      where: m.body != "",
      select: {m.body, a}
    )
    |> Repo.all()
    |> Enum.flat_map(fn {body, agent} ->
      folder = "agents/" <> agent.name
      marker = Path.join([dir, folder, @marker])

      case since_marker(marker, body) do
        :full -> [memory_item(agent, folder, marker, body, body, :full)]
        {:tail, tail} -> [memory_item(agent, folder, marker, body, tail, :tail)]
        _done_or_edited -> []
      end
    end)
  end

  defp memory_item(agent, folder, marker, body, text, mode) do
    %{
      kind: :memory,
      mode: mode,
      scope: {:agent, agent.id},
      folder: folder,
      label: "@" <> agent.name,
      source: text,
      marker: {marker, "#{sha(body)} #{byte_size(body)}"},
      archive: if(mode == :full, do: "memory-before-vault"),
      from: "memory"
    }
  end

  # What a source holds that its marker hasn't recorded: `:full` (no
  # marker), `{:tail, text}` (only added to since), `:done`, or `:edited`
  # (changed otherwise, so what's new can't be told). A marker from before
  # lengths were kept (a bare hash) is done or edited.
  defp since_marker(marker, source) do
    case read_marker(marker) do
      nil ->
        :full

      {hash, len} ->
        cond do
          sha(source) == hash ->
            :done

          len > 0 and byte_size(source) > len and sha(binary_part(source, 0, len)) == hash ->
            {:tail, binary_part(source, len, byte_size(source) - len)}

          true ->
            :edited
        end
    end
  end

  # -- NOTES.md ----------------------------------------------------------------------

  defp notes_items(dir) do
    Repo.all(Repository)
    |> Enum.flat_map(fn repository ->
      with {:ok, text} <- Elixir.File.read(notes_path(repository)),
           source when source != "" <- notes_source(text) do
        folder = "repos/" <> Location.repo_folder(repository, assign: false)
        marker = Path.join([dir, folder, @marker])

        case since_marker(marker, source) do
          :full -> [notes_item(repository, folder, marker, source, source, :full)]
          {:tail, tail} -> [notes_item(repository, folder, marker, source, tail, :tail)]
          _done_or_edited -> []
        end
      else
        _ -> []
      end
    end)
  end

  defp notes_item(repository, folder, marker, source, text, mode) do
    %{
      kind: :notes,
      mode: mode,
      scope: {:repo, repository.id},
      folder: folder,
      label: repository.name,
      source: text,
      whole: source,
      repository: repository,
      marker: {marker, "#{sha(source)} #{byte_size(source)}"},
      archive: if(mode == :full, do: "notes-before-vault"),
      from: "NOTES.md"
    }
  end

  defp changed_warnings(dir) do
    memory =
      from(m in AgentMemory,
        join: a in Canopy.Agents.Agent,
        on: a.id == m.agent_id,
        where: m.body != "",
        select: {m.body, a.name}
      )
      |> Repo.all()
      |> Enum.flat_map(fn {body, name} ->
        case since_marker(Path.join([dir, "agents", name, @marker]), body) do
          :edited ->
            [
              "@#{name}'s old memory was edited (not just added to) since it was imported, so Canopy can't tell what's new. Copy any new facts into @#{name}'s notes in Memory by hand."
            ]

          _ ->
            []
        end
      end)

    notes =
      Repo.all(Repository)
      |> Enum.flat_map(fn repository ->
        with folder when is_binary(folder) <- repository.vault_folder,
             {:ok, text} <- Elixir.File.read(notes_path(repository)),
             :edited <-
               since_marker(Path.join([dir, "repos", folder, @marker]), notes_source(text)) do
          [
            "NOTES.md for #{repository.name} was edited (not just added to) since it was imported, so Canopy can't tell what's new. Copy any new facts into the repository's notes in Memory by hand."
          ]
        else
          _ -> []
        end
      end)

    memory ++ notes
  end

  defp notes_path(repository), do: Path.join([repository.path, ".canopy", "NOTES.md"])

  # The text worth importing: below the pointer comment an earlier build
  # wrote, when there is one, without Canopy's standing header.
  defp notes_source(text) do
    text =
      case String.split(text, @pointer_comment, parts: 2) do
        [_pointer, original] -> String.trim_leading(original, "\n")
        [whole] -> whole
      end

    text
    |> String.replace_prefix(@shared_header, "")
    |> String.replace_prefix(String.trim(@shared_header), "")
    |> String.trim()
  end

  defp read_marker(path) do
    case Elixir.File.read(path) do
      {:ok, text} ->
        # hand-edited markers are read as best they can be, never raise
        case String.split(String.trim(text), " ") do
          [hash, len] ->
            case Integer.parse(len) do
              {n, ""} when n >= 0 -> {hash, n}
              _ -> {hash, 0}
            end

          [hash] ->
            {hash, 0}

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  defp sha(text), do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)

  # -- Applying ----------------------------------------------------------------------

  defp apply_item(dir, item) do
    item = assign_folder(dir, item)

    # mkdir_p and File.write! would follow a symlinked agents/<n> or
    # repos/<f> out of the vault: the item is skipped, and stays pending
    case Write.no_symlinked_folder(dir, item.folder <> "/" <> @marker) do
      :ok ->
        apply_notes(dir, item)

      {:error, _} ->
        Logger.warning(
          "vault: not importing #{item.label} #{item.from}: #{item.folder} is a symlink"
        )

        0
    end
  end

  defp apply_notes(dir, item) do
    notes = split(item.source)
    abs = Path.join(dir, item.folder)
    Elixir.File.mkdir_p!(abs)
    # an import cut off before its marker was written left these behind
    done = imported_bodies(dir, item)

    written =
      notes
      |> Enum.reject(&MapSet.member?(done, String.trim(&1.body)))
      |> Enum.map(fn note ->
        slug = Slug.unique(note.slug, &taken?(dir, item, &1))
        tags = Enum.uniq(note.tags ++ ["migrated"])

        changes = [
          {"title", note.title},
          {"description", note.description},
          {"tags", tags},
          {"pinned", false},
          {"superseded_by", nil},
          {"updated", note.updated || today()},
          {"updated_by", "migrated"},
          {"migrated_from", item.from}
        ]

        write_file(dir, item.scope, "#{item.folder}/#{slug}.md", File.render(changes, note.body))
      end)

    archived =
      if item.archive do
        item.source
        |> parts(@max_body)
        |> Enum.with_index(1)
        |> Enum.reject(fn {chunk, _} -> MapSet.member?(done, String.trim(chunk)) end)
        |> Enum.map(fn {chunk, i} ->
          base = if i == 1, do: item.archive, else: "#{item.archive}-part-#{i}"
          slug = Slug.unique(base, &taken?(dir, item, &1))

          changes = [
            {"title",
             "#{item.label} #{item.from} before the vault" <>
               if(i > 1, do: " (part #{i})", else: "")},
            {"description", "The original text, kept as it was; the notes above came from it."},
            {"tags", ["archive", "migrated"]},
            {"pinned", false},
            {"updated", today()},
            {"updated_by", "migrated"},
            {"migrated_from", item.from}
          ]

          write_file(dir, item.scope, "#{item.folder}/#{slug}.md", File.render(changes, chunk))
        end)
      else
        []
      end

    {marker, value} = item.marker
    Elixir.File.write!(marker, value <> "\n")
    count = length(written) + length(archived)
    Git.commit_all(dir, "migrate: #{item.label} #{item.from} (#{length(written)} notes)")
    Logger.info("vault: imported #{item.label} #{item.from} as #{length(written)} notes")
    count
  end

  defp today, do: Date.utc_today() |> Date.to_iso8601()

  # The plan writes nothing, so a repository's folder is assigned here.
  defp assign_folder(dir, %{kind: :notes, repository: repository} = item) do
    folder = "repos/" <> Location.repo_folder(repository)
    {_old, value} = item.marker
    %{item | folder: folder, marker: {Path.join([dir, folder, @marker]), value}}
  end

  defp assign_folder(_dir, item), do: item

  # Trimmed bodies of the notes an earlier run of this import wrote into the
  # folder (`migrated_from` this source).
  defp imported_bodies(dir, item) do
    abs = Path.join(dir, item.folder)

    case Elixir.File.ls(abs) do
      {:ok, names} ->
        for name <- names,
            Location.note_file?(name),
            {:ok, bytes} <- [Indexer.read(Path.join(abs, name))],
            parsed = File.parse(bytes, name),
            parsed.fields["migrated_from"] == item.from,
            into: MapSet.new(),
            do: String.trim(parsed.body)

      _ ->
        MapSet.new()
    end
  end

  defp taken?(dir, item, slug) do
    {kind, owner} = Note.columns(item.scope)

    # lstat: a symlink there, even a dangling one, is taken, so it's never written through
    match?({:ok, _}, Elixir.File.lstat(Path.join([dir, item.folder, slug <> ".md"]))) or
      Repo.exists?(
        from n in Note, where: n.scope_kind == ^kind and n.owner_id == ^owner and n.slug == ^slug
      )
  end

  defp write_file(dir, scope, relpath, bytes) do
    path = Path.join(dir, relpath)
    Elixir.File.write!(path, bytes)
    {:ok, stat} = Indexer.stat(path)
    Repo.transaction(fn -> Index.upsert(dir, scope, relpath, bytes, stat, :outside) end)
    relpath
  end

  # -- Splitting ---------------------------------------------------------------------

  @doc """
  Splits a memory or notes document into notes:
  `[%{slug, title, description, tags, body, updated}]`.

    * Sections start at `## ` headings.
    * A section headed only by a date whose body is a bullet list becomes
      one note per top-level bullet (title: its first sentence; slug: its
      first six words), dated by the heading.
    * Any other section is one note, titled from its heading (the text after
      a leading date) or its first line.
    * A note over 16 KB is split at paragraphs into linked parts.
    * Slugs are unique within the result (`-2`, `-3`).
  """
  def split(markdown) when is_binary(markdown) do
    markdown
    |> String.replace("\r\n", "\n")
    |> sections()
    |> Enum.flat_map(&section_notes/1)
    |> Enum.flat_map(&size_parts/1)
    |> unique_slugs()
  end

  def split(_), do: []

  defp sections(text) do
    # each section's lines are gathered in reverse, and put back in order as
    # the section closes: at the next heading, or (the last one) at the end
    {sections, {heading, lines}} =
      text
      |> String.split("\n")
      |> Enum.reduce({[], {nil, []}}, fn line, {done, {heading, lines}} ->
        if String.starts_with?(line, "## ") do
          {[{heading, Enum.reverse(lines)} | done],
           {String.trim_leading(line, "## ") |> String.trim(), []}}
        else
          {done, {heading, [line | lines]}}
        end
      end)

    [{heading, Enum.reverse(lines)} | sections]
    |> Enum.reverse()
    |> Enum.map(fn {heading, lines} -> {heading, lines |> Enum.join("\n") |> String.trim()} end)
    |> Enum.reject(fn {heading, body} -> body == "" and heading in [nil, ""] end)
    |> Enum.reject(fn {heading, body} ->
      heading == nil and String.starts_with?(body, "# ") and not String.contains?(body, "\n")
    end)
  end

  @date ~r/\A(\d{4}-\d{2}-\d{2})\b\s*(.*)\z/

  defp section_notes({heading, body}) do
    {date, rest} =
      case heading && Regex.run(@date, heading) do
        [_, date, rest] ->
          {date,
           rest
           |> String.trim()
           |> String.trim_leading("(")
           |> String.trim_trailing(")")
           |> String.trim()}

        _ ->
          {nil, heading}
      end

    cond do
      body == "" ->
        []

      date && rest == "" && bullet_list?(body) ->
        body |> bullets() |> Enum.map(&bullet_note(&1, date))

      true ->
        title =
          case rest do
            text when is_binary(text) and text != "" -> text
            _ -> first_line(body)
          end

        [note(title, title, body, date)]
    end
  end

  defp bullet_list?(body) do
    body
    |> String.split("\n")
    |> Enum.reject(&(String.trim(&1) == ""))
    |> case do
      [first | _] = lines ->
        bullet?(first) and
          Enum.all?(lines, &(bullet?(&1) or String.starts_with?(&1, [" ", "\t"])))

      [] ->
        false
    end
  end

  defp bullet?(line), do: String.starts_with?(line, ["- ", "* ", "+ "])

  defp bullets(body) do
    body
    |> String.split("\n")
    |> Enum.chunk_while(
      [],
      fn line, acc ->
        if bullet?(line) and acc != [],
          do: {:cont, Enum.reverse(acc), [line]},
          else: {:cont, [line | acc]}
      end,
      fn acc -> {:cont, Enum.reverse(acc), []} end
    )
    |> Enum.map(&(&1 |> Enum.join("\n") |> String.trim()))
    |> Enum.reject(&(&1 == ""))
  end

  defp bullet_note(bullet, date) do
    text = bullet |> String.replace(~r/\A[-*+]\s+/, "") |> String.split("\n") |> hd()
    title = text |> first_sentence() |> strip_markdown() |> File.truncate(80)

    words =
      text
      |> strip_markdown()
      |> String.split(~r/\s+/, trim: true)
      |> Enum.take(6)
      |> Enum.join(" ")

    note(title, words, bullet, date)
  end

  defp note(title, slug_text, body, date) do
    title = title |> strip_markdown() |> File.truncate(80)

    %{
      slug: Slug.normalize(slug_text) || Slug.normalize(title) || "note",
      title: if(title == "", do: "Note", else: title),
      description: File.describe(body),
      tags: [],
      body: body,
      updated: date
    }
  end

  defp first_line(body) do
    body
    |> String.split("\n")
    |> Enum.find("", &(String.trim(&1) != ""))
    |> String.replace(~r/\A[#>*+-]+\s*/, "")
  end

  defp first_sentence(text) do
    case Regex.run(~r/\A(.+?[.!?])(\s|\z)/, text) do
      [_, sentence, _] -> sentence
      _ -> text
    end
  end

  defp strip_markdown(text) do
    text
    |> String.replace(~r/\*\*|__|`/, "")
    |> String.replace(~r/\[([^\]]*)\]\([^)]*\)/, "\\1")
    |> String.trim()
  end

  defp size_parts(%{body: body} = note) do
    if byte_size(body) <= @max_body do
      [note]
    else
      chunks = parts(body, @max_body - 200)
      n = length(chunks)

      chunks
      |> Enum.with_index(1)
      |> Enum.map(fn {chunk, i} ->
        slug = if i == 1, do: note.slug, else: "#{note.slug}-part-#{i}"
        next = if i < n, do: "\n\nContinued in [[#{note.slug}-part-#{i + 1}]].", else: ""

        prev =
          if i > 1,
            do:
              "Continued from [[#{if i == 2, do: note.slug, else: "#{note.slug}-part-#{i - 1}"}]].\n\n",
            else: ""

        title = if i == 1, do: note.title, else: "#{note.title} (part #{i})"
        %{note | slug: slug, title: title, body: prev <> chunk <> next}
      end)
    end
  end

  @doc false
  # Text cut at paragraph boundaries into pieces of at most `max` bytes (a
  # paragraph longer than that is cut at a line, then hard).
  def parts(text, max) do
    text
    |> String.split(~r/\n{2,}/)
    |> Enum.flat_map(&hard_cut(&1, max))
    |> Enum.reduce([], fn para, acc ->
      case acc do
        [current | rest] when byte_size(current) + byte_size(para) + 2 <= max ->
          [current <> "\n\n" <> para | rest]

        _ ->
          [para | acc]
      end
    end)
    |> Enum.reverse()
  end

  defp hard_cut(text, max) when byte_size(text) <= max, do: [text]

  defp hard_cut(text, max) do
    {head, tail} = String.split_at(text, div(max, 4))
    [head | hard_cut(tail, max)]
  end

  defp unique_slugs(notes) do
    {notes, _} =
      Enum.map_reduce(notes, MapSet.new(), fn note, seen ->
        slug = Slug.unique(note.slug, &MapSet.member?(seen, &1))
        {%{note | slug: slug}, MapSet.put(seen, slug)}
      end)

    notes
  end
end
