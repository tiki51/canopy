defmodule Canopy.Assistant.Actions do
  @moduledoc """
  The changes the personal assistant makes, one function per action. The
  tools call these directly for what isn't destructive, and
  `Canopy.Assistant.Confirmations.confirm/1` calls them for what is, so both
  paths run the same code and check the same preconditions.

  Every action takes string-keyed `args` holding resolved ids (never names)
  and `by` (the PA's agent id), and returns `{:ok, receipts}` with one
  `%{"label", "href"}` per change, or `{:error, text}`.
  """

  alias Canopy.{Agents, Channels, Playbooks}
  alias Canopy.Channels.{Channel, Sections}
  alias Canopy.Playbooks.Playbook

  @doc "Runs action `name` (a `Canopy.Assistant.Confirmation` action)."
  def run(name, args, by) when is_binary(name) do
    case name do
      "channel_archive" -> channel_archive(args, by)
      "channel_remove_members" -> channel_remove_members(args, by)
      "channel_brief_set" -> channel_brief_set(args, by)
      "playbook_update" -> playbook_update(args, by)
      "playbook_delete" -> playbook_delete(args, by)
      "section_delete" -> section_delete(args, by)
      "playbook_start" -> playbook_start(args, by)
      "agent_update" -> agent_update(args, by)
      other -> {:error, "unknown action #{other}"}
    end
  end

  def channel_href(%{id: id}), do: "/channels/#{id}"
  def playbook_href(%{id: id}), do: "/playbooks/#{id}/edit"
  def repository_href(id), do: "/repositories/#{id}"
  def agent_href(%{id: id}), do: "/agents/#{id}"

  defp open_channel(id) do
    case Channels.get(id) do
      nil -> {:error, "that channel no longer exists"}
      %Channel{status: "archived"} = c -> {:error, "##{c.name} is archived"}
      channel -> {:ok, channel}
    end
  end

  defp any_channel(id) do
    case Channels.get(id) do
      nil -> {:error, "that channel no longer exists"}
      channel -> {:ok, channel}
    end
  end

  # -- Channels ----------------------------------------------------------------------

  def channel_archive(%{"channel_id" => id}, _by) do
    with {:ok, channel} <- open_channel(id),
         {:ok, channel} <- Channels.archive(channel) do
      {:ok, [receipt("Archived ##{channel.name}", channel_href(channel))]}
    end
    |> errors()
  end

  def channel_reopen(%{"channel_id" => id}, _by) do
    with {:ok, channel} <- any_channel(id),
         {:ok, channel} <- Channels.reopen(channel) do
      {:ok, [receipt("Reopened ##{channel.name}", channel_href(channel))]}
    end
    |> errors()
  end

  def channel_rename(%{"channel_id" => id, "name" => name}, by) do
    with {:ok, channel} <- any_channel(id),
         old = channel.name,
         {:ok, channel} <- Channels.rename(channel, name, by) do
      {:ok, [receipt("Renamed ##{old} to ##{channel.name}", channel_href(channel))]}
    end
    |> errors()
  end

  def channel_move(%{"channel_id" => id} = args, _by) do
    with {:ok, channel} <- any_channel(id),
         {:ok, section} <- section_or_top(args["section_id"], channel),
         {:ok, channel} <- Sections.move_channel(channel, section) do
      where = if section, do: section.name, else: "the top of the project"
      {:ok, [receipt("Moved ##{channel.name} to #{where}", channel_href(channel))]}
    end
    |> errors()
  end

  defp section_or_top(nil, _channel), do: {:ok, nil}

  defp section_or_top(id, channel) do
    case Sections.get(id) do
      %{repository_id: repo} = section when repo == channel.repository_id -> {:ok, section}
      _ -> {:error, "that section isn't in ##{channel.name}'s project"}
    end
  end

  def channel_remove_members(%{"channel_id" => id, "agent_ids" => agent_ids}, by) do
    with {:ok, channel} <- any_channel(id) do
      Enum.reduce_while(agent_ids, {:ok, []}, fn agent_id, {:ok, acc} ->
        agent = Agents.get(agent_id)

        case agent && Channels.remove_agent(channel, agent_id, by: by) do
          nil ->
            {:cont, {:ok, acc}}

          {:ok, 0} ->
            {:cont, {:ok, acc}}

          {:ok, _} ->
            {:cont,
             {:ok,
              acc ++
                [receipt("Removed @#{agent.name} from ##{channel.name}", channel_href(channel))]}}

          {:error, :owner} ->
            {:halt, {:error, "@#{agent.name} owns ##{channel.name}; hand the task off first"}}

          {:error, reason} ->
            {:halt, {:error, inspect(reason)}}
        end
      end)
    end
  end

  def channel_add_members(%{"channel_id" => id, "agent_ids" => agent_ids}, by) do
    with {:ok, channel} <- open_channel(id) do
      Enum.reduce_while(agent_ids, {:ok, []}, fn agent_id, {:ok, acc} ->
        agent = Agents.get(agent_id)

        case Channels.add_agent(channel, agent_id, by: by) do
          {:ok, :already_member} ->
            {:cont, {:ok, acc}}

          {:ok, _} ->
            {:cont,
             {:ok,
              acc ++ [receipt("Added @#{agent.name} to ##{channel.name}", channel_href(channel))]}}

          {:error, changeset} ->
            {:halt, {:error, Canopy.MCP.Tool.changeset_reason(changeset)}}
        end
      end)
    end
  end

  def channel_brief_set(%{"channel_id" => id, "brief" => brief}, by) do
    with {:ok, channel} <- open_channel(id),
         {:ok, channel} <- Channels.set_brief(channel, brief, by) do
      label =
        if channel.brief,
          do: "Set ##{channel.name}'s brief",
          else: "Cleared ##{channel.name}'s brief"

      {:ok, [receipt(label, channel_href(channel))]}
    end
    |> errors()
  end

  # -- Sections ----------------------------------------------------------------------

  # An absent "icon" keeps the icon (none, for a new section); "" removes it.
  # An absent "name" on a rename keeps the name.
  def section_create(%{"repository_id" => repo, "name" => name} = args, _by) do
    with {:ok, section} <- Sections.create(repo, name, args["icon"]) do
      {:ok, [receipt("Created section #{section_label(section)}", repository_href(repo))]}
    end
    |> errors()
  end

  def section_rename(%{"section_id" => id} = args, _by) do
    with %{} = old <- Sections.get(id) || {:error, "that section no longer exists"},
         {:ok, section} <-
           Sections.rename(old, Map.get(args, "name", old.name), Map.get(args, "icon", :keep)) do
      {:ok, [receipt(rename_label(old, section), repository_href(section.repository_id))]}
    end
    |> errors()
  end

  defp section_label(%{icon: nil, name: name}), do: name
  defp section_label(%{icon: icon, name: name}), do: "#{icon} #{name}"

  # an unchanged section reads as a rename, as it did before icons
  defp rename_label(%{name: old, icon: old_icon}, %{name: new, icon: new_icon} = section)
       when old != new or old_icon == new_icon,
       do: "Renamed section #{old} to #{section_label(section)}"

  defp rename_label(_old, %{icon: nil, name: name}), do: "Removed #{name}'s icon"
  defp rename_label(_old, %{icon: icon, name: name}), do: "Set #{name}'s icon to #{icon}"

  def section_delete(%{"section_id" => id}, _by) do
    with %{} = section <- Sections.get(id) || {:error, "that section no longer exists"},
         {:ok, _} <- Sections.delete(section) do
      {:ok, [receipt("Deleted section #{section.name}", repository_href(section.repository_id))]}
    end
    |> errors()
  end

  # -- Playbooks ----------------------------------------------------------------------

  def playbook_update(%{"playbook_id" => id} = args, _by) do
    with %Playbook{} = playbook <- Playbooks.get(id) || {:error, "that playbook no longer exists"},
         :ok <- same_version(playbook, args["lock_version"]) do
      attrs =
        %{}
        |> then(&if is_binary(args["body"]), do: Map.put(&1, :body, args["body"]), else: &1)
        |> then(
          &if is_boolean(args["enabled"]), do: Map.put(&1, :enabled, args["enabled"]), else: &1
        )

      case Playbooks.update(playbook, attrs) do
        {:ok, playbook} ->
          {:ok, [receipt("Updated playbook #{playbook.name}", playbook_href(playbook))]}

        {:error, %Ecto.Changeset{errors: errors} = changeset} ->
          if Keyword.has_key?(errors, :lock_version),
            do: {:error, "#{playbook.name} changed since; read it again"},
            else: {:error, Canopy.MCP.Tool.changeset_reason(changeset)}

        {:error, reason} ->
          {:error, inspect(reason)}
      end
    end
    |> errors()
  end

  defp same_version(_playbook, nil), do: :ok
  defp same_version(%Playbook{lock_version: v}, v), do: :ok
  defp same_version(playbook, _v), do: {:error, "#{playbook.name} changed since; read it again"}

  def playbook_delete(%{"playbook_id" => id} = args, _by) do
    with %Playbook{} = playbook <- Playbooks.get(id) || {:error, "that playbook no longer exists"},
         :ok <- same_version(playbook, args["lock_version"]),
         {:ok, _} <- Playbooks.delete(playbook) do
      {:ok, [receipt("Deleted playbook #{playbook.name}", "/playbooks")]}
    end
    |> errors()
  end

  def playbook_start(%{"playbook_id" => id, "channel_id" => channel_id} = args, by) do
    with %Playbook{} = playbook <- Playbooks.get(id) || {:error, "that playbook no longer exists"},
         {:ok, channel} <- open_channel(channel_id),
         %{} = coordinator <-
           Agents.get(args["coordinator_id"]) || {:error, "the coordinator no longer exists"},
         {:ok, run, _new?} <-
           Canopy.Playbooks.Runs.start(%{
             playbook: playbook,
             channel: channel,
             coordinator: coordinator,
             started_by_agent_id: by,
             brief: args["brief"],
             channel_name: args["channel_name"],
             assign: args["assign"]
           }) do
      {:ok,
       [receipt("Started #{playbook.name} in ##{run.channel.name}", channel_href(run.channel))]}
    end
    |> errors()
  end

  # -- Agents --------------------------------------------------------------------------

  @agent_fields ~w(display_name name role system_prompt group color engine model effort)

  def agent_fields, do: @agent_fields

  def agent_update(%{"agent_id" => id, "changes" => changes}, _by) do
    with %{} = agent <- Agents.get(id) || {:error, "that agent no longer exists"} do
      attrs =
        changes
        |> Map.take(@agent_fields)
        |> Enum.map(fn
          {"model", v} -> {"model_id", v}
          pair -> pair
        end)
        |> Map.new()

      case Agents.update(agent, attrs) do
        {:ok, agent} -> {:ok, [receipt("Updated @#{agent.name}", agent_href(agent))]}
        {:error, changeset} -> {:error, Canopy.MCP.Tool.changeset_reason(changeset)}
      end
    end
    |> errors()
  end

  # -- Helpers --------------------------------------------------------------------------

  defp receipt(label, href), do: %{"label" => label, "href" => href}

  defp errors({:ok, _} = ok), do: ok
  defp errors({:error, text}) when is_binary(text), do: {:error, text}

  defp errors({:error, %Ecto.Changeset{} = cs}),
    do: {:error, Canopy.MCP.Tool.changeset_reason(cs)}

  defp errors({:error, :dm}), do: {:error, "a DM or assistant chat has no section"}
  defp errors({:error, reason}), do: {:error, inspect(reason)}
  defp errors(other), do: {:error, inspect(other)}
end
