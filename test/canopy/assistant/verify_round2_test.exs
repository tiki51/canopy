defmodule Canopy.Assistant.VerifyRound2Test do
  # PA verify round 2: the §2 cases the round-2 fixes opened up. SEC-14, a
  # user message merged with a decision wake in either order; SEC-23, a secret
  # answer the user gave never reaches a later prompt or read.
  use Canopy.DataCase, async: false

  import Ecto.Query
  import Mox
  import Canopy.Fixtures
  import Canopy.MCPHelpers
  import Canopy.PlaybookHelpers

  alias Canopy.{Agents, Assistant, Channels, QuestionRequests, Repo, Runtime, Timeline}
  alias Canopy.Assistant.Screen
  alias Canopy.MCP.Tools
  alias Canopy.OpenCode.ClientMock, as: OC
  alias Canopy.Runtime.{ChannelServer, Router}

  setup :set_mox_global

  setup do
    repository = repository_fixture()
    stub_engine(self(), repository)
    stub(OC, :reply_question, fn _dir, _qid, _answers, _opts -> {:ok, true} end)
    stub(OC, :pending_questions, fn _dir, _opts -> {:ok, []} end)
    stub(OC, :pending_permissions, fn _dir, _opts -> {:ok, []} end)
    on_exit(&stop_channels/0)
    on_exit(fn -> Application.delete_env(:canopy, :turn_trigger_hook) end)

    {:ok, pa} = Agents.update(Assistant.agent(), %{engine: "opencode", model_id: nil})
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

    %{
      pa: pa,
      owner: owner,
      helper: helper,
      channel: channel,
      helper_session: session_fixture(%{channel: channel, agent_id: helper.id}),
      in_channel: session_fixture(%{channel: channel, agent_id: pa.id})
    }
  end

  describe "SEC-14: a user message merged with a decision wake" do
    setup ctx do
      {:ok, pid} = Runtime.ensure_channel(ctx.channel.id)
      %{pid: pid}
    end

    defp decide(ref), do: %{text: "decide #{ref}", trigger: "assistant", pa_refs: [ref]}

    defp wake(ctx, wake),
      do: GenServer.cast(ctx.pid, {:wake_counted, {:root, ctx.pa.id}, wake})

    defp complete(sid) do
      Phoenix.PubSub.broadcast(
        Canopy.PubSub,
        Canopy.OpenCode.EventStream.session_topic(sid),
        {:engine_event, %Canopy.Engine.Event{type: :agent_completed, session_id: sid, data: %{}}}
      )
    end

    defp info(ctx, sid) do
      %{session: session} = :sys.get_state(ctx.pid).turns[sid]
      ChannelServer.turn_info(ctx.pid, session.id)
    end

    defp busy!(ctx) do
      wake(ctx, decide("qr_first"))
      assert_receive {:prompted, sid, _body}, 2_000
      sid
    end

    test "decision wake first, then the user's message: still a decision turn that may reply",
         ctx do
      sid = busy!(ctx)

      wake(ctx, decide("qr_b"))
      wake(ctx, %{text: "the user asks: which port?", trigger: "user"})
      :sys.get_state(ctx.pid)
      complete(sid)

      assert_receive {:prompted, ^sid, body}, 2_000
      text = prompt_text(body)
      assert text =~ "decide qr_b"
      assert text =~ "the user asks: which port?"
      assert %{trigger: "assistant", pa_refs: ["qr_b"], pa_reply?: true} = info(ctx, sid)
      complete(sid)
    end

    test "two decision wakes and no user message never get to reply", ctx do
      sid = busy!(ctx)

      wake(ctx, decide("qr_b"))
      wake(ctx, decide("qr_c"))
      :sys.get_state(ctx.pid)
      complete(sid)

      assert_receive {:prompted, ^sid, _body}, 2_000
      assert %{trigger: "assistant", pa_reply?: false} = info(ctx, sid)
      complete(sid)
    end
  end

  describe "SEC-23: a secret answer the user gave" do
    defp secret_question!(ctx) do
      {:ok, q} =
        QuestionRequests.record(%{
          channel_id: ctx.channel.id,
          agent_session_id: ctx.helper_session.id,
          opencode_question_id: "que_" <> unique_suffix(),
          questions: [
            %{"header" => "Token", "question" => "API token?", "options" => [], "secret" => true}
          ],
          status: "pending"
        })

      q
    end

    test "never reaches the next decision prompt, the screen prompt or messages_read", ctx do
      q = secret_question!(ctx)

      assert {:ok, %{status: "answered"}} =
               Runtime.respond_question(ctx.channel.id, q.id, {:answered, [["s3cret-tok"]]})

      {:ok, next} =
        QuestionRequests.record(%{
          channel_id: ctx.channel.id,
          agent_session_id: ctx.helper_session.id,
          opencode_question_id: "que_" <> unique_suffix(),
          questions: [%{"header" => "Port", "question" => "Which port?", "options" => []}],
          status: "pending"
        })

      event =
        Repo.one!(
          from e in Timeline.Event,
            where: e.ref_id == ^next.id and e.event_type == "question_requested"
        )

      ctx_router = %{
        channel: %{name: ctx.channel.name, kind: "channel"},
        members: [ctx.owner.id, ctx.helper.id, ctx.pa.id],
        owner_agent_id: ctx.owner.id,
        user_name: "You",
        lookup: fn id -> Agents.get(id) end,
        thread_root: fn _ -> nil end,
        pa_mode: "safe",
        assistant_id: ctx.pa.id,
        pa_member?: true,
        pa_scope_answered: MapSet.new(),
        pa_escalations_since_user: 0
      }

      assert [{_, %{text: wake_text}}] = Router.wakeups(event, ctx_router)
      assert wake_text =~ "Which port?"
      refute wake_text =~ "s3cret-tok"

      screen =
        Screen.normalize(%{
          "screen" => "channel",
          "id" => ctx.channel.id,
          "path" => "/channels/#{ctx.channel.id}"
        })

      refute Screen.prompt(screen) =~ "s3cret-tok"

      Application.put_env(:canopy, :turn_trigger_hook, fn _, _ -> "assistant" end)
      assert {:ok, read} = call(Tools.MessagesRead, %{}, ctx.in_channel)
      refute read =~ "s3cret-tok"
    end
  end
end
