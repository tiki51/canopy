defmodule Canopy.Vault.Slug do
  @moduledoc """
  Note slugs. A slug is the canonical name of a note within its scope:
  lowercase ASCII letters, digits and dashes, at most #{80} characters.
  Comparisons always go through `normalize/1`, never byte equality, because
  APFS treats `Foo.md` and `foo.md` (and NFC and NFD forms) as one file.

  Pure.
  """

  @max 80
  @valid ~r/\A[a-z0-9][a-z0-9-]{0,79}\z/

  @doc "The longest slug."
  def max, do: @max

  @doc """
  The canonical form of any text: NFC, lowercase, accents dropped, every run
  of anything but `a-z0-9` turned into one dash, trimmed, at most #{@max}
  characters. nil when nothing is left.
  """
  @spec normalize(term) :: String.t() | nil
  def normalize(text) when is_binary(text) do
    slug =
      text
      |> String.trim()
      |> String.replace_suffix(".md", "")
      |> :unicode.characters_to_nfd_binary()
      |> case do
        bin when is_binary(bin) -> bin
        _ -> text
      end
      |> String.replace(~r/\p{Mn}/u, "")
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/, "-")
      |> String.trim("-")
      |> String.slice(0, @max)
      |> String.trim_trailing("-")

    if slug == "", do: nil, else: slug
  end

  def normalize(_), do: nil

  @doc "True for a slug Canopy may create a file for."
  def valid?(slug) when is_binary(slug), do: Regex.match?(@valid, slug)
  def valid?(_), do: false

  @doc """
  The slug for `text` with `-2`, `-3`, … appended until `taken?` says no.
  """
  def unique(base, taken?) when is_binary(base) and is_function(taken?, 1) do
    if taken?.(base) do
      Enum.find_value(2..10_000, fn n ->
        suffix = "-#{n}"
        candidate = String.slice(base, 0, @max - byte_size(suffix)) <> suffix
        if taken?.(candidate), do: nil, else: candidate
      end)
    else
      base
    end
  end
end
