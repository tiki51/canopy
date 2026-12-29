defmodule Canopy.Vault.Prompt do
  @moduledoc """
  Memory in prompts.

    * `blocks/2`: the memory blocks of the system prompt, one per scope
      (mine, the repository's, the team's): the pinned notes in full, then an
      index of the rest. Rendered once per session and stored with it
      (`Canopy.AgentSessions.put_memory_prompt/2`), because one changed byte
      in the system text costs the whole conversation's prompt cache. The
      render is deterministic: no clock, no relative times, sorted.
    * `changed/3`: the wake prompt's note of what others wrote since the
      session last looked, so a long-lived session hears about it.
    * `recall/4`: notes that look relevant to what woke the agent.
  """

  import Ecto.Query, warn: false

  alias Canopy.Repo
  alias Canopy.Vault
  alias Canopy.Vault.{Indexer, Note}

  @pinned_chars 1_500
  @index_chars 2_000
  @degrade_chars 1_400
  @delta_chars 600
  @recall_chars 800
  @recall_memory 3

  @doc """
  The stored blocks for an agent's session: `%{"memory" => mine + team,
  "notes" => the repository's}`.
  """
  def blocks(agent, repository) do
    # unthrottled: an edit made outside Canopy just before the session starts
    # belongs in the snapshot, since the delta only covers what comes after it
    if is_binary(Map.get(agent, :id)),
      do: Indexer.sweep(Vault.dir(), scopes(agent, repository), force: true)

    mine =
      case Map.get(agent, :id) do
        id when is_binary(id) -> block({:agent, id}, "mine", "Your memory")
        _ -> "Your memory (mine) is empty so far."
      end

    team = block(:team, "team", "Team memory")

    repo =
      case repository do
        %{id: id} when is_binary(id) -> block({:repo, id}, "repo", "This repository's memory")
        _ -> ""
      end

    %{"memory" => mine <> "\n\n" <> team, "notes" => repo}
  end

  @doc "One scope's block, rendered from the index (no file reads)."
  def block(scope, label, heading) do
    {kind, owner} = Note.columns(scope)

    notes =
      from(n in Note,
        where:
          n.scope_kind == ^kind and n.owner_id == ^owner and is_nil(n.superseded_by) and
            not is_nil(n.slug) and
            not fragment("EXISTS (SELECT 1 FROM json_each(?) WHERE value = 'archive')", n.tags),
        order_by: [asc: n.slug, asc: n.relpath]
      )
      |> Repo.all()

    case notes do
      [] ->
        "#{heading} (#{label}) is empty so far."

      notes ->
        {pinned, rest} = Enum.split_with(notes, & &1.pinned)

        header =
          "#{heading} (#{label}), as of this session's start: #{count(length(notes))}. Search with canopy_memory_search; open one with canopy_memory_get; write with canopy_memory_note_write (scope \"#{label}\"). Notes written since then aren't listed here, so search before deciding a note doesn't exist."

        [header, pinned_section(pinned), index_section(rest, pinned)]
        |> Enum.reject(&(&1 == ""))
        |> Enum.join("\n")
    end
  end

  defp count(1), do: "1 note"
  defp count(n), do: "#{n} notes"

  defp pinned_section([]), do: ""

  defp pinned_section(pinned) do
    {lines, _} =
      Enum.map_reduce(pinned, @pinned_chars, fn note, left ->
        body = String.trim(note.pinned_body || "")

        body =
          if String.length(body) > left,
            do: String.slice(body, 0, max(left, 0)) <> "…",
            else: body

        text =
          "- [[#{link_name(note)}]] #{note.title}" <>
            if(body == "", do: "", else: "\n" <> indent(body))

        {text, left - String.length(body)}
      end)

    "Pinned\n" <> Enum.join(lines, "\n")
  end

  defp indent(text), do: text |> String.split("\n") |> Enum.map_join("\n", &("  " <> &1))

  defp index_section([], _pinned), do: ""

  defp index_section(notes, _pinned) do
    lines = Enum.map(notes, &("- " <> line(&1)))
    full = Enum.join(lines, "\n")

    if String.length(full) <= @index_chars do
      "Index\n" <> full
    else
      "Index (the most linked; search for the rest)\n" <> degraded(notes)
    end
  end

  # Over budget: the most linked notes, then one line per tag, then a count.
  defp degraded(notes) do
    ranked = Enum.sort_by(notes, &{-&1.link_count, &1.slug, &1.relpath})

    {kept, _} =
      Enum.reduce_while(ranked, {[], 0}, fn note, {acc, used} ->
        text = "- " <> line(note)

        if used + String.length(text) + 1 > @degrade_chars,
          do: {:halt, {acc, used}},
          else: {:cont, {[{note, text} | acc], used + String.length(text) + 1}}
      end)

    kept = Enum.reverse(kept)
    kept_ids = MapSet.new(kept, fn {n, _} -> n.id end)
    left = Enum.reject(notes, &MapSet.member?(kept_ids, &1.id))

    used = kept |> Enum.map(&(String.length(elem(&1, 1)) + 1)) |> Enum.sum()

    tags =
      left
      |> Enum.flat_map(& &1.tags)
      |> Enum.frequencies()
      |> Enum.sort_by(fn {tag, n} -> {-n, tag} end)

    {tag_lines, shown} =
      Enum.reduce_while(tags, {[], used}, fn {tag, n}, {acc, used} ->
        text = "##{tag} (#{n})"

        if used + String.length(text) + 2 > @index_chars - 60,
          do: {:halt, {acc, used}},
          else: {:cont, {[text | acc], used + String.length(text) + 2}}
      end)

    _ = shown

    [
      Enum.map_join(kept, "\n", &elem(&1, 1)),
      if(tag_lines != [], do: "Tags of the rest: " <> Enum.join(Enum.reverse(tag_lines), ", ")),
      "…and #{length(left)} more: canopy_memory_search"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp line(%Note{} = note) do
    name = link_name(note)

    case String.trim(note.description || "") do
      "" -> "[[#{name}]] #{note.title}"
      desc -> "[[#{name}]] #{desc}"
    end
  end

  defp link_name(%Note{relpath: relpath, slug: slug}) do
    stem = relpath |> Path.basename() |> Path.rootname()
    if Canopy.Vault.Slug.normalize(stem) == slug, do: stem, else: slug
  end

  # -- The delta in a wake ---------------------------------------------------------

  @doc """
  Notes in the agent's scopes that someone else created or changed after
  `since`, newest first, at most #{@delta_chars} characters; `""` when none.
  Returns `{text, ids}`.
  """
  def changed(agent, repository, since) do
    scopes = scopes(agent, repository)
    Indexer.sweep(Vault.dir(), scopes)
    me = "agent:" <> agent.id

    notes =
      from(n in Note,
        where: ^scope_filter(scopes),
        # indexed_at, not updated_at: an outside edit's updated_at is the file's
        # mtime, which can be older than the session's last look
        where:
          n.indexed_at > ^since and not is_nil(n.slug) and
            (is_nil(n.stored_updated_by) or n.stored_updated_by != ^me),
        order_by: [desc: n.indexed_at, asc: n.relpath],
        limit: 50
      )
      |> Repo.all()
      |> Enum.map(&Note.hydrate(&1, Vault.dir()))

    case notes do
      [] ->
        {"", []}

      notes ->
        head = "Notes new or changed since your last turn (canopy_memory_get to open):"

        {lines, shown} =
          Enum.reduce_while(notes, {[], String.length(head)}, fn note, {acc, used} ->
            text = delta_line(note, agent)

            if used + String.length(text) + 1 > @delta_chars - 40 and acc != [],
              do: {:halt, {acc, used}},
              else: {:cont, {[{note, text} | acc], used + String.length(text) + 1}}
          end)

        _ = shown
        lines = Enum.reverse(lines)
        more = length(notes) - length(lines)
        tail = if more > 0, do: ["…and #{more} more: canopy_memory_search"], else: []
        text = Enum.join([head | Enum.map(lines, &elem(&1, 1))] ++ tail, "\n")
        {text, Enum.map(lines, &elem(&1, 0).id)}
    end
  end

  defp delta_line(note, agent) do
    link = Vault.link_text({:agent, agent.id}, note)

    marks =
      [scope_label(note.scope), if(note.pinned, do: "pinned, changed")] |> Enum.reject(&is_nil/1)

    desc = note.description |> to_string() |> Canopy.Vault.File.truncate(90)
    "- [[#{link}]] (#{Enum.join(marks, ", ")}) #{desc} · #{by(note.updated_by)}"
  end

  defp scope_label({:agent, _}), do: "mine"
  defp scope_label({:repo, _}), do: "repo"
  defp scope_label(:team), do: "team"

  defp by({:agent, id}) do
    case Canopy.Agents.get(id) do
      %{name: name} -> "by @" <> name
      nil -> "by an agent"
    end
  end

  defp by(:user), do: "by the user"
  defp by(_), do: "outside Canopy"

  # -- Recall ---------------------------------------------------------------------

  @doc """
  Notes that look relevant to `text` (what woke the agent): top 3 by bm25
  under the threshold, skipping pinned notes, `exclude:` ids (the delta's),
  and notes recalled in this session's last #{@recall_memory} wakes;
  at most #{@recall_chars} characters, or `""`.
  """
  def recall(agent, repository, text, opts \\ []) do
    if Canopy.Settings.get().memory_recall == false or String.trim(to_string(text)) == "" do
      ""
    else
      do_recall(agent, repository, text, opts)
    end
  end

  defp do_recall(agent, repository, text, opts) do
    session_id = Keyword.get(opts, :session_id)
    recent = recent(session_id)
    exclude = Keyword.get(opts, :exclude, []) ++ recent

    threshold =
      Keyword.get_lazy(opts, :threshold, fn ->
        Application.get_env(:canopy, :vault_recall_threshold, -2.0)
      end)

    hits =
      text
      |> String.slice(0, 1_000)
      |> Vault.search(
        scopes: scopes(agent, repository),
        any: true,
        limit: 8,
        exclude: exclude,
        marks: {"", ""}
      )
      |> Map.fetch!(:results)
      |> Enum.filter(&(&1.rank <= threshold and not &1.note.pinned))
      |> Enum.take(3)

    case hits do
      [] ->
        ""

      hits ->
        remember(session_id, Enum.map(hits, & &1.note.id))
        head = "Possibly relevant notes (canopy_memory_get to open):"

        lines =
          Enum.map(hits, fn %{note: note, snippet: snippet} ->
            link = Vault.link_text({:agent, agent.id}, note)

            snippet =
              snippet
              |> String.replace(~r/\s+/, " ")
              |> String.trim()
              |> Canopy.Vault.File.truncate(140)

            "- [[#{link}]] #{note.title} — \"#{snippet}\""
          end)

        Enum.join([head | lines], "\n") |> String.slice(0, @recall_chars)
    end
  end

  defp recent(nil), do: []

  defp recent(session_id) do
    if :ets.whereis(:vault_recalls) == :undefined do
      []
    else
      case :ets.lookup(:vault_recalls, session_id) do
        [{_, wakes}] -> List.flatten(wakes)
        [] -> []
      end
    end
  end

  defp remember(nil, _ids), do: :ok

  defp remember(session_id, ids) do
    if :ets.whereis(:vault_recalls) != :undefined do
      wakes = [ids | recent_wakes(session_id)] |> Enum.take(@recall_memory)
      :ets.insert(:vault_recalls, {session_id, wakes})
    end

    :ok
  end

  defp recent_wakes(session_id) do
    case :ets.lookup(:vault_recalls, session_id) do
      [{_, wakes}] -> wakes
      [] -> []
    end
  end

  defp scopes(agent, repository) do
    repo = with %{id: id} when is_binary(id) <- repository, do: [{:repo, id}]
    [{:agent, agent.id}] ++ List.wrap(repo) ++ [:team]
  end

  defp scope_filter(scopes) do
    Enum.reduce(scopes, dynamic(false), fn scope, acc ->
      {kind, owner} = Note.columns(scope)
      dynamic([n], ^acc or (n.scope_kind == ^kind and n.owner_id == ^owner))
    end)
  end
end
