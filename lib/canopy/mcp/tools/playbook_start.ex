defmodule Canopy.MCP.Tools.PlaybookStart do
  @moduledoc """
  Start a playbook run. You coordinate it: follow each step's instructions,
  delegate each step to its owner, and advance with canopy_playbook_advance.
  Canopy fills the roles (from the playbook's team and roles; `assign`
  overrides them) and adds anyone missing to the channel. With a
  `channel_name` the run gets a new channel, owned by you, and you are woken
  there; otherwise it runs in this channel and this call returns the first
  step's instructions. One run at a time per channel.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.MCP.{PlaybookText, Tool}
  alias Canopy.Playbooks
  alias Canopy.Playbooks.Runs

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
    field :name, {:required, :string}, description: "The playbook's name."

    field :brief, :string,
      description:
        "What this run is about, self-contained: everything the playbook's inputs ask for. Leave it out when the playbook is context enough."

    field :channel_name, :string,
      description:
        "Run it in a new channel with this name (you own it). Without it, the run happens in this channel."

    field :section, :string,
      description:
        "With channel_name: the sidebar section to file the new channel under, by name (canopy_channels_list shows the sections); an existing one matches in any case, otherwise it is created. Defaults to the playbook's section:, and an agent can't ask for no section when the playbook has one. Ignored without channel_name: a run never moves a channel."

    field :assign, :string,
      description: "Role overrides, comma separated: \"fix=@fullstack, test=@qa\"."

    field :coordinator, :string,
      description:
        "The personal assistant only (required from it): the agent that coordinates the run."

    field :channel, :string,
      description:
        "The personal assistant only: the existing channel to run it in (name, project/name or id), unless channel_name opens a new one."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn
      %{agent: %{kind: "assistant"}} = ctx, params -> assistant_start(ctx, params)
      ctx, params -> start(ctx, params)
    end)
  end

  # From the personal assistant: always a confirm card, and someone else
  # coordinates (it never coordinates a run itself).
  defp assistant_start(ctx, params) do
    channel_name = Tool.blank_to_nil(Map.get(params, :channel_name))

    with {:ok, playbook} <- find(Map.get(params, :name)),
         {:ok, coordinator} <- coordinator(Map.get(params, :coordinator)),
         {:ok, channel} <- target(ctx, Map.get(params, :channel), channel_name) do
      where = if channel_name, do: "a new channel ##{channel_name}", else: "##{channel.name}"

      Tool.pa_confirm(ctx, %{
        action: "playbook_start",
        args: %{
          "playbook_id" => playbook.id,
          "channel_id" => channel.id,
          "coordinator_id" => coordinator.id,
          "brief" => Tool.blank_to_nil(Map.get(params, :brief)),
          "channel_name" => channel_name,
          "assign" => Tool.blank_to_nil(Map.get(params, :assign))
        },
        title: "Start #{playbook.name} in #{where}, coordinated by @#{coordinator.name}?",
        body: Tool.blank_to_nil(Map.get(params, :brief)),
        confirm_label: "Start",
        href: Canopy.Assistant.Actions.channel_href(channel)
      })
    end
  end

  defp coordinator(ref) do
    case Tool.blank_to_nil(ref) do
      nil ->
        {:error, "name a coordinator: you never coordinate a run yourself"}

      ref ->
        with {:ok, agent} <- Tool.resolve_agent(ref, "coordinate") do
          cond do
            agent.kind == "assistant" -> {:error, "you never coordinate a run yourself"}
            not agent.active -> {:error, "@#{agent.name} is deactivated"}
            true -> {:ok, agent}
          end
        end
    end
  end

  defp target(ctx, nil, name) when is_binary(name), do: {:ok, ctx.channel}
  defp target(_ctx, nil, nil), do: {:error, "name the channel to run it in, or a channel_name"}
  defp target(ctx, ref, _name), do: Tool.resolve_channel(ctx, ref, reach: true)

  defp start(ctx, params) do
    with {:ok, playbook} <- find(Map.get(params, :name)),
         {:ok, run, new?} <-
           Runs.start(%{
             playbook: playbook,
             channel: ctx.channel,
             coordinator: ctx.agent,
             started_by_agent_id: ctx.agent.id,
             brief: Map.get(params, :brief),
             channel_name: Tool.blank_to_nil(Map.get(params, :channel_name)),
             section: Tool.blank_to_nil(Map.get(params, :section)),
             assign: Tool.blank_to_nil(Map.get(params, :assign))
           }) do
      {:ok, reply(run, new?, Tool.blank_to_nil(Map.get(params, :section)))}
    end
  end

  defp find(name) do
    case Tool.blank_to_nil(name) && Playbooks.get_by_name(name) do
      nil -> {:error, "no playbook named #{inspect(name)}; canopy_playbooks_list shows them"}
      playbook -> {:ok, playbook}
    end
  end

  defp reply(run, true, _section) do
    "started #{run.playbook_name} [#{run.id}] in the new channel ##{run.channel.name}#{section_note(run.channel.section)} (you own it; members joined). " <>
      "You will be woken there with the first step; there is nothing more to do here."
  end

  defp reply(run, false, section) do
    step = Runs.current_step(run)

    ignored =
      if section,
        do: "; section ignored: the run is in this channel, which keeps its place",
        else: ""

    "started #{run.playbook_name} [#{run.id}] in ##{run.channel.name}; you coordinate it#{ignored}.\n" <>
      "Now: " <>
      PlaybookText.step_header(run, step) <>
      "\n" <>
      PlaybookText.step_instructions(run, step) <>
      "\n\nWhen this step's work is done, call canopy_playbook_advance with the evidence in result."
  end

  defp section_note(%Canopy.Channels.Section{created?: true, name: name}),
    do: ", in the new section #{name}"

  defp section_note(%Canopy.Channels.Section{name: name}), do: ", in section #{name}"
  defp section_note(_), do: ""
end
