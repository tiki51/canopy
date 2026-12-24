defmodule Canopy.Assistant.VerifyRegressionsTest do
  # The four bugs the PA verify run found (T1–T4), one test each. Run them
  # on their own with `mix test --only pa_regression`.
  use Canopy.DataCase, async: false

  import Ecto.Query
  import Mox
  import Canopy.Fixtures
  import Canopy.MCPHelpers
  import Canopy.PlaybookHelpers

  alias Canopy.{Assistant, Channels, Messages, QuestionRequests, Repo, Timeline}
  alias Canopy.Assistant.{Decision, Decisions}
  alias Canopy.MCP.Tools
  alias Canopy.Playbooks.Runs
  alias Canopy.Runtime.Router

  @decision "A decision turn can only read and call canopy_assistant_decide."

  setup :set_mox_global

  setup do
    repository = repository_fixture()
    stub_engine(self(), repository)
    stub(Canopy.OpenCode.ClientMock, :pending_questions, fn _dir, _opts -> {:ok, []} end)
    stub(Canopy.OpenCode.ClientMock, :pending_permissions, fn _dir, _opts -> {:ok, []} end)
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

    %{
      pa: pa,
      owner: owner,
      helper: helper,
      channel: channel,
      helper_session: session_fixture(%{channel: channel, agent_id: helper.id}),
      in_channel: session_fixture(%{channel: channel, agent_id: pa.id})
    }
  end

  defp router_ctx(ctx) do
    %{
      channel: %{name: ctx.channel.name, kind: "channel"},
      members: [ctx.owner.id, ctx.helper.id, ctx.pa.id],
      owner_agent_id: ctx.owner.id,
      user_name: "You",
      lookup: fn id -> Canopy.Agents.get(id) end,
      thread_root: fn _ -> nil end,
      pa_mode: "safe",
      assistant_id: ctx.pa.id,
      pa_member?: true,
      pa_scope_answered: MapSet.new(),
      pa_escalations_since_user: 0
    }
  end

  # T1 (router.ex): the wake named only the header ("The ask: Port"), so in
  # Safe the PA decided without seeing what was asked.
  @tag :pa_regression
  test "T1: the decision prompt for a question carries the question text", ctx do
    {:ok, q} =
      QuestionRequests.record(%{
        channel_id: ctx.channel.id,
        agent_session_id: ctx.helper_session.id,
        opencode_question_id: "que_" <> unique_suffix(),
        questions: [
          %{
            "header" => "Port",
            "question" => "Which port should the server use?",
            "options" => []
          }
        ],
        status: "pending"
      })

    event =
      Repo.one!(
        from e in Timeline.Event,
          where: e.ref_id == ^q.id and e.event_type == "question_requested"
      )

    assert [{{:root, pa_id}, %{text: text, trigger: "assistant"}}] =
             Router.wakeups(event, router_ctx(ctx))

    assert pa_id == ctx.pa.id
    assert text =~ "Which port should the server use?"
  end

  # T2, SEC-05 (runs.ex fill_role/join_roster): the PA could be given a run
  # step, which then stalls because nobody can delegate to it.
  @tag :pa_regression
  test "T2: a run's roster can't name the PA (SEC-05)", ctx do
    playbook =
      playbook_fixture("pa-roster", [{"a", "A", "dev"}], "roles:\n  dev: #{ctx.owner.name}\n")

    result =
      Runs.start(%{
        playbook: playbook,
        channel: ctx.channel,
        coordinator: ctx.owner,
        started_by_agent_id: ctx.owner.id,
        brief: "x",
        assign: "dev=@#{ctx.pa.name}"
      })

    case result do
      {:error, reason} ->
        assert reason =~ ctx.pa.name

      {:ok, run, _} ->
        flunk("run started with roster #{inspect(run.roster)}: @#{ctx.pa.name} owns a step")
    end
  end

  # T3, SEC-13 (tool.ex pa_turn): a schedule, watch or lock wake got the
  # mention rules, so the PA could post in a normal channel.
  @tag :pa_regression
  test "T3: an unknown trigger gets the decision turn's rules (SEC-13)", ctx do
    for trigger <- ["scheduled", "watch", "lock", "delegation"] do
      Application.put_env(:canopy, :turn_trigger_hook, fn _, _ -> trigger end)

      assert {:error, @decision} = call(Tools.MessageSend, %{text: "hi"}, ctx.in_channel),
             trigger
    end
  end

  # T4, SEC-60 (decisions.ex held_count): nobody can post in an archived
  # channel, so a held escalation there kept the amber badge lit forever.
  @tag :pa_regression
  test "T4: a held escalation in an archived channel stops counting after 24 h (SEC-60)",
       ctx do
    {:ok, m} = Messages.post_agent_message(ctx.channel.id, ctx.helper.id, "@You which port?")
    assert m.mentions_user

    assert {:ok, _} =
             Decisions.decide(%{agent: ctx.pa, channel_id: ctx.channel.id}, %{
               "ref" => m.id,
               "decision" => "hold",
               "why" => "not settled"
             })

    before = Decisions.held_count()
    assert before >= 1
    {:ok, _} = Channels.archive(Channels.get!(ctx.channel.id))

    Repo.update_all(from(d in Decision, where: d.ref_id == ^m.id),
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -25 * 3600, :second)]
    )

    assert Decisions.held_count() == before - 1
  end
end
