defmodule CanopyWeb.AssistantScreen do
  @moduledoc """
  What the assistant's window says you're looking at: the screen map that goes
  with a message (`Canopy.Assistant.Screen` normalises and describes it).

      %{"screen" => "channel", "id" => "ch_…", "path" => "/channels/ch_…",
        "title" => "#reports", "extra" => %{"repository_id" => …, "thread_id" => …}}

  The window is a sticky LiveView and never sees the page's assigns, so the
  screen travels through the browser: `CanopyWeb.Nav` builds the default for
  every page (`from_route/4`) and pushes it as `"canopy:screen"`; a page that
  knows more (ChannelLive's open thread) calls `put/2`. Both push only when
  the screen changed.
  """

  import Phoenix.LiveView, only: [push_event: 3, put_private: 3]

  alias Canopy.{Agents, Channels, Playbooks, Repositories, Teams}

  @doc """
  The default screen of a routed page: its kind, the row it's about, its path
  and a title. `repository_id` (the open channel's, from Nav) goes in `extra`.
  """
  def from_route(view, live_action, params, path, repository_id \\ nil) do
    {screen, id, title} = describe(view, live_action, params || %{})

    %{
      "screen" => screen,
      "id" => id,
      "path" => path,
      "title" => title,
      "extra" => if(repository_id, do: %{"repository_id" => repository_id}, else: %{})
    }
  end

  @doc """
  Merges `extra` (or any top-level keys) over the page's default screen and
  pushes the result when it differs from the last one pushed.
  """
  def put(socket, %{} = changes) do
    base = socket.private[:pa_screen_base] || %{"extra" => %{}}

    screen =
      Map.merge(base, Map.delete(changes, "extra"))
      |> Map.put("extra", Map.merge(base["extra"] || %{}, changes["extra"] || %{}))
      |> Map.update!("extra", &reject_nil/1)

    push(socket, screen)
  end

  @doc false
  # Nav: the default for this page, remembered so `put/2` can merge over it.
  def put_default(socket, screen) do
    socket
    |> put_private(:pa_screen_base, screen)
    |> push(screen)
  end

  defp push(socket, screen) do
    if socket.private[:pa_screen] == screen do
      socket
    else
      socket
      |> put_private(:pa_screen, screen)
      |> push_event("canopy:screen", screen)
    end
  end

  defp reject_nil(map), do: map |> Enum.reject(fn {_k, v} -> is_nil(v) end) |> Map.new()

  # {screen, id, title} per routed view.
  defp describe(CanopyWeb.ChannelLive, _action, %{"id" => id}) do
    case Channels.get(id) do
      nil -> {"channel", nil, "Channel"}
      channel -> {"channel", channel.id, channel_title(channel)}
    end
  end

  defp describe(CanopyWeb.ChannelLive.Transcript, _action, %{"id" => id} = params) do
    agent = params["agent_id"] && Agents.get(params["agent_id"])
    channel = Channels.get(id)

    title =
      case {agent, channel} do
        {%{name: name}, %{} = channel} -> "@#{name}'s transcript in #{channel_title(channel)}"
        _ -> "Transcript"
      end

    {"transcript", channel && channel.id, title}
  end

  defp describe(CanopyWeb.ChannelLive.New, _action, _params), do: {"home", nil, "New channel"}

  defp describe(CanopyWeb.AgentsLive, action, %{"id" => id}) when action in [:show, :edit] do
    case Agents.get(id) do
      nil -> {"agents", nil, "Agents"}
      agent -> {"agent", agent.id, "@" <> agent.name}
    end
  end

  defp describe(view, _action, _params)
       when view in [CanopyWeb.AgentsLive, CanopyWeb.AgentImportLive, CanopyWeb.AgentGalleryLive],
       do: {"agents", nil, "Agents"}

  defp describe(CanopyWeb.TeamsLive, :edit, %{"id" => id}) do
    case Teams.get(id) do
      nil -> {"team", nil, "Teams"}
      team -> {"team", team.id, "@" <> team.name}
    end
  end

  defp describe(CanopyWeb.TeamsLive, _action, _params), do: {"team", nil, "Teams"}

  defp describe(CanopyWeb.PlaybooksLive, :start, %{"id" => id}) do
    case Playbooks.get(id) do
      nil -> {"playbooks", nil, "Playbooks"}
      playbook -> {"playbook", playbook.id, playbook.name}
    end
  end

  defp describe(CanopyWeb.PlaybooksLive, _action, _params), do: {"playbooks", nil, "Playbooks"}

  defp describe(CanopyWeb.PlaybookBuilderLive, :edit, %{"id" => id}) do
    case Playbooks.get(id) do
      nil -> {"playbook_builder", nil, "Playbook builder"}
      playbook -> {"playbook_builder", playbook.id, playbook.name}
    end
  end

  defp describe(CanopyWeb.PlaybookBuilderLive, _action, _params),
    do: {"playbook_builder", nil, "New playbook"}

  defp describe(CanopyWeb.RepositoriesLive, :show, %{"id" => id}) do
    case Enum.find(Repositories.list(), &(&1.id == id)) do
      nil -> {"repository", nil, "Repositories"}
      repository -> {"repository", repository.id, repository.name}
    end
  end

  defp describe(CanopyWeb.RepositoriesLive, _action, _params),
    do: {"repository", nil, "Repositories"}

  defp describe(CanopyWeb.SettingsLive, _action, _params), do: {"settings", nil, "Settings"}
  defp describe(CanopyWeb.CostsLive, _action, _params), do: {"costs", nil, "Costs"}
  defp describe(CanopyWeb.FilesLive, _action, _params), do: {"files", nil, "Files"}
  defp describe(CanopyWeb.ThreadsLive, _action, _params), do: {"threads", nil, "Threads"}
  defp describe(CanopyWeb.SearchLive, _action, _params), do: {"search", nil, "Search"}
  defp describe(_view, _action, _params), do: {"home", nil, "Canopy"}

  defp channel_title(%{kind: "dm"} = channel), do: Channels.dm_label(channel)
  defp channel_title(channel), do: "#" <> channel.name
end
