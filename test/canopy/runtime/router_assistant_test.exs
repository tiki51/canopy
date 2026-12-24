defmodule Canopy.Runtime.RouterAssistantTest do
  # no sandbox checkout: `Router.wakeups/2` decides from the ctx alone (RO-04)
  use ExUnit.Case, async: true

  alias Canopy.Runtime.Router
  alias Canopy.Timeline.Event

  @owner "agt_owner"
  @helper "agt_helper"
  @pa "agt_pa"

  defp ctx(overrides \\ %{}) do
    Map.merge(
      %{
        channel: %{name: "payments", kind: "channel"},
        members: [@owner, @helper, @pa],
        owner_agent_id: @owner,
        user_name: "Steven",
        lookup: fn
          @owner -> %{name: "owner"}
          @helper -> %{name: "helper"}
          @pa -> %{name: "pa"}
          _ -> nil
        end,
        thread_root: fn _ -> nil end,
        pa_mode: "safe",
        assistant_id: @pa,
        pa_member?: true,
        pa_scope_answered: MapSet.new(),
        pa_escalations_since_user: 0
      },
      overrides
    )
  end

  defp message(attrs) do
    %Event{
      event_type: "message",
      payload: Map.get(attrs, :payload, %{}),
      message:
        Map.merge(
          %{
            id: "msg_1",
            agent_id: nil,
            user: %{display_name: "Steven"},
            mentions: [],
            thread_id: nil,
            kind: "post",
            body: "hello",
            mentions_user: false
          },
          Map.delete(attrs, :payload)
        )
    }
  end

  defp question(payload \\ %{}),
    do: %Event{
      event_type: "question_requested",
      agent_id: @helper,
      ref_id: "qr_1",
      payload: Map.merge(%{"headers" => ["Port"]}, payload)
    }

  defp signoff(payload \\ %{}),
    do: %Event{
      event_type: "signoff_requested",
      agent_id: @helper,
      ref_id: "so_1",
      payload: Map.merge(%{"title" => "Ship it?", "question" => "Ready?"}, payload)
    }

  defp escalation(attrs \\ %{}),
    do:
      message(
        Map.merge(
          %{
            id: "msg_esc",
            agent_id: @helper,
            user: nil,
            mentions_user: true,
            body: "@Steven which port?"
          },
          attrs
        )
      )

  defp pa_wakes(wakes), do: for({{:root, @pa}, wake} <- wakes, do: wake)

  describe "decision wakes (RO-01)" do
    for mode <- ["off", "safe", "all"], member? <- [true, false] do
      @tag on: mode != "off" and member?
      test "mode #{mode}, member? #{member?}", %{on: on?} do
        ctx = ctx(%{pa_mode: unquote(mode), pa_member?: unquote(member?)})

        for event <- [
              question(),
              signoff(),
              signoff(%{"run_id" => "pbr_1", "step" => "build"}),
              escalation()
            ] do
          wakes = pa_wakes(Router.wakeups(event, ctx))

          if on? do
            assert [%{trigger: "assistant", text: text}] = wakes
            assert text =~ "canopy_assistant_decide"
          else
            assert wakes == []
          end
        end
      end
    end

    test "the decide prompt names the ref and the asker" do
      assert [%{text: text}] = pa_wakes(Router.wakeups(question(), ctx()))
      assert text =~ "qr_1"
      assert text =~ "helper"

      assert [%{text: text}] =
               pa_wakes(Router.wakeups(signoff(%{"run_id" => "pbr_1", "step" => "build"}), ctx()))

      assert text =~ "so_1"
      assert text =~ "playbook step build"
    end

    test "a question's prompt carries its text and options, and the wake its ref (T1)" do
      event =
        question(%{
          "asks" => [
            %{
              "header" => "Port",
              "question" => "Which port should the server use?",
              "options" => ["4100", "4200"]
            }
          ]
        })

      assert [%{text: text, pa_refs: ["qr_1"]}] = pa_wakes(Router.wakeups(event, ctx()))

      assert text =~
               "The ask: Port: Which port should the server use? (options: 4100, 4200)"

      # an older event with headers only still reads
      assert [%{text: text}] = pa_wakes(Router.wakeups(question(), ctx()))
      assert text =~ "The ask: Port\n"
    end
  end

  describe "never a decision wake (RO-02, RO-06)" do
    test "permission prompts" do
      event = %Event{
        event_type: "permission_requested",
        agent_id: @helper,
        ref_id: "pr_1",
        payload: %{}
      }

      assert pa_wakes(Router.wakeups(event, ctx())) == []
    end

    test "asks the assistant made itself" do
      assert pa_wakes(Router.wakeups(%{question() | agent_id: @pa}, ctx())) == []
      assert pa_wakes(Router.wakeups(%{signoff() | agent_id: @pa}, ctx())) == []
      assert pa_wakes(Router.wakeups(escalation(%{agent_id: @pa}), ctx())) == []
    end

    test "anything in an assistant chat" do
      ctx = ctx(%{channel: %{name: "pa-x", kind: "pa"}, members: [@pa], owner_agent_id: @pa})
      assert pa_wakes(Router.wakeups(question(), ctx)) == []
      assert pa_wakes(Router.wakeups(signoff(), ctx)) == []
    end

    test "a secret question" do
      assert pa_wakes(Router.wakeups(question(%{"secret" => true}), ctx(%{pa_mode: "all"}))) == []
    end

    test "a post that doesn't mention the user, and a system line" do
      assert pa_wakes(Router.wakeups(escalation(%{mentions_user: false}), ctx())) == []
      assert pa_wakes(Router.wakeups(escalation(%{kind: "system"}), ctx())) == []
    end
  end

  describe "mentions (RO-03, SEC-08)" do
    test "an agent's @pa in a channel doesn't wake it" do
      event = message(%{agent_id: @helper, user: nil, mentions: [@pa]})
      assert pa_wakes(Router.wakeups(event, ctx(%{pa_mode: "off"}))) == []
    end

    test "the user's @pa does, as a mention turn" do
      assert [wake] =
               pa_wakes(Router.wakeups(message(%{mentions: [@pa]}), ctx(%{pa_mode: "off"})))

      refute is_map(wake) and Map.get(wake, :trigger) == "assistant"
    end

    test "the owner fallback is never the assistant, and a thread's counterpart skips it" do
      # an agent's thread reply in a thread the assistant answered last
      ctx =
        ctx(%{
          pa_mode: "off",
          thread_root: fn "msg_root" -> %{id: "msg_root", agent_id: @helper} end,
          thread_last_agent: fn "msg_root", _opts -> @pa end
        })

      event = message(%{agent_id: @owner, user: nil, thread_id: "msg_root"})
      assert pa_wakes(Router.wakeups(event, ctx)) == []
    end
  end

  describe "escalation loop guard (SEC-50, SEC-51)" do
    test "a thread the assistant answered since the user posted" do
      ctx = ctx(%{pa_scope_answered: MapSet.new(["msg_root"])})
      assert pa_wakes(Router.wakeups(escalation(%{thread_id: "msg_root"}), ctx)) == []
      # another thread, or the top level, still routes
      assert [_] = pa_wakes(Router.wakeups(escalation(%{thread_id: "msg_other"}), ctx))
      assert [_] = pa_wakes(Router.wakeups(escalation(), ctx))
    end

    test "the cap" do
      cap = Canopy.Assistant.Decisions.escalation_cap()

      assert [_] =
               pa_wakes(Router.wakeups(escalation(), ctx(%{pa_escalations_since_user: cap - 1})))

      assert [] = pa_wakes(Router.wakeups(escalation(), ctx(%{pa_escalations_since_user: cap})))
    end
  end

  describe "sessions (SE-09)" do
    defp session_ctx,
      do: ctx(%{channel: %{name: "pa-x", kind: "pa"}, members: [@pa], owner_agent_id: @pa})

    test "an unaddressed user post wakes the assistant and steers, as in a DM" do
      assert [wake] = pa_wakes(Router.wakeups(message(%{}), session_ctx()))
      text = if is_map(wake), do: wake.text, else: wake
      refute text =~ "Current screen"
    end

    test "the screen the user sent ends the wake" do
      event =
        message(%{payload: %{"screen" => %{"prompt" => "Page: channel\nChannel: #payments"}}})

      assert [wake] = pa_wakes(Router.wakeups(event, session_ctx()))
      text = if is_map(wake), do: wake.text, else: wake
      assert text =~ "Current screen (sent with this message"
      assert text =~ "Page: channel\nChannel: #payments"
    end

    test "an agent's screen payload is ignored, and so is one outside a session" do
      event = message(%{payload: %{"screen" => %{"prompt" => "Page: x"}}})
      [wake] = Router.wakeups(event, ctx(%{pa_mode: "off"}))
      {_, wake} = wake
      text = if is_map(wake), do: wake.text, else: wake
      refute text =~ "Current screen"
    end
  end
end
