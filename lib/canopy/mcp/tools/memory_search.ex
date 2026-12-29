defmodule Canopy.MCP.Tools.MemorySearch do
  @moduledoc """
  Search memory: your own notes, this repository's and the team's, ranked by
  relevance. Open a result with canopy_memory_get.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.MCP.Tool
  alias Canopy.Vault
  alias Canopy.Vault.Tools

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()

    field :query, {:required, :string},
      description: "Words to look for (\"quoted phrase\", prefix*)."

    field :scope, :string,
      description:
        "\"all\" (default: yours, the repository's and the team's), \"mine\", \"repo\" or \"team\"."

    field :tag, :string, description: "Only notes with this tag."
    field :limit, :integer, description: "Most results (default 8, max 30)."

    field :include_superseded, :boolean,
      description: "Also notes marked superseded (default false)."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      if Vault.enabled?(), do: search(ctx, params), else: {:error, Tools.off()}
    end)
  end

  defp search(ctx, params) do
    query = Tool.blank_to_nil(Map.get(params, :query))

    with {:query, q} when is_binary(q) <- {:query, query},
         {:ok, scopes} <- Tools.scopes(ctx, Tool.blank_to_nil(Map.get(params, :scope)), "all") do
      limit = params |> Map.get(:limit) |> Kernel.||(8) |> max(1) |> min(30)

      %{results: results, total: total} =
        Vault.search(q,
          scopes: scopes,
          tag: Tool.blank_to_nil(Map.get(params, :tag)),
          limit: limit,
          include_superseded: Map.get(params, :include_superseded) == true,
          marks: {"", ""}
        )

      {:ok, reply(ctx, q, results, total)}
    else
      {:query, nil} -> {:error, "query is empty"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp reply(_ctx, q, [], _total),
    do: "No notes match #{inspect(q)}. Try fewer or other words, or scope \"all\"."

  defp reply(ctx, q, results, total) do
    lines =
      Enum.map(results, fn %{note: note, snippet: snippet} ->
        meta =
          [
            "(#{Tools.label(ctx, note.scope)})",
            note.description,
            Tools.tags(note.tags),
            Calendar.strftime(note.updated_at, "%-d %b"),
            note.superseded_by && "superseded by [[#{note.superseded_by}]]"
          ]
          |> Enum.reject(&(&1 in [nil, ""]))
          |> Enum.join(" · ")

        snippet = snippet |> String.replace(~r/\s+/, " ") |> String.trim()
        "- #{Tools.link(ctx, note)} #{meta}\n  #{snippet}"
      end)

    "#{length(results)} of #{total} notes for #{inspect(q)}\n" <> Enum.join(lines, "\n")
  end
end
