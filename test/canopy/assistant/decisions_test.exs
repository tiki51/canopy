defmodule Canopy.Assistant.DecisionsTest do
  use Canopy.DataCase, async: false

  import Ecto.Query
  import Mox
  import Canopy.Fixtures
  import Canopy.PlaybookHelpers

  alias Canopy.{Assistant, Channels, Messages, QuestionRequests, Repo, Signoffs, Timeline, Users}
  alias Canopy.Assistant.{Decision, Decisions}
  alias Canopy.OpenCode.ClientMock, as: OC
  alias Canopy.QuestionRequests.QuestionRequest
  alias Canopy.Signoffs.SignoffRequest

  setup :set_mox_global

  setup do
    repository = repository_fixture()
    owner = agent_fixture()
    helper = agent_fixture(%{name: "helper" <> unique_suffix()})

    channel =
      channel_fixture(%{
        repository_id: repository.id,
        owner_agent_id: owner.id,
        agent_ids: [helper.id]
      })

    {:ok, channel} = Channels.set_brief(channel, "Use port 4100 for everything.", "user")

    helper_session = session_fixture(%{channel: channel, agent_id: helper.id})
    stub_engine(self(), repository)
    stub(OC, :reply_question, fn _dir, _qid, _answers, _opts -> {:ok, true} end)
    stub(OC, :pending_questions, fn _dir, _opts -> {:ok, []} end)
    stub(OC, :pending_permissions, fn _dir, _opts -> {:ok, []} end)
    on_exit(&stop_channels/0)

    {:ok, channel} = Channels.set_pa_mode(channel, "safe")
    pa = Assistant.agent()
    Timeline.subscribe(channel.id)
    Assistant.subscribe()

    %{channel: channel, helper: helper, helper_session: helper_session, owner: owner, pa: pa}
  end

  defp decide(ctx, params),
    do:
      Decisions.decide(
        %{agent: ctx.pa, channel_id: ctx.channel.id},
        Map.new(params, fn {k, v} -> {to_string(k), v} end)
      )

  defp signoff!(ctx, attrs \\ %{}) do
    {:ok, s} =
      Signoffs.request(
        Map.merge(
          %{
            channel_id: ctx.channel.id,
            agent_id: ctx.helper.id,
            title: "Header",
            question: "Ship the header?"
          },
          attrs
        )
      )

    s
  end

  defp question!(ctx, questions \\ nil) do
    {:ok, q} =
      QuestionRequests.record(%{
        channel_id: ctx.channel.id,
        agent_session_id: ctx.helper_session.id,
        opencode_question_id: "que_" <> unique_suffix(),
        questions:
          questions ||
            [
              %{
                "header" => "Port",
                "question" => "Which port?",
                "options" => [%{"label" => "4100"}, %{"label" => "4200"}]
              }
            ],
        status: "pending"
      })

    q
  end

  defp escalation!(ctx, opts \\ []) do
    user = Users.local()
    body = Keyword.get(opts, :body, "@#{user.display_name} which port should I use?")

    {:ok, m} =
      case opts[:thread_id] do
        nil -> Messages.post_agent_message(ctx.channel.id, ctx.helper.id, body)
        root -> Messages.thread_reply(root, {:agent, ctx.helper.id}, body)
      end

    assert m.mentions_user
    m
  end

  defp flush_held_changed do
    receive do
      {:assistant, :held_changed} -> flush_held_changed()
    after
      0 -> :ok
    end
  end

  defp rows(ref), do: Repo.all(from d in Decision, where: d.ref_id == ^ref)

  defp age!(schema, id, hours),
    do:
      Repo.update_all(from(x in schema, where: x.id == ^id),
        set: [inserted_at: DateTime.add(DateTime.utc_now(), -hours * 3600, :second)]
      )

  describe "questions" do
    test "an answer resolves the card with the footer (DE-01)", ctx do
      q = question!(ctx)

      assert {:ok, text} =
               decide(ctx,
                 ref: q.id,
                 decision: "answer",
                 answers: ~s(["4100"]),
                 why: "The brief says 4100"
               )

      assert text =~ "4100"

      assert %QuestionRequest{status: "answered", answers: [["4100"]]} =
               Repo.get(QuestionRequest, q.id)

      assert_receive {:timeline, %{event_type: "question_resolved", payload: payload}}, 2_000
      assert payload["by"] == "assistant"
      assert payload["answered_by"] == ctx.pa.id
      assert payload["pa_reason"] == "The brief says 4100"

      assert [
               %Decision{
                 outcome: "answered",
                 answer: "4100",
                 reason: "The brief says 4100",
                 mode: "safe"
               } = d
             ] =
               rows(q.id)

      assert payload["pa_decision_id"] == d.id
      assert_receive {:timeline, %{event_type: "assistant_decided"}}
      assert_receive {:assistant, {:decision, %Decision{id: id}}} when id == d.id
    end

    test "the requested event carries the asks for the decision prompt, but not a secret's (T1)",
         ctx do
      q = question!(ctx)
      assert_receive {:timeline, %{event_type: "question_requested", ref_id: ref, payload: p}}
      assert ref == q.id

      assert p["asks"] == [
               %{"header" => "Port", "question" => "Which port?", "options" => ["4100", "4200"]}
             ]

      question!(ctx, [
        %{"header" => "Token", "question" => "?", "options" => [], "secret" => true}
      ])

      assert_receive {:timeline, %{event_type: "question_requested", payload: p}}
      assert p["secret"] == true
      refute Map.has_key?(p, "asks")
    end

    test "a late answer is posted by the assistant, never the user (DE-08)", ctx do
      q = question!(ctx)
      {:ok, q} = QuestionRequests.detach(q)
      stub(OC, :reply_question, fn _dir, _qid, _answers, _opts -> {:error, {:http, 404, ""}} end)

      assert {:ok, _} =
               decide(ctx, ref: q.id, decision: "answer", answers: ~s(["4100"]), why: "brief")

      assert_receive {:timeline,
                      %{event_type: "question_resolved", payload: %{"delivered" => "message"} = p}},
                     2_000

      message = Messages.get(p["message_id"])
      assert message.agent_id == ctx.pa.id
      assert is_nil(message.user_id)
      assert p["answered_by"] == ctx.pa.id
    end

    test "a secret question is held, in Safe and in All (SEC-21)", ctx do
      q =
        question!(ctx, [
          %{"header" => "Name", "question" => "Your name?", "options" => []},
          %{"header" => "Token", "question" => "API token?", "options" => [], "secret" => true}
        ])

      assert {:ok, text} =
               decide(ctx, ref: q.id, decision: "answer", answers: ~s(["a", "b"]), why: "x")

      assert text =~ "Secret answers stay with you"
      assert Repo.get(QuestionRequest, q.id).status == "pending"

      {:ok, _} = Channels.set_pa_mode(ctx.channel, "all")

      assert {:ok, text} =
               decide(ctx, ref: q.id, decision: "answer", answers: ~s(["a", "b"]), why: "x")

      assert text =~ "Secret answers stay with you"
      assert Repo.get(QuestionRequest, q.id).status == "pending"
    end

    test "the direct secret hold records, announces and counts (DE-06, SEC-22)", ctx do
      q =
        question!(ctx, [
          %{"header" => "Token", "question" => "?", "options" => [], "secret" => true}
        ])

      assert {:ok, d} = Decisions.hold_secret(q, Channels.get!(ctx.channel.id))
      assert %Decision{outcome: "held", reason: "Secret answers stay with you"} = d
      assert_receive {:timeline, %{event_type: "assistant_decided"}}
      assert_receive {:assistant, {:decision, %Decision{outcome: "held"}}}
      assert Assistant.bubble().held == 1
    end

    test "a replayed question counts once, and a second answer is already answered (DE-10)",
         ctx do
      q = question!(ctx)
      assert {:ok, _} = decide(ctx, ref: q.id, decision: "hold", why: "not settled")
      {:ok, q} = QuestionRequests.resolve(q, :rejected)

      {:ok, _} =
        QuestionRequests.record(%{opencode_question_id: q.opencode_question_id}, reopen: true)

      assert {:ok, _} = decide(ctx, ref: q.id, decision: "hold", why: "still not settled")

      assert length(rows(q.id)) == 2
      assert Assistant.bubble().held == 1

      # an answered row already there: the unique index answers for it
      Repo.insert!(%Decision{
        id: Canopy.ID.generate("asd"),
        channel_id: ctx.channel.id,
        kind: "question",
        ref_id: q.id,
        ask: "Port",
        outcome: "answered",
        answer: "4100",
        reason: "x",
        mode: "safe"
      })

      assert {:error, "already answered"} =
               decide(ctx, ref: q.id, decision: "answer", answers: ~s(["4100"]), why: "brief")

      # the row comes first: the conflict answers nothing on the card
      assert Repo.get(QuestionRequest, q.id).status == "pending"
    end

    test "an answer the card refuses leaves no answered row (DE-10, T7)", ctx do
      q = question!(ctx)
      stub(OC, :reply_question, fn _dir, _qid, _answers, _opts -> {:error, {:http, 500, ""}} end)

      assert {:error, "couldn't answer: " <> _} =
               decide(ctx, ref: q.id, decision: "answer", answers: ~s(["4100"]), why: "brief")

      assert rows(q.id) == []
      assert Repo.get(QuestionRequest, q.id).status == "pending"
      refute_received {:assistant, {:decision, _}}
    end

    test "nor does a channel server that exits under the answer", ctx do
      q = question!(ctx)
      stub(OC, :reply_question, fn _dir, _qid, _answers, _opts -> exit(:boom) end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, "couldn't answer: " <> _} =
                 decide(ctx, ref: q.id, decision: "answer", answers: ~s(["4100"]), why: "brief")
      end)

      assert rows(q.id) == []
      assert Repo.get(QuestionRequest, q.id).status == "pending"
    end

    test "a late answer to a secret question is never posted (SEC-23, T6)", ctx do
      q =
        question!(ctx, [
          %{"header" => "Token", "question" => "API token?", "options" => [], "secret" => true}
        ])

      {:ok, q} = QuestionRequests.detach(q)
      stub(OC, :reply_question, fn _dir, _qid, _answers, _opts -> {:error, {:http, 404, ""}} end)
      before = Repo.aggregate(Canopy.Messages.Message, :count)

      assert {:ok, %QuestionRequest{status: "rejected"}} =
               Canopy.Runtime.respond_question(ctx.channel.id, q.id, {:answered, [["s3cret"]]})

      assert Repo.aggregate(Canopy.Messages.Message, :count) == before

      # the asker is told to ask again, without the answer
      helper_sid = ctx.helper_session.engine_session_id
      assert_receive {:prompted, ^helper_sid, body}, 2_000
      assert prompt_text(body) =~ "never posts one to the channel"
      refute prompt_text(body) =~ "s3cret"
    end
  end

  describe "sign-offs" do
    test "accept: resolved by the assistant, posted as the assistant (DE-02)", ctx do
      s = signoff!(ctx)

      assert {:ok, _} =
               decide(ctx,
                 ref: s.id,
                 decision: "answer",
                 verdict: "accept",
                 why: "The task says ship it"
               )

      assert %SignoffRequest{status: "accepted", resolved_by: "assistant", message_id: mid} =
               Signoffs.get(s.id)

      message = Messages.get(mid)
      assert message.agent_id == ctx.pa.id
      assert ctx.helper.id in message.mentions

      assert_receive {:timeline, %{event_type: "signoff_resolved", payload: p}}, 2_000
      assert p["delivered"] == "message"
      assert p["answered_by"] == ctx.pa.id
      assert p["by"] == "assistant"
      assert is_binary(p["pa_decision_id"]) and p["pa_reason"] == "The task says ship it"
      assert [%Decision{outcome: "answered", answer: "Accepted"}] = rows(s.id)
    end

    test "Safe never rejects (SEC-30)", ctx do
      s = signoff!(ctx)
      assert {:ok, text} = decide(ctx, ref: s.id, decision: "answer", verdict: "reject", why: "x")
      assert text =~ "Safe never rejects work"
      assert Signoffs.get(s.id).status == "pending"
      assert [%Decision{outcome: "held", reason: "Safe never rejects work"}] = rows(s.id)
    end

    test "All rejects, and records unsure (DE-13)", ctx do
      {:ok, _} = Channels.set_pa_mode(ctx.channel, "all")
      s = signoff!(ctx)

      assert {:ok, _} =
               decide(ctx,
                 ref: s.id,
                 decision: "answer",
                 verdict: "reject",
                 why: "Wrong colour",
                 unsure: true
               )

      assert Signoffs.get(s.id).status == "rejected"

      assert [
               %Decision{
                 outcome: "answered",
                 answer: "Rejected",
                 mode: "all",
                 low_confidence: true
               }
             ] = rows(s.id)
    end

    test "unsure is ignored for the log in Safe, and holds (SEC-34)", ctx do
      s = signoff!(ctx)

      assert {:ok, text} =
               decide(ctx,
                 ref: s.id,
                 decision: "answer",
                 verdict: "accept",
                 why: "x",
                 unsure: true
               )

      assert text =~ "unsure"
      assert [%Decision{outcome: "held", low_confidence: false}] = rows(s.id)
    end

    test "spend wording is held in Safe (SEC-31)", ctx do
      for title <- [
            "Spend $5 more?",
            "Raise the budget",
            "What it costs",
            "Billing setup",
            "$ 20 top-up"
          ] do
        s = signoff!(ctx, %{title: title})

        assert {:ok, text} =
                 decide(ctx, ref: s.id, decision: "answer", verdict: "accept", why: "x")

        assert text =~ "spend", title
        assert Signoffs.get(s.id).status == "pending"
      end
    end

    test "spend wording in an option is held in Safe (R8)", ctx do
      s = signoff!(ctx, %{options: [%{label: "Keep the limit"}, %{label: "Raise it to $50"}]})

      assert {:ok, text} =
               decide(ctx, ref: s.id, decision: "answer", verdict: "accept:0", why: "x")

      assert text =~ "spend"
      assert Signoffs.get(s.id).status == "pending"

      q =
        question!(ctx, [
          %{
            "header" => "Model",
            "question" => "Which model?",
            "options" => [%{"label" => "Sonnet"}, %{"label" => "Opus, at $20 a day"}]
          }
        ])

      assert {:ok, text} =
               decide(ctx, ref: q.id, decision: "answer", answers: ~s(["Sonnet"]), why: "x")

      assert text =~ "spend"
      assert Repo.get(QuestionRequest, q.id).status == "pending"
    end

    test "why is required and capped (SEC-34)", ctx do
      s = signoff!(ctx)

      assert {:error, "why is required"} =
               decide(ctx, ref: s.id, decision: "answer", verdict: "accept", why: "  ")

      assert {:ok, _} =
               decide(ctx,
                 ref: s.id,
                 decision: "answer",
                 verdict: "accept",
                 why: String.duplicate("a", 300)
               )

      assert [%Decision{reason: reason}] = rows(s.id)
      assert String.length(reason) == 200
    end
  end

  describe "escalations" do
    test "an answer is a thread reply mentioning the asker (DE-04)", ctx do
      m = escalation!(ctx)

      assert {:ok, _} =
               decide(ctx, ref: m.id, decision: "answer", reply: "Use 4100.", why: "The brief")

      assert [%Decision{outcome: "answered", kind: "escalation"} = d] = rows(m.id)
      [reply] = Messages.list_thread(m.id) |> Enum.reject(&(&1.id == m.id))
      assert reply.agent_id == ctx.pa.id
      assert reply.thread_id == m.id
      assert ctx.helper.id in reply.mentions
      assert reply.body =~ "@#{ctx.helper.name}"

      assert_receive {:timeline, %{event_type: "message", message: %{id: id}, payload: p}}
                     when id == reply.id,
                     2_000

      assert p["answered_for"] == m.id
      assert p["pa_decision_id"] == d.id
      assert p["answered_by"] == ctx.pa.id
    end

    test "a reply in a thread stays in that thread", ctx do
      root = escalation!(ctx)
      m = escalation!(ctx, thread_id: root.id)

      assert {:ok, _} =
               decide(ctx, ref: m.id, decision: "answer", reply: "Use 4100.", why: "brief")

      assert Enum.any?(Messages.list_thread(root.id), &(&1.agent_id == ctx.pa.id))
    end

    test "noop records nothing (DE-07)", ctx do
      m = escalation!(ctx)

      assert {:ok, "Noted; nothing to answer."} =
               decide(ctx, ref: m.id, decision: "noop", why: "status only")

      assert rows(m.id) == []
      refute_receive {:assistant, {:decision, _}}, 50

      s = signoff!(ctx)
      assert {:error, text} = decide(ctx, ref: s.id, decision: "noop", why: "x")
      assert text =~ "noop is only"
    end

    test "already answered, and racing decides reply once (DE-09, SEC-55)", ctx do
      m = escalation!(ctx)

      results =
        1..2
        |> Enum.map(fn _ ->
          Task.async(fn ->
            decide(ctx, ref: m.id, decision: "answer", reply: "4100", why: "brief")
          end)
        end)
        |> Enum.map(&Task.await(&1, 10_000))

      assert Enum.count(results, &match?({:ok, _}, &1)) == 1
      assert {:error, "already answered"} in results
      assert length(rows(m.id)) == 1
      assert Enum.count(Messages.list_thread(m.id), &(&1.agent_id == ctx.pa.id)) == 1
    end

    test "refuses its own post, a pr_ ref and other channels' refs (DE-11, DE-12)", ctx do
      {:ok, own} =
        Messages.post_agent_message(
          ctx.channel.id,
          ctx.pa.id,
          "@#{Users.local().display_name} hi"
        )

      assert {:error, "that's your own post"} =
               decide(ctx, ref: own.id, decision: "noop", why: "x")

      assert {:error, text} = decide(ctx, ref: "pr_123", decision: "hold", why: "x")
      assert text =~ "permission prompts"

      other = channel_fixture()

      {:ok, elsewhere} =
        Signoffs.request(%{
          channel_id: other.id,
          agent_id: other.owner_agent_id,
          title: "x",
          question: "x?"
        })

      assert {:error, text} = decide(ctx, ref: elsewhere.id, decision: "hold", why: "x")
      assert text =~ "isn't in this channel"

      {:ok, _} = Channels.set_pa_mode(ctx.channel, "off")
      s = signoff!(ctx)

      assert {:error, "the assistant is off in this channel"} =
               decide(ctx, ref: s.id, decision: "hold", why: "x")
    end

    test "a card no longer pending (DE-11)", ctx do
      s = signoff!(ctx)
      {:ok, _} = Signoffs.accept(s, nil, nil)
      assert {:error, "already answered"} = decide(ctx, ref: s.id, decision: "hold", why: "x")
    end

    test "a non-assistant caller is refused", ctx do
      s = signoff!(ctx)

      assert {:error, _} =
               Decisions.decide(%{agent: ctx.helper, channel_id: ctx.channel.id}, %{
                 "ref" => s.id,
                 "decision" => "hold",
                 "why" => "x"
               })
    end
  end

  describe "held count" do
    test "a held sign-off counts while pending and fresh (BU-04)", ctx do
      s = signoff!(ctx)
      {:ok, _} = decide(ctx, ref: s.id, decision: "hold", why: "unsure")
      assert Assistant.bubble().held == 1

      age!(SignoffRequest, s.id, 25)
      assert Assistant.bubble().held == 0
      assert %{entries: [%Decision{outcome: "held"}]} = Decisions.list(ctx.channel.id)
    end

    test "closing a held card broadcasts held_changed after the commit (BU-06, SEC-61)", ctx do
      s = signoff!(ctx)
      {:ok, _} = decide(ctx, ref: s.id, decision: "hold", why: "unsure")
      assert_receive {:assistant, {:decision, _}}

      {:ok, _} = Signoffs.accept(s, nil, nil)
      assert_receive {:assistant, :held_changed}
      assert Assistant.bubble().held == 0
    end

    test "answering a held question broadcasts held_changed", ctx do
      q = question!(ctx)
      {:ok, _} = decide(ctx, ref: q.id, decision: "hold", why: "unsure")
      {:ok, _} = QuestionRequests.resolve(q, {:answered, [["4100"]]}, by: "user")
      assert_receive {:assistant, :held_changed}
    end

    test "detaching a held question changes nothing (BU-07)", ctx do
      q = question!(ctx)
      {:ok, _} = decide(ctx, ref: q.id, decision: "hold", why: "unsure")
      {:ok, _} = QuestionRequests.detach(q)
      refute_receive {:assistant, :held_changed}, 50
      assert Assistant.bubble().held == 1
    end

    test "a card with no held decision sends nothing (BU-08)", ctx do
      s = signoff!(ctx)
      {:ok, _} = Signoffs.accept(s, nil, nil)
      refute_receive {:assistant, :held_changed}, 50
    end

    test "a held escalation counts until the user posts in the channel (BU-05)", ctx do
      m = escalation!(ctx)
      {:ok, _} = decide(ctx, ref: m.id, decision: "hold", why: "unsure")
      assert Assistant.bubble().held == 1

      # a user post elsewhere doesn't clear it
      other = channel_fixture()
      {:ok, _} = Messages.post_user_message(other.id, Users.local().id, "hi")
      assert Assistant.bubble().held == 1

      {:ok, _} = Messages.post_user_message(ctx.channel.id, Users.local().id, "4100")
      assert Assistant.bubble().held == 0
      assert [%Decision{outcome: "held"}] = rows(m.id)
    end

    test "an archived channel's holds stop counting, and come back on reopen (SEC-60, T4)",
         ctx do
      m = escalation!(ctx)
      {:ok, _} = decide(ctx, ref: m.id, decision: "hold", why: "unsure")
      s = signoff!(ctx)
      {:ok, _} = decide(ctx, ref: s.id, decision: "hold", why: "unsure")
      assert Assistant.bubble().held == 2
      flush_held_changed()

      {:ok, channel} = Channels.archive(Channels.get!(ctx.channel.id))
      assert_receive {:assistant, :held_changed}
      assert Assistant.bubble().held == 0

      {:ok, _} = Channels.reopen(channel)
      assert_receive {:assistant, :held_changed}
      assert Assistant.bubble().held == 2
    end

    test "archiving a channel with no holds sends nothing", ctx do
      {:ok, _} = Channels.archive(Channels.get!(ctx.channel.id))
      refute_received {:assistant, :held_changed}
    end

    test "holds keep counting after the assistant is removed (SEC-62)", ctx do
      s = signoff!(ctx)
      {:ok, _} = decide(ctx, ref: s.id, decision: "hold", why: "unsure")
      {:ok, _} = Channels.remove_agent(ctx.channel, ctx.pa)
      assert Assistant.bubble().held == 1
    end
  end

  describe "the log" do
    test "list/2 and by_refs/1 (DE-14)", ctx do
      a = signoff!(ctx)
      b = signoff!(ctx)
      {:ok, _} = decide(ctx, ref: a.id, decision: "hold", why: "one")
      {:ok, _} = decide(ctx, ref: b.id, decision: "hold", why: "two")
      {:ok, _} = decide(ctx, ref: a.id, decision: "hold", why: "three")

      assert %{entries: [first, _], total: 3} = Decisions.list(ctx.channel.id, limit: 2)
      assert first.reason == "three"
      refs = Decisions.by_refs([a.id, b.id])
      assert refs[a.id].reason == "three"
      assert refs[b.id].reason == "two"
    end

    test "is read-only (DE-15)" do
      refute function_exported?(Decisions, :update, 2)
      refute function_exported?(Decisions, :delete, 1)
      refute :updated_at in Decision.__schema__(:fields)
    end

    test "escalation_state/1 rebuilds the guard (BU-09, SEC-54)", ctx do
      m = escalation!(ctx)
      {:ok, _} = decide(ctx, ref: m.id, decision: "answer", reply: "4100", why: "brief")
      n = escalation!(ctx)
      {:ok, _} = decide(ctx, ref: n.id, decision: "hold", why: "unsure")

      assert %{scopes: scopes, count: 1, held?: true} = Decisions.escalation_state(ctx.channel.id)
      assert MapSet.member?(scopes, m.id)

      {:ok, _} = Messages.post_user_message(ctx.channel.id, Users.local().id, "ok")
      assert %{count: 0, held?: false} = Decisions.escalation_state(ctx.channel.id)
    end
  end
end
