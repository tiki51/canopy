defmodule Canopy.Channels.SectionTest do
  use ExUnit.Case, async: true

  alias Canopy.Channels.Section

  # The shared vector table (frontend tech design §1). Text pictographs that
  # Unicode 17 dropped (★, ♔) pass here and stay out of the reject list.
  @accept [
    "🚀",
    "🦄",
    "\u{2764}\u{FE0F}",
    "\u{2764}",
    "👩‍💻",
    "👍🏽",
    "👩🏽‍❤️‍💋‍👨🏿",
    "🇬🇧",
    "🇯🇵",
    "🏴󠁧󠁢󠁳󠁣󠁴󠁿",
    "🏳️‍🌈",
    "#\u{FE0F}\u{20E3}",
    "1\u{FE0F}\u{20E3}",
    "1\u{20E3}"
  ]

  @reject [
    "ab",
    "#",
    "1",
    "é",
    "a🚀",
    "🚀🚀",
    "🚀 x",
    "🇬",
    "🇬🇧🇺",
    "\u{1F3FB}",
    "\u{FE0F}",
    "\u{200D}",
    "😀" <> String.duplicate("\u{301}", 40)
  ]

  # invalid UTF-8: graphemes call <<0xFF>> one cluster, and raise on the second
  @invalid [<<0xFF>>, "🚀" <> <<0xFF>>, <<0xF0, 0x9F, 0x9A>>]

  defp icon_change(icon) do
    Section.changeset(%Section{}, %{repository_id: "repo_x", name: "Releases", icon: icon})
  end

  defp icon_errors(changeset), do: for({:icon, {msg, _}} <- changeset.errors, do: msg)

  test "accepts one emoji of every shape" do
    for icon <- @accept do
      assert Section.emoji?(icon), inspect(icon)
      changeset = icon_change(icon)
      assert changeset.valid?, inspect(icon)
      assert Ecto.Changeset.get_change(changeset, :icon) == icon
    end
  end

  test "rejects anything that isn't exactly one emoji" do
    for icon <- @reject do
      refute Section.emoji?(icon), inspect(icon)
      assert icon_errors(icon_change(icon)) == ["must be a single emoji"], inspect(icon)
    end
  end

  test "invalid UTF-8 is an error, never a raise" do
    for icon <- @invalid do
      refute Section.emoji?(icon), inspect(icon)
      assert icon_errors(icon_change(icon)) == ["must be a single emoji"], inspect(icon)
    end
  end

  test "blank clears, and the icon is stored trimmed" do
    for blank <- ["", "  ", nil] do
      changeset = icon_change(blank)
      assert changeset.valid?, inspect(blank)
      assert Ecto.Changeset.get_field(changeset, :icon) == nil
    end

    assert Ecto.Changeset.get_change(icon_change(" 🚀 "), :icon) == "🚀"

    changeset = Section.rename_changeset(%Section{name: "Releases", icon: "🚀"}, %{icon: "  "})
    assert changeset.valid?
    assert Ecto.Changeset.get_field(changeset, :icon) == nil
  end

  test "a non-string icon fails the cast" do
    for icon <- [%{"a" => 1}, 1, ["🚀"]] do
      assert icon_errors(icon_change(icon)) == ["is invalid"], inspect(icon)
    end
  end

  # The pictograph check follows OTP's Unicode tables (16 today), where ★ is
  # Extended_Pictographic. A Unicode bump that changes that fails here.
  test "the pictograph probe follows OTP's Unicode tables" do
    assert Section.emoji?("★")
    assert Section.emoji?("♔")
    refute Section.emoji?("a")
    refute Section.emoji?("")
  end
end
