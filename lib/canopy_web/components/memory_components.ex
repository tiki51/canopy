defmodule CanopyWeb.MemoryComponents do
  @moduledoc """
  Pieces of the memory vault UI shared by `CanopyWeb.MemoryLive`, the agent
  page's Memory panel, Settings and the Search page: scope and author labels,
  a note's row, and a link chip for one note.

  A scope is `Canopy.Vault`'s: `{:agent, id}`, `{:repo, id}` or `:team`.
  Labels come from one `labels/0` map built per render, never from a lookup
  per row.
  """

  use CanopyWeb, :html

  alias Canopy.{Agents, Documents, Repositories, Schedules}
  alias CanopyWeb.MemoryLive

  @doc """
  `%{scope => label}` for every agent (`@name`) and repository (its name),
  plus `:team`.
  """
  def labels do
    agents = Map.new(Agents.list(), &{{:agent, &1.id}, "@" <> &1.name})
    repos = Map.new(Repositories.list(), &{{:repo, &1.id}, &1.name})

    agents |> Map.merge(repos) |> Map.put(:team, "team")
  end

  @doc "The scope's short label: `@backend`, `canopy`, `team`."
  def scope_label(:team, _labels), do: "team"
  def scope_label({:agent, _} = scope, labels), do: Map.get(labels, scope, "a removed agent")
  def scope_label({:repo, _} = scope, labels), do: Map.get(labels, scope, "a removed repository")
  def scope_label(_scope, _labels), do: ""

  @doc """
  Who changed a note: `@name`, the user's display name, or "outside Canopy"
  (Obsidian or an agent's shell; Canopy can't tell which).
  """
  def who({:agent, _} = author, labels, _user_name), do: Map.get(labels, author, "an agent")
  def who(:user, _labels, user_name), do: user_name
  def who(:outside, _labels, _user_name), do: "outside Canopy"
  def who(_author, _labels, _user_name), do: "someone"

  @doc "A note's size, as Settings and Files show sizes."
  def size(bytes) when is_integer(bytes), do: Documents.size_label(bytes)
  def size(_bytes), do: Documents.size_label(0)

  @doc "`214 notes · 1.2 MB`."
  def count_label(notes, bytes) do
    "#{notes} #{if notes == 1, do: "note", else: "notes"} · #{size(bytes)}"
  end

  @doc """
  One note in a list: title, scope, age and a pin. `patch` links within the
  memory page; `navigate` from elsewhere. A note whose frontmatter couldn't be
  read, or a duplicate (`slug: nil`), carries a "!" with the reason.
  """
  attr :note, :map, required: true
  attr :labels, :map, required: true
  attr :id, :string, required: true
  attr :current, :boolean, default: false
  attr :snippet, :any, default: nil, doc: "a search snippet (safe HTML)"
  attr :patch, :string, default: nil
  attr :navigate, :string, default: nil
  attr :scope?, :boolean, default: true, doc: "show the scope prefix"

  def note_row(assigns) do
    ~H"""
    <.link
      id={@id}
      patch={@patch}
      navigate={@navigate}
      aria-current={@current && "page"}
      class={[
        "flex flex-col gap-0.5 rounded-lg px-2.5 py-1.5 text-sm transition hover:bg-base-300/60",
        @current && "bg-base-300/70"
      ]}
    >
      <span class="flex min-w-0 items-center gap-1.5">
        <.icon
          :if={@note.pinned}
          name="hero-bookmark-solid"
          class="size-3.5 shrink-0 text-warning"
        />
        <span class="min-w-0 truncate font-medium">{@note.title}</span>
        <span
          :if={@note.frontmatter_error}
          class="badge badge-warning badge-xs shrink-0"
          title={@note.frontmatter_error}
          aria-label={@note.frontmatter_error}
        >
          !
        </span>
        <span
          :if={@note.superseded_by}
          class="badge badge-ghost badge-xs shrink-0"
          title={"Superseded by #{@note.superseded_by}"}
        >
          superseded
        </span>
        <time
          class="ml-auto shrink-0 text-[11px] text-base-content/50"
          datetime={@note.updated_at && DateTime.to_iso8601(@note.updated_at)}
        >
          {@note.updated_at && Schedules.relative(@note.updated_at)}
        </time>
      </span>
      <span :if={@scope?} class="truncate text-xs text-base-content/60">
        {scope_label(@note.scope, @labels)}
      </span>
      <span
        :if={@snippet}
        class="line-clamp-2 text-xs text-base-content/70 [&_mark]:rounded-sm [&_mark]:bg-warning/30 [&_mark]:px-0.5 [&_mark]:text-base-content"
      >
        {@snippet}
      </span>
    </.link>
    """
  end

  @doc """
  A note link (backlinks, Linked from, Similar): a chip like the `[[note]]`
  chips in messages; a link to a note that doesn't exist yet is dashed and
  offers to create it.
  """
  attr :link, :map, required: true, doc: "a `Canopy.Vault` link: scope, slug, title, exists?"
  attr :id, :string, default: nil

  def note_link(%{link: %{exists?: false}} = assigns) do
    ~H"""
    <.link
      id={@id}
      patch={MemoryLive.new_path(@link.slug)}
      class="rounded border border-dashed border-base-content/30 px-1 text-base-content/60 no-underline hover:text-base-content"
      title={"No note [[#{@link.slug}]] yet: create it"}
    >
      {@link.slug}
    </.link>
    """
  end

  def note_link(assigns) do
    ~H"""
    <.link
      id={@id}
      patch={MemoryLive.note_path(@link.scope, @link.slug)}
      class="note-chip rounded bg-info/10 px-1 font-medium text-info no-underline hover:bg-info/20"
    >
      {@link.title || @link.slug}
    </.link>
    """
  end
end
