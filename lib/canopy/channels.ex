defmodule Canopy.Channels do
  @moduledoc """
  Channels, their memberships, and ownership. `create/1` writes the channel, its
  task, and its memberships in one transaction.
  """

  import Ecto.Query, warn: false

  alias Canopy.Agents
  alias Canopy.Agents.Agent
  alias Canopy.Channels.{Channel, ChannelAgent, Section, Sections}
  alias Canopy.Repo
  alias Canopy.Tasks.Task
  alias Canopy.Teams
  alias Canopy.Timeline
  alias Ecto.Multi

  @preloads [:repository, :owner, :task, :section, agents: from(a in Agent, order_by: a.name)]

  def list_by_repository(repository_id) do
    Repo.all(
      from c in Channel,
        where: c.repository_id == ^repository_id,
        order_by: [asc: c.status, asc: c.name],
        preload: ^@preloads
    )
  end

  def list do
    Repo.all(from c in Channel, order_by: [asc: c.name], preload: ^@preloads)
  end

  def get!(id), do: Channel |> Repo.get!(id) |> Repo.preload(@preloads)

  def get(id), do: Channel |> Repo.get(id) |> Repo.preload(@preloads)

  @doc "Finds a channel by slug within a repository; a leading `#` is ignored."
  def get_by_name(repository_id, name) when is_binary(name) do
    name = name |> String.trim() |> String.trim_leading("#") |> String.downcase()

    Channel
    |> Repo.get_by(repository_id: repository_id, name: name)
    |> Repo.preload(@preloads)
  end

  @doc """
  Creates a channel with its task row and memberships.

  Accepted attrs: `:repository_id`, `:name`, `:topic`, `:owner_agent_id`,
  `:agent_ids` (members; the owner is always added), `:team_ids` (each adds
  its active members; with no owner given, the first team's lead owns the
  channel when active), `:task_title`, `:task_description`, `:brief` (with
  `:brief_by`, "user" or an agent id, default "user"). The task title
  defaults to the topic, then the name. A brief records the channel's one
  creation event, `brief_updated`, so its history starts here.

  The sidebar section, optionally: `:section` (a name, found in any case or
  created last through `Sections.find_or_create/2` in the same transaction,
  so a failed create leaves no section behind) or `:section_id` (a section of
  the same repository). A blank or nil `:section` means none. The returned
  channel's `section` is the resolved struct, whose `created?` says whether
  it is new. A bad section name comes back as an error on `:section` of the
  `%Channel{}` changeset, checked before anything is written.

  `:by` says who adds the members: "user", an agent id, or nil (the system).
  The personal assistant joins only when `by` is "user" or its own id, and
  owns only its own chats (`kind: "pa"`).
  """
  def create(attrs) when is_map(attrs) do
    attrs = Map.new(attrs, fn {k, v} -> {to_atom_key(k), v} end)
    by = attrs[:by]

    teams =
      attrs
      |> Map.get(:team_ids)
      |> List.wrap()
      |> Enum.map(&Teams.get/1)
      |> Enum.reject(&is_nil/1)

    team_member_ids =
      Enum.flat_map(teams, fn team -> Enum.map(Teams.active_members(team), & &1.id) end)

    owner_id = attrs[:owner_agent_id] || team_lead(teams, team_member_ids)
    attrs = Map.put(attrs, :owner_agent_id, owner_id)

    member_ids =
      (List.wrap(attrs[:agent_ids]) ++ team_member_ids ++ List.wrap(owner_id))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    changeset =
      attrs |> new_channel_changeset() |> check_section(attrs) |> check_assistant_owner()

    section_name = section_name(attrs)

    Multi.new()
    |> Multi.run(:section, fn _repo, _changes -> resolve_section(changeset, section_name) end)
    |> Multi.insert(:channel, fn %{section: section} ->
      if section,
        do: Ecto.Changeset.put_change(changeset, :section_id, section.id),
        else: changeset
    end)
    |> Multi.run(:brief_event, fn repo, %{channel: channel} -> creation_brief(repo, channel) end)
    |> Multi.insert(:task, fn %{channel: channel} ->
      Task.changeset(%Task{}, %{
        channel_id: channel.id,
        owner_agent_id: owner_id,
        title: attrs[:task_title] || attrs[:topic] || channel.name,
        description: attrs[:task_description]
      })
    end)
    |> Multi.run(:memberships, fn _repo, %{channel: channel} ->
      with {:ok, _} <- check_agents_exist(member_ids) do
        Enum.reduce_while(member_ids, {:ok, []}, fn agent_id, {:ok, acc} ->
          case insert_membership(channel.id, agent_id, by) do
            {:ok, membership} -> {:cont, {:ok, [membership | acc]}}
            {:error, changeset} -> {:halt, {:error, changeset}}
          end
        end)
      end
    end)
    |> Repo.transaction(mode: :immediate)
    |> case do
      {:ok, %{channel: channel, brief_event: event, section: section}} ->
        if event, do: Timeline.broadcast(event)
        notify()
        channel = get!(channel.id)
        {:ok, if(section, do: %{channel | section: section}, else: channel)}

      {:error, _step, changeset, _changes} ->
        {:error, changeset}
    end
  end

  defp section_name(attrs) do
    case attrs[:section] do
      name when is_binary(name) -> Section.normalize_name(name)
      _ -> nil
    end
  end

  # Only an assistant chat may be owned by the personal assistant.
  defp check_assistant_owner(changeset) do
    owner = Ecto.Changeset.get_field(changeset, :owner_agent_id)
    kind = Ecto.Changeset.get_field(changeset, :kind)

    if owner && kind != "pa" && Agents.assistant?(owner),
      do: Ecto.Changeset.add_error(changeset, :owner_agent_id, "can't be the personal assistant"),
      else: changeset
  end

  # Checks the section before the transaction, so a bad name is an error on
  # the channel's own changeset (beside any other) and nothing is written.
  defp check_section(changeset, attrs) do
    repository_id = Ecto.Changeset.get_field(changeset, :repository_id)

    cond do
      not is_nil(attrs[:section]) and not is_binary(attrs[:section]) ->
        Ecto.Changeset.add_error(changeset, :section, "must be a name")

      section_name(attrs) ->
        case Sections.validate_name(attrs[:section]) do
          :ok -> changeset
          {:error, message} -> Ecto.Changeset.add_error(changeset, :section, message)
        end

      attrs[:section_id] in [nil, ""] ->
        changeset

      true ->
        case Sections.get(attrs[:section_id]) do
          %Section{repository_id: ^repository_id} = section ->
            Ecto.Changeset.put_change(changeset, :section_id, section.id)

          _ ->
            Ecto.Changeset.add_error(changeset, :section_id, "is not a section of this project")
        end
    end
  end

  # Only a valid channel finds or creates its section, so an invalid one leaves
  # none behind; an insert failing later rolls the section back with it.
  defp resolve_section(_changeset, nil), do: {:ok, nil}
  defp resolve_section(%{valid?: false}, _name), do: {:ok, nil}

  defp resolve_section(changeset, name) do
    repository_id = Ecto.Changeset.get_field(changeset, :repository_id)

    case Sections.find_or_create(repository_id, name) do
      {:ok, section} ->
        {:ok, section}

      {:error, %Ecto.Changeset{} = section_changeset} ->
        {:error,
         Ecto.Changeset.add_error(
           %{changeset | action: :insert},
           :section,
           Sections.error_message(section_changeset) |> String.replace_prefix("Name ", "")
         )}
    end
  end

  defp new_channel_changeset(attrs) do
    changeset =
      %Channel{}
      |> Channel.changeset(attrs)
      |> Channel.brief_changeset(%{brief: attrs[:brief] || ""})

    if Ecto.Changeset.get_change(changeset, :brief),
      do:
        Ecto.Changeset.change(changeset,
          brief_updated_at: DateTime.utc_now(),
          brief_updated_by: attrs[:brief_by] || "user"
        ),
      else: changeset
  end

  defp creation_brief(_repo, %Channel{brief: nil}), do: {:ok, nil}

  defp creation_brief(repo, %Channel{} = channel) do
    channel
    |> brief_event_attrs(channel.brief_updated_by, nil)
    |> then(&Timeline.Event.changeset(%Timeline.Event{}, &1))
    |> repo.insert()
  end

  # The lead of the first team owns a channel created for it; an inactive lead
  # was not added, so the first active member stands in.
  defp team_lead([], _member_ids), do: nil

  defp team_lead([team | _], member_ids) do
    if team.lead_agent_id in member_ids,
      do: team.lead_agent_id,
      else: team |> Teams.active_members() |> Enum.map(& &1.id) |> List.first()
  end

  @topic "channels"

  @doc "Subscribe to `{:channels, :changed}`, sent when a channel is created, archived, or reopened."
  def subscribe, do: Phoenix.PubSub.subscribe(Canopy.PubSub, @topic)

  defp notify, do: Phoenix.PubSub.broadcast(Canopy.PubSub, @topic, {:channels, :changed})

  @doc """
  Broadcasts `{:channels, :changed}`: for a caller that created a channel
  inside a transaction of its own, once that transaction has committed.
  """
  def notify_changed, do: notify()

  @doc """
  The direct-message channel between the user and one or more agents in a
  repository, created on first use and found by its exact set of agents after
  that. DMs are ordinary channels with `kind: "dm"`: the first agent given owns
  it and all of them are members, so routing and the runtime treat a DM like any
  other channel. The user is always in a DM; there is no agent-only DM.
  """
  def ensure_dm(repository_id, %Agent{} = agent), do: ensure_dm(repository_id, [agent])

  def ensure_dm(repository_id, [%Agent{} | _] = agents) do
    # the personal assistant has no DM: its chats live in the assistant window
    if Enum.any?(agents, &(&1.kind == "assistant")),
      do: {:error, :assistant},
      else: do_ensure_dm(repository_id, agents)
  end

  defp do_ensure_dm(repository_id, agents) do
    agents = Enum.uniq_by(agents, & &1.id)
    wanted = agents |> Enum.map(& &1.id) |> Enum.sort()

    # One DM per set of agents, whichever repository it currently works in;
    # asking for it in another repository moves it there.
    list_dms()
    |> Enum.find(fn dm -> dm.agents |> Enum.map(& &1.id) |> Enum.sort() == wanted end)
    |> case do
      %Channel{repository_id: ^repository_id} = channel -> {:ok, channel}
      %Channel{} = channel -> switch_repository(channel, repository_id, "user")
      nil -> create_dm(repository_id, agents)
    end
  end

  @doc """
  Moves a DM to another repository: the conversation stays, the agents' sessions
  are recreated there on their next turn (after any turn in flight). Records
  `repository_switched`. Channels other than DMs keep their repository.
  """
  def switch_repository(%Channel{kind: "dm"} = channel, repository_id, by) do
    cond do
      channel.repository_id == repository_id ->
        {:ok, channel}

      is_nil(Repo.get(Canopy.Repositories.Repository, repository_id)) ->
        {:error, :unknown_repository}

      true ->
        from =
          channel.repository || Repo.get(Canopy.Repositories.Repository, channel.repository_id)

        to = Repo.get(Canopy.Repositories.Repository, repository_id)

        with {:ok, channel} <-
               channel |> Channel.changeset(%{repository_id: repository_id}) |> Repo.update() do
          {:ok, _} =
            Timeline.record(%{
              channel_id: channel.id,
              event_type: "repository_switched",
              ref_id: channel.id,
              payload: %{"from" => from && from.name, "to" => to.name, "by" => by}
            })

          # with no runtime for the channel, nothing defers the reset
          if is_nil(Canopy.Runtime.Supervisor.whereis(channel.id)),
            do:
              Enum.each(
                Canopy.AgentSessions.list_for_channel(channel.id),
                &Canopy.AgentSessions.delete/1
              )

          notify()
          {:ok, Repo.preload(channel, @preloads, force: true)}
        end
    end
  end

  def switch_repository(%Channel{}, _repository_id, _by), do: {:error, :not_a_dm}

  @doc "All DMs, newest first; scoped to a repository when given."
  def list_dms(repository_id \\ nil) do
    query = from c in Channel, where: c.kind == "dm", order_by: [desc: c.inserted_at]

    query =
      if repository_id, do: where(query, [c], c.repository_id == ^repository_id), else: query

    Repo.all(from c in query, preload: ^@preloads)
  end

  @doc ~S|"@backend, @reviewer": the agents of a DM, for titles and the sidebar.|
  def dm_label(%Channel{agents: agents}) when is_list(agents) and agents != [],
    do: Enum.map_join(agents, ", ", &("@" <> &1.name))

  def dm_label(%Channel{owner: %Agent{name: name}}), do: "@" <> name
  def dm_label(%Channel{name: name}), do: name

  defp create_dm(repository_id, [owner | _] = agents) do
    names = agents |> Enum.map(& &1.name) |> Enum.sort()
    base = String.slice("dm-" <> Enum.join(names, "-"), 0, 52)
    label = Enum.map_join(names, ", ", &("@" <> &1))

    name =
      if Repo.exists?(
           from c in Channel, where: c.repository_id == ^repository_id and c.name == ^base
         ),
         do:
           base <>
             "-" <> Base.encode32(:crypto.strong_rand_bytes(3), case: :lower, padding: false),
         else: base

    create(%{
      repository_id: repository_id,
      name: name,
      kind: "dm",
      owner_agent_id: owner.id,
      agent_ids: Enum.map(agents, & &1.id),
      topic: "Direct messages with #{label}",
      task_title: "Direct messages with #{label}"
    })
  end

  @doc "True for a direct-message channel."
  def dm?(%Channel{kind: "dm"}), do: true
  def dm?(_), do: false

  @doc "True for an assistant chat (`kind: \"pa\"`)."
  def pa?(%Channel{kind: "pa"}), do: true
  def pa?(_), do: false

  @doc "The repository id of a channel, or nil when it does not exist."
  def repository_id(id) when is_binary(id),
    do: Repo.one(from c in Channel, where: c.id == ^id, select: c.repository_id)

  @doc "Archives a channel and records `channel_archived`. Archiving twice is a no-op."
  def archive(%Channel{status: "archived"} = channel), do: {:ok, Repo.preload(channel, @preloads)}

  def archive(%Channel{} = channel), do: set_status(channel, "archived", "channel_archived")

  @doc """
  Reopens an archived channel and records `channel_reopened`. With
  `keep_open: true` (the deliberate Reopen, not the archive's Undo) it also
  dismisses the archive offer, but only when the task is already completed:
  a finished channel reopened on purpose doesn't ask again, while one archived
  mid-task still offers once its task is finished.
  """
  def reopen(channel, opts \\ [])

  def reopen(%Channel{status: "open"} = channel, opts) do
    if opts[:keep_open],
      do: keep_open(channel),
      else: {:ok, Repo.preload(channel, @preloads)}
  end

  def reopen(%Channel{} = channel, opts) do
    with {:ok, channel} <- set_status(channel, "open", "channel_reopened") do
      if opts[:keep_open], do: keep_open(channel), else: {:ok, channel}
    end
  end

  # Read the task fresh: the caller's channel may carry the task it was mounted with.
  defp keep_open(%Channel{id: id} = channel) do
    if Repo.exists?(from t in Task, where: t.channel_id == ^id and t.status == "completed"),
      do: dismiss_archive_offer(channel),
      else: {:ok, Repo.preload(channel, @preloads)}
  end

  @doc """
  True when the sidebar should mark a channel done and its page offer to
  archive it: an open group channel whose task is completed and whose offer
  was not dismissed. Reads only the struct (the task must be preloaded).
  """
  def archive_offer?(%Channel{
        kind: "channel",
        status: "open",
        archive_offer_dismissed_at: nil,
        task: %Task{status: "completed"}
      }),
      do: true

  def archive_offer?(_channel), do: false

  @doc """
  The archive offer's text for a channel: `%{title, by, agent_id,
  completed_at}`, or nil when there is no offer. It reads the channel and its
  task fresh by id (a page's own copy may hold the task it was mounted with),
  then the latest `task_updated` event that completed the task:

    * the event names an agent: `by: :agent`, `agent_id` that agent;
    * the event names none (you completed it): `by: :user`, `agent_id: nil`;
    * no such event (older data): `by: nil`, `agent_id: nil` and the task's
      `updated_at`. The owner is never credited: they may not have done it.
  """
  def archive_offer(%Channel{id: id}), do: archive_offer(id)

  def archive_offer(id) when is_binary(id) do
    with %Channel{} = channel <- Channel |> Repo.get(id) |> Repo.preload(:task),
         true <- archive_offer?(channel) do
      task = channel.task

      event =
        Repo.one(
          from e in Timeline.Event,
            where:
              e.channel_id == ^id and e.event_type == "task_updated" and
                fragment("json_extract(?, '$.changes.status')", e.payload) == "completed",
            order_by: [desc: e.inserted_at],
            limit: 1
        )

      {by, agent_id, completed_at} =
        case event do
          %{agent_id: nil} -> {:user, nil, event.inserted_at}
          %{agent_id: agent_id} -> {:agent, agent_id, event.inserted_at}
          nil -> {nil, nil, task.updated_at}
        end

      %{title: task.title, by: by, agent_id: agent_id, completed_at: completed_at}
    else
      _ -> nil
    end
  end

  @doc "Keeps a channel open for good: its archive offer never shows again. Idempotent."
  def dismiss_archive_offer(%Channel{archive_offer_dismissed_at: %DateTime{}} = channel),
    do: {:ok, Repo.preload(channel, @preloads)}

  def dismiss_archive_offer(%Channel{} = channel) do
    with {:ok, channel} <-
           channel
           |> Ecto.Changeset.change(archive_offer_dismissed_at: DateTime.utc_now())
           |> Repo.update() do
      notify()
      {:ok, Repo.preload(channel, @preloads, force: true)}
    end
  end

  @doc """
  Sets or clears (nil) the total dollars a channel may spend, and records
  `spend_limit_changed`. Only the user calls this: agents can set a limit when
  they create a channel, never change one. `by` is "user" or an agent name.
  """
  def set_spend_limit(%Channel{} = channel, limit, by \\ "user") do
    limit = normalize_limit(limit)

    with {:ok, updated} <-
           channel |> Channel.changeset(%{spend_limit: limit}) |> Repo.update() do
      if updated.spend_limit != channel.spend_limit do
        {:ok, _} =
          Timeline.record(%{
            channel_id: channel.id,
            event_type: "spend_limit_changed",
            ref_id: channel.id,
            payload: %{"limit" => updated.spend_limit, "by" => by}
          })

        notify()
      end

      {:ok, Repo.preload(updated, @preloads, force: true)}
    end
  end

  defp normalize_limit(nil), do: nil
  defp normalize_limit(""), do: nil
  defp normalize_limit(n) when is_number(n), do: n / 1

  defp normalize_limit(text) when is_binary(text) do
    case text |> String.trim() |> String.trim_leading("$") |> Float.parse() do
      {n, _} -> n
      :error -> text
    end
  end

  @doc """
  Sets the channel's brief, the standing context every agent here gets in its
  system text. `by` is "user" or the id of the agent that wrote it. Records
  `brief_updated` with the new text and the previous one, so every version
  can be read back and restored; an empty text clears the brief. A text the
  same as the stored one records nothing. Compared against the row as stored
  now, so a stale struct never loses an edit made meanwhile.
  """
  def set_brief(%Channel{id: id}, text, by) when is_binary(by) do
    current = Repo.get!(Channel, id)
    changeset = Channel.brief_changeset(current, %{brief: text || ""})

    cond do
      not changeset.valid? ->
        {:error, changeset}

      not Map.has_key?(changeset.changes, :brief) ->
        {:ok, Repo.preload(current, @preloads)}

      true ->
        changeset =
          Ecto.Changeset.change(changeset,
            brief_updated_at: DateTime.utc_now(),
            brief_updated_by: by
          )

        Multi.new()
        |> Multi.update(:channel, changeset)
        |> Timeline.multi_record(:event, fn %{channel: updated} ->
          brief_event_attrs(updated, by, current.brief)
        end)
        |> Repo.transaction()
        |> case do
          {:ok, %{channel: updated, event: event}} ->
            Timeline.broadcast(event)
            notify()
            {:ok, Repo.preload(updated, @preloads, force: true)}

          {:error, _step, changeset, _changes} ->
            {:error, changeset}
        end
    end
  end

  defp brief_event_attrs(channel, by, previous) do
    %{
      channel_id: channel.id,
      event_type: "brief_updated",
      agent_id: if(by == "user", do: nil, else: by),
      ref_id: channel.id,
      payload: %{"by" => by, "body" => channel.brief, "previous" => previous}
    }
  end

  @doc "A changeset over the brief alone, for the brief form."
  def change_brief(%Channel{} = channel, attrs \\ %{}),
    do: Channel.brief_changeset(channel, attrs)

  @doc """
  A rough token count for a brief (about four characters a token), for the
  editor's estimate; the UI labels it with a ≈.
  """
  def brief_tokens(nil), do: 0
  def brief_tokens(text) when is_binary(text), do: div(String.length(text) + 3, 4)

  @doc "The brief's versions, newest first: its `brief_updated` events."
  def brief_history(channel_id, limit \\ 20) do
    channel_id
    |> Timeline.list(types: ["brief_updated"], limit: limit)
    |> Enum.reverse()
  end

  @doc "The channel's spend limit as stored now (nil for none), without the rest of the row."
  def spend_limit(channel_id) when is_binary(channel_id) do
    Repo.one(from(c in Channel, where: c.id == ^channel_id, select: c.spend_limit))
  end

  def archived?(%Channel{status: "archived"}), do: true
  def archived?(_), do: false

  defp set_status(channel, status, event_type) do
    with {:ok, channel} <- channel |> Ecto.Changeset.change(status: status) |> Repo.update() do
      {:ok, _} =
        Timeline.record(%{
          channel_id: channel.id,
          event_type: event_type,
          ref_id: channel.id,
          payload: %{}
        })

      case status do
        "archived" ->
          # the check-in cadence ends (reopening doesn't bring it back)
          Canopy.CheckIn.Cadence.stop(channel.id, "archived")
          Canopy.Schedules.pause_for_channel(channel.id, "the channel was archived")

        "open" ->
          Canopy.Schedules.resume_for_channel(channel.id)
      end

      # an archived channel's held asks leave the assistant's count
      Canopy.Assistant.Decisions.channel_changed(channel.id)
      notify()
      {:ok, Repo.preload(channel, @preloads, force: true)}
    end
  end

  @doc """
  Renames a channel and records the visible `channel_renamed` line,
  `%{"from", "to", "by"}`; `by` is "user" or an agent id. The same name
  records nothing. Broadcasts `{:channels, :changed}`.
  """
  def rename(%Channel{} = channel, name, by) when is_binary(name) and is_binary(by) do
    changeset = Channel.changeset(channel, %{name: name})

    cond do
      not changeset.valid? ->
        {:error, changeset}

      not Map.has_key?(changeset.changes, :name) ->
        {:ok, Repo.preload(channel, @preloads)}

      true ->
        Multi.new()
        |> Multi.update(:channel, changeset)
        |> Timeline.multi_record(:event, fn %{channel: updated} ->
          %{
            channel_id: channel.id,
            agent_id: if(by == "user", do: nil, else: by),
            event_type: "channel_renamed",
            ref_id: channel.id,
            payload: %{"from" => channel.name, "to" => updated.name, "by" => by}
          }
        end)
        |> Repo.transaction()
        |> case do
          {:ok, %{channel: updated, event: event}} ->
            Timeline.broadcast(event)
            notify()
            {:ok, Repo.preload(updated, @preloads, force: true)}

          {:error, _step, changeset, _changes} ->
            {:error, changeset}
        end
    end
  end

  @doc """
  Sets whether the personal assistant answers for the user in a channel:
  "off", "safe" or "all". The user only; only for `kind: "channel"`. Safe or
  All adds the assistant (`added_by: "user"`) when it isn't a member; Off
  keeps the membership. Records `pa_mode_changed` `%{"mode", "by" => "user"}`
  and broadcasts `{:channels, :changed}`. The same mode records nothing.
  """
  def set_pa_mode(%Channel{} = channel, mode) do
    current = Repo.get!(Channel, channel.id)

    changeset =
      current
      |> Ecto.Changeset.change(pa_mode: mode)
      |> Ecto.Changeset.validate_inclusion(:pa_mode, Channel.pa_modes())
      |> then(fn cs ->
        if current.kind == "channel",
          do: cs,
          else: Ecto.Changeset.add_error(cs, :pa_mode, "is only for channels")
      end)

    cond do
      not changeset.valid? ->
        {:error, changeset}

      current.pa_mode == mode ->
        {:ok, Repo.preload(current, @preloads)}

      true ->
        pa = if mode in ["safe", "all"], do: Canopy.Assistant.agent()

        Multi.new()
        |> Multi.update(:channel, changeset)
        |> Multi.run(:membership, fn _repo, _ ->
          if pa && not member?(channel.id, pa.id) do
            with {:ok, row} <- insert_membership(channel.id, pa.id, "user"),
                 {:ok, event} <-
                   %Timeline.Event{}
                   |> Timeline.Event.changeset(%{
                     channel_id: channel.id,
                     agent_id: pa.id,
                     event_type: "member_added",
                     ref_id: pa.id,
                     payload: %{"agent_id" => pa.id}
                   })
                   |> Repo.insert() do
              {:ok, {row, event}}
            end
          else
            {:ok, nil}
          end
        end)
        |> Timeline.multi_record(:event, %{
          channel_id: channel.id,
          event_type: "pa_mode_changed",
          ref_id: channel.id,
          payload: %{"mode" => mode, "by" => "user"}
        })
        |> Repo.transaction()
        |> case do
          {:ok, %{channel: updated, event: event, membership: membership}} ->
            with {_row, added} <- membership, do: Timeline.broadcast(added)
            Timeline.broadcast(event)
            notify()
            {:ok, Repo.preload(updated, @preloads, force: true)}

          {:error, _step, changeset, _changes} ->
            {:error, changeset}
        end
    end
  end

  @doc """
  Who added each member: `%{agent_id => "user" | agent_id | nil}` (nil for
  rows from before this was kept, and system adds).
  """
  def added_by(channel) do
    channel_id = id_of(channel)

    Repo.all(
      from m in ChannelAgent,
        where: m.channel_id == ^channel_id,
        select: {m.agent_id, m.added_by}
    )
    |> Map.new()
  end

  def update(%Channel{} = channel, attrs) do
    attrs = Map.drop(Map.new(attrs), [:repository_id, "repository_id"])

    with {:ok, channel} <- channel |> Channel.changeset(attrs) |> Repo.update() do
      notify()
      {:ok, Repo.preload(channel, @preloads, force: true)}
    end
  end

  @doc """
  Adds an agent to a channel and records `member_added` on the timeline.
  Idempotent: adding a member again records nothing. `by:` is "user", the
  adding agent's id, or nil (the system); the personal assistant is refused
  unless `by` is "user" or its own id.
  """
  def add_agent(channel, agent, opts \\ []) do
    channel_id = id_of(channel)
    agent_id = id_of(agent)

    with {:ok, _} <- check_agents_exist([agent_id]) do
      if member?(channel_id, agent_id) do
        {:ok, :already_member}
      else
        with {:ok, membership} <- insert_membership(channel_id, agent_id, opts[:by]) do
          record_membership(channel_id, agent_id, "member_added")
          {:ok, membership}
        end
      end
    end
  end

  @doc """
  Removes an agent from a channel and records `member_removed`. The owner cannot
  be removed; hand the task off first. Returns the number of rows removed.

  Removing the personal assistant also turns the channel's `pa_mode` off in
  the same transaction and records `pa_mode_changed` with `"by"` the remover:
  `by:` "user" (the default) or the removing agent's id.
  """
  def remove_agent(channel, agent, opts \\ []) do
    channel_id = id_of(channel)
    agent_id = id_of(agent)
    by = opts[:by] || "user"

    if owner_id(channel) == agent_id do
      {:error, :owner}
    else
      pa_off? =
        Agents.assistant?(agent_id) and
          Repo.exists?(from c in Channel, where: c.id == ^channel_id and c.pa_mode != "off")

      Multi.new()
      |> Multi.delete_all(
        :removed,
        from(m in ChannelAgent, where: m.channel_id == ^channel_id and m.agent_id == ^agent_id)
      )
      |> Multi.run(:pa_off, fn repo, %{removed: {count, _}} ->
        if count > 0 and pa_off? do
          repo.update_all(from(c in Channel, where: c.id == ^channel_id), set: [pa_mode: "off"])

          %Timeline.Event{}
          |> Timeline.Event.changeset(%{
            channel_id: channel_id,
            agent_id: if(by == "user", do: nil, else: by),
            event_type: "pa_mode_changed",
            ref_id: channel_id,
            payload: %{"mode" => "off", "by" => by}
          })
          |> repo.insert()
        else
          {:ok, nil}
        end
      end)
      |> Repo.transaction()
      |> case do
        {:ok, %{removed: {count, _}, pa_off: pa_event}} ->
          if count > 0 do
            record_membership(channel_id, agent_id, "member_removed")

            Canopy.Locks.release_agent_in_channel(
              channel_id,
              agent_id,
              "removed from the channel"
            )
          end

          if pa_event do
            Timeline.broadcast(pa_event)
            notify()
          end

          {:ok, count}

        {:error, _step, reason, _} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Brings a team into a channel: its active members who are not in yet join,
  and one `team_added` event names them (no per-agent `member_added` lines).
  The membership is a snapshot; later edits to the team leave the channel
  alone. Adding never wakes anyone or changes the owner. `by` is "user" or the
  adding agent's id. Records nothing when nobody is added.

  Returns `{:ok, %{added: agents, already: agents, inactive: agents}}`, or
  `{:error, :dm}` (a DM keeps its agents).
  """
  def add_team(%Channel{kind: "dm"}, _team, _by), do: {:error, :dm}

  def add_team(%Channel{} = channel, %Teams.Team{} = team, by) do
    team = Repo.preload(team, [members: from(a in Agent, order_by: a.name)], force: true)
    {active, inactive} = Enum.split_with(team.members, & &1.active)
    member_ids = channel |> members() |> MapSet.new(& &1.id)
    {already, added} = Enum.split_with(active, &MapSet.member?(member_ids, &1.id))
    result = %{added: added, already: already, inactive: inactive}

    if added == [] do
      {:ok, result}
    else
      added
      |> Enum.reduce(Multi.new(), fn agent, multi ->
        Multi.insert(
          multi,
          {:membership, agent.id},
          ChannelAgent.changeset(%ChannelAgent{}, %{channel_id: channel.id, agent_id: agent.id}),
          on_conflict: :nothing,
          conflict_target: [:channel_id, :agent_id]
        )
      end)
      |> Timeline.multi_record(:event, %{
        channel_id: channel.id,
        agent_id: if(by == "user", do: nil, else: by),
        event_type: "team_added",
        ref_id: team.id,
        payload: %{
          "team_id" => team.id,
          "team_name" => team.name,
          "agent_ids" => Enum.map(added, & &1.id),
          "by" => by
        }
      })
      |> Repo.transaction()
      |> case do
        {:ok, %{event: event}} ->
          Timeline.broadcast(event)
          {:ok, result}

        {:error, _step, changeset, _changes} ->
          {:error, changeset}
      end
    end
  end

  defp owner_id(%Channel{owner_agent_id: id}), do: id

  defp owner_id(channel_id) when is_binary(channel_id),
    do: Repo.one(from c in Channel, where: c.id == ^channel_id, select: c.owner_agent_id)

  defp record_membership(channel_id, agent_id, type) do
    {:ok, _} =
      Timeline.record(%{
        channel_id: channel_id,
        agent_id: agent_id,
        event_type: type,
        ref_id: agent_id,
        payload: %{"agent_id" => agent_id}
      })
  end

  @doc "Agents that could be added to the channel: active ones not already members."
  def addable_agents(channel) do
    member_ids = channel |> members() |> MapSet.new(& &1.id)
    Enum.reject(Agents.list_active(), &MapSet.member?(member_ids, &1.id))
  end

  def member?(channel, agent) do
    channel_id = id_of(channel)
    agent_id = id_of(agent)

    Repo.exists?(
      from m in ChannelAgent, where: m.channel_id == ^channel_id and m.agent_id == ^agent_id
    )
  end

  @doc "The ids of the channels (DMs included) in a repository that an agent is a member of."
  def member_channel_ids(repository_id, agent_id) do
    Repo.all(
      from c in Channel,
        join: m in ChannelAgent,
        on: m.channel_id == c.id,
        where: c.repository_id == ^repository_id and m.agent_id == ^agent_id,
        select: c.id
    )
  end

  @doc "Returns the member agents of a channel, ordered by name."
  def members(channel) do
    channel_id = id_of(channel)

    Repo.all(
      from a in Agent,
        join: m in ChannelAgent,
        on: m.agent_id == a.id,
        where: m.channel_id == ^channel_id,
        order_by: [asc: a.name]
    )
  end

  @doc """
  Changes the channel owner and records an `owner_changed` event. `agent` may be
  nil to clear the owner. Passing the current owner is a no-op.
  """
  def set_owner(%Channel{} = channel, agent) do
    new_owner_id = if is_nil(agent), do: nil, else: id_of(agent)
    previous_owner_id = channel.owner_agent_id

    cond do
      new_owner_id == previous_owner_id ->
        {:ok, Repo.preload(channel, @preloads)}

      new_owner_id && channel.kind != "pa" && Agents.assistant?(new_owner_id) ->
        {:error,
         channel
         |> Channel.changeset(%{})
         |> Ecto.Changeset.add_error(:owner_agent_id, "can't be the personal assistant")}

      true ->
        do_set_owner(channel, new_owner_id, previous_owner_id)
    end
  end

  defp do_set_owner(channel, new_owner_id, previous_owner_id) do
    Multi.new()
    |> Multi.update(:channel, Channel.changeset(channel, %{owner_agent_id: new_owner_id}))
    |> Timeline.multi_record(:event, %{
      channel_id: channel.id,
      agent_id: new_owner_id,
      event_type: "owner_changed",
      ref_id: channel.id,
      payload: %{"from_agent_id" => previous_owner_id, "to_agent_id" => new_owner_id}
    })
    |> Repo.transaction()
    |> case do
      {:ok, %{channel: channel, event: event}} ->
        Timeline.broadcast(event)
        {:ok, Repo.preload(channel, @preloads, force: true)}

      {:error, _step, changeset, _} ->
        {:error, changeset}
    end
  end

  def change(%Channel{} = channel, attrs \\ %{}), do: Channel.changeset(channel, attrs)

  # SQLite reports foreign key failures without a constraint name, which makes
  # Ecto raise instead of returning a changeset error, so check ids up front.
  defp check_agents_exist(agent_ids) do
    known = Repo.all(from a in Agent, where: a.id in ^agent_ids, select: a.id)

    case agent_ids -- known do
      [] ->
        {:ok, []}

      [missing | _] ->
        changeset =
          %ChannelAgent{}
          |> ChannelAgent.changeset(%{agent_id: missing})
          |> Ecto.Changeset.add_error(:agent_id, "does not exist")

        {:error, changeset}
    end
  end

  # The personal assistant joins only when the user adds it, or it adds itself.
  defp insert_membership(channel_id, agent_id, by) do
    changeset =
      ChannelAgent.changeset(%ChannelAgent{}, %{
        channel_id: channel_id,
        agent_id: agent_id,
        added_by: by
      })

    if by not in ["user", agent_id] and Agents.assistant?(agent_id) do
      {:error,
       Ecto.Changeset.add_error(changeset, :agent_id, "@pa can only be added by the user")}
    else
      Repo.insert(changeset, on_conflict: :nothing, conflict_target: [:channel_id, :agent_id])
    end
  end

  defp id_of(%{id: id}), do: id
  defp id_of(id) when is_binary(id), do: id

  defp to_atom_key(key) when is_atom(key), do: key
  defp to_atom_key(key) when is_binary(key), do: String.to_existing_atom(key)
end
