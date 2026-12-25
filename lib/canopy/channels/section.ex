defmodule Canopy.Channels.Section do
  @moduledoc """
  A named group of a project's channels in the sidebar. Names are unique per
  repository whatever their (ASCII) case; `position` is 0-based and kept
  contiguous by `Canopy.Channels.Sections`. `icon`, when set, is one emoji
  shown before the name (`emoji?/1`).
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: {Canopy.ID, :generate, ["sec"]}}
  @foreign_key_type :string

  @name_max 40
  # one grapheme can carry any number of combining marks; the longest RGI
  # emoji (👩🏽‍❤️‍💋‍👨🏿) is 35 bytes
  @icon_max_bytes 64

  @type t :: %__MODULE__{}

  schema "channel_sections" do
    field :name, :string
    field :icon, :string
    field :position, :integer, default: 0
    field :collapsed, :boolean, default: false
    # true only on the struct `Sections.find_or_create/2` returns when it inserted
    field :created?, :boolean, virtual: true, default: false

    belongs_to :repository, Canopy.Repositories.Repository
    has_many :channels, Canopy.Channels.Channel

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The most characters a section name may hold."
  def name_max, do: @name_max

  def changeset(section, attrs) do
    section
    |> cast(attrs, [:repository_id, :name, :position, :collapsed, :icon])
    |> update_change(:name, &normalize_name/1)
    |> validate_required([:repository_id, :name])
    |> validate_name()
    |> validate_icon()
    |> foreign_key_constraint(:repository_id)
    |> unique_constraint([:repository_id, :name],
      error_key: :name,
      message: "is already a section in this project"
    )
  end

  def name_changeset(section, attrs) do
    section
    |> cast(attrs, [:name])
    |> update_change(:name, &normalize_name/1)
    |> validate_required([:name])
    |> validate_name()
    |> unique_constraint([:repository_id, :name],
      error_key: :name,
      message: "is already a section in this project"
    )
  end

  @doc "A rename, with an icon when attrs carry one (`Sections.rename/3`)."
  def rename_changeset(section, attrs) do
    section
    |> name_changeset(attrs)
    |> cast(attrs, [:icon])
    |> validate_icon()
  end

  @doc "The trimmed name; blank comes back as nil."
  def normalize_name(name) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  def normalize_name(other), do: other

  defp validate_name(changeset) do
    changeset
    |> validate_length(:name, max: @name_max)
    |> validate_format(:name, ~r/\A[^\r\n]*\z/, message: "must be on one line")
  end

  # Ecto's empty_values is only [""], so whitespace survives the cast: trim
  # here, and blank clears the icon like "" does.
  defp normalize_icon(icon) when is_binary(icon) do
    case String.trim(icon) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_icon(other), do: other

  defp validate_icon(changeset) do
    changeset
    |> update_change(:icon, &normalize_icon/1)
    |> validate_change(:icon, fn :icon, icon ->
      if emoji?(icon), do: [], else: [icon: "must be a single emoji"]
    end)
  end

  @doc """
  Whether `icon` is exactly one emoji: one grapheme that starts with an
  Extended_Pictographic codepoint, a flag (two regional indicators), or a
  keycap (`#️⃣`). At most #{@icon_max_bytes} bytes, and never raises, even on
  invalid UTF-8.
  """
  def emoji?(icon) when is_binary(icon) and byte_size(icon) <= @icon_max_bytes do
    # String.graphemes/1 raises on some invalid UTF-8, so check that first
    with true <- String.valid?(icon),
         [grapheme] <- String.graphemes(icon) do
      pictographic?(grapheme) or flag?(grapheme) or keycap?(grapheme)
    else
      _ -> false
    end
  end

  def emoji?(_icon), do: false

  # Elixir has no \p{Extended_Pictographic}, but grapheme rule GB11 joins
  # "c ZWJ 😀" into one cluster only when c is Extended_Pictographic, so the
  # check follows OTP's own Unicode tables.
  defp pictographic?(<<cp::utf8, _::binary>>),
    do: match?([_], String.graphemes(<<cp::utf8, 0x200D::utf8, 0x1F600::utf8>>))

  defp pictographic?(_grapheme), do: false

  defp flag?(<<a::utf8, b::utf8>>) when a in 0x1F1E6..0x1F1FF and b in 0x1F1E6..0x1F1FF,
    do: true

  defp flag?(_grapheme), do: false

  defp keycap?(<<key, rest::binary>>) when key in ~c"0123456789#*",
    do: rest in ["\u{20E3}", "\u{FE0F}\u{20E3}"]

  defp keycap?(_grapheme), do: false
end
