defmodule CanopyWeb.MarkdownTest do
  use ExUnit.Case, async: true

  alias CanopyWeb.Markdown

  test "local images are kept and get lazy loading" do
    html = Markdown.to_html("![shot](/files/doc_1/shot.png)")

    assert html =~
             ~s(<img loading="lazy" class="message-image" src="/files/doc_1/shot.png" alt="shot" />)
  end

  test "remote images become links" do
    html =
      Markdown.to_html("![tracker](https://evil.example/p.gif) and ![](https://x.example/y.png)")

    refute html =~ "<img"

    assert html =~
             ~s(<a target="_blank" rel="noopener noreferrer" href="https://evil.example/p.gif">tracker</a>)

    assert html =~ ~s(href="https://x.example/y.png">https://x.example/y.png</a>)
  end

  test "raw html stays escaped and mentions are highlighted" do
    html = Markdown.to_html("<img src=/files/x> hi @backend", mentions: ["backend"])
    refute html =~ "<img"
    assert html =~ "@backend</span>"
  end

  test "only known names are highlighted as mentions, in any case" do
    html =
      Markdown.to_html("@Backend, @crew and @nobody", mentions: MapSet.new(["backend", "crew"]))

    assert html =~ ~s(<span class="#{Markdown.mention_class()}">@Backend</span>)
    assert html =~ ~s(<span class="#{Markdown.mention_class()}">@crew</span>)
    assert html =~ "and @nobody"
    refute Markdown.to_html("hi @backend") =~ "<span"

    assert Markdown.mention_parts("to @backend and @nobody: ok", ["backend"]) ==
             [{:plain, "to "}, {:mention, "@backend"}, {:plain, " and @nobody: ok"}]
  end

  test "@here gets the accent chip only for a message whose @here resolved" do
    here = ~s(<span class="#{Markdown.here_class()}">)

    html = Markdown.to_html("@here and @Here, not `@here`", here: true)
    assert html =~ here <> "@here</span>"
    assert html =~ here <> "@Here</span>"
    assert html =~ "<code>@here</code>"

    html = Markdown.to_html("```\n@here\n```", here: true)
    refute html =~ "<span"

    # no stored entry: plain, even when an agent is called `here`
    refute Markdown.to_html("@here", mentions: ["here", "backend"]) =~ "<span"
    refute Markdown.to_html("@here @backend", mentions: ["backend"]) =~ here

    assert Markdown.mention_parts("@here @backend", ["backend"], here: true) ==
             [{:here, "@here"}, {:plain, " "}, {:mention, "@backend"}]

    assert Markdown.mention_parts("@here ok", ["here"]) == [{:plain, "@here ok"}]
  end

  test "a typed & before #name is not an entity, so the name is left alone" do
    html = Markdown.to_html("&#payments, but #payments", channels: %{"payments" => "ch_1"})
    assert html =~ "&amp;#payments, but <a "
  end

  test "#channel references become in-app links only for known channels" do
    channels = %{"payments" => "ch_1"}

    html =
      Markdown.to_html("see #payments and #unknown, not `#payments` in code, colour #0b1a33",
        channels: channels
      )

    assert html =~
             ~s(<a href="/channels/ch_1" data-phx-link="redirect" data-phx-link-state="push" class=")

    assert html =~ ">#payments</a> and #unknown"
    assert html =~ "<code>#payments</code>"
    assert html =~ "colour #0b1a33"
    refute Markdown.to_html("see #payments") =~ "<a"
    # never inside another link
    html = Markdown.to_html("[#payments](https://x.example/)", channels: channels)
    assert Regex.scan(~r/<a /, html) |> length() == 1
  end

  describe "previews" do
    test "plain/1 strips Markdown to one line of text" do
      body = """
      # Root cause

      **Root cause.** The `claim` step runs _after_ the charge:

      - first, see [the PR](https://x.test/1)
      - [x] then ![shot](/files/a.png)
      > quoted
      1. numbered

      ```elixir
      Payments.claim(invoice)
      ```
      ---
      """

      assert Markdown.plain(body) ==
               "Root cause Root cause. The claim step runs after the charge: first, see the PR " <>
                 "then shot quoted numbered Payments.claim(invoice)"
    end

    test "plain/1 keeps what only looks like Markdown" do
      assert Markdown.plain("rm *.ex *.exs in #billing, snake_case_name and @backend") ==
               "rm *.ex *.exs in #billing, snake_case_name and @backend"

      assert Markdown.plain("2 * 3 = 6") == "2 * 3 = 6"
    end

    test "plain/1 drops the unmatched markers of a cut fragment" do
      assert Markdown.plain("…the **Root cause is `claim") == "…the Root cause is claim"
      assert Markdown.plain(nil) == ""
      assert Markdown.plain("  \n ") == ""
    end

    test "preview_html/2 escapes everything but <code> and the match marks" do
      marks = {"\u0002", "\u0003"}

      html =
        "**\u0002Root\u0003 cause.** is `\u0002claim\u0003()` <b>x</b>\n- next"
        |> Markdown.preview_html(marks)
        |> Phoenix.HTML.safe_to_string()

      assert html ==
               "<mark>Root</mark> cause. is <code><mark>claim</mark>()</code> &lt;b&gt;x&lt;/b&gt; next"
    end

    test "preview_html/2 never leaves an unbalanced mark or a raw tag" do
      marks = {"\u0002", "\u0003"}

      html =
        "\u0002open `code\u0003 here` <script>alert(1)</script>"
        |> Markdown.preview_html(marks)
        |> Phoenix.HTML.safe_to_string()

      refute html =~ "<script"
      refute html =~ "\u0002"
      refute html =~ "\u0003"

      assert length(String.split(html, "<mark>")) == length(String.split(html, "</mark>"))
    end

    test "preview_html/3 with markdown: false keeps the text as written" do
      marks = {"\u0002", "\u0003"}

      html =
        "def __init__(self):\n    **kwargs \u0002hit\u0003"
        |> Markdown.preview_html(marks, markdown: false)
        |> Phoenix.HTML.safe_to_string()

      assert html == "def __init__(self): **kwargs <mark>hit</mark>"
    end
  end

  describe "document_html/1" do
    test "keeps single newlines soft and gives headings ids" do
      html = Markdown.document_html("# Retry design\n\nline one\nline two\n")
      assert html =~ ~s(<h1 id="doc-retry-design">)
      refute html =~ "<br"
    end

    test "escapes raw HTML and turns remote images into links" do
      html = Markdown.document_html("<script>x</script>\n\n![chart](https://evil.test/a.png)\n")
      refute html =~ "<script>"
      refute html =~ "<img"
      assert html =~ ~s(href="https://evil.test/a.png")
    end

    test "highlights code fences and leaves #links in the document" do
      html =
        Markdown.document_html(
          "[up](#top) [out](https://x.test)\n\n```elixir\nIO.puts(\"<b>\")\n```\n"
        )

      assert html =~ ~s(<pre class="doc-fence">)
      assert html =~ ~s(class="l-line")
      assert html =~ "&lt;b&gt;"
      assert html =~ ~s(<a href="#top">)
      assert html =~ ~s(target="_blank" rel="noopener noreferrer" href="https://x.test")
    end

    test "leaves fences plain in a document over 256 KB" do
      fence = "```elixir\nIO.puts(:hi)\n```\n\n"
      html = Markdown.document_html(fence <> String.duplicate("word ", 60_000))
      assert html =~ ~s(<pre class="doc-fence"><code class="language-plaintext">)
      refute html =~ "l-function"
    end
  end

  describe "[[note]] chips" do
    # A stand-in for Canopy.Vault.resolve/2: it records what it was asked.
    defp resolver(notes) do
      fn target ->
        send(self(), {:resolved, target})

        case Map.fetch(notes, target) do
          {:ok, {scope, slug, title}} ->
            {:ok, %{scope: scope, slug: slug, title: title, description: nil, exists?: true}}

          :error ->
            :error
        end
      end
    end

    @notes %{
      "e2e-gotchas" => {:team, "e2e-gotchas", "E2E gotchas"},
      "repos/canopy/test-lock" => {{:repo, "rep_1"}, "test-lock", "The test lock"},
      "a & b" => {:team, "a-b", "A and B"},
      "xss" => {:team, "xss", "<img src=x onerror=alert(1)>"},
      "steven's prefs" => {{:agent, "agt_1"}, "stevens-prefs", "Steven's prefs"}
    }

    test "MDEx leaves [[x]] as literal text" do
      assert Markdown.to_html("see [[e2e-gotchas]]") =~ "see [[e2e-gotchas]]"
    end

    test "a known note becomes a chip with its title; a missing one is dashed" do
      html = Markdown.to_html("see [[e2e-gotchas]] and [[nope]]", notes: resolver(@notes))

      assert html =~
               ~s(<a href="/memory?vault=team&amp;note=e2e-gotchas" data-phx-link="redirect" data-phx-link-state="push" class="note-chip)

      assert html =~ ">E2E gotchas</a>"
      assert html =~ ~s(title="No note [[nope]]">nope</span>)
      assert html =~ "border-dashed"
    end

    test "path form, a heading and an alias" do
      html =
        Markdown.to_html("[[repos/canopy/test-lock#Who holds it|the lock]]",
          notes: resolver(@notes)
        )

      assert_received {:resolved, "repos/canopy/test-lock"}
      assert html =~ ~s(href="/memory?vault=repo%3Arep_1&amp;note=test-lock#doc-who-holds-it")
      assert html =~ ">the lock</a>"
    end

    test "inside code or a link it stays text" do
      html =
        Markdown.to_html("`[[e2e-gotchas]]` and [x [[e2e-gotchas]]](https://example.com)",
          notes: resolver(@notes)
        )

      refute html =~ "note-chip"
      refute_received {:resolved, _}
    end

    test "a title is escaped, and a target with & or ' resolves as typed" do
      html = Markdown.to_html("[[xss]] [[a & b]] [[steven's prefs]]", notes: resolver(@notes))

      refute html =~ "<img"
      assert html =~ "&lt;img src=x onerror=alert(1)&gt;</a>"
      assert_received {:resolved, "a & b"}
      assert html =~ ">A and B</a>"
      assert_received {:resolved, "steven's prefs"}
      assert html =~ "Steven&#39;s prefs</a>"
    end

    test "an alias is escaped too" do
      html = Markdown.to_html("[[e2e-gotchas|<b>bold</b>]]", notes: resolver(@notes))
      refute html =~ "<b>"
      assert html =~ "&lt;b&gt;bold&lt;/b&gt;</a>"
    end

    test "without a resolver, or without [[, nothing is resolved" do
      assert Markdown.to_html("[[e2e-gotchas]]") =~ "[[e2e-gotchas]]"
      Markdown.to_html("no links here", notes: resolver(@notes))
      refute_received {:resolved, _}
    end

    test "document_html renders chips, and a missing link offers to create the note" do
      html =
        Markdown.document_html("# Notes\n\nsee [[e2e-gotchas]] and [[new idea]]",
          notes: resolver(@notes),
          note_missing: :new
        )

      assert html =~ ">E2E gotchas</a>"
      assert html =~ ~s(href="/memory?new=1&amp;title=new+idea")
      assert html =~ "No note [[new idea]] yet: create it"
    end
  end
end
