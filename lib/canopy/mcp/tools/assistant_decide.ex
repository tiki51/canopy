defmodule Canopy.MCP.Tools.AssistantDecide do
  @moduledoc """
  Record your decision for the user on an ask you were woken for: answer
  it, hold it for the user, or (a post that asks nothing) noop. Personal
  assistant only, in a decision turn. Call it once per ask.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.Assistant.Decisions
  alias Canopy.MCP.Tool

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()

    field :ref, {:required, :string},
      description: "The ask: a question (qr_…), a sign-off (so_…) or a post (msg_…)."

    field :decision, {:required, :string},
      description: ~s{"answer", "hold", or "noop" (a post that asks nothing).}

    field :answers, :string,
      description:
        "A question: a JSON array with one entry per question, each a label, a list of labels, or free text."

    field :verdict, :string,
      description:
        ~s{A sign-off: "accept", "accept:<i>" (the option's 0-based index) or "reject".}

    field :reply, :string,
      description: "A post: the reply, posted as a thread reply under it (it mentions the asker)."

    field :why, {:required, :string},
      description:
        "One line, at most 200 characters, citing your source (brief, task, an earlier answer)."

    field :unsure, :boolean, description: "All mode: you aren't sure (it shows in the log)."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      cond do
        ctx.agent.kind != "assistant" ->
          {:error, "only the personal assistant can use this tool"}

        ctx.channel.kind == "pa" ->
          {:error, "decisions are made in the channel that asked, in a decision turn"}

        true ->
          with :ok <- Tool.pa_check_ref(ctx, params.ref) do
            Decisions.decide(
              %{agent: ctx.agent, channel_id: ctx.channel.id},
              Map.new(params, fn {k, v} -> {to_string(k), v} end)
            )
          end
      end
    end)
  end
end
