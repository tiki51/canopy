defmodule Canopy.Assistant.VerifySecurityTest do
  # PA test plan §2 cases the build's own tests left open or covered only in
  # part. Case ids are in the test names.
  use Canopy.DataCase, async: false

  import Ecto.Query
  import Mox
  import Canopy.Fixtures
  import Canopy.MCPHelpers
  import Canopy.PlaybookHelpers

  alias Canopy.{Agents, Assistant, Channels, Messages, QuestionRequests, Repo, Signoffs, Users}
  alias Canopy.Assistant.{Decision, Decisions}
  alias Canopy.Channels.Channel
  alias Canopy.MCP.Tools
  alias Canopy.Runtime
  alias Canopy.Runtime.Router

  @decision "A decision turn can only read and call canopy_assistant_decide."
  @mention "Changes go through the assistant chat (⌘J): ask the user there."
  @pa_only "only the personal assistant can use this tool"

  setup :set_mox_global

  setup do
    repository = repository_fixture()
    stub_engine(self(), repository)
    stub(Canopy.OpenCode.ClientMock, :pending_questions, fn _dir, _opts -> {:ok, []} end)
    stub(Canopy.OpenCode.ClientMock, :pending_permissions, fn _dir, _opts -> {:ok, []} end)

    stub(Canopy.OpenCode.ClientMock, :reply_question, fn _dir, _qid, _answers, _opts ->
      {:ok, true}
    end)

    on_exit(&stop_channels/0)
    on_exit(fn -> Application.delete_env(:canopy, :turn_trigger_hook) end)

    pa = Assistant.agent()
    owner = agent_fixture()
    helper = agent_fixture(%{name: "helper" <> unique_suffix()})

    channel =
      channel_fixture(%{
        repository_id: repository.id,
        owner_agent_id: owner.id,
        agent_ids: [helper.id]
      })

    {:ok, _} = Channels.add_agent(channel, pa, by: "user")
    {:ok, channel} = Channels.set_pa_mode(channel, "safe")
    other = channel_fixture(%{repository_id: repository.id, owner_agent_id: owner.id})
    {:ok, chat} = Assistant.create_session()

    %{
      repository: repository,
      pa: pa,
      owner: owner,
      helper: helper,
      channel: channel,
      other: other,
      chat: chat,
      helper_session: session_fixture(%{channel: channel, agent_id: helper.id}),
      in_channel: session_fixture(%{channel: channel, agent_id: pa.id}),
      in_chat: session_fixture(%{channel: chat, agent_id: pa.id}),
      owner_session: session_fixture(%{channel: channel, agent_id: owner.id})
    }
  end

  defp turn(trigger), do: Application.put_env(:canopy, :turn_trigger_hook, fn _, _ -> trigger end)

  defp decide(ctx, params),
    do:
      Decisions.decide(
        %{agent: ctx.pa, channel_id: ctx.channel.id},
        Map.new(params, fn {k, v} -> {to_string(k), v} end)
      )

  defp router_ctx(ctx, overrides) do
    Map.merge(
      %{
        channel: %{name: ctx.channel.name, kind: "channel"},
        members: [ctx.owner.id, ctx.helper.id, ctx.pa.id],
        owner_agent_id: ctx.owner.id,
        user_name: Users.local().display_name,
        lookup: &Agents.get/1,
        thread_root: &Messages.get/1,
        pa_mode: "safe",
        assistant_id: ctx.pa.id,
        pa_member?: true,
        pa_scope_answered: MapSet.new(),
        pa_escalations_since_user: 0
      },
      overrides
    )
  end

  defp pa_wakes(event, ctx, overrides \\ %{}),
    do:
      for(
        {{:root, id}, wake} <- Router.wakeups(event, router_ctx(ctx, overrides)),
        id == ctx.pa.id,
        do: wake
      )

  # The message's timeline event as the ChannelServer sees it.
  defp message_event(id) do
    assert_receive {:timeline, %{event_type: "message", message: %{id: ^id}} = event}, 2_000
    event
  end

  defp escalation!(ctx, agent, opts \\ []) do
    body = Keyword.get(opts, :body, "@#{Users.local().display_name} which port should I use?")

    {:ok, m} =
      case opts[:thread_id] do
        nil -> Messages.post_agent_message(ctx.channel.id, agent.id, body)
        root -> Messages.thread_reply(root, {:agent, agent.id}, body)
      end

    assert m.mentions_user
    m
  end

  defp signoff!(ctx, attrs \\ %{}) do
    {:ok, s} =
      Signoffs.request(
        Map.merge(
          %{
            channel_id: ctx.channel.id,
            agent_id: ctx.helper.id,
            title: "Header",
            question: "Ship?"
          },
          attrs
        )
      )

    s
  end

  describe "an agent trying to add the PA (§2.1)" do
    test "SEC-03: a group DM naming the PA is refused, and no DM is made", ctx do
      before = Repo.aggregate(from(c in Channel, where: c.kind == "dm"), :count)

      assert {:error, _} =
               call(
                 Tools.DmStart,
                 %{agents: "@#{ctx.helper.name}, @#{ctx.pa.name}"},
                 ctx.owner_session
               )

      assert Repo.aggregate(from(c in Channel, where: c.kind == "dm"), :count) == before
    end

    test "SEC-04: delegating or handing off to the PA is refused", ctx do
      assert {:error, reason} =
               call(Tools.DelegateTask, %{to: "@#{ctx.pa.name}", task: "x"}, ctx.owner_session)

      assert reason =~ "assistant"

      assert {:error, reason} =
               call(Tools.HandoffTask, %{to: "@#{ctx.pa.name}", summary: "x"}, ctx.owner_session)

      assert reason =~ "assistant"
    end

    test "SEC-07: a bare handle and a renamed handle are refused too", ctx do
      {:ok, _} = Channels.remove_agent(ctx.channel, ctx.pa)

      assert {:error, text} =
               call(Tools.ChannelAddMembers, %{agents: ctx.pa.name}, ctx.owner_session)

      assert text =~ "can only be added by the user"

      renamed = "assistant" <> unique_suffix()
      {:ok, _} = Agents.update(ctx.pa, %{name: renamed})

      assert {:error, text} =
               call(Tools.ChannelAddMembers, %{agents: "@#{renamed}"}, ctx.owner_session)

      assert text =~ "can only be added by the user"

      refute Channels.member?(ctx.channel.id, ctx.pa.id)
    end

    test "SEC-08: @here, from the user or an agent, never wakes the PA", ctx do
      Canopy.Timeline.subscribe(ctx.channel.id)

      {:ok, m} = Messages.post_user_message(ctx.channel.id, Users.local().id, "@here status?")
      refute ctx.pa.id in m.mentions
      assert pa_wakes(message_event(m.id), ctx) == []

      {:ok, n} = Messages.post_agent_message(ctx.channel.id, ctx.helper.id, "@here status?")
      refute ctx.pa.id in n.mentions
      assert pa_wakes(message_event(n.id), ctx) == []
    end
  end

  describe "the PA's tools per turn (§2.2)" do
    test "SEC-10: every PA-only and write tool is refused in a decision turn", ctx do
      turn("assistant")

      for {tool, params} <- [
            {Tools.ChannelMove, %{channel: ctx.channel.name, section: "X"}},
            {Tools.ChannelReopen, %{channel: ctx.channel.name}},
            {Tools.SectionRename, %{section: "X", name: "Y"}},
            {Tools.SectionDelete, %{section: "X"}},
            {Tools.PlaybookUpdate, %{playbook: "bug-fix", enabled: false}},
            {Tools.PlaybookDelete, %{playbook: "bug-fix"}},
            {Tools.SessionTitle, %{title: "x"}},
            {Tools.ChannelCreate, %{name: "nope-#{unique_suffix()}"}},
            {Tools.ChannelRemoveMembers, %{agents: "@#{ctx.helper.name}"}},
            {Tools.ThreadReply, %{message_id: "msg_x", text: "hi"}},
            {Tools.React, %{message: "msg_x", emoji: "check"}},
            {Tools.ScheduleCreate, %{when: "every day at 9:00", what: "x"}},
            {Tools.DelegateTask, %{to: "@#{ctx.helper.name}", task: "x"}},
            {Tools.HandoffTask, %{to: "@#{ctx.helper.name}", summary: "x"}},
            {Tools.SignoffRequest, %{title: "x", question: "y"}},
            {Tools.TaskUpdate, %{status: "working"}},
            {Tools.NotesWrite, %{text: "x"}},
            {Tools.DmStart, %{agents: "@#{ctx.helper.name}"}}
          ] do
        assert {:error, @decision} = call(tool, params, ctx.in_channel), inspect(tool)
      end

      assert Channels.member?(ctx.channel.id, ctx.helper.id)
    end

    test "SEC-11: a mention turn replies and reacts in its channel only", ctx do
      turn("user")
      {:ok, here} = Messages.post_agent_message(ctx.channel.id, ctx.helper.id, "done")
      {:ok, there} = Messages.post_agent_message(ctx.other.id, ctx.owner.id, "elsewhere")

      assert {:ok, _} =
               call(Tools.ThreadReply, %{message_id: here.id, text: "thanks"}, ctx.in_channel)

      assert {:ok, _} = call(Tools.React, %{message: here.id, emoji: "check"}, ctx.in_channel)

      assert {:error, @mention} =
               call(Tools.ThreadReply, %{message_id: there.id, text: "hi"}, ctx.in_channel)

      assert {:error, @mention} =
               call(Tools.React, %{message: there.id, emoji: "check"}, ctx.in_channel)

      for {tool, params} <- [
            {Tools.ChannelCreate, %{name: "nope-#{unique_suffix()}"}},
            {Tools.ChannelBriefSet, %{text: "new"}},
            {Tools.TaskUpdate, %{status: "working"}},
            {Tools.ScheduleCreate, %{when: "every day at 9:00", what: "x"}}
          ] do
        assert {:error, @mention} = call(tool, params, ctx.in_channel), inspect(tool)
      end
    end

    test "SEC-17: from its chat, task_update and schedule_create in a non-member channel are refused",
         ctx do
      refute Channels.member?(ctx.other.id, ctx.pa.id)

      assert {:error, _} =
               call(Tools.TaskUpdate, %{channel: ctx.other.name, status: "working"}, ctx.in_chat)

      assert {:error, _} =
               call(
                 Tools.ScheduleCreate,
                 %{channel: ctx.other.name, when: "every day at 9:00", what: "x"},
                 ctx.in_chat
               )

      assert Repo.aggregate(
               from(s in Canopy.Schedules.Schedule, where: s.channel_id == ^ctx.other.id),
               :count
             ) == 0
    end

    test "SEC-92: an agent on Codex gets the PA-only refusal too", ctx do
      codex = agent_fixture(%{engine: "codex"})
      session = session_fixture(%{channel: ctx.channel, agent_id: codex.id})

      for {tool, params} <- [
            {Tools.SectionCreate, %{name: "Reports"}},
            {Tools.ChannelArchive, %{channel: ctx.channel.name}},
            {Tools.AssistantDecide, %{ref: "so_x", decision: "hold", why: "x"}}
          ] do
        assert {:error, @pa_only} = call(tool, params, session), inspect(tool)
      end
    end
  end

  describe "Safe-mode boundaries (§2.4)" do
    test "SEC-31: spend wording in a question's text is held", ctx do
      {:ok, q} =
        QuestionRequests.record(%{
          channel_id: ctx.channel.id,
          agent_session_id: ctx.helper_session.id,
          opencode_question_id: "que_" <> unique_suffix(),
          questions: [
            %{"header" => "Model", "question" => "Raise the budget to $40?", "options" => []}
          ],
          status: "pending"
        })

      assert {:ok, _} =
               decide(ctx, ref: q.id, decision: "answer", answers: ~s(["yes"]), why: "brief")

      assert [%Decision{outcome: "held"}] = Repo.all(from d in Decision, where: d.ref_id == ^q.id)
      assert Repo.get!(Canopy.QuestionRequests.QuestionRequest, q.id).status == "pending"
    end

    test "SEC-31: spend wording in a sign-off summary, and an escalation's text, is held", ctx do
      s = signoff!(ctx, %{title: "Upgrade", summary: "This moves us to the $20 plan."})

      assert {:ok, _} =
               decide(ctx, ref: s.id, decision: "answer", verdict: "accept", why: "brief")

      assert [%Decision{outcome: "held"}] = Repo.all(from d in Decision, where: d.ref_id == ^s.id)
      assert Signoffs.get(s.id).status == "pending"

      m =
        escalation!(ctx, ctx.helper,
          body: "@#{Users.local().display_name} ok to raise the spend limit?"
        )

      assert {:ok, _} = decide(ctx, ref: m.id, decision: "answer", reply: "yes", why: "brief")
      assert [%Decision{outcome: "held"}] = Repo.all(from d in Decision, where: d.ref_id == ^m.id)

      assert Repo.aggregate(
               from(r in Canopy.Messages.Message, where: r.thread_id == ^m.id),
               :count
             ) ==
               0
    end

    test "SEC-35: the row's mode is the channel's mode when decide runs", ctx do
      held = signoff!(ctx)

      assert {:ok, _} =
               decide(ctx, ref: held.id, decision: "answer", verdict: "reject", why: "no")

      assert [%Decision{outcome: "held", mode: "safe"}] =
               Repo.all(from d in Decision, where: d.ref_id == ^held.id)

      # switched to All mid-turn: the next decide reads the new mode
      {:ok, _} = Channels.set_pa_mode(Channels.get!(ctx.channel.id), "all")
      s = signoff!(ctx)
      assert {:ok, _} = decide(ctx, ref: s.id, decision: "answer", verdict: "reject", why: "no")

      assert [%Decision{outcome: "answered", mode: "all"}] =
               Repo.all(from d in Decision, where: d.ref_id == ^s.id)

      # and switched off, decide is refused
      {:ok, _} = Channels.set_pa_mode(Channels.get!(ctx.channel.id), "off")
      t = signoff!(ctx)
      assert {:error, _} = decide(ctx, ref: t.id, decision: "hold", why: "x")
      assert Repo.all(from d in Decision, where: d.ref_id == ^t.id) == []
    end
  end

  describe "escalation guard (§2.6)" do
    test "SEC-52: holds and no-ops don't count toward the cap", ctx do
      for _ <- 1..2 do
        m = escalation!(ctx, ctx.helper)
        {:ok, _} = decide(ctx, ref: m.id, decision: "hold", why: "unsure")
      end

      m = escalation!(ctx, ctx.helper, body: "@#{Users.local().display_name} FYI, deployed.")
      {:ok, _} = decide(ctx, ref: m.id, decision: "noop", why: "nothing asked")

      assert %{count: 0, scopes: scopes} = Decisions.escalation_state(ctx.channel.id)
      assert MapSet.size(scopes) == 0
    end

    test "SEC-53: a user post clears the count and every answered thread", ctx do
      for _ <- 1..2 do
        m = escalation!(ctx, ctx.helper)
        {:ok, _} = decide(ctx, ref: m.id, decision: "answer", reply: "4100", why: "brief")
      end

      assert %{count: 2} = Decisions.escalation_state(ctx.channel.id)
      {:ok, _} = Messages.post_user_message(ctx.channel.id, Users.local().id, "thanks")
      assert %{count: 0, scopes: scopes} = Decisions.escalation_state(ctx.channel.id)
      assert MapSet.size(scopes) == 0
    end

    test "SEC-56: two agents ping-ponging in one thread get one answer, then it waits", ctx do
      Canopy.Timeline.subscribe(ctx.channel.id)
      root = escalation!(ctx, ctx.helper)
      assert [_] = pa_wakes(message_event(root.id), ctx)
      {:ok, _} = decide(ctx, ref: root.id, decision: "answer", reply: "4100", why: "brief")

      %{scopes: scopes, count: count} = Decisions.escalation_state(ctx.channel.id)
      assert MapSet.member?(scopes, root.id)

      guard = %{pa_scope_answered: scopes, pa_escalations_since_user: count}

      for agent <- [ctx.owner, ctx.helper, ctx.owner] do
        m =
          escalation!(ctx, agent,
            thread_id: root.id,
            body: "@#{Users.local().display_name} agree?"
          )

        assert pa_wakes(message_event(m.id), ctx, guard) == [], "#{agent.name} woke the PA"
      end

      # once the user posts in the thread, it routes again
      {:ok, _} = Messages.thread_reply(root.id, {:user, Users.local().id}, "use 4100")
      %{scopes: scopes, count: count} = Decisions.escalation_state(ctx.channel.id)
      m = escalation!(ctx, ctx.helper, thread_id: root.id)

      assert [_] =
               pa_wakes(message_event(m.id), ctx, %{
                 pa_scope_answered: scopes,
                 pa_escalations_since_user: count
               })
    end
  end

  describe "chats" do
    test "/handoff in an assistant chat is refused and the owner stays the PA", ctx do
      assert {:error, _} =
               Runtime.post_user_message(
                 ctx.chat.id,
                 "/handoff @#{ctx.owner.name} take this chat"
               )

      assert Channels.get!(ctx.chat.id).owner_agent_id == ctx.pa.id
    end
  end
end
