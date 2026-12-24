defmodule Canopy.MCP.Tools.PlaybookUpdate do
  @moduledoc """
  Replace a playbook's text, and/or enable or disable it. A new text asks
  the user to confirm first: end your turn after calling it. Personal
  assistant only, in its chat.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Assistant.Actions
  alias Canopy.MCP.Tool
  alias Canopy.Playbooks.Definition

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
    field :playbook, {:required, :string}, description: "The playbook's name or id."

    field :body, :string,
      description: "The whole new text (frontmatter and steps), as canopy_playbook_get shows it."

    field :enabled, :boolean, description: "Enable (true) or disable (false) it."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      body = Tool.blank_to_nil(Map.get(params, :body))
      enabled = Map.get(params, :enabled)

      with :ok <- Tool.assistant_only(ctx, session_only: true),
           {:ok, playbook} <- Tool.resolve_playbook(Map.get(params, :playbook)),
           :ok <- something(body, enabled),
           :ok <- check_body(body) do
        args =
          %{"playbook_id" => playbook.id, "lock_version" => playbook.lock_version}
          |> then(&if body, do: Map.put(&1, "body", body), else: &1)
          |> then(&if is_boolean(enabled), do: Map.put(&1, "enabled", enabled), else: &1)

        if body && body != playbook.body do
          Tool.pa_confirm(ctx, %{
            action: "playbook_update",
            args: args,
            title: "Replace the text of the playbook #{playbook.name}?",
            body: "Runs already started keep the text they started with.",
            confirm_label: "Replace",
            href: Actions.playbook_href(playbook)
          })
        else
          Tool.pa_receipts(ctx, Actions.playbook_update(Map.delete(args, "body"), ctx.agent.id))
        end
      end
    end)
  end

  defp something(nil, nil), do: {:error, "give a body, enabled, or both"}
  defp something(_body, _enabled), do: :ok

  defp check_body(nil), do: :ok

  defp check_body(body) do
    case Definition.parse(body) do
      {:ok, _} -> :ok
      {:error, reason} when is_binary(reason) -> {:error, "the text doesn't parse: " <> reason}
      {:error, reasons} -> {:error, "the text doesn't parse: " <> inspect(reasons)}
    end
  end
end
