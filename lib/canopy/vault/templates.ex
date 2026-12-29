defmodule Canopy.Vault.Templates do
  @moduledoc """
  An agent's notes in agent templates. The memory section is text after the
  template's memory marker:

    * **Exported** as one block per note, each a `<!-- canopy:note <slug> -->`
      line and then the note file as it is on disk (frontmatter and body), so
      the slug, title, description, tags, pin and `[[links]]` all come back.
    * **Imported** from that form, or from an older template's Markdown,
      which `Canopy.Vault.Migrate.split/1` turns into notes.

  A structured note's title and description are kept only when its file set
  them, so an imported note goes on deriving them from its body.
  """

  alias Canopy.Vault
  alias Canopy.Vault.{File, Indexer, Migrate, Slug, Write}

  @max_notes 500
  @note_line ~r/^<!-- canopy:note ([^\s>]+) -->[ \t]*$/m

  @doc "The most notes one template may carry."
  def max_notes, do: @max_notes

  @doc "A template's memory text as notes."
  def notes(nil), do: nil

  def notes(text) when is_binary(text) do
    if Regex.match?(@note_line, text), do: structured(text), else: Migrate.split(text)
  end

  def notes(list) when is_list(list), do: list

  defp structured(text) do
    @note_line
    |> Regex.split(text, include_captures: true)
    |> Enum.drop(1)
    |> Enum.chunk_every(2)
    |> Enum.flat_map(fn
      [line, bytes] ->
        [_, name] = Regex.run(@note_line, line)
        slug = Slug.normalize(name) || "note"
        parsed = File.parse(String.trim(bytes) <> "\n", slug <> ".md")
        fields = parsed.fields

        [
          %{
            slug: slug,
            title: if(Map.has_key?(fields, "title"), do: parsed.title),
            description: if(Map.has_key?(fields, "description"), do: parsed.description),
            tags: parsed.tags,
            pinned: parsed.pinned,
            superseded_by: parsed.superseded_by,
            body: parsed.body
          }
        ]

      _ ->
        []
    end)
  end

  @doc "Why a template's notes can't be imported, as error lines."
  def errors(nil), do: []

  def errors(notes) when is_list(notes) do
    too_many =
      if length(notes) > @max_notes,
        do: ["the memory has more than #{@max_notes} notes"],
        else: []

    too_big =
      notes
      |> Enum.filter(&(byte_size(&1.body) > Write.max_body()))
      |> Enum.map(&"the note #{&1.slug} is over #{div(Write.max_body(), 1024)} KB")

    too_many ++ too_big
  end

  @doc "The agent's notes as a template's memory section, or nil when it has none."
  def export(agent_id) do
    scope = {:agent, agent_id}

    case Vault.list([scope], sort: :slug, limit: @max_notes, include_superseded: true) do
      %{notes: []} ->
        nil

      %{notes: notes} ->
        notes
        |> Enum.filter(& &1.slug)
        |> Enum.flat_map(fn note ->
          case Indexer.read(Path.join(Vault.dir(), note.relpath)) do
            {:ok, bytes} -> ["<!-- canopy:note #{note.slug} -->\n" <> String.trim(bytes)]
            :error -> []
          end
        end)
        |> Enum.join("\n\n")
    end
  end

  @doc "True when the agent already has exactly these notes (by slug and text)."
  def same?(_agent_id, nil), do: true

  def same?(agent_id, notes) do
    current =
      Vault.list([{:agent, agent_id}], limit: @max_notes, include_superseded: true).notes
      |> Enum.flat_map(fn note ->
        case Vault.get({:agent, agent_id}, note.slug) do
          {:ok, %{note: %{body: body}}} -> [{note.slug, String.trim(body)}]
          _ -> []
        end
      end)
      |> MapSet.new()

    MapSet.new(notes, &{&1.slug, String.trim(&1.body)}) == current
  end

  @doc """
  Writes a template's notes for an agent: `:import` and `:append` add them
  (a taken name gets `-2`), `:replace` first moves the agent's notes to the
  vault's `.trash/`. Returns `%{written: n, failed: [{slug, reason}]}`.
  """
  def import(_agent_id, nil, _mode), do: %{written: 0, failed: []}

  def import(_agent_id, _notes, mode) when mode not in [:import, :replace, :append],
    do: %{written: 0, failed: []}

  def import(agent_id, notes, mode) do
    scope = {:agent, agent_id}
    dir = Vault.dir()

    Canopy.Vault.Mutex.run(dir, fn ->
      if mode == :replace do
        for note <- Vault.list([scope], limit: @max_notes, include_superseded: true).notes do
          Vault.write(scope, note.slug, %{}, mode: :delete, base_rev: note.rev, author: :user)
        end
      end

      results =
        Enum.map(notes, fn note ->
          slug = Slug.unique(note.slug, &(Vault.find(scope, &1) != nil))

          attrs =
            %{
              title: note.title,
              description: note.description,
              tags: Map.get(note, :tags, []),
              pinned: Map.get(note, :pinned, false),
              superseded_by: Map.get(note, :superseded_by),
              body: note.body
            }
            |> Map.reject(fn {key, value} -> key in [:title, :description] and is_nil(value) end)

          case Vault.write(scope, slug, attrs, mode: :create, author: :user) do
            {:ok, _} -> :ok
            error -> {slug, reason(error)}
          end
        end)

      failed = Enum.reject(results, &(&1 == :ok))
      %{written: length(results) - length(failed), failed: failed}
    end)
  end

  defp reason({:error, :pin_budget, _}), do: "over the pinned budget"
  defp reason({:error, :too_large, _}), do: "too large"
  defp reason({:error, :read_only}), do: "the vault is read-only here"
  defp reason({:error, :invalid_slug}), do: "not a note name"
  defp reason({:error, {:io, reason}}), do: "couldn't be written (#{reason})"
  defp reason(other), do: inspect(other)
end
