defmodule CanopyWeb.AssistantComponentsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias CanopyWeb.{AssistantComponents, SignoffComponents}

  defp decision(attrs) do
    Map.merge(
      %{
        id: "asd_1",
        kind: "question",
        outcome: "answered",
        answer: "Comma",
        reason: "the brief says so",
        ask: "Comma or semicolon?",
        asker_agent_id: "agt_1",
        low_confidence: false,
        inserted_at: DateTime.utc_now()
      },
      attrs
    )
  end

  describe "outcome_text/1" do
    test "says what the assistant did, by kind" do
      assert AssistantComponents.outcome_text(decision(%{})) == "Answered “Comma”"
      assert AssistantComponents.outcome_text(decision(%{outcome: "held"})) == "Left for you"

      assert AssistantComponents.outcome_text(decision(%{kind: "signoff", answer: nil})) ==
               "Accepted"

      assert AssistantComponents.outcome_text(
               decision(%{kind: "signoff", answer: "Accepted: Option B"})
             ) == "Accepted: Option B"

      # All mode can reject a sign-off
      assert AssistantComponents.outcome_text(decision(%{kind: "signoff", answer: "reject"})) ==
               "Rejected"
    end
  end

  describe "decision_row/1" do
    test "a rejected sign-off reads Rejected, with the cross" do
      html =
        render_component(&AssistantComponents.decision_row/1,
          decision: decision(%{kind: "signoff", answer: "reject", reason: "the tests fail"}),
          names: %{"agt_1" => "reviewer"}
        )

      assert html =~ "Rejected"
      assert html =~ "hero-x-mark-mini"
      assert html =~ "Sign-off"
      assert html =~ "@reviewer"
      assert html =~ "the tests fail"
    end

    test "a held secret question says why it waits, and an unsure one is flagged" do
      html =
        render_component(&AssistantComponents.decision_row/1,
          decision: decision(%{outcome: "held", reason: "Secret answers stay with you"}),
          names: %{}
        )

      assert html =~ "Left for you"
      assert html =~ "— Secret answers stay with you"

      html =
        render_component(&AssistantComponents.decision_row/1,
          decision: decision(%{low_confidence: true}),
          names: %{}
        )

      assert html =~ "unsure"
    end
  end

  describe "confirm_card/1" do
    defp requested(at) do
      %{
        id: "evt_1",
        inserted_at: at,
        payload: %{
          "confirm_id" => "acf_1",
          "title" => "Archive #reports-pdf?",
          "confirm_label" => "Archive"
        }
      }
    end

    test "pending: the buttons; past 24 hours: Expired, no buttons" do
      now = DateTime.utc_now()

      html =
        render_component(&AssistantComponents.confirm_card/1, event: requested(now), now: now)

      assert html =~ ~s(data-status="pending")
      assert html =~ "pa-confirm-yes-acf_1"

      old = DateTime.add(now, -25, :hour)

      html =
        render_component(&AssistantComponents.confirm_card/1, event: requested(old), now: now)

      assert html =~ ~s(data-status="expired")
      assert html =~ "Expired"
      refute html =~ "pa-confirm-yes-acf_1"
    end

    test "resolved: the outcome, and a failure's error" do
      for {status, text} <- [{"confirmed", "Done"}, {"cancelled", "Cancelled"}] do
        html =
          render_component(&AssistantComponents.confirm_card/1,
            event: requested(DateTime.utc_now()),
            resolved: %{"status" => status, "error" => nil}
          )

        assert html =~ text
        refute html =~ "pa-confirm-yes-acf_1"
      end

      html =
        render_component(&AssistantComponents.confirm_card/1,
          event: requested(DateTime.utc_now()),
          resolved: %{"status" => "failed", "error" => "The channel was reopened."}
        )

      assert html =~ "The channel was reopened."
      assert html =~ "text-error"
    end
  end

  describe "signoff_line/1" do
    defp resolved(payload) do
      %{
        id: "evt_9",
        ref_id: "so_9",
        channel_id: "ch_1",
        inserted_at: DateTime.utc_now(),
        payload: Map.merge(%{"status" => "accepted", "title" => "Design"}, payload)
      }
    end

    test "answered by you: no footer" do
      html = render_component(&SignoffComponents.signoff_line/1, id: "x", event: resolved(%{}))
      assert html =~ "You accepted"
      refute html =~ "data-answered-footer"
    end

    test "answered by the assistant: it says so, and the footer has its reason" do
      payload = %{
        "by" => "assistant",
        "answered_by" => "agt_pa",
        "pa_decision_id" => "asd_9",
        "pa_reason" => "test and reviewer agreed"
      }

      html =
        render_component(&SignoffComponents.signoff_line/1,
          id: "x",
          event: resolved(payload),
          names: %{"agt_pa" => "pa"}
        )

      assert html =~ "@pa accepted"
      assert html =~ "data-answered-footer"
      assert html =~ "test and reviewer agreed"

      # a freestanding answer posted as @pa's message: only the footer shows
      html =
        render_component(&SignoffComponents.signoff_line/1,
          id: "x",
          event:
            resolved(Map.merge(payload, %{"delivered" => "message", "message_id" => "msg_1"})),
          names: %{"agt_pa" => "pa"}
        )

      refute html =~ "@pa accepted"
      assert html =~ "data-answered-footer"

      assert SignoffComponents.event_line(
               "signoff_resolved",
               Map.put(payload, "status", "accepted"),
               nil
             ) =~
               "The assistant accepted"
    end
  end
end
