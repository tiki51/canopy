defmodule Canopy.Runtime.ChannelServerAssistantTest do
  # The personal assistant's turns in a channel server: merged decision
  # wakes and the bubble's working ring.
  use Canopy.DataCase, async: false

  import Mox
  import Canopy.Fixtures
  import Canopy.PlaybookHelpers

  alias Canopy.{Agents, Assistant, Channels, Runtime}
  alias Canopy.Assistant.Working
  alias Canopy.Runtime.ChannelServer

  setup :set_mox_global

  setup do
    repository = repository_fixture()
    stub_engine(self(), repository)
    on_exit(&stop_channels/0)

    {:ok, pa} = Agents.update(Assistant.agent(), %{engine: "opencode", model_id: nil})
    owner = agent_fixture()
    channel = channel_fixture(%{repository_id: repository.id, owner_agent_id: owner.id})
    {:ok, _} = Channels.add_agent(channel, pa, by: "user")
    {:ok, pid} = Runtime.ensure_channel(channel.id)

    %{pa: pa, channel: channel, pid: pid}
  end

  defp decide(ref), do: %{text: "decide #{ref}", trigger: "assistant", pa_refs: [ref]}

  defp wake(ctx, wake), do: GenServer.cast(ctx.pid, {:wake_counted, {:root, ctx.pa.id}, wake})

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

  # the first decision turn, so later wakes wait behind it and merge
  defp busy!(ctx) do
    wake(ctx, decide("qr_first"))
    assert_receive {:prompted, sid, _body}, 2_000
    sid
  end

  test "decision wakes that merge keep every ask and run as one decision turn (T5)", ctx do
    sid = busy!(ctx)
    assert %{trigger: "assistant", pa_refs: ["qr_first"], pa_reply?: false} = info(ctx, sid)

    wake(ctx, decide("qr_b"))
    wake(ctx, decide("so_c"))
    :sys.get_state(ctx.pid)
    complete(sid)

    assert_receive {:prompted, ^sid, body}, 2_000
    text = prompt_text(body)
    assert text =~ "decide qr_b"
    assert text =~ "decide so_c"
    assert %{trigger: "assistant", pa_refs: ["qr_b", "so_c"], pa_reply?: false} = info(ctx, sid)
    complete(sid)
  end

  test "the user's own message merged in keeps its text and may be replied to (T5)", ctx do
    sid = busy!(ctx)

    wake(ctx, %{text: "the user asks: which port?", trigger: "user"})
    wake(ctx, decide("qr_b"))
    :sys.get_state(ctx.pid)
    complete(sid)

    assert_receive {:prompted, ^sid, body}, 2_000
    text = prompt_text(body)
    assert text =~ "the user asks: which port?"
    assert text =~ "decide qr_b"
    assert text =~ "This turn also answers the user's own message"
    assert %{trigger: "assistant", pa_refs: ["qr_b"], pa_reply?: true} = info(ctx, sid)
    complete(sid)
  end

  test "a turn no decision wake started may decide nothing", ctx do
    wake(ctx, %{text: "the daily check", trigger: "scheduled"})
    assert_receive {:prompted, sid, _body}, 2_000
    assert %{trigger: "scheduled", pa_refs: [], pa_reply?: false} = info(ctx, sid)
    complete(sid)
  end

  test "an aborted turn whose agent left the channel still clears the ring", ctx do
    sid = busy!(ctx)
    :sys.get_state(ctx.pid)
    assert Working.working?(ctx.channel.id)

    :sys.replace_state(ctx.pid, &%{&1 | index: Map.delete(&1.index, sid)})
    stub(Canopy.OpenCode.ClientMock, :abort, fn _dir, _sid, _opts -> {:ok, true} end)
    assert {:ok, %{aborted: 1}} = ChannelServer.stop_all(ctx.pid)
    refute Working.working?(ctx.channel.id)
  end

  test "the working ring stays while another of the assistant's turns runs (R6)", ctx do
    sid = busy!(ctx)
    # the prompt goes out before the turn is recorded
    :sys.get_state(ctx.pid)
    assert Working.working?(ctx.channel.id)

    # a second turn of the assistant's (a thread's, say) still running
    :sys.replace_state(ctx.pid, fn state ->
      %{state | turns: Map.put(state.turns, "ses_other", state.turns[sid])}
    end)

    complete(sid)
    :sys.get_state(ctx.pid)
    assert Working.working?(ctx.channel.id)

    :sys.replace_state(ctx.pid, fn state ->
      %{state | turns: Map.delete(state.turns, "ses_other")}
    end)

    wake(ctx, decide("qr_next"))
    assert_receive {:prompted, ^sid, _body}, 2_000
    complete(sid)
    :sys.get_state(ctx.pid)
    refute Working.working?(ctx.channel.id)
  end
end
