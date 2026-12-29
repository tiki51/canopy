defmodule CanopyWeb.TimelineComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  alias CanopyWeb.TimelineComponents

  defp render_body(body, opts \\ []) do
    assigns = %{
      body: body,
      inline: Keyword.get(opts, :inline, false),
      mentions: Keyword.get(opts, :mentions, ["reviewer"])
    }

    rendered_to_string(~H"""
    <TimelineComponents.message_text body={@body} inline={@inline} mentions={@mentions} />
    """)
  end

  defp render_turn(event, opts \\ []) do
    assigns = %{event: event, root: opts[:root], activity: opts[:activity] || %{}}

    rendered_to_string(~H"""
    <TimelineComponents.timeline_item
      id="e"
      event={@event}
      names={%{"agt_1" => "backend"}}
      user_name="Priya"
      root={@root}
      activity={@activity}
    />
    """)
  end

  defp text_of(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()

  test "avatar initials switch to navy where white would fail contrast" do
    assert TimelineComponents.initial_color("#1e40af") == "white"
    assert TimelineComponents.initial_color("#7c3aed") == "white"
    assert TimelineComponents.initial_color("#ca8a04") == "#0B1834"
    assert TimelineComponents.initial_color("#0891B2") == "#0B1834"
    # Mid grey fails AA with both; white (4.3:1) still beats navy (4.2:1).
    assert TimelineComponents.initial_color("#7a7a7a") == "white"
    assert TimelineComponents.initial_color("not a colour") == "white"
  end

  test "markdown renders lists, code, tables and line breaks" do
    html =
      render_body("""
      @Steven

      Prioritize these:
      1. Add idempotency (`payments.py:21`)
      2. One retry owner

      ```python
      def charge(): pass
      ```

      | option | cost |
      |---|---|
      | a | low |

      first line
      second line
      """)

    assert html =~ ~s(class="message-body break-words">)
    assert html =~ ~s(<ol>\n<li>Add idempotency \(<code>payments.py:21</code>\))
    assert html =~ ~s(<pre><code class="language-python">def charge\(\): pass\n</code></pre>)
    assert html =~ ~s(<table>) and html =~ ~s(<td>low</td>)
    assert html =~ ~s(first line<br />\nsecond line)
  end

  test "mentions are highlighted outside code and left alone inside it" do
    html = render_body("ping @reviewer, not `@reviewer` and not\n```\n@reviewer\n```")

    assert html =~
             ~s(ping <span class="rounded bg-secondary/10 px-1 font-medium text-secondary">@reviewer</span>, not <code>@reviewer</code>)

    assert html =~ ~s(<pre><code>@reviewer\n</code></pre>)
    assert length(String.split(html, "<span class=")) == 2
  end

  test "raw html is escaped and unsafe links are neutralised" do
    html = render_body("<script>alert(1)</script> <b>bold?</b> [x](javascript:alert(1))")

    refute html =~ "<script>"
    assert html =~ "&lt;script&gt;alert(1)&lt;/script&gt;"
    refute html =~ "<b>"
    refute html =~ ~s(href="javascript)
    refute html =~ "<a "
  end

  test "links open in a new tab" do
    html = render_body("see https://example.com/docs")

    assert html =~
             ~s(<a target="_blank" rel="noopener noreferrer" href="https://example.com/docs">https://example.com/docs</a>)
  end

  test "inline bodies keep the text as written and highlight mentions" do
    html = render_body("handed off to @reviewer: **not bold**", inline: true)

    assert html =~
             ~s(handed off to <span class="rounded bg-secondary/10 px-1 font-medium text-secondary">@reviewer</span>: **not bold**</span>)

    refute html =~ "<strong>"
    refute html =~ ~r/<span[^>]*>\s/
  end

  test "a nil body renders nothing" do
    assert render_body(nil) =~ ~s(class="message-body break-words"></div>)
  end

  test "a turn the user stopped reads as stopped, not as an error" do
    turn = fn outcome ->
      TimelineComponents.event_text(
        %{
          event_type: "agent_turn_completed",
          agent_id: "agt_1",
          payload: %{"outcome" => outcome}
        },
        %{"agt_1" => "backend"},
        "Priya"
      )
    end

    assert turn.("stopped") =~ "was stopped by Priya"
    refute turn.("stopped") =~ "error"
    assert turn.("error") =~ "stopped with an error"
  end

  test "a pass reads as a sentence, not as the internal pass verb" do
    names = %{"agt_1" => "researcher", "agt_2" => "test"}

    turn = fn agent_id, note ->
      TimelineComponents.event_text(
        %{
          event_type: "agent_turn_completed",
          agent_id: agent_id,
          payload: %{"outcome" => "ok", "passed" => true, "note" => note}
        },
        names,
        "Priya"
      )
    end

    assert turn.("agt_1", "nothing to add") == "@researcher had nothing to add"
    assert turn.("agt_1", nil) == "@researcher had nothing to add"
    assert turn.("agt_2", "holding the lock") == "@test is holding the lock"
    assert turn.("agt_2", "Waiting on @backend.") == "@test is waiting on @backend"

    assert turn.("agt_1", "already answered above") ==
             "@researcher had nothing to add: already answered above"

    refute turn.("agt_1", "nothing to add") =~ "passed"
    assert TimelineComponents.pass_phrase("holding the lock") == "holding the lock"
    assert TimelineComponents.pass_phrase(nil) == "nothing to add"
  end

  test "a pass keeps its grey check in the finished card" do
    event = %{
      id: "evt_pass",
      channel_id: "chn_1",
      event_type: "agent_turn_completed",
      agent_id: "agt_1",
      inserted_at: ~U[2026-09-29 10:00:00Z],
      payload: %{"outcome" => "ok", "passed" => true, "note" => "nothing to add", "tools" => 1}
    }

    # a plain line when nothing was recorded
    html = render_turn(event)
    assert html =~ "@backend had nothing to add"
    assert html =~ "hero-check-circle-mini"
    refute html =~ "passed"

    # the card, when its call was recorded
    activity = [
      %{
        "key" => "c1",
        "kind" => "tool",
        "status" => "ok",
        "category" => "other",
        "step" => 0,
        "label" => "canopy_pass"
      }
    ]

    html = render_turn(put_in(event, [:payload, "activity"], activity))
    doc = LazyHTML.from_fragment(html)
    assert text_of(doc, "#turn-toggle-evt_pass") =~ "@backend had nothing to add"
    assert html =~ ~r/hero-check-circle-mini[^"]*text-base-content\/50/
  end

  test "a delegation the user asked for names the user, once, for the owner" do
    text = fn payload ->
      TimelineComponents.event_text(
        %{event_type: "delegation_created", agent_id: "agt_1", payload: payload},
        %{"agt_1" => "backend", "agt_2" => "researcher"},
        "Priya"
      )
    end

    base = %{"to_agent_id" => "agt_2", "description" => "list every handler"}

    assert text.(Map.put(base, "from_agent_id", "agt_1")) ==
             "@backend delegated to @researcher: list every handler"

    assert text.(base |> Map.put("from_agent_id", "agt_1") |> Map.put("by", "user")) ==
             "Priya delegated to @researcher for @backend: list every handler"

    assert text.(Map.put(base, "by", "user")) ==
             "Priya delegated to @researcher: list every handler"
  end

  test "a session reset says who reset it, or that the agent's engine changed" do
    text = fn payload ->
      TimelineComponents.event_text(
        %{event_type: "session_reset", agent_id: "agt_1", payload: payload},
        %{"agt_1" => "backend"},
        "Priya"
      )
    end

    assert text.(%{"by" => "user"}) ==
             "Priya reset @backend's session; it starts fresh on its next turn"

    assert text.(%{
             "by" => "engine_change",
             "from_engine" => "opencode",
             "to_engine" => "claude_code"
           }) ==
             "@backend started a fresh session: its engine changed from OpenCode to Claude Code"
  end

  test "interrupts read as sentences; a steered turn says what it took mid-turn" do
    text = fn type, payload ->
      TimelineComponents.event_text(
        %{event_type: type, agent_id: "agt_1", payload: payload},
        %{"agt_1" => "backend"},
        "Priya"
      )
    end

    assert text.("agent_interrupted", %{"mode" => "next_step"}) ==
             "@backend will read your message after its current step"

    assert text.("agent_interrupted", %{"mode" => "next_step", "held" => true}) ==
             "@backend will read your message once the card is answered"

    assert text.("agent_interrupted", %{"mode" => "now"}) == "Priya interrupted @backend"

    assert text.("agent_turn_completed", %{
             "outcome" => "ok",
             "interrupted_by" => ["msg_1"],
             "tools" => 3
           }) == "@backend finished · took 1 message mid-turn · 3 tools"

    assert text.("agent_turn_completed", %{"outcome" => "interrupted", "interrupted_by" => ["m"]}) ==
             "@backend was interrupted by Priya"

    assert TimelineComponents.activity_class(%{
             event_type: "agent_interrupted",
             payload: %{"mode" => "next_step"}
           }) == "routine"

    refute TimelineComponents.activity_class(%{
             event_type: "agent_interrupted",
             payload: %{"mode" => "now"}
           })
  end

  test "question events read as sentences, not raw event names" do
    text = fn type, payload ->
      TimelineComponents.event_text(
        %{event_type: type, agent_id: "agt_1", payload: payload},
        %{"agt_1" => "backend"},
        "Priya"
      )
    end

    assert text.("question_requested", %{"headers" => ["Claim key"]}) ==
             "@backend asked a question"

    assert text.("question_resolved", %{"status" => "answered", "by" => "user"}) ==
             "Priya answered @backend's question"

    assert text.("question_resolved", %{"status" => "answered"}) == "question answered"

    assert text.("question_resolved", %{"status" => "rejected", "by" => "user"}) ==
             "Priya dismissed @backend's question"
  end

  test "lock events read as sentences, and the uneventful ones are routine" do
    names = %{"agt_1" => "backend", "agt_2" => "fullstack"}

    text = fn type, payload ->
      TimelineComponents.event_text(
        %{event_type: type, agent_id: "agt_1", payload: payload},
        names,
        "Priya"
      )
    end

    assert text.("lock_granted", %{
             "name" => "tests",
             "promoted" => false,
             "reason" => "full suite"
           }) ==
             "@backend took the `tests` lock: full suite"

    assert text.("lock_granted", %{"name" => "tests", "promoted" => true}) ==
             "the `tests` lock passed to @backend"

    assert text.("lock_queued", %{
             "name" => "tests",
             "position" => 2,
             "holder_agent_id" => "agt_2"
           }) ==
             "@backend is waiting for the `tests` lock held by @fullstack (2nd in line)"

    assert text.("lock_released", %{
             "name" => "tests",
             "released_by" => "turn_end",
             "was" => "held",
             "next_agent_id" => "agt_2"
           }) == "@backend's turn ended, releasing the `tests` lock; next: @fullstack"

    assert text.("lock_released", %{
             "name" => "tests",
             "released_by" => "user",
             "was" => "held",
             "note" => "force-released by Priya"
           }) == "Priya took the `tests` lock back from @backend: force-released by Priya"

    assert text.("lock_released", %{
             "name" => "tests",
             "released_by" => "user",
             "user" => true,
             "was" => "held"
           }) ==
             "Priya released the `tests` lock"

    assert text.("lock_released", %{
             "name" => "tests",
             "released_by" => "lease",
             "was" => "held",
             "note" => "not used within 3 minutes"
           }) == "the `tests` lock was taken back from @backend: not used within 3 minutes"

    assert text.("lock_released", %{
             "name" => "tests",
             "released_by" => "agent",
             "was" => "waiting"
           }) ==
             "@backend left the line for the `tests` lock"

    routine = &TimelineComponents.activity_class(%{event_type: &1, payload: &2})
    assert routine.("lock_granted", %{"promoted" => false}) == "routine"
    assert routine.("lock_granted", %{"promoted" => true}) == nil
    assert routine.("lock_released", %{"released_by" => "turn_end"}) == "routine"

    assert routine.("lock_released", %{"released_by" => "turn_end", "next_agent_id" => "agt_2"}) ==
             nil

    assert routine.("lock_released", %{"released_by" => "lease", "note" => "x"}) == nil
    assert routine.("lock_queued", %{}) == nil

    # every auto-approval by a global permission stays in the default feed
    assert routine.("permission_auto_approved", %{"grant_id" => "gp_1"}) == nil
    assert routine.("permission_auto_approved", %{"request_id" => "per_1"}) == nil
  end

  test "paths inside the repository read relative to its root" do
    root = "/Users/me/tmp/acme-billing"

    assert TimelineComponents.relative_paths("#{root}/acme/billing/payments.py", root) ==
             "acme/billing/payments.py"

    assert TimelineComponents.relative_paths("cd #{root} && pytest #{root}/tests", root <> "/") ==
             "pytest tests"

    assert TimelineComponents.relative_paths(~s(cd "#{root}" && mix test), root) == "mix test"

    assert TimelineComponents.relative_paths("cd #{root}/acme && pytest", root) ==
             "cd acme && pytest"

    assert TimelineComponents.relative_paths("ls #{root}", root) == "ls ."

    assert TimelineComponents.relative_paths("/Users/me/tmp/acme-billing-2/x.py", root) ==
             "/Users/me/tmp/acme-billing-2/x.py"

    assert TimelineComponents.relative_paths("#{root}/a.py", nil) == "#{root}/a.py"
  end

  test "a first-version card hides step rows and drops a detail that repeats the title" do
    root = "/Users/me/tmp/acme-billing"

    event = %{
      id: "evt_1",
      channel_id: "chn_1",
      event_type: "agent_turn_completed",
      agent_id: "agt_1",
      inserted_at: ~U[2026-09-29 10:00:00Z],
      payload: %{
        "outcome" => "ok",
        "activity" => [
          %{
            "key" => "t1",
            "kind" => "tool",
            "label" => "Read acme/billing/payments.py",
            "detail" => "#{root}/acme/billing/payments.py"
          },
          %{
            "key" => "file-#{root}/acme/billing/payments.py",
            "kind" => "file",
            "label" => "payments.py",
            "detail" => "#{root}/acme/billing/payments.py"
          },
          %{
            "key" => "step-1",
            "kind" => "step",
            "label" => "step tool_use",
            "detail" => "218 tokens"
          },
          %{
            "key" => "t2",
            "kind" => "tool",
            "label" => "Run tests",
            "detail" => "pytest #{root}/tests"
          }
        ]
      }
    }

    html = render_turn(event, root: root, activity: %{open?: true})
    doc = LazyHTML.from_fragment(html)

    assert text_of(doc, "#turn-evt_1-t1") =~ "Read acme/billing/payments.py"
    refute text_of(doc, "#turn-evt_1-t1") =~ "— acme/billing/payments.py"
    # a file row labelled with the file's name shows its path instead
    assert text_of(doc, "#turn-evt_1-file--Users-me-tmp-acme-billing-acme-billing-payments-py") =~
             "acme/billing/payments.py"

    assert text_of(doc, "#turn-evt_1-t2") =~ "Run tests — pytest tests"
    # (the row key, a path, still names the row for the toggle event)
    refute LazyHTML.text(doc) =~ "/Users/me"
    refute html =~ "step tool_use"
    refute html =~ "218 tokens"
    # first-version rows know no durations, and there are no step dividers
    assert LazyHTML.query(doc, "[data-step-divider]") |> Enum.count() == 0
    refute text_of(doc, "#turn-evt_1-t2") =~ ~r/\d+\.\ds/
  end

  test "a detail the row doesn't need is dropped" do
    redundant? = &TimelineComponents.redundant_detail?/2

    assert redundant?.("Grep enqueue_charge", "enqueue_charge")
    assert redundant?.("Read acme/billing/payments.py", "acme/billing/payments.py")
    assert redundant?.("pytest -q", "pytest -q")
    assert redundant?.("canopy handoff_get", "ho_01M3P6W96MG9ABCDEFGHJKMNPQ")
    assert redundant?.("canopy message_send", "Reviewed the diff. Approving.")
    assert redundant?.("canopy_thread_reply", "Done.")

    refute redundant?.("Run tests", "pytest tests")
    refute redundant?.("Run the tests", "test")
    refute redundant?.("acme/billing/payments.py", "payments.py")
    refute redundant?.("canopy messages_search", "claim key")
    refute redundant?.("canopy handoff_get", nil)
  end

  test "a row labelled with a file's name shows its path instead" do
    assert TimelineComponents.path_label("payments.py", "acme/billing/payments.py") ==
             {"acme/billing/payments.py", nil}

    assert TimelineComponents.path_label("Run tests", "pytest tests") ==
             {"Run tests", "pytest tests"}

    assert TimelineComponents.path_label("s.py", "acme/billing/payments.py") ==
             {"s.py", "acme/billing/payments.py"}

    assert TimelineComponents.path_label("", "acme/") == {"", "acme/"}
    assert TimelineComponents.path_label("patch", nil) == {"patch", nil}
  end

  test "a finished card keeps its narration and shows the closing note when open" do
    note = "Reviewed the diff. Approving with two small notes."

    event = %{
      id: "evt_2",
      channel_id: "chn_1",
      event_type: "agent_turn_completed",
      agent_id: "agt_1",
      inserted_at: ~U[2026-09-29 10:00:00Z],
      payload: %{
        "outcome" => "ok",
        "final_text" => note,
        "activity" => [
          %{"key" => "text-1", "kind" => "text", "label" => "Reading the diff first."},
          %{"key" => "t1", "kind" => "tool", "label" => "canopy message_send", "detail" => note},
          %{"key" => "step-1", "kind" => "step", "label" => "step end_turn"}
        ]
      }
    }

    closed = render_turn(event)
    assert closed =~ ~s(id="turn-toggle-evt_2")
    assert closed =~ ~s(aria-expanded="false")
    refute closed =~ "Reading the diff first."
    refute closed =~ "Closing note"

    html = render_turn(event, activity: %{open?: true})
    assert html =~ "Reading the diff first."
    assert html =~ "canopy message_send"
    refute html =~ "— #{note}"
    assert html =~ ~s(id="turn-evt_2-note")
    assert html =~ "Closing note"
  end

  test "a finished turn with nothing recorded is still a plain line" do
    event = %{
      id: "evt_3",
      channel_id: "chn_1",
      event_type: "agent_turn_completed",
      agent_id: "agt_1",
      inserted_at: ~U[2026-09-29 10:00:00Z],
      payload: %{"outcome" => "ok", "tools" => 0, "activity" => []}
    }

    html = render_turn(event)
    assert html =~ ~s(id="line-evt_3")
    refute html =~ ~s(id="turn-evt_3")
  end

  test "rows show their category, status, duration and exit code; steps get dividers" do
    root = "/r"

    activity = [
      %{
        "key" => "text-a",
        "kind" => "text",
        "category" => "note",
        "step" => 0,
        "label" => "Testing."
      },
      %{
        "key" => "c1",
        "kind" => "tool",
        "status" => "error",
        "category" => "shell",
        "step" => 0,
        "label" => "mix test test/billing",
        "command" => "cd /r && mix test test/billing",
        "duration_ms" => 38_400,
        "exit_code" => 1,
        "fact" => "exit 1"
      },
      %{
        "key" => "c2",
        "kind" => "tool",
        "status" => "ok",
        "category" => "edit",
        "step" => 1,
        "label" => "/r/acme/payments.py",
        "path" => "/r/acme/payments.py",
        "duration_ms" => 200,
        "adds" => 12,
        "dels" => 3,
        "fact" => "+12 −3"
      },
      %{
        "key" => "c3",
        "kind" => "tool",
        "status" => "error",
        "category" => "shell",
        "step" => 1,
        "label" => "rm -rf build",
        "denied" => true
      }
    ]

    event = %{
      id: "evt_4",
      channel_id: "chn_1",
      event_type: "agent_turn_completed",
      agent_id: "agt_1",
      inserted_at: ~U[2026-09-29 10:00:00Z],
      payload: %{
        "outcome" => "ok",
        "tools" => 3,
        "activity" => activity,
        "activity_meta" => %{
          "v" => 2,
          "tallies" => %{"shell" => 2, "edit" => 1, "errors" => 2},
          "dropped" => 0,
          "steps" => [900, 2_100],
          "files" => [%{"path" => "/r/acme/payments.py", "adds" => 12, "dels" => 3}]
        }
      }
    }

    html = render_turn(event, root: root, activity: %{open?: true})
    doc = LazyHTML.from_fragment(html)

    assert [row] = LazyHTML.query(doc, "#turn-evt_4-c1") |> Enum.to_list()
    assert LazyHTML.attribute(row, "data-category") == ["shell"]
    assert LazyHTML.attribute(row, "data-status") == ["error"]
    assert text_of(doc, "#turn-evt_4-c1") =~ "exit 1"
    assert text_of(doc, "#turn-evt_4-c1") =~ "38.4s"
    assert html =~ ~s(bg-error/5)
    assert text_of(doc, "#turn-evt_4-c1-toggle") =~ "mix test test/billing"

    assert LazyHTML.attribute(LazyHTML.query(doc, "#turn-evt_4-c3"), "data-status") == ["denied"]
    assert text_of(doc, "#turn-evt_4-c2") =~ "acme/payments.py"
    assert text_of(doc, "#turn-evt_4-c2") =~ "+12 −3"

    # two steps: a divider each, with its tokens
    assert LazyHTML.query(doc, "[data-step-divider]") |> Enum.count() == 2
    assert html =~ "2.1k tok"

    # the changed file is a chip with its counts that opens Changes on it
    assert [chip] =
             LazyHTML.query(doc, "#turn-evt_4-files button[phx-value-path]") |> Enum.to_list()

    assert LazyHTML.attribute(chip, "phx-value-path") == ["acme/payments.py"]
    assert LazyHTML.text(chip) =~ "+12"

    # the filter chips count from the tallies
    assert text_of(doc, "#turn-evt_4-filter-errors") =~ "2"
    assert text_of(doc, "#turn-evt_4-filter-shell") =~ "2"

    # the turn ended well: no red quote in the header, the last failed call
    # muted with a count of the failures
    assert LazyHTML.query(doc, "#turn-evt_4-first-error") |> Enum.empty?()
    assert text_of(doc, "#turn-evt_4-last-error") =~ "rm -rf build"
    assert [last] = LazyHTML.query(doc, "#turn-evt_4-last-error") |> Enum.to_list()
    assert hd(LazyHTML.attribute(last, "class")) =~ "text-base-content/60"
    refute hd(LazyHTML.attribute(last, "class")) =~ "text-error"
    assert text_of(doc, "#turn-evt_4-errors") =~ "2 errors"

    # with a closing note, the header shows the note instead
    noted =
      event
      |> put_in([:payload, "final_text"], "Fixed it; the **billing** tests pass.")
      |> render_turn(root: root)
      |> LazyHTML.from_fragment()

    assert text_of(noted, "#turn-evt_4-note") =~ "Fixed it; the billing tests pass."
    assert text_of(noted, "#turn-evt_4-errors") =~ "2 errors"
    assert LazyHTML.query(noted, "#turn-evt_4-last-error") |> Enum.empty?()

    # a turn that ended in an error still quotes its first failure in red
    failed =
      event
      |> put_in([:payload, "outcome"], "error")
      |> render_turn(root: root)
      |> LazyHTML.from_fragment()

    assert text_of(failed, "#turn-evt_4-first-error") =~ "exit 1: mix test test/billing"
    assert LazyHTML.query(failed, "#turn-evt_4-errors") |> Enum.empty?()

    # an opened row shows its detail; a turn from before details were kept says so
    open =
      render_turn(event,
        root: root,
        activity: %{
          open?: true,
          open_rows: MapSet.new(["c1"]),
          details: %{
            "c1" => %{
              "input" => "cd /r && mix test",
              "output" => "1 failure",
              "output_lines" => 1
            }
          }
        }
      )

    assert open =~ ~s(id="turn-evt_4-c1-detail")
    assert open =~ "1 failure"
    assert open =~ ~s(id="turn-evt_4-c1-command-text")

    old =
      render_turn(event,
        activity: %{open?: true, open_rows: MapSet.new(["c1"]), details: :not_recorded}
      )

    assert old =~ ~s(id="turn-evt_4-c1-detail")
    assert old =~ "recorded for turns before"
  end

  test "a long card starts with its earlier steps collapsed" do
    entries =
      for step <- 0..3, i <- 1..50 do
        %{key: "c#{step}-#{i}", kind: :tool, status: :ok, label: "x", step: step}
      end

    card = %{Canopy.Runtime.Activity.new() | entries: entries}
    items = TimelineComponents.activity_items(card)
    rows = Enum.filter(items, &(&1.type == :row))

    # 200 rows in four steps: whole steps collapse while at least 120 rows stay shown
    assert Enum.count(rows, & &1.early?) == 50
    assert Enum.count(items, &(&1.type == :divider)) == 4
    refute List.last(rows).early?

    short = %{card | entries: Enum.take(entries, 100)}
    refute Enum.any?(TimelineComponents.activity_items(short), & &1.early?)
  end

  test "an agent's message carries the receipt of the turn that posted it" do
    message = %{
      id: "msg_1",
      channel_id: "chn_1",
      agent_id: "agt_1",
      agent: %{name: "backend", color: nil},
      user: nil,
      kind: "post",
      body: "Fixed.",
      inserted_at: ~U[2026-09-29 10:00:00Z],
      sent_to_channel: false,
      thread_id: nil,
      documents: []
    }

    assigns = %{message: message}

    html =
      rendered_to_string(~H"""
      <TimelineComponents.message_item
        message={@message}
        names={%{}}
        user_name="Priya"
        receipt={%{event_id: "evt_9", tools: 14, duration_ms: 185_000}}
      />
      """)

    assert html =~ ~s(id="message-receipt-msg_1")
    assert html =~ "activity=evt_9"
    assert html =~ "14 tools · 3m 5s"
  end

  test "diffs tint added and removed lines" do
    assigns = %{diff: "--- a/x.py\n+++ b/x.py\n@@ -1 +1 @@\n-old\n+new\n same\n"}

    html =
      rendered_to_string(~H"""
      <TimelineComponents.diff_view id="d" diff={@diff} />
      """)

    assert html =~ ~s(data-diff="add"><span class="text-success">+</span>new</span>)
    assert html =~ ~s(data-diff="del"><span class="text-error">-</span>old</span>)
    assert html =~ ~s(class="block px-4 bg-success/10")
    assert html =~ ~s(class="block px-4 bg-error/10")
  end

  describe "check-in lines" do
    defp check_in_event(payload) do
      %{
        id: "evt_c",
        event_type: "check_in_requested",
        agent_id: "agt_pm",
        inserted_at: ~U[2026-12-24 12:00:00Z],
        payload: Map.put(payload, "by", "user")
      }
    end

    test "say what the press did, from the reader's side, and are never routine" do
      names = %{"agt_pm" => "project-manager"}
      text = &TimelineComponents.event_text(check_in_event(&1), names, "Priya")

      assert text.(%{"outcome" => "started", "behind" => nil}) ==
               "You asked @project-manager to check in"

      assert text.(%{"outcome" => "queued", "behind" => "owner"}) ==
               "You asked @project-manager to check in · queued behind its current turn"

      assert text.(%{"outcome" => "queued", "behind" => "channel"}) ==
               "You asked @project-manager to check in · queued behind the current turn"

      assert text.(%{"outcome" => "lifted_hold"}) ==
               "You asked @project-manager to check in · lifted the hold"

      refute TimelineComponents.activity_class(check_in_event(%{"outcome" => "started"}))
    end

    test "render as a muted line with the signal icon" do
      assigns = %{event: check_in_event(%{"outcome" => "started"})}

      html =
        rendered_to_string(~H"""
        <TimelineComponents.timeline_item
          id="e"
          event={@event}
          names={%{"agt_pm" => "project-manager"}}
          user_name="Priya"
        />
        """)

      assert html =~ "hero-signal-mini"
      assert html =~ "You asked @project-manager to check in"
    end
  end

  describe "check-in cadence lines" do
    defp cadence_event(type, payload, agent_id \\ "agt_pm") do
      %{
        id: "evt_k",
        event_type: type,
        agent_id: agent_id,
        inserted_at: ~U[2026-12-25 10:30:00Z],
        payload: payload
      }
    end

    @names %{"agt_pm" => "project-manager"}

    defp text(type, payload, agent_id \\ "agt_pm"),
      do: TimelineComponents.event_text(cadence_event(type, payload, agent_id), @names, "Priya")

    defp html(event) do
      assigns = %{event: event}

      rendered_to_string(~H"""
      <TimelineComponents.timeline_item
        id="e"
        event={@event}
        names={%{"agt_pm" => "project-manager"}}
        user_name="Priya"
      />
      """)
    end

    test "every_long reads the intervals' labels" do
      assert TimelineComponents.every_long("5m") == "every 5 minutes"
      assert TimelineComponents.every_long("15m") == "every 15 minutes"
      assert TimelineComponents.every_long("1h") == "every hour"
      assert TimelineComponents.every_long("2d") == "every 2d"
    end

    test "set, and changed with what it was" do
      set = %{"every" => "15m", "previous" => nil, "next_run_at" => "2026-12-25T10:45:00Z"}

      assert text("check_in_cadence_set", set) ==
               "You set @project-manager to check in every 15 minutes"

      assert text("check_in_cadence_set", %{set | "every" => "1h", "previous" => "5m"}) ==
               "You changed @project-manager's check-ins to every hour (was every 5 minutes)"

      event = cadence_event("check_in_cadence_set", set)
      refute TimelineComponents.activity_class(event)
      assert html(event) =~ "hero-clock-mini"
    end

    test "cleared by the user, and each way it stops by itself" do
      cleared = &text("check_in_cadence_cleared", %{"every" => "15m", "reason" => &1})

      assert cleared.("user") == "You turned off @project-manager's scheduled check-ins"
      assert cleared.("task_completed") == "Scheduled check-ins stopped: the task is done"
      assert cleared.("run_ended") == "Scheduled check-ins stopped: the run ended"
      assert cleared.("archived") == "Scheduled check-ins stopped: the channel was archived"
      assert cleared.("something_new") == "Scheduled check-ins stopped"

      event = cadence_event("check_in_cadence_cleared", %{"every" => "15m", "reason" => "user"})
      refute TimelineComponents.activity_class(event)
      assert html(event) =~ "hero-clock-mini"
    end

    test "with no agent the lines drop the name" do
      assert text("check_in_cadence_set", %{"every" => "15m", "previous" => nil}, nil) ==
               "You set scheduled check-ins to every 15 minutes"

      assert text("check_in_cadence_cleared", %{"every" => "15m", "reason" => "user"}, nil) ==
               "You turned off scheduled check-ins"

      assert text("check_in_requested", %{"by" => "cadence", "every" => "15m"}, nil) ==
               "Scheduled check-in · every 15m"
    end

    test "a tick that ran is routine, with the clock icon; a press stays as it was" do
      tick =
        cadence_event("check_in_requested", %{
          "by" => "cadence",
          "every" => "15m",
          "outcome" => "started"
        })

      assert TimelineComponents.event_text(tick, @names, "Priya") ==
               "Scheduled check-in · @project-manager · every 15m"

      assert TimelineComponents.activity_class(tick) == "routine"
      assert html(tick) =~ "hero-clock-mini"

      queued = put_in(tick.payload["outcome"], "queued") |> put_in([:payload, "behind"], "owner")

      assert TimelineComponents.event_text(queued, @names, "Priya") ==
               "Scheduled check-in · @project-manager · every 15m · queued behind its current turn"

      for press <- [%{"by" => "user", "outcome" => "started"}, %{"outcome" => "started"}] do
        event = cadence_event("check_in_requested", press)
        assert text("check_in_requested", press) == "You asked @project-manager to check in"
        refute TimelineComponents.activity_class(event)
        assert html(event) =~ "hero-signal-mini"
      end
    end
  end

  describe "brief lines" do
    defp brief_event(by, body, agent_id \\ nil) do
      %{
        id: "evt_b",
        event_type: "brief_updated",
        agent_id: agent_id,
        inserted_at: ~U[2026-10-03 12:00:00Z],
        payload: %{"by" => by, "body" => body, "previous" => nil}
      }
    end

    test "says who updated or cleared the brief, and is never routine" do
      names = %{"agt_be" => "backend"}

      assert TimelineComponents.event_text(brief_event("user", "Goal."), names, "Priya") ==
               "Priya updated the channel brief"

      assert TimelineComponents.event_text(
               brief_event("agt_be", "Goal.", "agt_be"),
               names,
               "Priya"
             ) == "@backend updated the channel brief"

      assert TimelineComponents.event_text(brief_event("user", nil), names, "Priya") ==
               "Priya cleared the channel brief"

      refute TimelineComponents.activity_class(brief_event("user", "Goal."))
    end

    test "the new text is one click away in a <details>; a clear has none" do
      assigns = %{event: brief_event("agt_be", "Don't touch **vendor/**.", "agt_be")}

      html =
        rendered_to_string(~H"""
        <TimelineComponents.timeline_item
          id="e"
          event={@event}
          names={%{"agt_be" => "backend"}}
          user_name="Priya"
        />
        """)

      assert html =~ "@backend updated the channel brief"
      assert html =~ ~s(id="brief-change-evt_b")
      assert html =~ "<strong>vendor/</strong>"

      assigns = %{event: brief_event("user", nil)}

      html =
        rendered_to_string(~H"""
        <TimelineComponents.timeline_item id="e" event={@event} names={%{}} user_name="Priya" />
        """)

      assert html =~ "Priya cleared the channel brief"
      refute html =~ "brief-change-"
    end
  end

  describe "playbook and watch lines" do
    @names %{"agt_pm" => "pm", "agt_be" => "backend", "agt_fe" => "frontend"}

    defp line(type, payload, agent_id \\ "agt_pm") do
      TimelineComponents.event_text(
        %{event_type: type, agent_id: agent_id, payload: Map.put(payload, "playbook", "bug-fix")},
        @names,
        "Steven"
      )
    end

    test "a run's lines" do
      assert line("playbook_started", %{"steps" => 6, "brief" => "login broken"}) ==
               "@pm started the bug-fix playbook · 6 steps: login broken"

      # started with files: the kickoff post below carries the brief, so no suffix
      assert line("playbook_started", %{"steps" => 6}) ==
               "@pm started the bug-fix playbook · 6 steps"

      assert line(
               "playbook_started",
               %{
                 "steps" => 6,
                 "brief" => "x",
                 "trigger" => %{"key" => "pr:3"},
                 "coordinator_agent_id" => "agt_pm"
               },
               nil
             ) ==
               "a GitHub watch started the bug-fix playbook for @pm (pr:3) · 6 steps"

      assert line("playbook_step_completed", %{
               "title" => "Reproduce",
               "next" => "fix",
               "next_title" => "Fix",
               "next_owner_ids" => ["agt_be", "agt_fe"]
             }) == "bug-fix: Reproduce done → Fix (@backend, @frontend)"

      assert line("playbook_approval_requested", %{"title" => "User sign-off"}) ==
               "bug-fix is waiting for your sign-off on User sign-off"

      assert line(
               "playbook_approval_resolved",
               %{"title" => "User sign-off", "approved" => false, "note" => "still blue"},
               nil
             ) ==
               "Steven asked for changes on User sign-off of bug-fix: still blue"

      assert line("playbook_coordinator_changed", %{
               "from_agent_id" => "agt_pm",
               "to_agent_id" => "agt_be",
               "by" => "handoff"
             }) ==
               "bug-fix: lead @pm → @backend (it followed the handoff)"

      assert line("playbook_stalled", %{"title" => "Fix", "quiet_s" => 1900}) ==
               "bug-fix has been on Fix for 31 min with no activity; nudged @pm"

      assert line("playbook_completed", %{"outcome" => nil}) == "the bug-fix playbook is complete"

      assert TimelineComponents.activity_class(%{event_type: "playbook_step_started"}) ==
               "routine"
    end

    test "agent-written markdown in a line is stripped, not shown raw" do
      assert line("playbook_completed", %{"outcome" => "- **Design:** Option B\n- `a.py`"}) ==
               "the bug-fix playbook is complete: Design: Option B · a.py"

      # Runs flattens the outcome to one line before it reaches the event.
      assert line("playbook_completed", %{"outcome" => "- **Design:** B - **Tests:** 16 pass"}) ==
               "the bug-fix playbook is complete: Design: B · Tests: 16 pass"

      assert line("playbook_step_completed", %{
               "title" => "Fix",
               "result" => "Fixed - **5** files"
             }) ==
               "bug-fix: Fix done: Fixed - 5 files"

      assert line("playbook_completed", %{"outcome" => "**  **"}) ==
               "the bug-fix playbook is complete"

      # A cut that lands on a space leaves none before the ellipsis.
      long = String.duplicate("a", 158) <> " " <> String.duplicate("b", 10)

      assert line("playbook_completed", %{"outcome" => long}) ==
               "the bug-fix playbook is complete: " <> String.duplicate("a", 158) <> "…"

      assert TimelineComponents.event_text(
               %{
                 event_type: "delegation_created",
                 agent_id: "agt_pm",
                 payload: %{
                   "from_agent_id" => "agt_pm",
                   "to_agent_id" => "agt_be",
                   "description" => "Fix `export_csv` (**reports.py:25**)"
                 }
               },
               @names,
               "Steven"
             ) == "@pm delegated to @backend: Fix export_csv (reports.py:25)"
    end

    test "a watch firing" do
      assert TimelineComponents.event_text(
               %{
                 event_type: "schedule_fired",
                 agent_id: "agt_pm",
                 payload: %{
                   "kind" => "watch",
                   "keys" => ["pr:1", "pr:2"],
                   "watch" => "new pull requests in a/b",
                   "runs" => 0
                 }
               },
               @names,
               "Steven"
             ) == "a watch found 2 new items for @pm (new pull requests in a/b)"
    end
  end

  describe "engine pause lines" do
    @names %{"agt_be" => "backend", "agt_de" => "designer", "agt_qa" => "qa"}

    defp pause_line(type, payload, agent_id \\ "agt_be") do
      TimelineComponents.event_text(
        %{event_type: type, agent_id: agent_id, payload: payload},
        @names,
        "Steven"
      )
    end

    defp at(minutes),
      do: DateTime.utc_now() |> DateTime.add(minutes * 60) |> DateTime.truncate(:second)

    defp t(at), do: TimelineComponents.reset_text(at)

    @switch %{
      "from_engine" => "claude_code",
      "from_model" => "opus",
      "to_engine" => "codex",
      "to_model" => "gpt-5-codex",
      "kind" => "usage",
      "reason" => "usage limit",
      "new_session" => true,
      "hit" => true
    }

    test "engine_fallback: the agent hit the limit and carried on" do
      reset = at(90)
      p = Map.put(@switch, "resets_at", DateTime.to_iso8601(reset))

      assert pause_line("engine_fallback", p) ==
               "@backend hit the Claude Code usage limit (resets #{t(reset)}) and carried on with Codex › gpt-5-codex in a new session. Back to opus at #{t(DateTime.add(reset, 60))}."

      assert pause_line("engine_fallback", %{
               @switch
               | "new_session" => false,
                 "from_model" => nil
             }) ==
               "@backend hit the Claude Code usage limit and carried on with Codex › gpt-5-codex. Back to its own model when Claude Code is resumed."

      # a missing hit reads as true
      assert pause_line("engine_fallback", Map.delete(p, "hit")) ==
               pause_line("engine_fallback", p)
    end

    test "engine_fallback with hit false: woken while its engine was already paused" do
      reset = at(90)
      p = Map.merge(@switch, %{"hit" => false, "resets_at" => DateTime.to_iso8601(reset)})

      assert pause_line("engine_fallback", p) ==
               "Claude Code is paused (usage limit, resets #{t(reset)}), so @backend is working on Codex › gpt-5-codex in a new session. Back to opus at #{t(DateTime.add(reset, 60))}."

      assert pause_line("engine_fallback", %{
               p
               | "resets_at" => nil,
                 "new_session" => false,
                 "from_model" => nil,
                 "to_engine" => "opencode",
                 "to_model" => "anthropic/claude-sonnet-4-5"
             }) ==
               "Claude Code is paused (usage limit), so @backend is working on OpenCode › anthropic/claude-sonnet-4-5. Back to its own model when Claude Code is resumed."
    end

    test "engine_paused: no fallback, or one that can't be used" do
      reset = at(60)
      nudge = DateTime.add(reset, 60)

      p = %{
        "engine" => "claude_code",
        "kind" => "usage",
        "reason" => "usage limit",
        "resets_at" => DateTime.to_iso8601(reset),
        "nudge_at" => DateTime.to_iso8601(nudge),
        "fallback_unavailable" => nil
      }

      assert pause_line("engine_paused", p, "agt_de") ==
               "@designer hit the Claude Code usage limit and has no fallback. It waits for the reset; a nudge is scheduled for #{t(nudge)}."

      assert pause_line(
               "engine_paused",
               %{
                 p
                 | "fallback_unavailable" => "Codex › gpt-5-codex",
                   "resets_at" => nil,
                   "nudge_at" => nil
               },
               "agt_de"
             ) ==
               "@designer hit the Claude Code usage limit; its fallback Codex › gpt-5-codex can't be used right now. It waits until you release Claude Code."
    end

    test "a billing pause is the engine's report, not something the agent hit" do
      billing = %{"kind" => "billing", "reason" => "insufficient balance", "resets_at" => nil}

      assert pause_line(
               "engine_paused",
               Map.merge(billing, %{"engine" => "claude_code", "fallback_unavailable" => nil}),
               "agt_de"
             ) ==
               "Claude Code is paused (insufficient balance) and @designer has no fallback. It waits until you release Claude Code."

      assert pause_line(
               "engine_paused",
               Map.merge(billing, %{
                 "engine" => "claude_code",
                 "fallback_unavailable" => "Codex › gpt-5-codex"
               }),
               "agt_de"
             ) ==
               "Claude Code is paused (insufficient balance) and @designer's fallback Codex › gpt-5-codex can't be used right now. It waits until you release Claude Code."

      assert pause_line("engine_fallback", Map.merge(@switch, billing)) ==
               "Claude Code is paused (insufficient balance), so @backend carried on with Codex › gpt-5-codex in a new session. Back to opus when Claude Code is resumed."
    end

    test "the turn that hit a limit doesn't read as an error" do
      event = %{
        id: "evt_9",
        channel_id: "chn_1",
        event_type: "agent_turn_completed",
        agent_id: "agt_be",
        inserted_at: ~U[2026-10-20 10:00:00Z],
        payload: %{
          "outcome" => "error",
          "duration_ms" => 100,
          "limit" => %{"kind" => "usage", "reason" => "usage limit", "resets_at" => nil}
        }
      }

      assert pause_line("agent_turn_completed", event.payload) =~
               ~r/^@backend hit the usage limit( ·|$)/

      billing =
        Map.put(event.payload, "limit", %{"kind" => "billing", "reason" => "insufficient balance"})

      assert pause_line("agent_turn_completed", billing) =~
               ~r/^@backend stopped: insufficient balance/

      html = render_turn(event)
      refute html =~ "stopped with an error"
      assert html =~ "hero-pause-circle-mini"
      doc = LazyHTML.from_fragment(html)
      assert ["muted"] = doc |> LazyHTML.query("[data-tone]") |> LazyHTML.attribute("data-tone")
      # the text sits on the icon's row: nothing before it in the pre-wrap span
      assert doc |> LazyHTML.query("#line-evt_9 [data-line-text]") |> LazyHTML.text() =~ ~r/^@/
      # the engine_paused / engine_fallback line beside it is the one to see
      assert TimelineComponents.activity_class(event) == "routine"

      # a turn with a card shows the pause icon, not the red cross
      card_html = render_turn(put_in(event.payload["final_text"], "Partway."))
      assert card_html =~ "hero-pause-circle-mini"
      refute card_html =~ "hero-x-circle-mini"
    end

    test "engine_wake_dropped" do
      reset = at(60)
      nudge = DateTime.add(reset, 60)

      p = %{
        "engine" => "claude_code",
        "resets_at" => DateTime.to_iso8601(reset),
        "nudge_at" => DateTime.to_iso8601(nudge)
      }

      assert pause_line("engine_wake_dropped", p, "agt_de") ==
               "Didn't wake @designer: Claude Code is paused until #{t(reset)}. The #{t(nudge)} nudge will pick this up."

      assert pause_line(
               "engine_wake_dropped",
               %{p | "resets_at" => nil, "nudge_at" => nil},
               "agt_de"
             ) ==
               "Didn't wake @designer: Claude Code is paused until you release it."
    end

    test "engine_resumed: who is back, who was nudged" do
      p = %{
        "engine" => "claude_code",
        "by" => "reset",
        "returned" => [%{"agent_id" => "agt_be", "model" => "opus"}],
        "nudged" => ["agt_de"]
      }

      assert pause_line("engine_resumed", p, nil) ==
               "Claude Code's limit reset. @backend is back on opus; @designer was nudged to continue."

      assert pause_line(
               "engine_resumed",
               %{
                 p
                 | "by" => "user",
                   "returned" => [%{"agent_id" => "agt_be", "model" => nil}],
                   "nudged" => ["agt_de", "agt_qa"]
               },
               nil
             ) ==
               "You resumed Claude Code. @backend is back on its own model; @designer and @qa were nudged to continue."

      assert pause_line("engine_resumed", %{p | "returned" => [], "nudged" => []}, nil) ==
               "Claude Code's limit reset."
    end

    test "Canopy's own nudge schedule" do
      run_at = at(61)

      assert pause_line(
               "schedule_created",
               %{
                 "source" => "auto",
                 "kind" => "once",
                 "instruction" => "Continue where you left off.",
                 "run_at" => DateTime.to_iso8601(run_at),
                 "created_by_agent_id" => nil
               },
               "agt_de"
             ) ==
               "Canopy scheduled a nudge for @designer: once at #{t(run_at)} · Continue where you left off."

      assert pause_line(
               "schedule_fired",
               %{"source" => "auto", "kind" => "once", "instruction" => "Continue."},
               "agt_de"
             ) == "Canopy's nudge fired for @designer: Continue."
    end

    test "tones and icons" do
      for {type, tone, icon} <- [
            {"engine_fallback", "warning", "hero-arrows-right-left-mini"},
            {"engine_paused", "warning", "hero-pause-mini"},
            {"engine_wake_dropped", "muted", "hero-clock-mini"},
            {"engine_resumed", "success", "hero-arrow-path-mini"}
          ] do
        event = %{
          id: "evt_1",
          event_type: type,
          agent_id: "agt_1",
          payload: %{"engine" => "claude_code", "from_engine" => "claude_code"},
          inserted_at: ~U[2026-10-20 10:00:00Z]
        }

        doc = event |> render_turn() |> LazyHTML.from_fragment()
        assert [^tone] = doc |> LazyHTML.query("[data-tone]") |> LazyHTML.attribute("data-tone")
        assert render_turn(event) =~ icon
        # none of them is routine, so the compact timeline keeps them
        assert TimelineComponents.activity_class(event) == nil
      end
    end

    test "a message written on a fallback carries the chip; others don't" do
      message = %{
        id: "msg_1",
        channel_id: "chn_1",
        agent_id: "agt_1",
        agent: %{name: "backend", color: nil},
        user: nil,
        kind: "post",
        body: "Done.",
        inserted_at: ~U[2026-10-20 10:00:00Z],
        sent_to_channel: false,
        thread_id: nil,
        documents: [],
        fallback: %{"engine" => "codex", "model" => "gpt-5-codex", "from_engine" => "claude_code"}
      }

      render = fn message ->
        assigns = %{message: message}

        rendered_to_string(~H"""
        <TimelineComponents.message_item message={@message} names={%{}} user_name="Priya" />
        """)
      end

      doc = message |> render.() |> LazyHTML.from_fragment()
      chip = LazyHTML.query(doc, "#message-fallback-msg_1")
      assert LazyHTML.text(chip) =~ "Codex · fallback"

      assert LazyHTML.attribute(chip, "title") == [
               "Written on the fallback, Codex › gpt-5-codex, while Claude Code was paused"
             ]

      refute render.(%{message | fallback: nil}) =~ "message-fallback-"
    end

    test "a turn on a fallback carries the chip in its header" do
      event = %{
        id: "evt_7",
        channel_id: "chn_1",
        event_type: "agent_turn_completed",
        agent_id: "agt_1",
        inserted_at: ~U[2026-10-20 10:00:00Z],
        payload: %{
          "outcome" => "ok",
          "final_text" => "Done.",
          "fallback" => %{
            "engine" => "opencode",
            "model" => "anthropic/x",
            "from_engine" => "claude_code"
          }
        }
      }

      assert render_turn(event) =~ ~r/id="turn-evt_7-fallback"[^>]*>\s*OpenCode · fallback/
      refute render_turn(%{event | payload: Map.delete(event.payload, "fallback")}) =~ "-fallback"
    end

    test "Canopy's nudge is marked Auto in the schedule list" do
      schedule = fn id, source ->
        %{
          id: id,
          kind: "once",
          status: "active",
          status_reason: nil,
          source: source,
          next_run_at: ~U[2026-10-20 15:01:00Z],
          cron: nil,
          instruction: "Continue.",
          agent: %{name: "designer"},
          channel_id: "chn_1",
          channel: %{name: "general"}
        }
      end

      assigns = %{schedules: [schedule.("sch_1", "auto"), schedule.("sch_2", nil)]}

      html =
        rendered_to_string(~H"""
        <TimelineComponents.schedule_list id="sl" schedules={@schedules} />
        """)

      assert html =~ ~r/id="sl-sch_1-auto"[^>]*>\s*Auto/
      refute html =~ "sl-sch_2-auto"
    end

    test "the countdown says the time left, then resuming…" do
      future = System.os_time(:millisecond) + :timer.minutes(134) + 30_000
      assigns = %{until: future}

      html =
        rendered_to_string(~H"""
        <TimelineComponents.countdown id="cd" until={@until} />
        """)

      assert html =~ ~r/phx-update="ignore"[^>]*>in 2h 14m</
      assert TimelineComponents.countdown_text(-1) == "resuming…"

      assigns = %{until: System.os_time(:millisecond) - 1_000}

      assert rendered_to_string(~H"""
             <TimelineComponents.countdown id="cd" until={@until} />
             """) =~ "resuming…"
    end
  end
end
