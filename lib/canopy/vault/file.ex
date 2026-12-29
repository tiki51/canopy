defmodule Canopy.Vault.File do
  @moduledoc """
  A note file: Markdown with optional YAML frontmatter.

  `parse/2` is tolerant and never fails: a file with no frontmatter is all
  body, and one whose frontmatter won't parse is all body too, with `error`
  set. `splice/3` writes changes back line by line: only the lines of the
  keys Canopy owns that are being changed are replaced, and every other byte
  (unknown keys, comments, nested Obsidian properties, CRLF line ends) stays
  as it was. `Canopy.Frontmatter` is used for parsing only, because its
  encoder is deliberately small and a parse→emit round trip would rewrite
  what it doesn't know.

  Pure.
  """

  alias Canopy.Frontmatter

  @owned ~w(title description tags pinned superseded_by updated updated_by)
  @max_read 256 * 1024
  @max_header 16 * 1024
  @description_chars 150

  @doc "The frontmatter keys Canopy owns, in the order it writes them."
  def owned_keys, do: @owned

  @doc "The most of a file the index reads."
  def max_read, do: @max_read

  @doc """
  Parses a note. Returns `%{title, description, tags, pinned, superseded_by,
  updated, updated_by, fields, body, error}`: `fields` is the whole
  frontmatter map (text keys), `error` a human-readable line or nil.
  """
  def parse(bytes, filename) when is_binary(bytes) do
    {bytes, over?} =
      if byte_size(bytes) > @max_read,
        do: {binary_part(bytes, 0, @max_read), true},
        else: {bytes, false}

    bytes = String.replace_invalid(bytes)

    {fields, body, error} =
      case split_lines(bytes) do
        {:none, _} ->
          {%{}, normalize(bytes), nil}

        {:unclosed, _} ->
          {%{}, normalize(bytes), "the frontmatter has no closing --- line"}

        {:ok, _open, header, _close, rest} ->
          yaml = header |> Enum.join() |> normalize()

          with :ok <- Frontmatter.check_size(yaml, @max_header, "the frontmatter"),
               :ok <- Frontmatter.check_no_anchors(yaml),
               {:ok, data} <- parse_yaml(yaml) do
            {data, rest |> Enum.join() |> normalize() |> String.trim_leading("\n"), nil}
          else
            {:error, [line | _]} -> {%{}, normalize(bytes), line}
          end
      end

    error = if over?, do: "file is over 256 KB", else: error
    stem = filename |> Path.basename() |> Path.rootname()

    %{
      title: text(fields["title"]) || stem,
      description: text(fields["description"]) || describe(body),
      tags: tags(fields["tags"]),
      pinned: fields["pinned"] in [true, "true", "yes"],
      superseded_by: text(fields["superseded_by"]),
      updated: text(fields["updated"]),
      updated_by: text(fields["updated_by"]),
      fields: fields,
      body: body,
      error: error
    }
  end

  defp parse_yaml(""), do: {:ok, %{}}
  defp parse_yaml(yaml), do: Frontmatter.parse(yaml)

  defp normalize(text), do: text |> String.trim_leading("﻿") |> String.replace("\r\n", "\n")

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      value -> value
    end
  end

  defp text(value) when is_number(value), do: to_string(value)
  defp text(_), do: nil

  @doc "The first line of a body that isn't a heading, as a description."
  def describe(body) do
    body
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.find("", &(&1 != "" and not String.starts_with?(&1, ["#", "---", "```"])))
    |> String.replace(~r/^[-*+]\s+/, "")
    |> truncate(@description_chars)
  end

  @doc "Text cut to `n` characters, with an ellipsis when cut."
  def truncate(text, n) do
    if String.length(text) > n, do: String.slice(text, 0, n - 1) <> "…", else: text
  end

  @doc "Tags as Canopy keeps them: lowercase, no `#`, no spaces, unique."
  def tags(value) do
    value
    |> List.wrap()
    |> Enum.flat_map(fn
      tag when is_binary(tag) -> String.split(tag, [",", " "], trim: true)
      tag when is_number(tag) -> [to_string(tag)]
      _ -> []
    end)
    |> Enum.map(&clean_tag/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

  defp clean_tag(tag) do
    tag
    |> String.trim()
    |> String.trim_leading("#")
    |> String.downcase()
    |> String.replace(~r/[^\p{L}\p{N}_\/-]/u, "")
  end

  # -- Writing ---------------------------------------------------------------

  @doc """
  The new bytes for a note: `changes` (`[{key, value}]`, keys from
  `owned_keys/0`) spliced into the frontmatter of `bytes` line by line, and
  the body replaced when `body` is a string (kept byte for byte when nil).
  A file with no frontmatter gets a block with just the changed keys.
  """
  def splice(bytes, changes, body) when is_binary(bytes) and is_list(changes) do
    nl = if String.contains?(bytes, "\r\n"), do: "\r\n", else: "\n"

    case split_lines(bytes) do
      {:ok, open, yaml, close, rest} ->
        yaml = Enum.reduce(changes, yaml, &put_key(&2, &1, nl))
        close = if String.ends_with?(close, "\n"), do: close, else: close <> nl
        rest_body = if is_binary(body), do: format_body(body, nl), else: Enum.join(rest)
        IO.iodata_to_binary([open, yaml, close, rest_body])

      _none ->
        existing = if is_binary(body), do: format_body(body, nl), else: bytes
        new_document(changes, existing, nl)
    end
  end

  @doc "A new note's bytes: the frontmatter fields, then the body."
  def render(changes, body), do: new_document(changes, format_body(body, "\n"), "\n")

  defp new_document(changes, body, nl) do
    lines = Enum.map(changes, fn {key, value} -> encode(key, value) <> nl end)
    IO.iodata_to_binary(["---", nl, lines, "---", nl, body])
  end

  defp format_body(body, nl) do
    case String.trim(body) do
      "" -> ""
      text -> text |> String.replace("\r\n", "\n") |> String.replace("\n", nl) |> Kernel.<>(nl)
    end
  end

  # Replaces the key's top-level line and its continuation lines (indented,
  # or `- ` items) with one line, or adds the line at the end.
  defp put_key(lines, {key, value}, nl) do
    line = encode(key, value) <> nl
    prefix = key <> ":"

    case Enum.find_index(lines, &key_line?(&1, prefix)) do
      nil ->
        lines ++ [line]

      i ->
        {before, [_ | after_key]} = Enum.split(lines, i)
        rest = Enum.drop_while(after_key, &continuation?/1)
        before ++ [line | rest]
    end
  end

  defp key_line?(line, prefix) do
    String.starts_with?(line, prefix) and
      (byte_size(line) == byte_size(prefix) or
         binary_part(line, byte_size(prefix), 1) in [" ", "\t", "\r", "\n"])
  end

  defp continuation?(line), do: String.starts_with?(line, [" ", "\t", "- "])

  @doc "One frontmatter line for an owned key, without the line end."
  def encode(key, value)
  def encode(key, nil), do: "#{key}:"
  def encode(key, value) when is_boolean(value), do: "#{key}: #{value}"

  def encode(key, value) when is_list(value),
    do: "#{key}: [" <> Enum.map_join(value, ", ", &Frontmatter.scalar/1) <> "]"

  def encode(key, value) when is_binary(value) do
    case String.replace(value, ~r/\s*\n\s*/, " ") |> String.trim() do
      "" -> "#{key}:"
      text -> "#{key}: " <> Frontmatter.scalar(text)
    end
  end

  # -- Lines -------------------------------------------------------------------

  # A file as lines with their line ends kept: `{:ok, open, yaml_lines,
  # close, body_lines}` when it opens with frontmatter, `{:unclosed, lines}` when the
  # block never closes, `{:none, lines}` otherwise.
  defp split_lines(bytes) do
    lines = String.split(bytes, ~r/(?<=\n)/)

    case lines do
      [first | rest] ->
        if first |> String.trim_leading("﻿") |> String.trim_trailing() == "---" do
          case Enum.find_index(rest, &(String.trim_trailing(&1) == "---")) do
            nil ->
              {:unclosed, lines}

            i ->
              {yaml, [close | body]} = Enum.split(rest, i)
              {:ok, first, yaml, close, body}
          end
        else
          {:none, lines}
        end

      [] ->
        {:none, []}
    end
  end
end
