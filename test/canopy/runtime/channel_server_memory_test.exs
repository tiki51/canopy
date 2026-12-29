defmodule Canopy.Runtime.ChannelServerMemoryTest do
  @moduledoc """
  Memory in prompts: the blocks in the system text are rendered once per
  session and stay byte-identical while notes change (so the prompt cache
  holds); what others wrote meanwhile rides in the next wake, once.
  """
  use Canopy.DataCase, async: false

  import Mox

  alias Canopy.{AgentSessions, Fixtures, Runtime, Timeline, Vault}
  alias Canopy.Engine.Event
  alias Canopy.OpenCode.ClientMock, as: OC
  alias Canopy.OpenCode.EventStream

  setup :set_mox_global
  setup :verify_on_exit!
  setup :vault

  setup %{vault_dir: dir} do
    scenario = Fixtures.scenario()
    Timeline.subscribe(scenario.channel.id)
    stub(OC, :mcp_status, fn _dir, _opts -> {:ok, %{"canopy" => %{"status" => "connected"}}} end)
    Canopy.MCP.mark_registered(scenario.repository.id)
    test_pid = self()

    stub(OC, :prompt_async, fn _dir, sid, body, _opts ->
      send(test_pid, {:prompted, sid, body})
      {:ok, ""}
    end)

    {:ok, pid} = Runtime.ensure_channel(scenario.channel.id, start_stream: false)
    # the channel server reads this test's vault
    Canopy.Vault.Location.own(dir, pid)

    on_exit(fn ->
      Canopy.Vault.Location.disown(pid)
      Runtime.stop_channel(scenario.channel.id)
    end)

    Map.put(scenario, :pid, pid)
  end

  defp turn(ctx, text) do
    sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, text)
    assert_receive {:prompted, ^sid, body}, 2_000

    Phoenix.PubSub.broadcast(
      Canopy.PubSub,
      EventStream.session_topic(sid),
      {:engine_event,
       %Event{type: :agent_completed, session_id: sid, data: %{}, raw_type: "test"}}
    )

    assert_receive {:timeline, %{event_type: "agent_turn_completed"}}, 2_000
    body
  end

  defp wake_text(%{parts: [%{text: text} | _]}), do: text

  test "the system text is byte-identical across note writes; changes ride in the wake once",
       ctx do
    _ =
      note_fixture(%{
        scope: {:agent, ctx.agent.id},
        slug: "steven-prefs",
        body: "Short questions.",
        pinned: true
      })

    first = turn(ctx, "first")
    assert first.system =~ "Your memory (mine), as of this session's start: 1 note."
    assert first.system =~ "[[steven-prefs]]"
    refute wake_text(first) =~ "Notes new or changed"

    # a create, a description change, a pin, and a link that changes another
    # note's link count
    _ = note_fixture(%{slug: "test-lock", description: "One e2e run at a time"})

    _ =
      note_fixture(%{
        scope: {:repo, ctx.repository.id},
        slug: "ports",
        body: "See [[team/test-lock]]."
      })

    {:ok, %{note: pref}} = Vault.get({:agent, ctx.agent.id}, "steven-prefs")

    {:ok, _} =
      Vault.write({:agent, ctx.agent.id}, "steven-prefs", %{description: "Few, direct"},
        mode: :replace,
        base_rev: pref.rev
      )

    second = turn(ctx, "second")
    assert second.system == first.system
    text = wake_text(second)
    assert text =~ "Notes new or changed since your last turn"
    assert text =~ "[[test-lock]] (team) One e2e run at a time · by the user"
    assert text =~ "(mine, pinned, changed)"
    # before the closing time line
    assert text =~ ~r/Notes new or changed.*\nThe time now is/s

    third = turn(ctx, "third")
    assert third.system == first.system
    refute wake_text(third) =~ "Notes new or changed"
  end

  test "a compaction or a new engine session renders the blocks afresh", ctx do
    first = turn(ctx, "first")
    assert first.system =~ "Your memory (mine) is empty so far."
    _ = note_fixture(%{scope: {:agent, ctx.agent.id}, slug: "fresh"})

    session = AgentSessions.get!(ctx.session.id)
    AgentSessions.clear_memory_prompt(session)
    # the server's copy is what a compaction clears
    :sys.replace_state(ctx.pid, fn state ->
      %{state | sessions: Map.update!(state.sessions, ctx.agent.id, &%{&1 | memory_prompt: nil})}
    end)

    second = turn(ctx, "second")
    assert second.system =~ "[[fresh]]"
  end

  test "turning the vault off and on again drops the stored blocks, so the next turn renders them",
       ctx do
    first = turn(ctx, "first")
    assert first.system =~ "Your memory (mine) is empty so far."
    _ = note_fixture(%{scope: {:agent, ctx.agent.id}, slug: "while-on"})

    {:ok, _} = Vault.set_enabled(false)
    {:ok, _} = Vault.set_enabled(true)
    _ = :sys.get_state(ctx.pid)
    assert %{memory_prompt: nil, memory_seen_at: nil} = AgentSessions.get!(ctx.session.id)

    second = turn(ctx, "second")
    assert second.system =~ "[[while-on]]"
  end
end
