defmodule Canopy.MCP.Tools.SessionTitle do
  @moduledoc """
  Name the current assistant chat, after the first exchange: a few words on
  what it is about. Personal assistant only, in its chat.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.{Assistant, Repo}
  alias Canopy.Channels.Channel
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()
    field :title, {:required, :string}, description: "The chat's title, at most 60 characters."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      with :ok <- Tool.assistant_only(ctx, session_only: true),
           title when is_binary(title) <-
             Tool.blank_to_nil(Map.get(params, :title)) || {:error, "title is empty"} do
        title = String.slice(title, 0, 60)

        case ctx.channel
             |> Repo.reload!()
             |> Channel.changeset(%{topic: title})
             |> Repo.update() do
          {:ok, _} ->
            Assistant.broadcast(:sessions_changed)
            {:ok, "Named this chat \"#{title}\"."}

          {:error, changeset} ->
            {:error, Tool.changeset_reason(changeset)}
        end
      end
    end)
  end
end
