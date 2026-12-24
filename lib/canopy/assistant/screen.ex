defmodule Canopy.Assistant.Screen do
  @moduledoc """
  The screen the user was on when they sent the assistant a message: what
  the window's chip shows (`describe/1`), and the block appended to the PA's
  wake prompt (`prompt/1`). Built when the message is sent and stored in the
  message event's payload (`"screen"`), never in the system text, so the
  cached prefix doesn't change.

  The browser sends `%{"screen", "id", "path", "title", "extra"}`;
  `normalize/1` keeps only what it can trust.
  """

  import Ecto.Query

  alias Canopy.{Agents, Channels, Messages, Playbooks, Repo, Teams}
  alias Canopy.Messages.Message
  alias Canopy.Playbooks.Runs

  @screens ~w(channel agent agents team playbook playbook_builder playbooks settings search
              costs files threads repository transcript home)
  @extra_keys ~w(repository_id thread_id section)
  @title_max 120
  @prompt_max 6_000
  @brief_max 500
  @last_messages 20
  @line_max 160

  def screens, do: @screens

  @doc """
  The screen as the server keeps it, or nil (no screen, or an unknown one).
  Keeps the known keys, drops a non-local `path`, caps `title` at
  #{@title_max} characters, and checks that `id` names something that
  exists for its screen (a stale id becomes nil).
  """
  def normalize(%{"screen" => screen} = map) when screen in @screens do
    extra =
      case map["extra"] do
        %{} = extra ->
          extra
          |> Map.take(@extra_keys)
          |> Enum.filter(fn {_k, v} -> is_binary(v) and v != "" end)
          |> Map.new()

        _ ->
          %{}
      end

    %{
      "screen" => screen,
      "id" => checked_id(screen, map["id"]),
      "path" => local_path(map["path"]),
      "title" => title(map["title"]),
      "extra" => extra
    }
  end

  def normalize(%{screen: _} = map),
    do: map |> Map.new(fn {k, v} -> {to_string(k), v} end) |> normalize()

  def normalize(_), do: nil

  defp checked_id(_screen, id) when not is_binary(id) or id == "", do: nil

  defp checked_id(screen, id) do
    exists? =
      case screen do
        s when s in ["channel"] -> not is_nil(Channels.get(id))
        "agent" -> not is_nil(Agents.get(id))
        "team" -> not is_nil(Teams.get(id))
        s when s in ["playbook", "playbook_builder"] -> not is_nil(Playbooks.get(id))
        "repository" -> Repo.exists?(from r in Canopy.Repositories.Repository, where: r.id == ^id)
        _ -> true
      end

    if exists?, do: id, else: nil
  rescue
    _ -> nil
  end

  defp local_path("/" <> rest = path) do
    if String.starts_with?(rest, "/") or String.contains?(path, ["\\", "://"]),
      do: nil,
      else: String.slice(path, 0, 500)
  end

  defp local_path(_), do: nil

  defp title(text) when is_binary(text) do
    line = text |> String.replace(~r/\s+/u, " ") |> String.trim()
    if String.length(line) > @title_max, do: String.slice(line, 0, @title_max), else: line
  end

  defp title(_), do: nil

  @doc """
  What the chip shows: `%{title, attached}`. `attached` names what the
  assistant gets with the message ("task, 3 agents, last 20 messages").
  """
  def describe(nil), do: nil

  def describe(%{"screen" => "channel", "id" => id} = screen) when is_binary(id) do
    channel = Channels.get(id)

    attached =
      case thread_id(screen) do
        nil ->
          base = "task, #{length(channel.agents)} agents, last #{@last_messages} messages"

          case run_label(channel.id) do
            nil -> base
            run -> base <> ", " <> run
          end

        thread ->
          "thread, #{reply_count(thread)} replies"
      end

    %{title: screen["title"] || "#" <> channel.name, attached: attached}
  end

  def describe(%{"screen" => "agent"} = screen),
    do: %{title: screen["title"] || "Agent", attached: "role and settings"}

  def describe(%{"screen" => s} = screen) when s in ["playbook", "playbook_builder"],
    do: %{title: screen["title"] || "Playbook", attached: "playbook text"}

  def describe(%{"screen" => "search"} = screen),
    do: %{title: screen["title"] || "Search", attached: "query"}

  def describe(%{} = screen), do: %{title: screen["title"] || "Page", attached: "page"}

  defp thread_id(screen), do: get_in(screen, ["extra", "thread_id"])

  defp reply_count(root_id),
    do: Repo.one(from m in Message, where: m.thread_id == ^root_id, select: count(m.id))

  defp run_label(channel_id) do
    case Runs.active_for_channel(channel_id) do
      nil ->
        nil

      run ->
        steps = run.steps || []

        case Runs.current_step(run) do
          nil -> nil
          step -> "run step #{step.position + 1} of #{length(steps)}"
        end
    end
  end

  @doc """
  The snapshot stored on the message event: `%{"screen", "id", "path",
  "title", "attached", "prompt"}`, or nil for no screen.
  """
  def snapshot(nil), do: nil

  def snapshot(screen) do
    %{title: title, attached: attached} = describe(screen)

    %{
      "screen" => screen["screen"],
      "id" => screen["id"],
      "path" => screen["path"],
      "title" => title,
      "attached" => attached,
      "prompt" => prompt(screen)
    }
  end

  @doc """
  The facts behind `describe/1`, for the PA's wake prompt, capped at
  #{@prompt_max} bytes. Everything beyond is a pointer the PA can follow with
  its tools.
  """
  def prompt(nil), do: ""

  def prompt(screen) do
    lines =
      [
        "Page: #{screen["screen"]}" <> if(screen["path"], do: " (#{screen["path"]})", else: ""),
        if(screen["title"], do: "Title: #{screen["title"]}"),
        # what the window's chip promised
        "Attached: " <> describe(screen).attached
      ] ++ facts(screen)

    lines |> Enum.reject(&is_nil/1) |> Enum.join("\n") |> cap()
  end

  defp facts(%{"screen" => "channel", "id" => id} = screen) when is_binary(id) do
    channel = Channels.get(id)
    task = channel.task
    roles = Map.new(channel.agents, &{&1.id, &1.role})

    [
      "Channel: ##{channel.name} (#{channel.id}) in #{channel.repository && channel.repository.name}",
      if(channel.brief, do: "Brief: " <> String.slice(channel.brief, 0, @brief_max)),
      if(task,
        do:
          "Task: #{task.title} (#{task.status})" <>
            if(channel.owner, do: ", owner @#{channel.owner.name}", else: "")
      ),
      "Members: " <>
        Enum.map_join(channel.agents, ", ", fn a ->
          "@#{a.name}" <> if(roles[a.id], do: " (#{roles[a.id]})", else: "")
        end)
    ] ++ messages_block(channel.id, thread_id(screen))
  end

  defp facts(%{"screen" => "agent", "id" => id}) when is_binary(id) do
    agent = Agents.get(id)

    [
      "Agent: @#{agent.name} (#{agent.id}), #{agent.role || "no role"}",
      "Engine: #{Agents.effective_engine(agent)}, model: #{Agents.effective_model(agent).model_id || "default"}"
    ]
  end

  defp facts(%{"screen" => s, "id" => id})
       when s in ["playbook", "playbook_builder"] and is_binary(id) do
    playbook = Playbooks.get(id)

    [
      "Playbook: #{playbook.name} (#{playbook.id})",
      "Text:",
      String.slice(playbook.body, 0, 3_000)
    ]
  end

  defp facts(%{"screen" => "search", "path" => path}) when is_binary(path) do
    case URI.parse(path).query do
      nil -> []
      query -> ["Query: " <> (URI.decode_query(query)["q"] || "")]
    end
  end

  defp facts(_screen), do: []

  defp messages_block(channel_id, nil) do
    messages =
      Repo.all(
        from m in Message,
          where: m.channel_id == ^channel_id and is_nil(m.thread_id) and m.kind != "system",
          order_by: [desc: m.inserted_at, desc: m.id],
          limit: @last_messages,
          preload: [:agent, :user]
      )
      |> Enum.reverse()

    ["Last #{length(messages)} messages:" | Enum.map(messages, &message_line/1)]
  end

  defp messages_block(_channel_id, root_id) do
    case Messages.get(root_id) do
      nil ->
        []

      root ->
        replies =
          Repo.all(
            from m in Message,
              where: m.thread_id == ^root_id,
              order_by: [desc: m.inserted_at, desc: m.id],
              limit: @last_messages,
              preload: [:agent, :user]
          )
          |> Enum.reverse()

        ["Thread:", message_line(root) | Enum.map(replies, &message_line/1)]
    end
  end

  defp message_line(%Message{} = m) do
    author =
      cond do
        m.agent -> "@" <> m.agent.name
        true -> "user"
      end

    text = (m.body || "") |> String.replace(~r/\s+/u, " ") |> String.trim()
    "#{m.id} #{author}: #{String.slice(text, 0, @line_max)}"
  end

  defp cap(text) when byte_size(text) <= @prompt_max, do: text

  defp cap(text) do
    text
    |> binary_part(0, @prompt_max - 3)
    |> String.chunk(:valid)
    |> Enum.filter(&String.valid?/1)
    |> Enum.join()
    |> Kernel.<>("…")
  end
end
