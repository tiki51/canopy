defmodule Canopy.MCP.Tools.MemoryRead do
  @moduledoc """
  Read your memory across repositories in full. The first part of it is
  already in your system prompt; call this when it says the memory continues.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Memory
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, _params ->
      if Canopy.Vault.enabled?(), do: vault(ctx), else: memory(ctx)
    end)
  end

  defp memory(ctx) do
    case Memory.get(ctx.agent.id) do
      "" -> {:ok, "Your memory is empty. Write to it with canopy_memory_write."}
      body -> {:ok, body}
    end
  end

  # The memory vault is on: memory is notes, so this is the index of yours.
  defp vault(ctx) do
    Canopy.Vault.sweep([{:agent, ctx.agent.id}])
    index = Canopy.Vault.Prompt.block({:agent, ctx.agent.id}, "mine", "Your memory")

    {:ok,
     index <>
       "\n\nThis tool is deprecated: search your notes with canopy_memory_search, open one with canopy_memory_get, write with canopy_memory_note_write."}
  end
end
