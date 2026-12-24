defmodule CanopyWeb.DmController do
  @moduledoc """
  Opens the direct-message channel between the user and an agent, creating it
  on first use, then redirects into it. The assistant has no DM: a link to
  one opens its window on the page the link was on (`?pa=open`).

  A DM lives in a repository like any channel (the agent needs a working
  directory), so `?repository=<id>` picks one; without it the current
  repository is the first one on file.
  """

  use CanopyWeb, :controller

  alias Canopy.{Agents, Channels, Repositories}

  def show(conn, %{"agent_id" => agent_id} = params) do
    agent = Agents.get(agent_id)

    if agent && Agents.assistant?(agent),
      do: open_assistant(conn),
      else: open_dm(conn, agent, params)
  end

  # The assistant has no DM: its chats live in the bubble. Back to the page
  # the link was on (this host's path only, never another site), with the
  # window open.
  defp open_assistant(conn) do
    path = referer_path(conn) || "/"
    uri = URI.parse(path)
    query = (uri.query || "") |> URI.decode_query() |> Map.put("pa", "open")
    redirect(conn, to: (uri.path || "/") <> "?" <> URI.encode_query(query))
  end

  defp referer_path(conn) do
    with [referer | _] <- get_req_header(conn, "referer"),
         %URI{host: host, path: "/" <> rest = path} = uri <- URI.parse(referer),
         true <- host == conn.host and not String.starts_with?(rest, "/") do
      if uri.query, do: path <> "?" <> uri.query, else: path
    else
      _ -> nil
    end
  end

  defp open_dm(conn, agent, params) do
    with {:agent, %{} = agent} <- {:agent, agent},
         {:repository, %{} = repository} <- {:repository, pick_repository(params["repository"])},
         {:ok, channel} <- Channels.ensure_dm(repository.id, agent) do
      redirect(conn, to: ~p"/channels/#{channel.id}")
    else
      {:agent, nil} ->
        conn |> put_flash(:error, "That agent no longer exists.") |> redirect(to: ~p"/agents")

      {:repository, nil} ->
        conn
        |> put_flash(:error, "Add a repository before messaging an agent.")
        |> redirect(to: ~p"/repositories")

      {:error, _changeset} ->
        conn
        |> put_flash(:error, "Could not open a direct message with that agent.")
        |> redirect(to: ~p"/agents")
    end
  end

  defp pick_repository(nil), do: List.first(Repositories.list())

  defp pick_repository(id) when is_binary(id),
    do: Enum.find(Repositories.list(), &(&1.id == id)) || pick_repository(nil)
end
