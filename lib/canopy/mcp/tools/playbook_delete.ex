defmodule Canopy.MCP.Tools.PlaybookDelete do
  @moduledoc """
  Delete a playbook (refused while a run of it is in progress). Asks the
  user to confirm first: end your turn after calling it. Personal assistant
  only, in its chat.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Assistant.Actions
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
    field :playbook, {:required, :string}, description: "The playbook's name or id."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      with :ok <- Tool.assistant_only(ctx, session_only: true),
           {:ok, playbook} <- Tool.resolve_playbook(Map.get(params, :playbook)) do
        Tool.pa_confirm(ctx, %{
          action: "playbook_delete",
          args: %{"playbook_id" => playbook.id, "lock_version" => playbook.lock_version},
          title: "Delete the playbook #{playbook.name}?",
          body: "Finished runs keep their own copy of its text.",
          confirm_label: "Delete",
          href: Actions.playbook_href(playbook)
        })
      end
    end)
  end
end
