defmodule Canopy.Assistant.RunsTest do
  # The personal assistant and playbook runs: starting one, Safe's final
  # sign-off rule, the chatter brake on its approvals, and the roster.
  use Canopy.DataCase, async: false

  import Ecto.Query
  import Mox
  import Canopy.Fixtures
  import Canopy.PlaybookHelpers

  alias Canopy.{Assistant, Channels, Repo, Runtime, Signoffs, Timeline}
  alias Canopy.Assistant.{Confirmations, Decision, Decisions}
  alias Canopy.Playbooks.{Run, Runs, Step}

  setup :set_mox_global

  setup do
    repository = repository_fixture()
    stub_engine(self(), repository)
    on_exit(&stop_channels/0)

    owner = agent_fixture()
    dev = agent_fixture(%{name: "dev-" <> unique_suffix()})

    channel =
      channel_fixture(%{
        repository_id: repository.id,
        owner_agent_id: owner.id,
        agent_ids: [dev.id]
      })

    pa = Assistant.agent()
    {:ok, channel} = Channels.set_pa_mode(channel, "safe")
    Timeline.subscribe(channel.id)

    %{repository: repository, owner: owner, dev: dev, channel: channel, pa: pa}
  end

  defp playbook!(ctx, steps),
    do: playbook_fixture("pa-run-" <> unique_suffix(), steps, "roles:\n  dev: #{ctx.dev.name}\n")

  # A run in the channel, coordinated by the owner, held at its approval step
  # `gate`; `next:` is where approving it leads (`approval_next`).
  defp awaiting!(ctx, steps, gate, opts \\ []) do
    {:ok, run, false} =
      Runs.start(%{
        playbook: playbook!(ctx, steps),
        channel: ctx.channel,
        coordinator: ctx.owner,
        started_by_agent_id: ctx.owner.id,
        brief: "the brief"
      })

    me = {:agent, ctx.owner.id}
    {:ok, run, {:step, ^gate}} = Runs.advance(run, me, result: "fixed")

    {:ok, run, :awaiting_approval} =
      Runs.advance(run, me, Keyword.merge([result: "ready"], Keyword.take(opts, [:next])))

    {run, Signoffs.pending_for_run(run.id)}
  end

  defp decide(ctx, params),
    do:
      Decisions.decide(
        %{agent: ctx.pa, channel_id: ctx.channel.id},
        Map.new(params, fn {k, v} -> {to_string(k), v} end)
      )

  defp accept(ctx, card),
    do: decide(ctx, ref: card.id, decision: "answer", verdict: "accept", why: "brief")

  defp outcome(card),
    do: Repo.one!(from d in Decision, where: d.ref_id == ^card.id, select: d.outcome)

  @gated [
    {"fix", "Fix", "dev"},
    {"sign", "Sign-off", "coordinator", "approval: user"},
    {"wrap", "Wrap up", "coordinator"}
  ]

  @last [{"fix", "Fix", "dev"}, {"sign", "Sign-off", "coordinator", "approval: user"}]

  describe "starting a run" do
    test "from a confirm card, in an existing channel, wakes the coordinator", ctx do
      {:ok, chat} = Assistant.create_session()
      playbook = playbook!(ctx, @gated)
      owner_name = ctx.owner.name

      {:ok, _} =
        Confirmations.request(%{channel: chat}, %{
          action: "playbook_start",
          args: %{
            "playbook_id" => playbook.id,
            "channel_id" => ctx.channel.id,
            "coordinator_id" => ctx.owner.id,
            "brief" => "fix the header"
          },
          title: "Start #{playbook.name} in ##{ctx.channel.name}?",
          body: "Coordinated by @#{owner_name}.",
          confirm_label: "Start",
          href: "/channels/#{ctx.channel.id}"
        })

      [card] = Confirmations.pending(chat.id)
      assert {:ok, %{status: "confirmed"}} = Confirmations.confirm(card.id)

      assert %Run{started_by_agent_id: pa_id} = Runs.active_for_channel(ctx.channel.id)
      assert pa_id == ctx.pa.id

      assert_receive {:prompted, _sid, body}, 2_000
      assert prompt_text(body) =~ playbook.name

      # the assistant's start is an agent wake: it doesn't reset the budget
      assert {:ok, pid} = Runtime.ensure_channel(ctx.channel.id)
      assert :sys.get_state(pid).chatter == 1
    end

    test "the coordinator starting its own run here isn't woken", ctx do
      {:ok, _run, false} =
        Runs.start(%{
          playbook: playbook!(ctx, @gated),
          channel: ctx.channel,
          coordinator: ctx.owner,
          started_by_agent_id: ctx.owner.id,
          brief: "x"
        })

      refute_receive {:prompted, _, _}, 200
    end
  end

  describe "the roster (SEC-05)" do
    test "assign can't name the assistant", ctx do
      assert {:error, reason} =
               Runs.start(%{
                 playbook: playbook!(ctx, @gated),
                 channel: ctx.channel,
                 coordinator: ctx.owner,
                 started_by_agent_id: ctx.owner.id,
                 brief: "x",
                 assign: "dev=@#{ctx.pa.name}"
               })

      assert reason =~ "@#{ctx.pa.name} is the personal assistant"
      assert Runs.active_for_channel(ctx.channel.id) == nil
    end

    test "nor a playbook's default, nor the coordinator", ctx do
      playbook =
        playbook_fixture("pa-def-" <> unique_suffix(), @gated, "roles:\n  dev: #{ctx.pa.name}\n")

      assert {:error, reason} =
               Runs.start(%{
                 playbook: playbook,
                 channel: ctx.channel,
                 coordinator: ctx.owner,
                 started_by_agent_id: ctx.owner.id,
                 brief: "x"
               })

      assert reason =~ "personal assistant"

      assert {:error, reason} =
               Runs.start(%{
                 playbook: playbook!(ctx, @gated),
                 channel: ctx.channel,
                 coordinator: ctx.pa,
                 brief: "x"
               })

      assert reason =~ "the coordinator can't be @#{ctx.pa.name}"
    end
  end

  describe "next_step/2 and final_step?/2" do
    defp run_of(steps) do
      %Run{
        steps:
          steps
          |> Enum.with_index(1)
          |> Enum.map(fn {{id, next}, i} ->
            %Step{step_id: id, position: i, approval_next: next}
          end)
      }
    end

    defp at(run, id), do: Enum.find(run.steps, &(&1.step_id == id))

    test "the following position, the step asked for, or nil at the end" do
      run = run_of([{"a", nil}, {"b", nil}, {"c", nil}])
      assert %Step{step_id: "b"} = Runs.next_step(run, at(run, "a"))
      assert Runs.next_step(run, at(run, "c")) == nil
      refute Runs.final_step?(run, at(run, "b"))
      assert Runs.final_step?(run, at(run, "c"))
    end

    test "approval_next wins, back or forward, even from the last position" do
      run = run_of([{"a", nil}, {"b", "d"}, {"c", nil}, {"d", "a"}])
      assert %Step{step_id: "d"} = Runs.next_step(run, at(run, "b"))
      assert %Step{step_id: "a"} = Runs.next_step(run, at(run, "d"))
      refute Runs.final_step?(run, at(run, "d"))
    end
  end

  describe "Safe and a run's sign-off" do
    test "a middle step is answered", ctx do
      {_run, card} = awaiting!(ctx, @gated, "sign")
      assert {:ok, text} = accept(ctx, card)
      assert text =~ "Answered for the user"
      assert outcome(card) == "answered"
      assert Runs.get!(card.run_id).current_step == "wrap"
    end

    test "the last step by position is held", ctx do
      {_run, card} = awaiting!(ctx, @last, "sign")
      assert {:ok, text} = accept(ctx, card)
      assert text =~ "Safe leaves a run's final sign-off to you"
      assert outcome(card) == "held"
      assert Signoffs.get(card.id).status == "pending"
    end

    test "the last step whose approval leads back isn't final, so it's answered", ctx do
      # advance never holds on a backward next, so set where approving leads
      {run, card} = awaiting!(ctx, @last, "sign")
      sign = Enum.find(run.steps, &(&1.step_id == "sign"))
      {:ok, _} = sign |> Ecto.Changeset.change(approval_next: "fix") |> Repo.update()

      assert {:ok, _} = accept(ctx, card)
      assert outcome(card) == "answered"
      assert Runs.get!(run.id).current_step == "fix"
    end

    test "a middle step whose approval jumps to the end isn't final either", ctx do
      steps = @gated ++ [{"notes", "Notes", "coordinator"}]
      {_run, card} = awaiting!(ctx, steps, "sign", next: "notes")
      assert {:ok, _} = accept(ctx, card)
      assert outcome(card) == "answered"
    end

    test "All answers a final sign-off", ctx do
      {:ok, _} = Channels.set_pa_mode(ctx.channel, "all")
      {_run, card} = awaiting!(ctx, @last, "sign")
      assert {:ok, _} = accept(ctx, card)
      assert outcome(card) == "answered"
      assert Runs.get!(card.run_id).status == "completed"
    end
  end

  describe "the chatter brake" do
    setup do
      {:ok, _} =
        Canopy.Settings.update(%{serialize_turns: false, chatter_pause: true, chatter_limit: 2})

      :ok
    end

    defp one_short!(ctx) do
      {:ok, pid} = Runtime.ensure_channel(ctx.channel.id)
      :sys.replace_state(pid, &%{&1 | chatter: 1})
      pid
    end

    test "the assistant's approval wakes the coordinator, counted: the next wake is held",
         ctx do
      {_run, card} = awaiting!(ctx, @gated, "sign")
      pid = one_short!(ctx)

      assert {:ok, _} = accept(ctx, card)
      assert_receive {:prompted, sid, body}, 2_000
      assert prompt_text(body) =~ "approved"
      assert :sys.get_state(pid).chatter == 2

      Phoenix.PubSub.broadcast(
        Canopy.PubSub,
        Canopy.OpenCode.EventStream.session_topic(sid),
        {:engine_event, %Canopy.Engine.Event{type: :agent_completed, session_id: sid, data: %{}}}
      )

      :sys.get_state(pid)

      {:ok, _} =
        Canopy.Messages.post_agent_message(ctx.channel.id, ctx.owner.id, "@#{ctx.dev.name} go")

      assert_receive {:chatter, :paused}, 2_000
    end

    test "the user's approval still resets it", ctx do
      {run, _card} = awaiting!(ctx, @gated, "sign")
      pid = one_short!(ctx)

      assert {:ok, _run, {:step, "wrap"}} = Runs.approve(run)
      assert_receive {:prompted, _sid, _body}, 2_000
      assert :sys.get_state(pid).chatter <= 1
      refute :sys.get_state(pid).paused
    end
  end
end
