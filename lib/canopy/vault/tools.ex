defmodule Canopy.Vault.Tools do
  @moduledoc """
  What the memory tools (`canopy_memory_search`, `canopy_memory_get`,
  `canopy_memory_note_write` and the old tools, aliases while the vault is
  on) share: scope parameters,
  identity-checked access, the session's read revs, and reply copy.
  """

  alias Canopy.MCP.Format
  alias Canopy.Vault
  alias Canopy.Vault.{Location, Slug}

  @reads :vault_reads

  @doc "The error the vault's own tools (search, get, note_write) give while it's off."
  def off,
    do:
      "the memory vault is off, so there are no notes: read your memory with canopy_memory_read and the repository's notes with canopy_notes_read"

  # -- Scopes -------------------------------------------------------------------

  @doc """
  A scope parameter as scopes: `"mine"`, `"repo"`, `"team"`, or `"all"` (every
  scope the agent reads). `{:error, text}` for anything else.
  """
  def scopes(ctx, value, default) do
    case value || default do
      "mine" -> {:ok, [{:agent, ctx.agent.id}]}
      "repo" -> repo(ctx)
      "team" -> {:ok, [:team]}
      "all" -> {:ok, Vault.readable_scopes(ctx)}
      other -> {:error, "scope must be mine, repo, team or all (got #{inspect(other)})"}
    end
  end

  defp repo(%{repository: %{id: id}}), do: {:ok, [{:repo, id}]}
  defp repo(_ctx), do: {:error, "this session has no repository"}

  @doc "A scope's short label for replies."
  def label(ctx, {:agent, id}) do
    if id == ctx.agent.id, do: "mine", else: "@" <> agent_name(id)
  end

  def label(_ctx, {:repo, id}) do
    case Canopy.Repo.get(Canopy.Repositories.Repository, id) do
      %{name: name} -> "repo " <> name
      _ -> "repo"
    end
  end

  def label(_ctx, :team), do: "team"

  defp agent_name(id) do
    case Canopy.Agents.get(id) do
      %{name: name} -> name
      nil -> "an agent"
    end
  end

  @doc """
  Where a note reference points for this agent: `{:ok, scope, slug}` for path
  form (checked against what the agent may read), or for a bare name the
  first of `scopes` that has it (the first scope when none does).
  """
  def locate(ctx, ref, scopes) do
    case Location.parse_ref(ref) do
      {:path, scope, x} ->
        with :ok <- allowed(ctx, scope), slug when is_binary(slug) <- Slug.normalize(x) do
          {:ok, scope, slug}
        else
          nil -> {:error, "no note [[#{ref}]]"}
          error -> error
        end

      {:bare, x} ->
        case Slug.normalize(x) do
          nil ->
            {:error, "no note [[#{ref}]]: a note name needs letters or digits"}

          slug ->
            Vault.sweep(scopes)
            found = Enum.find(scopes, &Vault.find(&1, slug))
            {:ok, found || hd(scopes), slug}
        end

      :error ->
        {:error, "no note [[#{ref}]]: use a name like e2e-gotchas, or team/x, repos/<folder>/x"}
    end
  end

  @doc "`:ok` when the agent may use `scope`, else `{:error, text}`."
  def allowed(ctx, scope) do
    case Vault.authorize(ctx, scope, :read) do
      :ok ->
        :ok

      {:error, :forbidden} ->
        {:error,
         "that is not your note: you read your own notes, this repository's and the team's"}
    end
  end

  # -- Reads by this session ----------------------------------------------------------

  @doc "Remembers the rev this session last read of a note."
  def remember_read(ctx, note) do
    if :ets.whereis(@reads) != :undefined,
      do: :ets.insert(@reads, {{ctx.session.id, note.id}, note.rev})

    :ok
  end

  @doc "The rev this session last read of a note, or nil."
  def last_read(ctx, note_id) do
    if :ets.whereis(@reads) != :undefined do
      case :ets.lookup(@reads, {ctx.session.id, note_id}) do
        [{_, rev}] -> rev
        [] -> nil
      end
    end
  end

  # -- Reply copy -----------------------------------------------------------------

  @doc "The link text for a note from this agent's own scope."
  def link(ctx, note), do: "[[" <> Vault.link_text({:agent, ctx.agent.id}, note) <> "]]"

  @doc "Who changed a note last, for replies."
  def by({:agent, id}), do: "@" <> agent_name(id)
  def by(:user), do: "the user"
  def by(_), do: "outside Canopy"

  @doc "A note's tags as `#a #b`, or nil."
  def tags([]), do: nil
  def tags(tags), do: Enum.map_join(tags, " ", &("#" <> &1))

  @doc "The header lines `canopy_memory_get` puts above a body."
  def header(ctx, %{note: note, links: links, backlinks: backlinks}) do
    first =
      [
        "#{link(ctx, note)} #{inspect(note.title)}",
        label(ctx, note.scope),
        tags(note.tags),
        "updated #{Format.relative_time(note.updated_at)} by #{by(note.updated_by)}",
        Canopy.Documents.size_label(note.bytes),
        "rev #{note.rev}"
      ]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" · ")

    # another agent's private note may link here: it isn't named, nor described
    readable = fn links -> Enum.filter(links, &(Vault.authorize(ctx, &1.scope, :read) == :ok)) end
    links = readable.(links)
    backlinks = readable.(backlinks)

    lines = [
      first,
      note.pinned && "Pinned: it rides in full in the prompt of everyone who reads this scope.",
      note.superseded_by && "Superseded by [[#{note.superseded_by}]]: read that one instead.",
      note.frontmatter_error && "Note: #{note.frontmatter_error}.",
      "File: #{note.path}",
      link_line(ctx, "Links to", Enum.filter(links, & &1.exists?)),
      dangling_line(Enum.reject(links, & &1.exists?)),
      link_line(ctx, "Linked from", backlinks)
    ]

    lines |> Enum.reject(&(&1 in [nil, false])) |> Enum.join("\n")
  end

  defp link_line(_ctx, _label, []), do: nil

  defp link_line(ctx, label, links) do
    {shown, more} = Enum.split(links, 5)

    text =
      Enum.map_join(shown, ", ", fn l ->
        desc = l.description |> to_string() |> Canopy.Vault.File.truncate(60)
        String.trim("#{link(ctx, l)} #{desc}")
      end)

    more = if more == [], do: "", else: " (#{length(more)} more)"
    "#{label}: #{text}#{more}"
  end

  defp dangling_line([]), do: nil

  defp dangling_line(links),
    do: "Links to notes that don't exist yet: " <> Enum.map_join(links, ", ", &"[[#{&1.slug}]]")

  @doc "A section of a body: from `heading` to the next heading of the same or a higher level."
  def section(body, heading) do
    target = Slug.normalize(heading)
    lines = String.split(body, "\n")

    case Enum.find_index(
           lines,
           &(heading_level(&1) > 0 and Slug.normalize(heading_text(&1)) == target)
         ) do
      nil ->
        :error

      i ->
        level = heading_level(Enum.at(lines, i))
        rest = Enum.drop(lines, i + 1)
        len = Enum.find_index(rest, &(heading_level(&1) in 1..level//1)) || length(rest)
        {:ok, Enum.join([Enum.at(lines, i) | Enum.take(rest, len)], "\n")}
    end
  end

  defp heading_level(line) do
    case Regex.run(~r/\A(#{"#"}{1,6})\s/, line) do
      [_, hashes] -> String.length(hashes)
      _ -> 0
    end
  end

  defp heading_text(line), do: String.replace(line, ~r/\A#+\s*/, "")

  @doc "The reply for a failed write, as tool error text."
  def write_error(ctx, ref, error) do
    case error do
      {:error, :conflict, %{current: current}} ->
        "note [[#{ref}]] changed since you read it (#{changed_by(current)} #{Format.relative_time(current.updated_at)}). Get it again, then write."

      {:error, :too_large, %{bytes: bytes, max: max}} ->
        "that would make [[#{ref}]] #{Canopy.Documents.size_label(bytes)}; a note holds #{Canopy.Documents.size_label(max)}. Write the new part as its own note and link it with [[#{ref}]]."

      {:error, :pin_budget, %{used: used, max: max}} ->
        "pinned notes in this scope would use #{used} of #{max} characters, so [[#{ref}]] can't be pinned. Unpin one first, or keep this one unpinned."

      {:error, :exists} ->
        "[[#{ref}]] already exists: append to it, or get it and replace it"

      {:error, :not_found} ->
        "no note [[#{ref}]]"

      {:error, :invalid_slug} ->
        "#{inspect(ref)} is not a note name: use letters, digits and dashes"

      {:error, :frontmatter_unreadable} ->
        "[[#{ref}]]'s frontmatter can't be read, so replace is refused. Append still works; ask the user to fix the file."

      {:error, :read_only} ->
        Canopy.Vault.Lock.warning(Vault.dir()) || "the vault is read-only here"

      {:error, :forbidden} ->
        "that is not your note: you write your own notes, this repository's and the team's"

      {:error, {:io, :trash_symlink}} ->
        "the vault's .trash is a symlink, so [[#{ref}]] wasn't deleted; ask the user to make .trash a plain folder"

      {:error, {:io, :symlink}} ->
        "[[#{ref}]] is a symlink in the vault; Canopy doesn't follow those"

      {:error, {:io, reason}} ->
        "could not write [[#{ref}]]: #{inspect(reason)}"

      other ->
        _ = ctx
        "could not write [[#{ref}]]: #{inspect(other)}"
    end
  end

  defp changed_by(note) do
    case note.updated_by do
      :outside -> "edited outside Canopy"
      who -> "by #{by(who)}"
    end
  end
end
