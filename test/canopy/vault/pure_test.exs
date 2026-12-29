defmodule Canopy.Vault.PureTest do
  use ExUnit.Case, async: true

  alias Canopy.Vault.{File, Links, Slug}

  describe "Slug" do
    test "normalises case, accents, NFC/NFD and punctuation" do
      assert Slug.normalize("E2E Gotchas") == "e2e-gotchas"
      assert Slug.normalize("  My   Note.md ") == "my-note"
      assert Slug.normalize("Café crème") == "cafe-creme"
      nfd = :unicode.characters_to_nfd_binary("Café")
      assert Slug.normalize(nfd) == Slug.normalize("Café")
      assert Slug.normalize("--a__b--") == "a-b"
    end

    test "caps at 80 characters and has no slug for nothing left" do
      assert String.length(Slug.normalize(String.duplicate("ab ", 60))) <= 80
      refute String.ends_with?(Slug.normalize(String.duplicate("ab ", 60)), "-")
      assert Slug.normalize("日本語") == nil
      assert Slug.normalize("!!!") == nil
      assert Slug.normalize(nil) == nil
    end

    test "valid? and unique" do
      assert Slug.valid?("e2e-gotchas")
      refute Slug.valid?("-x")
      refute Slug.valid?("Has Caps")
      taken = MapSet.new(["a", "a-2"])
      assert Slug.unique("a", &MapSet.member?(taken, &1)) == "a-3"
      assert Slug.unique("b", &MapSet.member?(taken, &1)) == "b"
    end
  end

  describe "File.parse" do
    test "a file with no frontmatter is all body, titled from its name" do
      parsed = File.parse("# Heading\n\nFirst line here.\n", "My Note.md")
      assert parsed.title == "My Note"
      assert parsed.description == "First line here."
      assert parsed.body =~ "First line here."
      assert parsed.error == nil
    end

    test "fields are read and coerced" do
      text = "---\ntitle: E2E\ntags: e2e\npinned: true\nsuperseded_by: new-way\n---\nBody.\n"
      parsed = File.parse(text, "x.md")
      assert parsed.title == "E2E"
      assert parsed.tags == ["e2e"]
      assert parsed.pinned
      assert parsed.superseded_by == "new-way"
      assert parsed.body == "Body.\n"
    end

    test "broken YAML is indexed as all body, with an error" do
      text = "---\ntitle: [unclosed\n---\nStill readable.\n"
      parsed = File.parse(text, "broken.md")
      assert parsed.error =~ "invalid YAML"
      assert parsed.body =~ "Still readable."
      assert parsed.title == "broken"
    end

    test "anchors are refused, BOM and CRLF accepted, an unclosed block errs" do
      assert File.parse("---\na: &x 1\nb: *x\n---\nB\n", "a.md").error =~ "anchors"
      parsed = File.parse("﻿---\r\ntitle: T\r\n---\r\nBody\r\n", "a.md")
      assert parsed.title == "T"
      assert parsed.body == "Body\n"
      assert File.parse("---\ntitle: T\nno close\n", "a.md").error =~ "closing"
    end

    test "a file over 256 KB is cut and flagged" do
      parsed = File.parse(String.duplicate("x", 300 * 1024), "big.md")
      assert parsed.error == "file is over 256 KB"
      assert byte_size(parsed.body) == 256 * 1024
    end
  end

  describe "File.splice" do
    test "only the changed key's line differs; nested properties, floats, comments and CRLF stay" do
      original =
        "---\r\ntitle: Old\r\n# a comment\r\naliases:\r\n  - one\r\n  - two\r\nscore: 4.5\r\nnested:\r\n  deep: [1, 2]\r\ntags:\r\n  - a\r\n  - b\r\n---\r\nBody stays.\r\n"

      spliced = File.splice(original, [{"title", "New"}, {"tags", ["x"]}], nil)

      assert spliced ==
               "---\r\ntitle: New\r\n# a comment\r\naliases:\r\n  - one\r\n  - two\r\nscore: 4.5\r\nnested:\r\n  deep: [1, 2]\r\ntags: [x]\r\n---\r\nBody stays.\r\n"
    end

    test "a new key goes before the closing line, and the body is replaced only when given" do
      original = "---\ntitle: T\n---\nOld body.\n"

      assert File.splice(original, [{"pinned", true}], nil) ==
               "---\ntitle: T\npinned: true\n---\nOld body.\n"

      assert File.splice(original, [], "New body.") == "---\ntitle: T\n---\nNew body.\n"
    end

    test "a file with no frontmatter gets a block with just the changed keys" do
      assert File.splice("Plain text.\n", [{"title", "T"}], nil) ==
               "---\ntitle: T\n---\nPlain text.\n"
    end

    test "values that need quoting are quoted" do
      assert File.encode("description", "a: b # c") == ~s(description: "a: b # c")
      assert File.encode("superseded_by", nil) == "superseded_by:"
      assert File.encode("tags", ["2026", "e2e"]) == ~s(tags: ["2026", e2e])
    end
  end

  describe "Links" do
    test "finds plain, heading, alias and path-form links" do
      body = "See [[a]], [[b#Setup]], [[c|the c note]], [[team/x]] and [[My Note]]."

      assert Links.extract(body) == [
               %{target: "a", heading: nil, alias: nil},
               %{target: "b", heading: "Setup", alias: nil},
               %{target: "c", heading: nil, alias: "the c note"},
               %{target: "team/x", heading: nil, alias: nil},
               %{target: "My Note", heading: nil, alias: nil}
             ]
    end

    test "ignores links in code fences and inline code" do
      body = "Real [[a]].\n\n```\n[[fenced]]\n```\n\nAnd `[[inline]]` too."
      assert Enum.map(Links.extract(body), & &1.target) == ["a"]
    end
  end
end
