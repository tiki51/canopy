defmodule Canopy.MCP.Tools.MemoryGet do
  @moduledoc """
  Open one memory note: its text, what it links to and what links to it, and
  its rev (canopy_memory_note_write's replace and delete check it). `[[note]]`
  looks in your own notes, then this repository's, then the team's;
  `team/x`, `repos/<folder>/x` and `note#heading` work too.
  """

  use Anubis.Server.Component, type: :tool

  alias Canopy.MCP.Tool
  alias Canopy.Vault
  alias Canopy.Vault.Tools

  schema do
    field :canopy_session_id, :string, description: Tool.identity_description()

    field :note, {:required, :string},
      description:
        "The note: a name like e2e-gotchas or [[E2E gotchas]], path form team/x, or x#heading for one section."

    field :scope, :string,
      description:
        "Where a bare name is looked up: \"all\" (default), \"mine\", \"repo\" or \"team\"."
  end

  @impl true
  def execute(params, frame) do
    Tool.run(params, frame, fn ctx, params ->
      if Vault.enabled?(), do: get(ctx, params), else: {:error, Tools.off()}
    end)
  end

  defp get(ctx, params) do
    raw =
      params
      |> Map.get(:note)
      |> to_string()
      |> String.trim()
      |> String.trim_leading("[[")
      |> String.trim_trailing("]]")

    {ref, heading} = split_heading(raw)

    with {:ref, ref} when ref != "" <- {:ref, ref},
         {:ok, scopes} <- Tools.scopes(ctx, Tool.blank_to_nil(Map.get(params, :scope)), "all"),
         {:ok, scope, slug} <- Tools.locate(ctx, ref, scopes),
         :ok <- Tools.allowed(ctx, scope) do
      case Vault.get(scope, slug) do
        {:ok, found} ->
          Tools.remember_read(ctx, found.note)
          Vault.touch_read(found.note)
          {:ok, render(ctx, found, heading, ref)}

        {:error, :not_found, suggestions} ->
          {:error, not_found(ref, suggestions)}
      end
    else
      {:ref, _} -> {:error, "note is empty"}
      {:error, reason} -> {:error, reason}
    end
  end

  defp split_heading(text) do
    case String.split(text, "#", parts: 2) do
      [ref, heading] -> {String.trim(ref), String.trim(heading)}
      [ref] -> {String.trim(ref), nil}
    end
  end

  defp render(ctx, found, nil, _ref), do: Tools.header(ctx, found) <> "\n\n" <> found.note.body

  defp render(ctx, found, heading, ref) do
    case Tools.section(found.note.body, heading) do
      {:ok, section} ->
        Tools.header(ctx, found) <> "\n\n" <> section

      :error ->
        Tools.header(ctx, found) <>
          "\n\n(no heading #{inspect(heading)} in [[#{ref}]]; the whole note follows)\n\n" <>
          found.note.body
    end
  end

  defp not_found(ref, []), do: "no note [[#{ref}]] (canopy_memory_search finds the rest)"

  defp not_found(ref, suggestions) do
    did = Enum.map_join(suggestions, ", ", &"[[#{&1}]]")
    "no note [[#{ref}]]. Did you mean #{did}? (canopy_memory_search finds the rest)"
  end
end
