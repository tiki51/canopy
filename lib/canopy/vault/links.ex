defmodule Canopy.Vault.Links do
  @moduledoc """
  The `[[note]]` links in a note body: `[[slug]]`, `[[slug#heading]]`,
  `[[slug|alias]]`, and Obsidian path form (`[[team/x]]`,
  `[[repos/canopy/x]]`). Links inside code fences and inline code are not
  links. `![[embeds]]` count as links too, as in Obsidian.

  Pure.
  """

  @link ~r/\[\[([^\[\]|#\n]+)(?:#([^\[\]|\n]+))?(?:\|([^\[\]\n]+))?\]\]/

  @doc "The links in order: `[%{target, heading, alias}]`, targets trimmed."
  def extract(body) when is_binary(body) do
    body
    |> strip_code()
    |> then(&Regex.scan(@link, &1))
    |> Enum.map(fn match ->
      [_, target | rest] = match ++ List.duplicate("", 4 - length(match))
      [heading, label | _] = rest

      %{
        target: String.trim(target),
        heading: blank(heading),
        alias: blank(label)
      }
    end)
    |> Enum.reject(&(&1.target == ""))
  end

  def extract(_), do: []

  defp blank(text) do
    case String.trim(text) do
      "" -> nil
      text -> text
    end
  end

  # Fenced blocks and inline code spans become blanks of the same shape, so
  # nothing inside them reads as a link.
  defp strip_code(body) do
    body
    |> String.replace(~r/^(```|~~~)[^\n]*\n.*?(?:^\1[^\n]*$|\z)/ms, "")
    |> String.replace(~r/(`+)(?:(?!\1).)+?\1/s, "")
  end
end
