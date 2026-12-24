defmodule Canopy.Assistant do
  @moduledoc """
  The personal assistant (PA): one agent row with `kind: "assistant"` that
  the user talks to in a floating chat window, and that can answer for the
  user in channels where they turned it on (`Canopy.Channels.set_pa_mode/2`).

  Each chat ("session") is a channel with `kind: "pa"`, owned by the PA and
  with the PA as its only member, so turns, the timeline, costs, search and
  unread all work as in any channel. Sessions are left out of the sidebar,
  the home redirect, unread and attention.

  PubSub topic `"assistant"` (`subscribe/0`):

    * `{:assistant, :sessions_changed}`: a session was created, renamed, got
      a message, or its waiting state changed
    * `{:assistant, {:status, :working | :idle, channel_id}}`: an assistant
      turn started or ended (in a session, or a decision turn in a channel)
    * `{:assistant, {:decision, decision}}`: a decision was recorded
    * `{:assistant, :held_changed}`: the held count may have dropped with no
      new decision (see `Canopy.Assistant.Decisions`)
  """

  import Ecto.Query

  alias Canopy.Agents
  alias Canopy.Agents.Agent
  alias Canopy.Assistant.{Confirmation, Confirmations, Decisions, Screen, Working}
  alias Canopy.Channels
  alias Canopy.Channels.Channel
  alias Canopy.Messages.Message
  alias Canopy.Repo

  @topic "assistant"
  @names ~w(pa assistant pa-2 pa-3)
  @prompt_path Application.app_dir(:canopy, "priv/templates/assistant/pa.md")
  @external_resource @prompt_path
  @prompt File.read!(@prompt_path) |> String.trim()

  # a pending confirm card older than this counts as expired everywhere
  @expiry_hours 24

  @doc "Hours after which a pending card stops counting (waiting, held)."
  def expiry_hours, do: @expiry_hours

  @doc "The cutoff for `expiry_hours/0`, as of now."
  def fresh_since, do: DateTime.add(DateTime.utc_now(), -@expiry_hours, :hour)

  # -- The agent -----------------------------------------------------------------

  @doc "The PA's role prompt as shipped."
  def default_prompt, do: @prompt

  @doc """
  The personal assistant, created on first use: `@pa` (or `@assistant`, then
  `@pa-2`, when the name is taken), on Claude Code with `sonnet`. Inside an
  immediate transaction, and the partial unique index `agents_one_assistant`
  settles any race.
  """
  def agent do
    case get() do
      %Agent{} = agent -> agent
      nil -> create()
    end
  end

  @doc "The PA if it exists; never creates it."
  def get, do: Repo.one(from a in Agent, where: a.kind == "assistant", limit: 1)

  @doc "The PA's id if it exists; never creates it."
  def id, do: Repo.one(from a in Agent, where: a.kind == "assistant", select: a.id, limit: 1)

  defp create do
    result =
      Repo.transaction(
        fn ->
          case get() do
            %Agent{} = agent -> {:existing, agent}
            nil -> {:created, insert(@names)}
          end
        end,
        mode: :immediate
      )

    case result do
      {:ok, {:created, agent}} ->
        Agents.broadcast_changed()
        agent

      {:ok, {:existing, agent}} ->
        agent

      {:error, _} ->
        get() || raise "could not create the personal assistant"
    end
  rescue
    Ecto.ConstraintError -> get() || reraise_create()
  end

  defp reraise_create, do: raise("could not create the personal assistant")

  defp insert([name | rest]) do
    changeset =
      %Agent{}
      |> Agent.changeset(%{
        name: name,
        display_name: "PA",
        role: "Personal assistant",
        system_prompt: @prompt,
        engine: "claude_code",
        model_id: "sonnet",
        permission_mode: "default",
        color: "#16a34a"
      })
      |> Ecto.Changeset.put_change(:kind, "assistant")

    case Repo.insert(changeset) do
      {:ok, agent} ->
        agent

      {:error, %Ecto.Changeset{errors: errors}} = error ->
        if Keyword.has_key?(errors, :name) and rest != [],
          do: insert(rest),
          else: Repo.rollback(error)
    end
  end

  # -- Sessions --------------------------------------------------------------------

  @doc """
  Starts a new chat: a `kind: "pa"` channel owned by the PA, in
  `repository_id:` (default: the first repository). `{:error,
  :no_repository}` when there is no repository at all.
  """
  def create_session(opts \\ []) do
    case repository_id(opts[:repository_id]) do
      nil ->
        {:error, :no_repository}

      repository_id ->
        pa = agent()
        suffix = Base.encode32(:crypto.strong_rand_bytes(5), case: :lower, padding: false)

        with {:ok, channel} <-
               Channels.create(%{
                 repository_id: repository_id,
                 name: "pa-" <> suffix,
                 kind: "pa",
                 owner_agent_id: pa.id,
                 by: pa.id,
                 task_title: "Assistant chat"
               }) do
          broadcast(:sessions_changed)
          {:ok, channel}
        end
    end
  end

  defp repository_id(id) when is_binary(id) and id != "" do
    if Repo.exists?(from r in Canopy.Repositories.Repository, where: r.id == ^id),
      do: id,
      else: repository_id(nil)
  end

  defp repository_id(_),
    do:
      Repo.one(
        from r in Canopy.Repositories.Repository,
          order_by: [asc: r.name, asc: r.id],
          select: r.id,
          limit: 1
      )

  @doc "A session by id (`kind: \"pa\"` only), or nil."
  def get_session(id) when is_binary(id) do
    case Channels.get(id) do
      %Channel{kind: "pa"} = channel -> channel
      _ -> nil
    end
  end

  def get_session(_), do: nil

  @doc """
  The sessions with any message, newest first, as `%{id, title, last_line,
  updated_at, waiting?}`. `title` is the session's topic, else its first user
  message cut to 60 characters; `last_line` the last message's first line;
  `waiting?` a pending confirm card less than #{@expiry_hours} h old.

  Options: `search:` (matches the title or any message text), `limit:`.
  """
  def list_sessions(opts \\ []) do
    latest =
      from(m in Message,
        join: c in Channel,
        on: c.id == m.channel_id and c.kind == "pa",
        group_by: m.channel_id,
        select: {m.channel_id, max(m.inserted_at)}
      )
      |> Repo.all()

    latest =
      case opts[:search] do
        text when is_binary(text) and text != "" ->
          ids = search_ids(text, Enum.map(latest, &elem(&1, 0)))
          Enum.filter(latest, fn {id, _} -> MapSet.member?(ids, id) end)

        _ ->
          latest
      end

    latest =
      latest
      |> Enum.sort_by(fn {_id, at} -> at end, {:desc, DateTime})
      |> then(fn list -> if n = opts[:limit], do: Enum.take(list, n), else: list end)

    ids = Enum.map(latest, &elem(&1, 0))
    channels = Repo.all(from c in Channel, where: c.id in ^ids) |> Map.new(&{&1.id, &1})
    waiting = waiting_ids(ids)

    for {id, at} <- latest, channel = channels[id] do
      %{
        id: id,
        title: title(channel),
        last_line: last_line(id),
        updated_at: at,
        waiting?: MapSet.member?(waiting, id)
      }
    end
  end

  defp search_ids(text, ids) do
    needle = "%" <> String.downcase(text) <> "%"

    titled =
      Repo.all(
        from c in Channel,
          where: c.id in ^ids and like(fragment("lower(?)", c.topic), ^needle),
          select: c.id
      )

    found =
      text
      |> Canopy.Search.search(
        channel_ids: ids,
        channel_kinds: ["pa"],
        sources: ["message"],
        include_archived: true,
        limit: 200,
        prefix_last: true
      )
      |> Map.fetch!(:results)
      |> Enum.map(& &1.channel.id)

    MapSet.new(titled ++ found)
  end

  defp title(%Channel{topic: topic}) when is_binary(topic) and topic != "", do: topic

  defp title(%Channel{id: id}) do
    body =
      Repo.one(
        from m in Message,
          where: m.channel_id == ^id and not is_nil(m.user_id),
          order_by: [asc: m.inserted_at, asc: m.id],
          select: m.body,
          limit: 1
      )

    case body do
      nil -> "New chat"
      body -> body |> first_line() |> cut(60)
    end
  end

  defp last_line(id) do
    from(m in Message,
      where: m.channel_id == ^id and m.kind != "system",
      order_by: [desc: m.inserted_at, desc: m.id],
      select: m.body,
      limit: 1
    )
    |> Repo.one()
    |> first_line()
  end

  defp first_line(nil), do: ""

  defp first_line(text),
    do: text |> String.trim() |> String.split("\n", parts: 2) |> hd() |> String.trim()

  defp cut(text, n) do
    if String.length(text) > n, do: String.slice(text, 0, n - 1) <> "…", else: text
  end

  defp waiting_ids([]), do: MapSet.new()

  defp waiting_ids(ids) do
    since = fresh_since()

    Repo.all(
      from c in Confirmation,
        where: c.session_id in ^ids and c.status == "pending" and c.inserted_at > ^since,
        distinct: true,
        select: c.session_id
    )
    |> MapSet.new()
  end

  @doc """
  Sends the user's message to a session, with the screen they were on
  (`Canopy.Assistant.Screen.normalize/1`; nil sends none). Returns `{:ok,
  message}`, or:

    * `{:error, :not_found}`: no session with that id (a reset deleted it,
      or a stale id); start a new one
    * `{:error, text}`: ready to show, from `Canopy.Runtime.post_user_message/3`
      (the session is archived, or Canopy is resetting)

  A spend limit or the chatter brake is not an error: the message posts and
  the session shows the usual hold notice.
  """
  def send_message(session_id, body, opts \\ []) do
    case get_session(session_id) do
      nil ->
        {:error, :not_found}

      _session ->
        screen = Screen.normalize(opts[:screen])

        case Canopy.Runtime.post_user_message(session_id, body, screen: screen) do
          {:ok, %Message{} = message} ->
            broadcast(:sessions_changed)
            {:ok, message}

          {:ok, other} ->
            broadcast(:sessions_changed)
            {:ok, other}

          {:error, %Ecto.Changeset{} = changeset} ->
            {:error, changeset_error(changeset)}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  defp changeset_error(changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {message, _} -> message end)
    |> Enum.map_join("; ", fn {field, messages} -> "#{field} #{Enum.join(messages, ", ")}" end)
  end

  # -- Bubble ----------------------------------------------------------------------

  @doc """
  The bubble's state: `working` (an assistant turn runs anywhere), `unread`
  (unread PA messages across sessions), `held` (held decisions still waiting
  on the user; see `Canopy.Assistant.Decisions.held_count/0`).
  """
  def bubble do
    %{
      working: Working.any?(),
      unread: Canopy.Unread.assistant_count(Canopy.Users.local()),
      held: Decisions.held_count()
    }
  end

  # -- Confirm cards ---------------------------------------------------------------

  @doc "The user confirms a card. See `Canopy.Assistant.Confirmations.confirm/1`."
  defdelegate confirm(id), to: Confirmations

  @doc "The user cancels a card. See `Canopy.Assistant.Confirmations.cancel/1`."
  defdelegate cancel(id), to: Confirmations

  # -- PubSub ----------------------------------------------------------------------

  def subscribe, do: Phoenix.PubSub.subscribe(Canopy.PubSub, @topic)

  @doc false
  def broadcast(message),
    do: Phoenix.PubSub.broadcast(Canopy.PubSub, @topic, {:assistant, message})
end
