defmodule Canopy.MCP.Tools.MemoryNoteWrite do
  @moduledoc """
  Write a note in the memory vault: append to the note a fact belongs in,
  create one with a title and a one-line description, replace one you read
  with canopy_memory_get, or delete one. Scope "mine" (default) for what
  only you need, "repo" for what every agent in this repository needs,
  "team" for every agent anywhere.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.MCP.Tool
  alias Canopy.Vault
  alias Canopy.Vault.{Slug, Tools}

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()

    field :note, :string,
      description:
        "The note's name (e2e-gotchas), or path form (team/x). A new note gets this name."

    field :text, :string,
      description: "Markdown to append, or the note's whole new text when mode is replace."

    field :mode, :string,
      description:
        "\"append\" (default; creates the note if there's none), \"create\", \"replace\" or \"delete\"."

    field :title, :string, description: "The note's title."

    field :description, :string,
      description: "One line, shown in the prompt index (about 150 characters)."

    field :tags, :string, description: "Comma-separated tags."

    field :pinned, :boolean,
      description: "Pinned notes ride in full in every prompt (1,500 characters per scope)."

    field :superseded_by, :string,
      description: "The note that replaces this one; hides it from the index."

    field :rev, :string,
      description: "For replace and delete: the rev you read (defaults to your last read)."

    field :scope, :string, description: "\"mine\" (default), \"repo\" or \"team\"."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      if Vault.enabled?(), do: write(ctx, params, "mine"), else: {:error, Tools.off()}
    end)
  end

  @doc false
  # also canopy_memory_write and canopy_notes_write while the vault is on
  def write(ctx, params, default_scope) do
    mode = Tool.blank_to_nil(Map.get(params, :mode)) || "append"
    note = Tool.blank_to_nil(Map.get(params, :note))
    text = Map.get(params, :text)

    with {:mode, mode} when mode in ~w(append create replace delete) <- {:mode, mode},
         {:ok, [scope]} <-
           Tools.scopes(ctx, Tool.blank_to_nil(Map.get(params, :scope)), default_scope) do
      if note,
        do: named(ctx, scope, note, String.to_existing_atom(mode), text, params),
        else: legacy(ctx, scope, mode, text)
    else
      {:mode, _} -> {:error, "mode must be append, create, replace or delete"}
      {:ok, _many} -> {:error, "write to one scope: mine, repo or team"}
      {:error, reason} -> {:error, reason}
    end
  end

  # -- A named note ---------------------------------------------------------------

  defp named(ctx, scope, ref, mode, text, params) do
    ref = ref |> String.trim() |> String.trim_leading("[[") |> String.trim_trailing("]]")

    with {:ok, scope, slug} <- Tools.locate(ctx, ref, [scope]),
         :ok <- writable(ctx, scope) do
      existing = Vault.find(scope, slug)
      mode = if mode == :append and is_nil(existing), do: :create, else: mode
      attrs = attrs(params, text, mode, ref, existing)

      with {:ok, opts} <- rev_opts(ctx, mode, existing, params, slug) do
        opts = [mode: mode, author: {:agent, ctx.agent.id}, ctx: ctx] ++ opts

        case Vault.write(scope, slug, attrs, opts) do
          {:ok, result} -> {:ok, done(ctx, mode, result)}
          error -> {:error, Tools.write_error(ctx, slug, error)}
        end
      end
    end
  end

  defp writable(ctx, scope) do
    case Vault.authorize(ctx, scope, :write) do
      :ok ->
        :ok

      {:error, :forbidden} ->
        {:error,
         "that is not your note: you write your own notes, this repository's and the team's"}
    end
  end

  defp attrs(params, text, mode, ref, existing) do
    given =
      [:title, :description, :superseded_by]
      |> Enum.flat_map(fn key ->
        case Map.fetch(params, key) do
          {:ok, value} when is_binary(value) -> [{key, value}]
          _ -> []
        end
      end)
      |> Map.new()

    given =
      if is_binary(Map.get(params, :tags)), do: Map.put(given, :tags, params.tags), else: given

    given =
      if is_boolean(Map.get(params, :pinned)),
        do: Map.put(given, :pinned, params.pinned),
        else: given

    given = if is_binary(text) and mode != :delete, do: Map.put(given, :body, text), else: given

    if mode == :create and is_nil(existing) and not Map.has_key?(given, :title),
      do: Map.put(given, :title, title_from(ref, text)),
      else: given
  end

  defp title_from(ref, text) do
    heading = text && Regex.run(~r/^#+\s+(.+)$/m, text)

    case heading do
      [_, title] ->
        String.trim(title)

      _ ->
        ref |> String.split("/") |> List.last() |> String.replace("-", " ") |> String.capitalize()
    end
  end

  defp rev_opts(ctx, mode, existing, params, slug) when mode in [:replace, :delete] do
    case Tool.blank_to_nil(Map.get(params, :rev)) ||
           (existing && Tools.last_read(ctx, existing.id)) do
      nil ->
        if existing,
          do: {:error, "get [[#{slug}]] first (canopy_memory_get), then write"},
          else: {:error, "no note [[#{slug}]]"}

      rev ->
        {:ok, [base_rev: rev]}
    end
  end

  defp rev_opts(_ctx, _mode, _existing, _params, _slug), do: {:ok, []}

  defp done(ctx, :delete, %{note: note}),
    do: "deleted #{Tools.link(ctx, note)}: the file moved to .trash/ in the vault."

  defp done(ctx, mode, %{note: note, similar: similar, dangling: dangling}) do
    verb = %{create: "created", append: "appended to", replace: "replaced"}[mode]
    Tools.remember_read(ctx, note)

    [
      "#{verb} #{Tools.link(ctx, note)} (#{Tools.label(ctx, note.scope)}, #{Canopy.Documents.size_label(note.bytes)}, rev #{note.rev}).",
      similar != [] &&
        "Similar notes exist: " <>
          Enum.map_join(similar, ", ", &"#{Tools.link(ctx, &1)} #{&1.description}") <>
          ". Append there instead?",
      dangling != [] &&
        "Links to notes that don't exist yet: " <>
          Enum.map_join(dangling, ", ", &"[[#{&1}]]") <> "."
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join("\n")
  end

  # -- The old habit: no note named -------------------------------------------------

  defp legacy(_ctx, _scope, mode, _text) when mode in ~w(replace delete) do
    {:error,
     "memory is notes now, so there's no whole memory to #{mode}. Name the note: canopy_memory_get it, then canopy_memory_note_write with note, mode \"#{mode}\" (canopy_memory_search finds it)."}
  end

  defp legacy(ctx, scope, _mode, text) do
    text = to_string(text) |> String.trim()

    if text == "" do
      {:error, "text is empty"}
    else
      line = first_line(text)
      words = line |> String.split(~r/\s+/, trim: true) |> Enum.take(6) |> Enum.join(" ")
      base = Slug.normalize(words) || "note"
      title = line |> Canopy.Vault.File.truncate(80)

      case same_note(scope, base, text) do
        nil -> legacy_create(ctx, scope, base, title, text)
        slug -> {:ok, "Already noted in [[#{slug}]]; nothing written. Name the note next time."}
      end
    end
  end

  # The note an earlier call with this same text made (`base`, `base-2`, …),
  # so repeating the old habit doesn't pile up copies.
  defp same_note(scope, base, text) do
    Stream.concat([base], Stream.map(2..20, &"#{base}-#{&1}"))
    |> Stream.take_while(&(Vault.find(scope, &1) != nil))
    |> Enum.find(fn slug ->
      case Vault.get(scope, slug) do
        {:ok, %{note: %{body: body}}} when is_binary(body) -> String.trim(body) == text
        _ -> false
      end
    end)
  end

  defp legacy_create(ctx, scope, base, title, text) do
    slug = Slug.unique(base, &(Vault.find(scope, &1) != nil))

    case Vault.write(scope, slug, %{title: title, body: text},
           mode: :create,
           author: {:agent, ctx.agent.id},
           ctx: ctx
         ) do
      {:ok, result} ->
        {:ok,
         done(ctx, :create, result) <>
           "\nMemory is a set of notes now: next time write with canopy_memory_note_write and name the note (note: \"#{slug}\") to add to it, or a new name for a new topic."}

      error ->
        {:error, Tools.write_error(ctx, slug, error)}
    end
  end

  defp first_line(text) do
    text
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.find("", &(&1 != "" and not Regex.match?(~r/\A#+\s*\d{4}-\d{2}-\d{2}\s*\z/, &1)))
    |> String.replace(~r/\A[#>*+-]+\s*/, "")
  end
end
