defmodule Canopy.Runtime.ChannelServerCheckInClaudeTest do
  @moduledoc """
  The Check in button with an owner on Claude Code (the fake CLI): a status
  that lands, and a check-in on an owner whose engine hits its usage limit,
  which carries on on the fallback (OpenCode, a Mox double).
  """
  use Canopy.DataCase, async: false

  import Mox

  alias Canopy.{Fixtures, Runtime, Timeline}
  alias Canopy.Engine.Event
  alias Canopy.OpenCode.ClientMock, as: OC
  alias Canopy.OpenCode.EventStream

  @fake Path.expand("../../support/fake_claude.sh", __DIR__)
  @fixtures Path.expand("../../support/claude_code_fixtures", __DIR__)
  @fallback "opencode:opencode/gpt-5-nano"

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    previous = Application.get_env(:canopy, :claude_code)
    on_exit(fn -> Application.put_env(:canopy, :claude_code, previous) end)
    stub(OC, :mcp_status, fn _dir, _opts -> {:ok, %{"canopy" => %{"status" => "connected"}}} end)

    owner =
      Fixtures.agent_fixture(%{
        name: "lead" <> Fixtures.unique_suffix(),
        engine: "claude_code",
        model_id: "opus",
        fallback: @fallback
      })

    repository = Fixtures.repository_fixture()
    channel = Fixtures.channel_fixture(%{repository_id: repository.id, owner_agent_id: owner.id})
    Canopy.MCP.mark_registered(repository.id)
    Timeline.subscribe(channel.id)
    ctx = %{owner: owner, repository: repository, channel: channel, previous: previous}
    claude_script(ctx, "check_in.jsonl")
    {:ok, pid} = Runtime.ensure_channel(channel.id, start_stream: false)
    on_exit(fn -> Runtime.stop_channel(channel.id) end)
    Map.put(ctx, :pid, pid)
  end

  defp claude_script(ctx, name) do
    Application.put_env(:canopy, :claude_code,
      default_config_dir: ctx.previous[:default_config_dir],
      binary: @fake,
      env: [{"FAKE_CLAUDE_SCRIPT", Path.join(@fixtures, name)}]
    )
  end

  defp stub_prompts(test_pid) do
    stub(OC, :create_session, fn _dir, _body, _opts -> {:ok, %{"id" => "ses_fb"}} end)

    stub(OC, :prompt_async, fn _dir, sid, body, _opts ->
      send(test_pid, {:prompted, sid, body})
      {:ok, ""}
    end)
  end

  defp finish_oc(sid) do
    Phoenix.PubSub.broadcast(
      Canopy.PubSub,
      EventStream.session_topic(sid),
      {:engine_event,
       %Event{type: :agent_completed, session_id: sid, data: %{}, raw_type: "test"}}
    )
  end

  defp prompt_text(%{parts: [%{text: text} | _]}), do: text

  test "the owner's status lands as its reply; pending goes true, then false", ctx do
    oid = ctx.owner.id
    assert {:ok, :started} = Runtime.check_in(ctx.channel.id)
    assert_receive {:check_in, true}, 5_000

    assert_receive {:timeline,
                    %{
                      event_type: "message",
                      agent_id: ^oid,
                      message: %{body: "**Check-in: the parser**" <> _}
                    }},
                   10_000

    assert_receive {:timeline,
                    %{event_type: "agent_turn_completed", payload: %{"trigger" => "check_in"}}},
                   5_000

    assert_receive {:check_in, false}, 2_000
  end

  test "R11: an owner at work on its fallback: queued behind its turn", ctx do
    stub_prompts(self())
    claude_script(ctx, "usage-limit.jsonl")
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "fix the retry bug")
    assert_receive {:prompted, "ses_fb", _}, 10_000

    assert {:ok, {:queued, :owner}} = Runtime.check_in(ctx.channel.id)
    assert_receive {:check_in, true}, 2_000

    finish_oc("ses_fb")
    assert_receive {:prompted, "ses_fb", body}, 5_000
    assert prompt_text(body) =~ "The user pressed Check in."
  end

  test "R12: a check-in turn that hits the limit reruns on the fallback, still pending", ctx do
    stub_prompts(self())
    claude_script(ctx, "usage-limit.jsonl")
    assert {:ok, :started} = Runtime.check_in(ctx.channel.id)
    assert_receive {:check_in, true}, 5_000

    assert_receive {:prompted, "ses_fb", body}, 10_000
    text = prompt_text(body)
    assert text =~ "You were moved from Claude Code (usage limit)."
    assert text =~ "The user pressed Check in."
    _ = :sys.get_state(ctx.pid)
    refute_received {:check_in, false}

    finish_oc("ses_fb")
    assert_receive {:check_in, false}, 2_000
  end
end
