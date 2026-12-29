defmodule Canopy.Runtime.ChannelServerTest do
  use Canopy.DataCase, async: false

  import Mox
  import Canopy.RuntimeHelpers, only: [settle: 0]

  alias Canopy.{AgentSessions, Delegations, Handoffs, Messages, PermissionRequests, Timeline}
  alias Canopy.Fixtures
  alias Canopy.OpenCode.ClientMock, as: OC
  alias Canopy.Engine.Event
  alias Canopy.OpenCode.EventStream
  alias Canopy.Runtime
  alias Canopy.Runtime.ChannelServer
  alias Canopy.Timeline.ActivityDetails

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    reviewer = Fixtures.agent_fixture(%{name: "reviewer#{Fixtures.unique_suffix()}"})
    scenario = Fixtures.scenario(members: [reviewer])
    Timeline.subscribe(scenario.channel.id)

    # MCP registration is checked once per server; treat it as already registered.
    stub(OC, :mcp_status, fn _dir, _opts -> {:ok, %{"canopy" => %{"status" => "connected"}}} end)
    Canopy.MCP.mark_registered(scenario.repository.id)

    {:ok, pid} = Runtime.ensure_channel(scenario.channel.id, start_stream: false)
    on_exit(fn -> Runtime.stop_channel(scenario.channel.id) end)
    {:ok, Map.merge(scenario, %{reviewer: reviewer, pid: pid})}
  end

  defp expect_prompt(test_pid, n \\ 1) do
    expect(OC, :prompt_async, n, fn _dir, sid, body, _opts ->
      send(test_pid, {:prompted, sid, body})
      {:ok, ""}
    end)
  end

  defp oc_event(session_id, type, data),
    do: %Event{type: type, session_id: session_id, data: data, raw_type: "test"}

  defp emit(session_id, type, data) do
    Phoenix.PubSub.broadcast(
      Canopy.PubSub,
      EventStream.session_topic(session_id),
      {:engine_event, oc_event(session_id, type, data)}
    )
  end

  test "attachments on the waking message go to OpenCode as file parts and into .canopy/files",
       ctx do
    test_pid = self()
    png = File.read!(Path.expand("../../support/files/red.png", __DIR__))

    {:ok, shot} =
      Canopy.Documents.create(%{
        filename: "shot.png",
        mime: "image/png",
        source: {:binary, png},
        user_id: ctx.user.id
      })

    {:ok, note} =
      Canopy.Documents.create(%{
        filename: "note.md",
        source: {:binary, "# hi"},
        user_id: ctx.user.id
      })

    {:ok, spec} =
      Canopy.Documents.create(%{
        filename: "spec.pdf",
        mime: "application/pdf",
        source: {:binary, "%PDF-1.4"},
        user_id: ctx.user.id
      })

    expect(OC, :prompt_async, fn _dir, _sid, body, _opts ->
      send(test_pid, {:prompted, body})
      {:ok, ""}
    end)

    {:ok, _} =
      Runtime.post_user_message(ctx.channel.id, "see attached",
        attachments: [shot.id, note.id, spec.id]
      )

    assert_receive {:prompted, body}, 2_000
    assert [%{type: "text", text: text}, image_part, text_part] = body.parts
    assert text =~ "#{shot.id} shot.png (image, 75 B) — attached to this prompt as an image"
    assert text =~ "#{spec.id} spec.pdf (pdf, 8 B) — at .canopy/files/#{spec.id}-spec.pdf"

    assert image_part == %{
             type: "file",
             mime: "image/png",
             filename: "shot.png",
             url: "data:image/png;base64," <> Base.encode64(png)
           }

    assert text_part == %{
             type: "file",
             mime: "text/plain",
             filename: "note.md",
             url: "data:text/plain;base64," <> Base.encode64("# hi")
           }

    for doc <- [shot, note, spec] do
      assert File.exists?(
               Path.join(ctx.repository.path, ".canopy/files/#{doc.id}-#{doc.filename}")
             )
    end

    emit(ctx.session.engine_session_id, :agent_completed, %{})

    assert_receive {:timeline,
                    %{event_type: "agent_turn_completed", payload: %{"attachments" => 2}}},
                   2_000
  end

  test "wakes caused by a busy agent's posts wait for its turn and arrive merged", ctx do
    %{channel: channel, agent: owner, reviewer: reviewer, session: session} = ctx
    test_pid = self()
    png = File.read!(Path.expand("../../support/files/red.png", __DIR__))

    stub(OC, :prompt_async, fn _dir, sid, body, _opts ->
      send(test_pid, {:prompted, sid, body})
      {:ok, ""}
    end)

    stub(OC, :create_session, fn _dir, _body, _opts ->
      {:ok, %{"id" => "ses_rev_" <> Fixtures.unique_suffix()}}
    end)

    # the owner's turn starts
    {:ok, _} = Runtime.post_user_message(channel.id, "get the reviewer's opinion on the logo")
    assert_receive {:prompted, owner_sid, _}, 2_000
    assert owner_sid == session.engine_session_id

    # mid-turn: a heads-up mentioning the reviewer, then the image in a second post
    {:ok, first} =
      Messages.post_agent_message(
        channel.id,
        owner.id,
        "@#{reviewer.name}, opinion needed on the logo; image next."
      )

    {:ok, shot} =
      Canopy.Documents.create(%{
        filename: "logo.png",
        mime: "image/png",
        source: {:binary, png},
        agent_id: owner.id
      })

    {:ok, _second} =
      Messages.post_agent_message(channel.id, owner.id, "Here it is, @#{reviewer.name}.",
        attachments: [shot.id]
      )

    settle()
    refute_receive {:prompted, _, _}, 20

    # the owner's turn ends: one wake for the reviewer, carrying both posts
    emit(owner_sid, :agent_completed, %{})
    assert_receive {:prompted, _reviewer_sid, body}, 2_000
    settle()
    refute_receive {:prompted, _, _}, 20

    [%{type: "text", text: text}, image_part] = body.parts
    assert text =~ "Here it is, @#{reviewer.name}."

    assert text =~
             "Earlier in the same turn the sender also posted:\n- [#{first.id}]: @#{reviewer.name}, opinion needed on the logo; image next."

    assert text =~ "#{shot.id} logo.png (image, 75 B) — attached to this prompt as an image"
    assert image_part.mime == "image/png"
  end

  test "with pausing turned off, agents keep waking each other past the limit", ctx do
    {:ok, _} = Canopy.Settings.update(%{chatter_pause: false, chatter_limit: 1})
    test_pid = self()

    stub(OC, :prompt_async, fn _dir, sid, _body, _opts ->
      send(test_pid, {:prompted, sid})
      {:ok, ""}
    end)

    owner_sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive {:prompted, ^owner_sid}, 2_000
    emit(owner_sid, :agent_completed, %{})

    for _ <- 1..3 do
      {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "and another thing")
      assert_receive {:prompted, ^owner_sid}, 2_000
      emit(owner_sid, :agent_completed, %{})
    end

    refute_received {:chatter, :paused}
    refute Runtime.paused?(ctx.channel.id)
  end

  test "the chatter budget pauses agent-to-agent wakeups, and Continue or a user message resumes them",
       ctx do
    {:ok, _} = Canopy.Settings.update(%{chatter_pause: true, chatter_limit: 2})

    test_pid = self()

    stub(OC, :prompt_async, fn _dir, sid, body, _opts ->
      send(test_pid, {:prompted, sid, body})
      {:ok, ""}
    end)

    owner_sid = ctx.session.engine_session_id

    # turn 1: the user's message wakes the owner
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "what do you think?")
    assert_receive {:prompted, ^owner_sid, _}, 2_000
    emit(owner_sid, :agent_completed, %{})

    # turn 2: the reviewer's unaddressed post wakes the owner (the budget's last turn)
    {:ok, _} =
      Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "I think it is the index.")

    assert_receive {:prompted, ^owner_sid, body}, 2_000
    assert [%{text: wake}] = body.parts
    assert wake =~ "from @#{ctx.reviewer.name}"
    emit(owner_sid, :agent_completed, %{})

    # turn 3 would exceed the budget: held, with a note and a broadcast, no prompt
    {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "Also the scheduler.")
    assert_receive {:chatter, :paused}, 2_000

    assert_receive {:timeline, %{event_type: "message", message: %{kind: "system", body: note}}},
                   2_000

    assert note =~ "Paused after 2 agent turns"
    settle()
    refute_receive {:prompted, _, _}, 20
    assert Runtime.paused?(ctx.channel.id)

    # Continue runs what was held
    assert :ok = Runtime.continue(ctx.channel.id)
    assert_receive {:chatter, :resumed}, 1_000
    assert_receive {:prompted, ^owner_sid, _}, 2_000
    refute Runtime.paused?(ctx.channel.id)
    emit(owner_sid, :agent_completed, %{})

    # a second pause, then the user's own message resets the budget and wakes the owner
    {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "One more thing.")
    assert_receive {:prompted, ^owner_sid, _}, 2_000
    emit(owner_sid, :agent_completed, %{})
    {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "And another.")
    assert_receive {:chatter, :paused}, 2_000
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "carry on")
    assert_receive {:chatter, :resumed}, 1_000
    assert_receive {:prompted, ^owner_sid, _}, 2_000
    refute Runtime.paused?(ctx.channel.id)
  end

  test "Stop all aborts every turn, drops what was waiting, and holds the channel until the user replies",
       ctx do
    test_pid = self()

    stub(OC, :prompt_async, fn _dir, sid, body, _opts ->
      send(test_pid, {:prompted, sid, body})
      {:ok, ""}
    end)

    owner_sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive {:prompted, ^owner_sid, _}, 2_000

    # arrives while the owner works: queued behind the turn
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "and this")
    settle()
    refute_receive {:prompted, _, _}, 20

    expect(OC, :abort, fn _dir, ^owner_sid, _opts -> {:ok, true} end)
    assert {:ok, %{aborted: 1, dropped: 1}} = Runtime.stop_all(ctx.channel.id)

    assert_receive {:chatter, :stopped}, 1_000

    assert_receive {:timeline,
                    %{event_type: "agent_turn_completed", payload: %{"outcome" => "stopped"}}},
                   2_000

    assert_receive {:timeline, %{event_type: "message", message: %{kind: "system", body: note}}},
                   2_000

    assert note =~ "Stopped all agent activity: 1 turn aborted, 1 queued wake dropped"

    # the user's stop is not an error: the session is idle, with nothing to report
    assert %{status: "idle", last_error: nil} = AgentSessions.get!(ctx.session.id)

    assert Runtime.stopped?(ctx.channel.id)
    assert Runtime.paused?(ctx.channel.id)
    assert Runtime.status(ctx.channel.id) == %{ctx.agent.id => :idle}

    # the queued message is not sent, and OpenCode's own report of the abort
    # changes nothing
    emit(owner_sid, :agent_error, %{error: %{"data" => %{"message" => "Aborted"}}})
    emit(owner_sid, :agent_completed, %{})
    settle()
    refute_receive {:prompted, _, _}, 20
    refute_received {:timeline, %{event_type: "agent_turn_completed"}}

    # agents talking among themselves wake nobody while stopped
    {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "one more thought")
    settle()
    refute_receive {:prompted, _, _}, 20
    assert Runtime.stopped?(ctx.channel.id)

    # the user's own message lifts the stop and wakes the owner as usual
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "ok, carry on")
    assert_receive {:chatter, :resumed}, 1_000
    assert_receive {:prompted, ^owner_sid, _}, 2_000
    refute Runtime.stopped?(ctx.channel.id)
    refute Runtime.paused?(ctx.channel.id)
  end

  test "/stop in the composer is the stop button", ctx do
    expect_prompt(self())
    owner_sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive {:prompted, ^owner_sid, _}, 2_000

    expect(OC, :abort, fn _dir, ^owner_sid, _opts -> {:ok, true} end)
    assert {:ok, %{aborted: 1, dropped: 0}} = Runtime.post_user_message(ctx.channel.id, "/stop")
    assert Runtime.stopped?(ctx.channel.id)
  end

  test "a turn that already posted through the tools keeps its closing text on the card, not as a reply",
       ctx do
    expect_prompt(self())
    sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "what did you find?")
    assert_receive {:prompted, ^sid, _}, 2_000

    # the agent posts its findings itself, as message_send would
    {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "Found it: the index.")
    assert_receive {:timeline, %{event_type: "message", message: %{kind: "post"}}}, 2_000

    emit(sid, :text_done, %{
      message_id: "m",
      part_id: "p9",
      text: "Posted my findings. Summary: the index."
    })

    emit(sid, :agent_completed, %{})

    assert_receive {:timeline, %{event_type: "agent_turn_completed", payload: payload}}, 2_000
    assert payload["final_text"] == "Posted my findings. Summary: the index."
    settle()
    refute_receive {:timeline, %{event_type: "message", message: %{kind: "reply"}}}, 20
  end

  test "resetting a session deletes it, is refused mid-turn, and the next wake creates a new one",
       ctx do
    test_pid = self()
    old_sid = ctx.session.engine_session_id

    stub(OC, :prompt_async, fn _dir, sid, _body, _opts ->
      send(test_pid, {:prompted, sid})
      {:ok, ""}
    end)

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive {:prompted, ^old_sid}, 2_000
    assert {:error, :busy} = Runtime.reset_session(ctx.channel.id, ctx.agent.id)
    emit(old_sid, :agent_completed, %{})
    assert_receive {:agent_status, _, :idle}, 2_000

    assert :ok = Runtime.reset_session(ctx.channel.id, ctx.agent.id, "user")

    assert_receive {:timeline,
                    %{
                      event_type: "session_reset",
                      payload: %{"engine_session_id" => ^old_sid} = p
                    }},
                   2_000

    # enough to read the old session's transcript once its row is gone
    assert p["engine"] == "opencode"
    assert p["directory"] == ctx.repository.path

    assert AgentSessions.get_root(ctx.channel.id, ctx.agent.id) == nil
    assert {:error, :no_session} = Runtime.reset_session(ctx.channel.id, ctx.agent.id)

    expect(OC, :create_session, fn _dir, %{title: title}, _opts ->
      assert title =~ "@#{ctx.agent.name}"
      {:ok, %{"id" => "ses_fresh"}}
    end)

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "again")
    assert_receive {:prompted, "ses_fresh"}, 2_000

    assert %{engine_session_id: "ses_fresh"} =
             AgentSessions.get_root(ctx.channel.id, ctx.agent.id)
  end

  test "a DM moved to another repository finishes the current turn, then continues there", ctx do
    test_pid = self()
    other = Fixtures.repository_fixture()
    {:ok, dm} = Canopy.Channels.ensure_dm(ctx.repository.id, ctx.agent)
    dm_session = Fixtures.session_fixture(%{channel: dm, agent_id: ctx.agent.id})
    Timeline.subscribe(dm.id)
    {:ok, _} = Runtime.ensure_channel(dm.id, start_stream: false)
    on_exit(fn -> Runtime.stop_channel(dm.id) end)

    stub(OC, :prompt_async, fn dir, sid, _body, _opts ->
      send(test_pid, {:prompted, dir, sid})
      {:ok, ""}
    end)

    # the new repository has no MCP registration yet
    stub(OC, :add_mcp, fn _dir, _name, _config, _opts ->
      {:ok, %{"canopy" => %{"status" => "connected"}}}
    end)

    stub(OC, :dispose_instance, fn _dir, _opts -> {:ok, true} end)

    old_sid = dm_session.engine_session_id
    old_dir = ctx.repository.path
    {:ok, _} = Runtime.post_user_message(dm.id, "hello")
    assert_receive {:prompted, ^old_dir, ^old_sid}, 2_000

    # switched while the turn runs: nothing happens until it ends
    {:ok, _} = Runtime.switch_dm_repository(dm.id, other.id, "@" <> ctx.agent.name)
    assert_receive {:timeline, %{event_type: "repository_switched"}}, 2_000
    Process.sleep(100)
    assert Canopy.AgentSessions.get_root(dm.id, ctx.agent.id).engine_session_id == old_sid

    emit(old_sid, :agent_completed, %{})
    assert_receive {:agent_status, _, :idle}, 2_000
    Process.sleep(100)
    assert Canopy.AgentSessions.get_root(dm.id, ctx.agent.id) == nil

    # the next wake creates a session in the new repository's directory
    new_dir = other.path

    expect(OC, :create_session, fn dir, _body, _opts ->
      assert dir == new_dir
      {:ok, %{"id" => "ses_moved"}}
    end)

    {:ok, _} = Runtime.post_user_message(dm.id, "and now?")
    assert_receive {:prompted, ^new_dir, "ses_moved"}, 2_000
  end

  test "the first prompt in a repository installs the identity plugin and reloads OpenCode's instance",
       ctx do
    test_pid = self()
    File.rm_rf!(Path.join(ctx.repository.path, ".opencode"))

    expect(OC, :dispose_instance, fn dir, _opts ->
      assert dir == ctx.repository.path
      assert File.exists?(Canopy.MCP.project_plugin_path(dir))
      send(test_pid, :disposed)
      {:ok, true}
    end)

    expect_prompt(self())
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive :disposed, 2_000
    assert_receive {:prompted, _, _}, 2_000
  end

  test "one turn at a time: a second agent woken mid-turn waits, shows queued, and starts when the first ends",
       ctx do
    test_pid = self()
    owner_sid = ctx.session.engine_session_id

    reviewer_session =
      Fixtures.session_fixture(%{channel: ctx.channel, agent_id: ctx.reviewer.id})

    reviewer_sid = reviewer_session.engine_session_id

    stub(OC, :prompt_async, fn _dir, sid, _body, _opts ->
      send(test_pid, {:prompted, sid})
      {:ok, ""}
    end)

    # the user mentions both: the owner is not mentioned, so only the reviewer... use two messages
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "owner, go")
    assert_receive {:prompted, ^owner_sid}, 2_000

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.reviewer.name} you too")
    assert_receive {:agent_status, reviewer_id, :queued}, 2_000
    assert reviewer_id == ctx.reviewer.id
    settle()
    refute_receive {:prompted, ^reviewer_sid}, 20
    assert Runtime.status(ctx.channel.id)[ctx.reviewer.id] == :queued

    emit(owner_sid, :agent_completed, %{})
    assert_receive {:prompted, ^reviewer_sid}, 2_000
    assert Runtime.status(ctx.channel.id)[ctx.reviewer.id] == :busy
  end

  test "an agent woken repeatedly behind its own turn is queued once, for the newest message",
       ctx do
    # with turns serialized the later wakes would wait in line instead (tested below)
    {:ok, _} = Canopy.Settings.update(%{serialize_turns: false})
    expect_prompt(self(), 2)
    owner_sid = ctx.session.engine_session_id

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive {:prompted, ^owner_sid, _}, 2_000

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "second thing")
    {:ok, third} = Runtime.post_user_message(ctx.channel.id, "third thing")
    settle()
    refute_receive {:prompted, _, _}, 20

    assert %{queues: %{^owner_sid => [wake]}} = :sys.get_state(ctx.pid)
    assert wake.text =~ "Message ID: #{third.id}"
    assert wake.text =~ "Other messages arrived while you were busy"

    emit(owner_sid, :agent_completed, %{})
    assert_receive {:prompted, ^owner_sid, body}, 2_000
    assert [%{text: text}] = body.parts
    assert text =~ "Message ID: #{third.id}"
    emit(owner_sid, :agent_completed, %{})
    settle()
    refute_receive {:prompted, _, _}, 20
  end

  test "an agent waiting for its turn is listed once however often it is woken", ctx do
    test_pid = self()
    owner_sid = ctx.session.engine_session_id

    reviewer_session =
      Fixtures.session_fixture(%{channel: ctx.channel, agent_id: ctx.reviewer.id})

    reviewer_sid = reviewer_session.engine_session_id

    stub(OC, :prompt_async, fn _dir, sid, _body, _opts ->
      send(test_pid, {:prompted, sid})
      {:ok, ""}
    end)

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "owner, go")
    assert_receive {:prompted, ^owner_sid}, 2_000

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.reviewer.name} you too")
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.reviewer.name} and this")
    assert_receive {:agent_status, _, :queued}, 2_000
    assert [{{:root, reviewer_id}, _}] = :sys.get_state(ctx.pid).waiting
    assert reviewer_id == ctx.reviewer.id

    emit(owner_sid, :agent_completed, %{})
    assert_receive {:prompted, ^reviewer_sid}, 2_000
    emit(reviewer_sid, :agent_completed, %{})
    settle()
    refute_receive {:prompted, ^reviewer_sid}, 20
  end

  test "with serialization off, agents woken together run at once", ctx do
    {:ok, _} = Canopy.Settings.update(%{serialize_turns: false})
    test_pid = self()
    owner_sid = ctx.session.engine_session_id

    reviewer_session =
      Fixtures.session_fixture(%{channel: ctx.channel, agent_id: ctx.reviewer.id})

    reviewer_sid = reviewer_session.engine_session_id

    stub(OC, :prompt_async, fn _dir, sid, _body, _opts ->
      send(test_pid, {:prompted, sid})
      {:ok, ""}
    end)

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "owner, go")
    assert_receive {:prompted, ^owner_sid}, 2_000
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.reviewer.name} you too")
    assert_receive {:prompted, ^reviewer_sid}, 2_000
    refute_received {:agent_status, _, :queued}
  end

  describe "one session per agent" do
    setup ctx do
      test_pid = self()

      reviewer_session =
        Fixtures.session_fixture(%{channel: ctx.channel, agent_id: ctx.reviewer.id})

      stub(OC, :prompt_async, fn _dir, sid, body, _opts ->
        send(test_pid, {:prompted, sid, body})
        {:ok, ""}
      end)

      %{reviewer_session: reviewer_session, reviewer_sid: reviewer_session.engine_session_id}
    end

    defp delegate_to_reviewer(ctx, description \\ "trace every enqueue path") do
      {:ok, delegation} =
        Delegations.create(%{
          channel_id: ctx.channel.id,
          task_id: ctx.task.id,
          from_agent_id: ctx.agent.id,
          to_agent_id: ctx.reviewer.id,
          parent_session_id: ctx.session.id,
          description: description
        })

      delegation
    end

    defp prompt_text(%{parts: [%{text: text} | _]}), do: text

    test "an agent's delegation runs in the delegate's own session; completion wakes the delegator",
         ctx do
      %{reviewer_sid: reviewer_sid} = ctx
      owner_sid = ctx.session.engine_session_id

      delegation = delegate_to_reviewer(ctx)
      assert_receive {:prompted, ^reviewer_sid, body}, 2_000
      text = prompt_text(body)
      assert text =~ "Delegation ID: #{delegation.id}"
      assert text =~ "trace every enqueue path"
      # the task is in the wake itself, not in a reminder
      refute text =~ "pending delegation"

      delegation = Delegations.get!(delegation.id)
      assert delegation.status == "working"
      assert delegation.child_session_id == ctx.reviewer_session.id

      assert [_] =
               Enum.filter(
                 AgentSessions.list_for_channel(ctx.channel.id),
                 &(&1.agent_id == ctx.reviewer.id)
               )

      emit(reviewer_sid, :text_done, %{message_id: "m", part_id: "p", text: "Found three paths."})
      emit(reviewer_sid, :agent_completed, %{})

      assert_receive {:timeline,
                      %{
                        event_type: "agent_turn_completed",
                        payload: %{"delegation_id" => did, "delegation_ids" => [did]}
                      }},
                     2_000

      assert did == delegation.id

      {:ok, _} = Delegations.complete(delegation, "Found three paths.")
      assert_receive {:prompted, ^owner_sid, body}, 2_000
      assert prompt_text(body) =~ "completed by @#{ctx.reviewer.name}"
      assert prompt_text(body) =~ "Found three paths."
    end

    test "a delegation for a delegate mid-turn queues on its session and starts after the turn",
         ctx do
      {:ok, _} = Canopy.Settings.update(%{serialize_turns: false})
      %{reviewer_sid: reviewer_sid} = ctx

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.reviewer.name} the logs?")
      assert_receive {:prompted, ^reviewer_sid, _}, 2_000

      delegation = delegate_to_reviewer(ctx)
      settle()
      refute_receive {:prompted, _, _}, 20
      assert %{queues: %{^reviewer_sid => [wake]}} = :sys.get_state(ctx.pid)
      assert wake.delegation_ids == [delegation.id]
      # marked working when it goes out, not while it waits
      assert Delegations.get!(delegation.id).status == "requested"

      emit(reviewer_sid, :agent_completed, %{})

      # the message turn carried no delegation
      assert_receive {:timeline,
                      %{event_type: "agent_turn_completed", payload: %{"delegation_id" => nil}}},
                     2_000

      assert_receive {:prompted, ^reviewer_sid, body}, 2_000
      assert prompt_text(body) =~ "Delegation ID: #{delegation.id}"
      assert Delegations.get!(delegation.id).status == "working"
    end

    test "two delegations waiting for a busy delegate merge, keeping both tasks", ctx do
      {:ok, _} = Canopy.Settings.update(%{serialize_turns: false})
      %{reviewer_sid: reviewer_sid} = ctx

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.reviewer.name} the logs?")
      assert_receive {:prompted, ^reviewer_sid, _}, 2_000

      first = delegate_to_reviewer(ctx)
      second = delegate_to_reviewer(ctx, "and every retry path")
      settle()
      refute_receive {:prompted, _, _}, 20

      emit(reviewer_sid, :agent_completed, %{})
      assert_receive {:prompted, ^reviewer_sid, body}, 2_000
      text = prompt_text(body)
      assert text =~ "Delegation ID: #{first.id}"
      assert text =~ "trace every enqueue path"
      assert text =~ "Delegation ID: #{second.id}"
      assert text =~ "and every retry path"
      refute text =~ "Other messages arrived"
      assert Delegations.get!(first.id).status == "working"
      assert Delegations.get!(second.id).status == "working"

      emit(reviewer_sid, :agent_completed, %{})

      assert_receive {:timeline,
                      %{
                        event_type: "agent_turn_completed",
                        payload: %{"delegation_id" => did, "delegation_ids" => [_, _] = dids}
                      }},
                     2_000

      assert did == first.id
      assert dids == [first.id, second.id]
    end

    test "the delegator's same-turn mention waits for the delegate's turn and, the delegation still open, wakes it then with the reminder until the delegation is done",
         ctx do
      {:ok, _} = Canopy.Settings.update(%{serialize_turns: false})
      %{reviewer_sid: reviewer_sid} = ctx
      owner_sid = ctx.session.engine_session_id

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "get the queue traced")
      assert_receive {:prompted, ^owner_sid, _}, 2_000

      # mid-turn the owner delegates (the delegate starts at once), then posts about it
      delegation = delegate_to_reviewer(ctx)
      assert_receive {:prompted, ^reviewer_sid, _}, 2_000

      {:ok, post} =
        Messages.post_agent_message(
          ctx.channel.id,
          ctx.agent.id,
          "@#{ctx.reviewer.name} also check the retry path."
        )

      emit(owner_sid, :agent_completed, %{})
      settle()
      refute_receive {:prompted, _, _}, 20
      assert %{queues: queues, waiting: []} = :sys.get_state(ctx.pid)
      assert Map.get(queues, reviewer_sid, []) == []

      # the delegate's turn ends with the delegation open: the post wakes it now
      emit(reviewer_sid, :agent_completed, %{})
      assert_receive {:prompted, ^reviewer_sid, body}, 2_000
      text = prompt_text(body)
      assert text =~ "Message ID: #{post.id}"
      assert text =~ "You have a pending delegation in ##{ctx.channel.name}:"
      assert text =~ ~s{- #{delegation.id} from @#{ctx.agent.name} ("trace every enqueue path")}
      emit(reviewer_sid, :agent_completed, %{})
      settle()
      refute_receive {:prompted, _, _}, 20

      # done: the next prompt carries no reminder
      {:ok, _} = Delegations.complete(Delegations.get!(delegation.id), "two paths")
      assert_receive {:prompted, ^owner_sid, _}, 2_000
      emit(owner_sid, :agent_completed, %{})

      {:ok, _} =
        Runtime.post_user_message(ctx.channel.id, "@#{ctx.reviewer.name} thanks, one more")

      assert_receive {:prompted, ^reviewer_sid, body}, 2_000
      refute prompt_text(body) =~ "pending delegation"
    end

    test "the delegator's mention of its fresh delegate in the same turn wakes the delegate once",
         ctx do
      {:ok, _} = Canopy.Settings.update(%{serialize_turns: false})
      %{reviewer_sid: reviewer_sid} = ctx
      owner_sid = ctx.session.engine_session_id

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "get the queue traced")
      assert_receive {:prompted, ^owner_sid, _}, 2_000

      # in one turn the owner delegates (the delegate starts at once), then @mentions it
      delegation = delegate_to_reviewer(ctx)
      assert_receive {:prompted, ^reviewer_sid, body}, 2_000
      assert prompt_text(body) =~ "Delegation ID: #{delegation.id}"

      {:ok, _} =
        Messages.post_agent_message(
          ctx.channel.id,
          ctx.agent.id,
          "@#{ctx.reviewer.name} (#{delegation.id}) is tracing the queue."
        )

      emit(owner_sid, :agent_completed, %{})
      settle()

      # no mention wake waits behind the delegation turn
      assert %{queues: queues, waiting: []} = :sys.get_state(ctx.pid)
      assert Map.get(queues, reviewer_sid, []) == []

      # the delegate reports in that turn: the post has nothing left to add
      {:ok, _} = Delegations.complete(Delegations.get!(delegation.id), "two paths")
      assert_receive {:prompted, ^owner_sid, _}, 2_000
      emit(reviewer_sid, :agent_completed, %{})
      settle()
      refute_receive {:prompted, ^reviewer_sid, _}, 50
    end

    test "a same-turn mention of a delegate whose turn already ended wakes it only while the delegation is open",
         ctx do
      {:ok, _} = Canopy.Settings.update(%{serialize_turns: false})
      %{reviewer_sid: reviewer_sid} = ctx
      owner_sid = ctx.session.engine_session_id

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "get the queue traced")
      assert_receive {:prompted, ^owner_sid, _}, 2_000
      open = delegate_to_reviewer(ctx)
      assert_receive {:prompted, ^reviewer_sid, _}, 2_000

      {:ok, post} =
        Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "@#{ctx.reviewer.name} ping")

      # the delegate is done with its turn before the delegator's ends
      emit(reviewer_sid, :agent_completed, %{})
      settle()
      refute_receive {:prompted, _, _}, 20

      emit(owner_sid, :agent_completed, %{})
      assert_receive {:prompted, ^reviewer_sid, body}, 2_000
      assert prompt_text(body) =~ "Message ID: #{post.id}"
      emit(reviewer_sid, :agent_completed, %{})
      {:ok, _} = Delegations.complete(Delegations.get!(open.id), "done")
      assert_receive {:prompted, ^owner_sid, _}, 2_000

      # the same again, but the delegate reported before the delegator's turn ended
      done = delegate_to_reviewer(ctx, "and every retry path")
      assert_receive {:prompted, ^reviewer_sid, _}, 2_000

      {:ok, _} =
        Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "@#{ctx.reviewer.name} ping")

      {:ok, _} = Delegations.complete(Delegations.get!(done.id), "none")
      emit(reviewer_sid, :agent_completed, %{})
      emit(owner_sid, :agent_completed, %{})
      settle()
      refute_receive {:prompted, ^reviewer_sid, _}, 50
    end

    test "a mention posted before its delegation in the same turn is handled like one after it",
         ctx do
      {:ok, _} = Canopy.Settings.update(%{serialize_turns: false})
      %{reviewer_sid: reviewer_sid} = ctx
      owner_sid = ctx.session.engine_session_id

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "get the queue traced")
      assert_receive {:prompted, ^owner_sid, _}, 2_000

      {:ok, post} =
        Messages.post_agent_message(
          ctx.channel.id,
          ctx.agent.id,
          "@#{ctx.reviewer.name} a task for you is coming."
        )

      delegation = delegate_to_reviewer(ctx)
      assert_receive {:prompted, ^reviewer_sid, _}, 2_000

      emit(owner_sid, :agent_completed, %{})
      settle()
      refute_receive {:prompted, _, _}, 20
      assert Map.get(:sys.get_state(ctx.pid).queues, reviewer_sid, []) == []

      emit(reviewer_sid, :agent_completed, %{})
      assert_receive {:prompted, ^reviewer_sid, body}, 2_000
      assert prompt_text(body) =~ "Message ID: #{post.id}"
      assert prompt_text(body) =~ delegation.id
    end

    test "a same-turn mention kept for a delegate joins a wake queued on its session in one turn",
         ctx do
      {:ok, _} = Canopy.Settings.update(%{serialize_turns: false})
      %{reviewer_sid: reviewer_sid} = ctx
      owner_sid = ctx.session.engine_session_id

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "get the queue traced")
      assert_receive {:prompted, ^owner_sid, _}, 2_000
      delegate_to_reviewer(ctx)
      assert_receive {:prompted, ^reviewer_sid, _}, 2_000

      {:ok, post} =
        Messages.post_agent_message(
          ctx.channel.id,
          ctx.agent.id,
          "@#{ctx.reviewer.name} also check the retry path."
        )

      emit(owner_sid, :agent_completed, %{})
      settle()

      # a later delegation queues on the delegate's session behind its turn
      queued = delegate_to_reviewer(ctx, "and every retry path")
      settle()
      refute_receive {:prompted, _, _}, 20
      assert %{queues: %{^reviewer_sid => [_]}} = :sys.get_state(ctx.pid)

      emit(reviewer_sid, :agent_completed, %{})
      assert_receive {:prompted, ^reviewer_sid, body}, 2_000
      text = prompt_text(body)
      assert text =~ "Delegation ID: #{queued.id}"
      assert text =~ "Message ID: #{post.id}"

      emit(reviewer_sid, :agent_completed, %{})
      settle()
      refute_receive {:prompted, ^reviewer_sid, _}, 50
    end

    test "same-turn mentions from two delegators kept for a delegate each reach it with a queued delegation",
         ctx do
      {:ok, _} = Canopy.Settings.update(%{serialize_turns: false})
      %{reviewer_sid: reviewer_sid} = ctx
      owner_sid = ctx.session.engine_session_id

      tester = Fixtures.agent_fixture(%{name: "tester#{Fixtures.unique_suffix()}"})
      {:ok, _} = Canopy.Channels.add_agent(ctx.channel, tester)
      tester_session = Fixtures.session_fixture(%{channel: ctx.channel, agent_id: tester.id})
      tester_sid = tester_session.engine_session_id

      # the delegate is busy, and both delegators are at work
      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.reviewer.name} the logs?")
      assert_receive {:prompted, ^reviewer_sid, _}, 2_000
      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{tester.name} check retries")
      assert_receive {:prompted, ^tester_sid, _}, 2_000
      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "get the queue traced")
      assert_receive {:prompted, ^owner_sid, _}, 2_000

      # each delegates to it and posts about it in that turn
      delegate_to_reviewer(ctx)

      {:ok, _} =
        Delegations.create(%{
          channel_id: ctx.channel.id,
          task_id: ctx.task.id,
          from_agent_id: tester.id,
          to_agent_id: ctx.reviewer.id,
          parent_session_id: tester_session.id,
          description: "reproduce the retry bug"
        })

      {:ok, first} =
        Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "@#{ctx.reviewer.name} one")

      {:ok, second} =
        Messages.post_agent_message(ctx.channel.id, tester.id, "@#{ctx.reviewer.name} two")

      # the delegate takes both delegations in its next turn; the posts wait for it
      emit(reviewer_sid, :agent_completed, %{})
      assert_receive {:prompted, ^reviewer_sid, _}, 2_000
      emit(owner_sid, :agent_completed, %{})
      emit(tester_sid, :agent_completed, %{})
      settle()
      refute_receive {:prompted, _, _}, 20

      queued = delegate_to_reviewer(ctx, "and every retry path")
      settle()
      assert %{queues: %{^reviewer_sid => [_]}} = :sys.get_state(ctx.pid)

      emit(reviewer_sid, :agent_completed, %{})
      assert_receive {:prompted, ^reviewer_sid, body}, 2_000
      text = prompt_text(body)
      assert text =~ "Delegation ID: #{queued.id}"
      assert text =~ "Message ID: #{first.id}"
      assert text =~ "Message ID: #{second.id}"

      emit(reviewer_sid, :agent_completed, %{})
      settle()
      refute_receive {:prompted, ^reviewer_sid, _}, 50
    end

    test "an agent's mention of another with no delegation to it still wakes it", ctx do
      {:ok, _} = Canopy.Settings.update(%{serialize_turns: false})
      %{reviewer_sid: reviewer_sid} = ctx
      owner_sid = ctx.session.engine_session_id

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "get the queue traced")
      assert_receive {:prompted, ^owner_sid, _}, 2_000

      {:ok, post} =
        Messages.post_agent_message(
          ctx.channel.id,
          ctx.agent.id,
          "@#{ctx.reviewer.name} can you check the logs?"
        )

      emit(owner_sid, :agent_completed, %{})
      assert_receive {:prompted, ^reviewer_sid, body}, 2_000
      assert prompt_text(body) =~ "Message ID: #{post.id}"
    end

    test "the delegator's mention of its delegate in a later turn still wakes it", ctx do
      {:ok, _} = Canopy.Settings.update(%{serialize_turns: false})
      %{reviewer_sid: reviewer_sid} = ctx
      owner_sid = ctx.session.engine_session_id

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "get the queue traced")
      assert_receive {:prompted, ^owner_sid, _}, 2_000
      delegate_to_reviewer(ctx)
      assert_receive {:prompted, ^reviewer_sid, _}, 2_000
      emit(owner_sid, :agent_completed, %{})
      emit(reviewer_sid, :agent_completed, %{})
      settle()

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "any news on the trace?")
      assert_receive {:prompted, ^owner_sid, _}, 2_000

      {:ok, post} =
        Messages.post_agent_message(
          ctx.channel.id,
          ctx.agent.id,
          "@#{ctx.reviewer.name} anything yet?"
        )

      emit(owner_sid, :agent_completed, %{})
      assert_receive {:prompted, ^reviewer_sid, body}, 2_000
      assert prompt_text(body) =~ "Message ID: #{post.id}"
    end

    test "one turn at a time: a delegation and the delegator's mention of it make one wake",
         ctx do
      %{reviewer_sid: reviewer_sid} = ctx
      owner_sid = ctx.session.engine_session_id

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "get the queue traced")
      assert_receive {:prompted, ^owner_sid, _}, 2_000

      delegation = delegate_to_reviewer(ctx)
      second = delegate_to_reviewer(ctx, "and every retry path")

      {:ok, post} =
        Messages.post_agent_message(
          ctx.channel.id,
          ctx.agent.id,
          "@#{ctx.reviewer.name} please also check the retries in #{String.slice(delegation.id, 0, 11)}."
        )

      settle()
      refute_receive {:prompted, _, _}, 20
      assert [{{:root, _}, _}] = :sys.get_state(ctx.pid).waiting

      emit(owner_sid, :agent_completed, %{})
      assert_receive {:prompted, ^reviewer_sid, body}, 2_000
      text = prompt_text(body)
      assert text =~ "Delegation ID: #{delegation.id}"
      assert text =~ "trace every enqueue path"
      assert text =~ "Delegation ID: #{second.id}"
      assert text =~ "arrived while it waited (Message ID: #{post.id})"
      refute text =~ "canopy_pass"

      emit(reviewer_sid, :agent_completed, %{})
      settle()
      refute_receive {:prompted, _, _}, 20
    end
  end

  test "child sessions left from before are not attached; the agent's next wake starts its own session",
       ctx do
    child =
      Fixtures.session_fixture(%{
        channel: ctx.channel,
        agent_id: ctx.reviewer.id,
        parent_session_id: ctx.session.id
      })

    Runtime.stop_channel(ctx.channel.id)
    {:ok, pid} = Runtime.ensure_channel(ctx.channel.id, start_stream: false)
    state = :sys.get_state(pid)
    refute Map.has_key?(state.index, child.engine_session_id)
    refute Map.has_key?(state.sessions, ctx.reviewer.id)

    expect(OC, :create_session, fn _dir, body, _opts ->
      refute Map.has_key?(body, :parentID)
      {:ok, %{"id" => "ses_reviewer"}}
    end)

    expect_prompt(self())
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.reviewer.name} hello")
    assert_receive {:prompted, "ses_reviewer", _}, 2_000
  end

  test "a billing error pauses the engine; its wakes are dropped with one line; Release lets a message wake again",
       ctx do
    test_pid = self()
    sid = ctx.session.engine_session_id
    Canopy.EnginePauses.subscribe()

    stub(OC, :prompt_async, fn _dir, _sid, _body, _opts ->
      send(test_pid, :prompted)
      {:ok, ""}
    end)

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive :prompted, 2_000

    error = %{
      "name" => "ProviderError",
      "data" => %{
        "message" => "Insufficient balance. Manage your billing here: https://opencode.ai/billing"
      }
    }

    emit(sid, :agent_error, %{error: error})
    assert_receive {:engine_pauses, :changed}, 2_000
    assert %{kind: "billing", resets_at: nil} = Canopy.EnginePauses.get("opencode")

    assert_receive {:timeline,
                    %{event_type: "engine_paused", payload: %{"engine" => "opencode"}}},
                   2_000

    assert_receive {:timeline,
                    %{event_type: "agent_turn_completed", payload: %{"outcome" => "error"}}},
                   2_000

    refute_received {:timeline, %{event_type: "agent_error"}}

    # while paused: no prompt, one line however many wakes are dropped
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "hello?")
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "anyone?")
    settle()
    refute_receive :prompted, 20
    assert_received {:timeline, %{event_type: "engine_wake_dropped"}}
    refute_received {:timeline, %{event_type: "engine_wake_dropped"}}

    :ok = Canopy.EnginePauses.resume("opencode")
    assert_receive {:timeline, %{event_type: "engine_resumed", payload: %{"by" => "user"}}}, 2_000
    # the agent that waited is nudged
    assert_receive :prompted, 2_000
  end

  test "a turn whose context passed the cap gets its session compacted afterwards", ctx do
    test_pid = self()
    sid = ctx.session.engine_session_id

    {:ok, _} =
      Canopy.Agents.update(ctx.agent, %{model_provider: "opencode", model_id: "gpt-5-nano"})

    stub(OC, :prompt_async, fn _dir, _sid, _body, _opts ->
      send(test_pid, :prompted)
      {:ok, ""}
    end)

    expect(OC, :summarize, fn _dir,
                              ^sid,
                              %{providerID: "opencode", modelID: "gpt-5-nano"},
                              _opts ->
      send(test_pid, :compacted)
      {:ok, true}
    end)

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive :prompted, 2_000

    # a small step, then one that carried 45k tokens of context
    emit(sid, :step_completed, %{
      part_id: "s1",
      reason: "tool-calls",
      cost: 0.001,
      tokens: %{"input" => 900, "output" => 50, "cache" => %{"read" => 100}}
    })

    emit(sid, :step_completed, %{
      part_id: "s2",
      reason: "stop",
      cost: 0.02,
      tokens: %{"input" => 5_000, "output" => 80, "cache" => %{"read" => 40_000}}
    })

    emit(sid, :agent_completed, %{})

    assert_receive :compacted, 2_000

    assert_receive {:timeline,
                    %{
                      event_type: "session_compacted",
                      payload: %{"context" => 45_000, "cap" => 40_000}
                    }},
                   2_000

    # a small turn does not compact
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "again")
    assert_receive :prompted, 2_000

    emit(sid, :step_completed, %{
      part_id: "s3",
      reason: "stop",
      cost: 0.001,
      tokens: %{"input" => 2_000, "output" => 10, "cache" => %{"read" => 3_000}}
    })

    emit(sid, :agent_completed, %{})
    assert_receive {:timeline, %{event_type: "agent_turn_completed"}}, 2_000
    settle()
    refute_receive {:timeline, %{event_type: "session_compacted"}}, 20
  end

  test "a turn summary records what woke it, its model calls, and tokens", ctx do
    expect_prompt(self())
    sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive {:prompted, ^sid, _}, 2_000

    emit(sid, :step_completed, %{
      part_id: "s1",
      reason: "tool-calls",
      cost: 0.001,
      tokens: %{"input" => 900, "output" => 50, "cache" => %{"read" => 100, "write" => 20}}
    })

    emit(sid, :step_completed, %{
      part_id: "s2",
      reason: "stop",
      cost: 0.002,
      tokens: %{"input" => 1_000, "output" => 30, "reasoning" => 5, "cache" => %{"read" => 900}}
    })

    emit(sid, :agent_completed, %{})

    assert_receive {:timeline, %{event_type: "agent_turn_completed", payload: p}}, 2_000
    assert p["trigger"] == "user"
    assert p["steps"] == 2
    assert p["context"] == 1_900

    assert p["tokens"] == %{
             "input" => 1_900,
             "output" => 80,
             "reasoning" => 5,
             "cache_read" => 1_000,
             "cache_write" => 20
           }

    # an agent's post wakes the owner: trigger "agent"
    expect_prompt(self())
    {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "found something")
    assert_receive {:prompted, ^sid, _}, 2_000
    emit(sid, :agent_completed, %{})

    assert_receive {:timeline,
                    %{event_type: "agent_turn_completed", payload: %{"trigger" => "agent"}}},
                   2_000
  end

  test "a turn records its engine, directory, session and first and last engine messages", ctx do
    expect_prompt(self())
    sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive {:prompted, ^sid, _}, 2_000

    assert_receive {:timeline, %{event_type: "agent_started", payload: started}}, 2_000
    assert started["engine"] == "opencode"
    assert started["directory"] == ctx.repository.path
    assert started["engine_session_id"] == sid

    for id <- ["msg_a1", "msg_a2", "msg_a3"] do
      emit(sid, :step_completed, %{message_id: id, reason: "stop", cost: 0.0, tokens: %{}})
    end

    emit(sid, :agent_completed, %{})

    assert_receive {:timeline, %{event_type: "agent_turn_completed", payload: p}}, 2_000
    assert p["engine_session_id"] == sid
    assert p["engine_message_ids"] == %{"first" => "msg_a1", "last" => "msg_a3"}

    # a turn without a model call has no ids to record
    expect_prompt(self())
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "again")
    assert_receive {:prompted, ^sid, _}, 2_000
    emit(sid, :agent_completed, %{})

    assert_receive {:timeline,
                    %{event_type: "agent_turn_completed", payload: %{"engine_message_ids" => nil}}},
                   2_000
  end

  test "a channel that reached its spend limit drops wakes until the user raises it", ctx do
    {:ok, _} = Canopy.Channels.set_spend_limit(ctx.channel, 1.0)
    assert_receive {:timeline, %{event_type: "spend_limit_changed"}}, 2_000

    {:ok, _} =
      Timeline.record(%{
        channel_id: ctx.channel.id,
        agent_id: ctx.agent.id,
        event_type: "agent_turn_completed",
        payload: %{"outcome" => "ok", "cost" => 1.5, "tools" => 0, "duration_ms" => 1}
      })

    assert_receive {:timeline, %{event_type: "agent_turn_completed"}}, 2_000

    # no prompt goes out; the channel records that the limit was reached, once
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "keep going")

    assert_receive {:timeline,
                    %{
                      event_type: "spend_limit_reached",
                      payload: %{"limit" => 1.0, "spent" => 1.5}
                    }},
                   2_000

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "hello?")
    settle()
    refute_receive {:timeline, %{event_type: "spend_limit_reached"}}, 20
    refute :busy in Map.values(Runtime.status(ctx.channel.id))

    # raising the limit lets the next message through
    {:ok, _} = Canopy.Channels.set_spend_limit(ctx.channel, 5.0)
    expect_prompt(self())
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "now?")
    sid = ctx.session.engine_session_id
    assert_receive {:prompted, ^sid, _}, 2_000
  end

  test "a server whose state predates a struct field (dev code reload) heals itself", ctx do
    # simulate a reload: the running state lacks fields the new module expects
    :sys.replace_state(ctx.pid, fn state -> Map.drop(state, [:waiting, :limit_noted]) end)
    assert %{} = ChannelServer.status(ctx.pid)
    assert Map.has_key?(:sys.get_state(ctx.pid), :waiting)
  end

  # A reaction is row state with no timeline event: the server hears only
  # `{:reactions, _}` on the channel topic, and its catch-all drops it.
  describe "reactions never wake" do
    setup ctx do
      test_pid = self()

      stub(OC, :prompt_async, fn _dir, sid, body, _opts ->
        send(test_pid, {:prompted, sid, body})
        {:ok, ""}
      end)

      reviewer_session =
        Fixtures.session_fixture(%{channel: ctx.channel, agent_id: ctx.reviewer.id})

      Map.put(ctx, :reviewer_session, reviewer_session)
    end

    defp quiet!(ctx) do
      _ = :sys.get_state(ctx.pid)
      refute_received {:prompted, _, _}
      assert Runtime.status(ctx.channel.id) |> Map.values() |> Enum.all?(&(&1 == :idle))
    end

    test "the user's or an agent's reaction on a post wakes nobody", ctx do
      # the owner's own post wakes nobody
      {:ok, post} = Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "Merged the fix.")
      quiet!(ctx)

      assert {:ok, :added} = Canopy.Reactions.toggle(post.id, {:user, ctx.user.id}, "check")
      assert_receive {:reactions, _}
      quiet!(ctx)

      assert {:ok, _} =
               Canopy.MCPHelpers.call(
                 Canopy.MCP.Tools.React,
                 %{message: post.id, emoji: "thumbs_up"},
                 ctx.reviewer_session
               )

      assert_receive {:reactions, _}
      quiet!(ctx)
      settle()
      refute_receive {:prompted, _, _}, 20
    end

    test "a reaction on a thread reply wakes neither the reply's author nor the root's", ctx do
      {:ok, root} = Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "Which width?")
      # the root's own author replying wakes nobody
      {:ok, reply} = Messages.thread_reply(root.id, {:agent, ctx.agent.id}, "390px, I think.")
      quiet!(ctx)

      assert {:ok, :added} = Canopy.Reactions.add(reply.id, {:user, ctx.user.id}, "eyes")
      assert {:ok, :added} = Canopy.Reactions.add(reply.id, {:agent, ctx.reviewer.id}, "check")
      assert_receive {:reactions, %{thread_id: thread_id}}
      assert thread_id == root.id
      quiet!(ctx)
      settle()
      refute_receive {:prompted, _, _}, 20
    end

    test "a reaction leaves a chatter pause in place; the user's next message lifts it", ctx do
      {:ok, _} = Canopy.Settings.update(%{chatter_pause: true, chatter_limit: 2})
      owner_sid = ctx.session.engine_session_id

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "what do you think?")
      assert_receive {:prompted, ^owner_sid, _}, 2_000
      emit(owner_sid, :agent_completed, %{})

      {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "The index.")
      assert_receive {:prompted, ^owner_sid, _}, 2_000
      emit(owner_sid, :agent_completed, %{})

      {:ok, held} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "And more.")
      assert_receive {:chatter, :paused}, 2_000
      assert Runtime.paused?(ctx.channel.id)

      assert {:ok, :added} = Canopy.Reactions.add(held.id, {:user, ctx.user.id}, "thumbs_up")
      assert_receive {:reactions, _}
      _ = :sys.get_state(ctx.pid)
      assert Runtime.paused?(ctx.channel.id)
      settle()
      refute_received {:chatter, :resumed}
      refute_receive {:prompted, _, _}, 20

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "carry on")
      assert_receive {:chatter, :resumed}, 1_000
      assert_receive {:prompted, ^owner_sid, _}, 2_000
      refute Runtime.paused?(ctx.channel.id)
    end
  end

  describe "thread turns" do
    test "a reply in a thread starts a turn for that thread; its lines and closing text stay there",
         ctx do
      expect_prompt(self())
      sid = ctx.session.engine_session_id
      agent_id = ctx.agent.id
      # the owner's own post wakes nobody
      {:ok, root} = Messages.post_agent_message(ctx.channel.id, agent_id, "Which width?")
      root_id = root.id

      {:ok, _} =
        Runtime.post_user_message(ctx.channel.id, "what about mobile?", thread_id: root_id)

      assert_receive {:prompted, ^sid, %{parts: [%{text: text}]}}, 2_000
      assert text =~ "Thread: #{root_id}"
      assert text =~ "canopy_thread_reply"

      assert_receive {:timeline,
                      %{event_type: "agent_started", thread_id: ^root_id, in_channel: false}},
                     1_000

      assert_receive {:turn_thread, ^agent_id, ^root_id}, 1_000
      assert ChannelServer.turn_threads(ctx.pid) == %{agent_id => root_id}
      assert Runtime.turn_threads(ctx.channel.id) == %{agent_id => root_id}

      assert %{channel_id: _, agent_id: ^agent_id, thread_id: ^root_id} =
               Enum.find(Runtime.working_threads(), &(&1.thread_id == root_id))

      emit(sid, :text_done, %{message_id: "m", part_id: "p1", text: "Mobile is 390px."})
      emit(sid, :agent_completed, %{})

      assert_receive {:timeline,
                      %{
                        event_type: "agent_turn_completed",
                        thread_id: ^root_id,
                        in_channel: false,
                        payload: %{"thread_id" => ^root_id}
                      }},
                     2_000

      # the final text answers in the thread, as a reply that wakes nobody
      assert_receive {:timeline,
                      %{
                        event_type: "message",
                        in_channel: false,
                        message: %{kind: "reply", body: "Mobile is 390px.", thread_id: ^root_id}
                      }},
                     2_000

      assert_receive {:turn_thread, ^agent_id, nil}, 1_000
      assert ChannelServer.turn_threads(ctx.pid) == %{}
      settle()
      refute_receive {:prompted, _, _}, 20
    end

    test "wakes merged from two threads make a channel turn; from one thread, a thread turn",
         ctx do
      expect_prompt(self(), 3)
      sid = ctx.session.engine_session_id
      {:ok, a} = Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "thread a")
      {:ok, b} = Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "thread b")

      # a channel turn is running; two threads' replies queue behind it and merge
      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "first")
      assert_receive {:prompted, ^sid, _}, 2_000
      assert_receive {:timeline, %{event_type: "agent_started", thread_id: nil}}, 1_000

      {:ok, in_a} = Runtime.post_user_message(ctx.channel.id, "in a", thread_id: a.id)
      {:ok, in_b} = Runtime.post_user_message(ctx.channel.id, "in b", thread_id: b.id)
      emit(sid, :agent_completed, %{})

      assert_receive {:prompted, ^sid, %{parts: [%{text: text}]}}, 2_000

      # the channel turn's prompt carries no one thread's instructions, and
      # lists every message with where to answer it
      refute text =~ "not canopy_message_send"
      refute text =~ "Thread: "
      assert text =~ "not tied to one thread"

      assert text =~
               "- #{in_a.id}, in thread #{a.id}: read it with canopy_messages_read thread=#{a.id}"

      assert text =~ "- #{in_b.id}, in thread #{b.id}"

      assert_receive {:timeline,
                      %{event_type: "agent_started", thread_id: nil, in_channel: true}},
                     1_000

      assert ChannelServer.turn_threads(ctx.pid) == %{}

      # two replies in one thread keep its scope
      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "a again", thread_id: a.id)
      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "and again", thread_id: a.id)
      emit(sid, :agent_completed, %{})

      assert_receive {:prompted, ^sid, %{parts: [%{text: text}]}}, 2_000
      assert text =~ "Thread: #{a.id}"
      refute text =~ "not tied to one thread"
      a_id = a.id
      assert_receive {:timeline, %{event_type: "agent_started", thread_id: ^a_id}}, 1_000
      assert ChannelServer.turn_threads(ctx.pid) == %{ctx.agent.id => a_id}
    end

    test "a thread's wake merged with the channel's makes a channel turn listing both", ctx do
      expect_prompt(self(), 2)
      sid = ctx.session.engine_session_id
      {:ok, a} = Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "thread a")

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "first")
      assert_receive {:prompted, ^sid, _}, 2_000

      {:ok, in_a} = Runtime.post_user_message(ctx.channel.id, "in a", thread_id: a.id)
      {:ok, plain} = Runtime.post_user_message(ctx.channel.id, "and in the channel")
      emit(sid, :agent_completed, %{})

      assert_receive {:prompted, ^sid, %{parts: [%{text: text}]}}, 2_000
      assert text =~ "Message ID: #{plain.id}"
      assert text =~ "post your findings with canopy_message_send"
      assert text =~ "- #{in_a.id}, in thread #{a.id}"

      assert text =~
               "- #{plain.id}, in the channel: answer in the channel with canopy_message_send"
    end

    test "a busy agent's posts in a thread and in the channel wake as one channel turn",
         ctx do
      %{channel: channel, agent: owner, reviewer: reviewer, session: session} = ctx
      test_pid = self()

      stub(OC, :prompt_async, fn _dir, sid, body, _opts ->
        send(test_pid, {:prompted, sid, body})
        {:ok, ""}
      end)

      stub(OC, :create_session, fn _dir, _body, _opts -> {:ok, %{"id" => "ses_rev_mixed"}} end)

      {:ok, root} = Messages.post_user_message(channel.id, ctx.user.id, "root")
      sid = session.engine_session_id
      assert_receive {:prompted, ^sid, _}, 2_000

      # mid-turn, the owner mentions the reviewer in the thread, then in the channel
      {:ok, in_thread} =
        Messages.thread_reply(root.id, {:agent, owner.id}, "@#{reviewer.name} in the thread")

      {:ok, in_channel} =
        Messages.post_agent_message(channel.id, owner.id, "@#{reviewer.name} in the channel")

      emit(sid, :agent_completed, %{})

      assert_receive {:prompted, "ses_rev_mixed", %{parts: [%{text: text} | _]}}, 2_000
      refute text =~ "not canopy_message_send"
      assert text =~ "- #{in_thread.id}, in thread #{root.id}"
      assert text =~ "- #{in_channel.id}, in the channel"
    end

    test "an agent error in a thread turn stays in the thread", ctx do
      expect_prompt(self())
      sid = ctx.session.engine_session_id
      {:ok, root} = Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "root")
      root_id = root.id
      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go", thread_id: root_id)
      assert_receive {:prompted, ^sid, _}, 2_000

      emit(sid, :agent_error, %{error: %{"name" => "Boom"}})

      assert_receive {:timeline,
                      %{event_type: "agent_error", thread_id: ^root_id, in_channel: false}},
                     2_000
    end
  end

  test "a passed turn posts no reply and the summary says so", ctx do
    expect_prompt(self())
    sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "thanks, all good")
    assert_receive {:prompted, ^sid, _}, 2_000

    assert :ok = Runtime.pass(ctx.channel.id, sid, "just an acknowledgement")
    assert {:error, :no_turn} = Runtime.pass(ctx.channel.id, "ses_nope", nil)

    emit(sid, :text_done, %{message_id: "m", part_id: "p1", text: "Acknowledged, nothing to do."})
    emit(sid, :agent_completed, %{})

    assert_receive {:timeline, %{event_type: "agent_turn_completed", payload: payload}}, 2_000
    assert payload["passed"] == true
    assert payload["note"] == "just an acknowledgement"
    settle()
    refute_receive {:timeline, %{event_type: "message", message: %{kind: "reply"}}}, 20
    assert_receive {:agent_status, _, :idle}, 1_000
  end

  test "a user message wakes the owner on its existing session with the wake prompt and tools map",
       ctx do
    expect_prompt(self())

    {:ok, message} = Runtime.post_user_message(ctx.channel.id, "please look at the retries")

    sid = ctx.session.engine_session_id
    assert_receive {:prompted, ^sid, body}, 2_000

    # the repository's shared notes exist before the first prompt
    assert File.read!(Canopy.Notes.shared_path(ctx.repository.path)) =~ "# Shared notes"
    assert [%{type: "text", text: text}] = body.parts
    assert text =~ "Message ID: #{message.id}"
    # short messages ride along in the wake prompt, so no read is needed
    assert text =~ "Message text:\nplease look at the retries"
    # every Canopy tool, less the personal assistant's and (the vault off) the
    # memory vault's
    assert body.tools ==
             Map.put(
               Map.new(
                 Canopy.MCP.Server.assistant_only_tools() ++ Canopy.MCP.Server.vault_tools(),
                 &{"canopy_#{&1}", false}
               ),
               "canopy_*",
               true
             )

    assert body.system =~ "@#{ctx.agent.name}"
    assert body.agent == "build"

    assert_receive {:timeline, %{event_type: "agent_started"}}, 1_000
    assert_receive {:agent_status, agent_id, :busy}, 1_000
    assert agent_id == ctx.agent.id
    assert %{status: "busy"} = AgentSessions.get!(ctx.session.id)
    assert ChannelServer.status(ctx.pid) == %{ctx.agent.id => :busy}
  end

  test "a mention wakes the mentioned member, creating its session and registering MCP once",
       ctx do
    reviewer = ctx.reviewer
    test_pid = self()

    expect(OC, :create_session, fn dir, %{title: title, agent: "build"}, _opts ->
      assert dir == ctx.repository.path
      assert title =~ "@#{reviewer.name}"
      {:ok, %{"id" => "ses_reviewer_new"}}
    end)

    expect_prompt(test_pid)

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{reviewer.name} can you check this?")

    assert_receive {:prompted, "ses_reviewer_new", body}, 2_000
    assert body.system =~ "@#{reviewer.name}"

    assert %{engine_session_id: "ses_reviewer_new"} =
             AgentSessions.get_root(ctx.channel.id, reviewer.id)
  end

  test "prompts queue while the agent is busy and drain when the turn completes", ctx do
    expect_prompt(self(), 2)
    sid = ctx.session.engine_session_id

    {:ok, m1} = Runtime.post_user_message(ctx.channel.id, "first")
    assert_receive {:prompted, ^sid, %{parts: [%{text: t1}]}}, 2_000
    assert t1 =~ m1.id

    {:ok, m2} = Runtime.post_user_message(ctx.channel.id, "second")
    settle()
    refute_receive {:prompted, ^sid, _}, 20

    emit(sid, :agent_completed, %{})
    assert_receive {:prompted, ^sid, %{parts: [%{text: t2}]}}, 2_000
    assert t2 =~ m2.id
  end

  test "execution events become telemetry, a stored reply, and a turn summary", ctx do
    expect_prompt(self())
    sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive {:prompted, ^sid, _}, 2_000

    emit(sid, :tool_started, %{
      call_id: "c1",
      tool: "read",
      status: :running,
      input: %{},
      title: nil,
      message_id: "m",
      part_id: "p1"
    })

    emit(sid, :tool_completed, %{
      call_id: "c1",
      tool: "read",
      status: :ok,
      input: %{},
      title: "README.md",
      output: "...",
      error: nil,
      metadata: %{},
      time: %{},
      message_id: "m",
      part_id: "p1"
    })

    # file.edited has no session id on the wire; it must still land on the busy turn
    Phoenix.PubSub.broadcast(
      Canopy.PubSub,
      EventStream.repository_topic(ctx.repository.id),
      {:engine_event, oc_event(nil, :file_changed, %{path: "/repo/lib/a.ex"})}
    )

    emit(sid, :text_done, %{message_id: "m", part_id: "p2", text: "Step 1: looking."})
    emit(sid, :text_done, %{message_id: "m", part_id: "p3", text: "I found the bug in a.ex."})
    emit(sid, :turn_usage, %{message_id: "m", cost: 0.0025, tokens: %{}, finish: "stop"})

    assert_receive {:telemetry, agent_id, %Event{type: :tool_completed}}, 1_000
    assert agent_id == ctx.agent.id

    # the runtime folds the card as events arrive; finished text parts are
    # kept with the tools, so the card can show them in place
    card = ChannelServer.telemetry(ctx.pid, ctx.agent.id)

    assert [
             %{kind: :tool, key: "c1", status: :ok, changed: false},
             %{kind: :text, label: "Step 1: looking."},
             %{kind: :text, label: "I found the bug in a.ex."}
           ] = card.entries

    assert [%{path: "/repo/lib/a.ex"}] = card.files
    assert is_integer(card.started_at)

    emit(sid, :agent_completed, %{})

    assert_receive {:timeline,
                    %{
                      event_type: "message",
                      message: %{kind: "reply", body: "I found the bug in a.ex."}
                    }},
                   2_000

    assert_receive {:timeline, %{event_type: "agent_turn_completed", payload: payload}}, 2_000
    assert payload["tools"] == 1
    assert payload["files"] == ["/repo/lib/a.ex"]

    # the narration stays on the card in place; the closing text is the reply
    assert [
             %{"kind" => "tool", "status" => "ok", "label" => "README.md", "category" => "read"},
             %{"kind" => "text", "label" => "Step 1: looking."}
           ] = payload["activity"]

    assert %{"v" => 2, "tallies" => %{"read" => 1}, "files" => [%{"path" => "/repo/lib/a.ex"}]} =
             payload["activity_meta"]

    # the turn names the reply it posted, so the reply links back to the card
    assert [reply_id] = payload["message_ids"]

    # the summary is recorded before the reply so its card sits above the message
    [summary, reply] =
      Timeline.list(ctx.channel.id, types: ["agent_turn_completed", "message"]) |> Enum.take(-2)

    assert summary.event_type == "agent_turn_completed"
    assert reply.event_type == "message"
    assert reply.ref_id == reply_id
    # the read's output is a detail, stored apart from the payload
    assert %{"c1" => %{"output" => "..."}} = ActivityDetails.fetch(summary.id)
    assert_in_delta payload["cost"], 0.0025, 0.00001
    assert payload["outcome"] == "ok"
    assert_receive {:agent_status, _, :idle}, 1_000
    assert %{status: "idle"} = AgentSessions.get!(ctx.session.id)
    assert ChannelServer.telemetry(ctx.pid, ctx.agent.id).entries == []
  end

  test "a long turn keeps its first rows and exact tallies; broadcasts carry excerpts", ctx do
    expect_prompt(self())
    sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive {:prompted, ^sid, _}, 2_000

    big = Enum.map_join(1..1_000, "\n", &"log line #{&1}")

    for i <- 1..250 do
      emit(sid, :tool_started, %{
        call_id: "c#{i}",
        tool: "bash",
        input: %{"command" => "echo #{i}"}
      })

      emit(sid, :tool_completed, %{
        call_id: "c#{i}",
        tool: "bash",
        status: :ok,
        input: %{"command" => "echo #{i}"},
        output: if(i == 1, do: big, else: "#{i}"),
        metadata: %{"output" => big, "exit" => 0},
        exit_code: 0,
        time: %{}
      })
    end

    # the first call's output went out cut to its head and tail, stamped
    assert_receive {:telemetry, _, %Event{type: :tool_completed, data: %{call_id: "c1"} = data}},
                   2_000

    assert data.output_lines == 1_000
    assert length(String.split(data.output, "\n")) == 121
    assert data.metadata == %{}
    assert is_integer(data.at)

    # the view that mounts now gets the folded card
    card = Runtime.telemetry(ctx.channel.id, ctx.agent.id)
    assert card.tool_count == 250
    assert hd(card.entries).key == "c1"

    emit(sid, :agent_completed, %{})
    assert_receive {:timeline, %{event_type: "agent_turn_completed"} = summary}, 5_000

    payload = summary.payload
    assert payload["tools"] == 250
    assert payload["activity_meta"]["tallies"] == %{"shell" => 250}
    assert payload["activity_meta"]["dropped"] == 0
    assert length(payload["activity"]) == 250
    assert %{"key" => "c1", "fact" => "exit 0"} = hd(payload["activity"])

    details = ActivityDetails.fetch(summary.id)
    assert map_size(details) == 250
    assert details["c1"]["output_lines"] == 1_000
    assert details["c1"]["truncated"] == true
  end

  test "the turn summary lists the messages the agent posted during the turn", ctx do
    expect_prompt(self())
    sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive {:prompted, ^sid, _}, 2_000

    {:ok, first} = Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "Looking.")
    {:ok, second} = Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "Found it.")
    emit(sid, :text_done, %{message_id: "m", part_id: "p", text: "Recap."})
    emit(sid, :agent_completed, %{})

    assert_receive {:timeline, %{event_type: "agent_turn_completed", payload: payload}}, 2_000
    assert payload["message_ids"] == [first.id, second.id]
    # it posted through the tools, so the closing text is a recap, not a reply
    assert payload["final_text"] == "Recap."
  end

  test "an agent error ends the turn with an error status and event", ctx do
    expect_prompt(self())
    sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive {:prompted, ^sid, _}, 2_000

    emit(sid, :agent_error, %{
      error: %{"name" => "ProviderAuthError", "data" => %{"message" => "bad key"}}
    })

    assert_receive {:timeline, %{event_type: "agent_error", payload: %{"reason" => "bad key"}}},
                   2_000

    assert_receive {:timeline,
                    %{event_type: "agent_turn_completed", payload: %{"outcome" => "error"}}},
                   2_000

    assert %{status: "error", last_error: "bad key"} = AgentSessions.get!(ctx.session.id)
  end

  test "permission requests are recorded from events and answered through the client", ctx do
    expect_prompt(self())
    sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "edit something")
    assert_receive {:prompted, ^sid, _}, 2_000

    request = %{
      "id" => "per_123",
      "sessionID" => sid,
      "permission" => "edit",
      "patterns" => ["notes.txt"],
      "metadata" => %{"diff" => "+perm: test"},
      "tool" => %{"messageID" => "m", "callID" => "c9"}
    }

    emit(sid, :approval_required, %{request: request})
    assert_receive {:timeline, %{event_type: "permission_requested", ref_id: pr_id}}, 2_000

    pr = PermissionRequests.get!(pr_id)
    assert pr.status == "pending"
    assert pr.metadata["diff"] == "+perm: test"
    assert pr.tool_call_id == "c9"
    assert pr.agent_session_id == ctx.session.id

    expect(OC, :reply_permission, fn _dir, "per_123", :once, _opts -> {:ok, true} end)
    assert {:ok, %{status: "once"}} = Runtime.respond_permission(ctx.channel.id, pr.id, :once)
    assert_receive {:timeline, %{event_type: "permission_resolved"}}, 2_000

    # a late approval_resolved event for the same request is a no-op
    emit(sid, :approval_resolved, %{request_id: "per_123", reply: "once"})
    Process.sleep(50)
    assert PermissionRequests.get!(pr.id).status == "once"
  end

  test "a handoff wakes the target, and acceptance wakes the previous owner", ctx do
    reviewer = ctx.reviewer
    owner_sid = ctx.session.engine_session_id
    test_pid = self()

    expect(OC, :create_session, fn _dir, _body, _opts -> {:ok, %{"id" => "ses_reviewer_ho"}} end)
    expect_prompt(test_pid, 2)

    {:ok, handoff} =
      Handoffs.request(%{
        channel_id: ctx.channel.id,
        task_id: ctx.task.id,
        from_agent_id: ctx.agent.id,
        to_agent_id: reviewer.id,
        summary: "race isolated",
        reason: "needs db work",
        suggested_next_step: "add uniqueness"
      })

    assert_receive {:prompted, "ses_reviewer_ho", %{parts: [%{text: text}]}}, 2_000
    assert text =~ "Handoff ID: #{handoff.id}"

    # the reviewer finishes inspecting and accepts
    emit("ses_reviewer_ho", :agent_completed, %{})
    {:ok, _} = Handoffs.accept(Handoffs.get!(handoff.id))
    assert_receive {:prompted, ^owner_sid, %{parts: [%{text: text}]}}, 2_000
    assert text =~ "accepted your handoff"
    assert_receive {:timeline, %{event_type: "owner_changed"}}, 2_000

    # the previous owner finishes its turn (one turn at a time per channel)
    emit(owner_sid, :agent_completed, %{})
    assert_receive {:agent_status, _, :idle}, 2_000

    # the server refreshed the channel: a user message now wakes the new owner
    expect_prompt(test_pid)
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "how is it going?")
    assert_receive {:prompted, "ses_reviewer_ho", _}, 2_000
  end

  test "abort goes to the agent's session and telemetry is empty for unknown agents", ctx do
    sid = ctx.session.engine_session_id
    expect(OC, :abort, fn _dir, ^sid, _opts -> {:ok, true} end)
    assert {:ok, true} = Runtime.abort(ctx.channel.id, ctx.agent.id)
    assert {:error, :no_session} = ChannelServer.abort(ctx.pid, "agt_nobody")
    assert Runtime.telemetry(ctx.channel.id, "agt_nobody").entries == []
  end

  test "an agent's turn aborted by the user closes as stopped, not as an error", ctx do
    test_pid = self()

    stub(OC, :prompt_async, fn _dir, sid, body, _opts ->
      send(test_pid, {:prompted, sid, body})
      {:ok, ""}
    end)

    sid = ctx.session.engine_session_id
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive {:prompted, ^sid, _}, 2_000

    expect(OC, :abort, fn _dir, ^sid, _opts -> {:ok, true} end)
    assert {:ok, true} = Runtime.abort(ctx.channel.id, ctx.agent.id)

    # OpenCode reports the abort as an error
    emit(sid, :agent_error, %{error: %{"data" => %{"message" => "Aborted"}}})

    assert_receive {:timeline,
                    %{event_type: "agent_turn_completed", payload: %{"outcome" => "stopped"}}},
                   2_000

    refute_received {:timeline, %{event_type: "agent_error"}}
    assert %{status: "idle", last_error: nil} = AgentSessions.get!(ctx.session.id)
  end

  test "MCP registration is added when missing, and once per boot even when OpenCode still has one" do
    fresh = Fixtures.scenario()
    Timeline.subscribe(fresh.channel.id)
    stub(OC, :mcp_status, fn _dir, _opts -> {:ok, %{}} end)

    expect(OC, :add_mcp, fn _dir, "canopy", config, _opts ->
      assert config.type == "remote"
      assert config.url =~ "/mcp"
      assert config.headers["Authorization"] =~ "Bearer "
      {:ok, %{"canopy" => %{"status" => "connected"}}}
    end)

    expect_prompt(self(), 2)
    {:ok, _} = Runtime.ensure_channel(fresh.channel.id, start_stream: false)
    on_exit(fn -> Runtime.stop_channel(fresh.channel.id) end)

    {:ok, _} = Runtime.post_user_message(fresh.channel.id, "one")
    assert_receive {:prompted, _, _}, 2_000
    emit(fresh.session.engine_session_id, :agent_completed, %{})
    {:ok, _} = Runtime.post_user_message(fresh.channel.id, "two")
    assert_receive {:prompted, _, _}, 2_000

    # A second channel in the same repository, this boot: nothing to re-post.
    sibling =
      Fixtures.channel_fixture(%{
        repository_id: fresh.repository.id,
        owner_agent_id: fresh.agent.id
      })

    Fixtures.session_fixture(%{channel: sibling, agent_id: fresh.agent.id})
    stub(OC, :mcp_status, fn _dir, _opts -> {:ok, %{"canopy" => %{"status" => "connected"}}} end)
    expect_prompt(self())
    {:ok, _} = Runtime.ensure_channel(sibling.id, start_stream: false)
    on_exit(fn -> Runtime.stop_channel(sibling.id) end)
    {:ok, _} = Runtime.post_user_message(sibling.id, "three")
    assert_receive {:prompted, _, _}, 2_000

    # A registration left over from an earlier Canopy boot is reposted so
    # OpenCode picks up the current tool list.
    stale = Fixtures.scenario()
    Timeline.subscribe(stale.channel.id)

    expect(OC, :add_mcp, fn _dir, "canopy", _config, _opts ->
      {:ok, %{"canopy" => %{"status" => "connected"}}}
    end)

    expect_prompt(self())
    {:ok, _} = Runtime.ensure_channel(stale.channel.id, start_stream: false)
    on_exit(fn -> Runtime.stop_channel(stale.channel.id) end)
    {:ok, _} = Runtime.post_user_message(stale.channel.id, "four")
    assert_receive {:prompted, _, _}, 2_000
    assert Canopy.MCP.registered_this_boot?(stale.repository.id)
  end

  test "messages posted by agents through contexts route like any other", ctx do
    # an agent post mentioning the reviewer wakes the reviewer, not the poster
    reviewer = ctx.reviewer
    expect(OC, :create_session, fn _dir, _body, _opts -> {:ok, %{"id" => "ses_rev_2"}} end)
    expect_prompt(self())

    {:ok, _} =
      Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "@#{reviewer.name} please review")

    assert_receive {:prompted, "ses_rev_2", _}, 2_000
    settle()
    refute_receive {:prompted, _, _}, 20
  end

  describe "default models" do
    # a turn whose context passes the 40k cap, so the session compacts after it
    defp big_turn(sid) do
      emit(sid, :step_completed, %{
        part_id: "big-" <> Fixtures.unique_suffix(),
        reason: "stop",
        cost: 0.02,
        tokens: %{"input" => 5_000, "output" => 80, "cache" => %{"read" => 40_000}}
      })

      emit(sid, :agent_completed, %{})
    end

    test "an agent without a model is prompted with the OpenCode default, read every turn", ctx do
      expect_prompt(self(), 3)
      sid = ctx.session.engine_session_id

      # no default: no model, OpenCode picks
      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "one")
      assert_receive {:prompted, ^sid, body}, 2_000
      refute Map.has_key?(body, :model)
      emit(sid, :agent_completed, %{})

      assert_receive {:timeline,
                      %{
                        event_type: "agent_turn_completed",
                        payload: %{"model" => "opencode default"}
                      }},
                     2_000

      {:ok, _} =
        Canopy.Settings.put_default_model("opencode", %{
          model_provider: "opencode",
          model_id: "gpt-5-nano"
        })

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "two")
      assert_receive {:prompted, ^sid, body}, 2_000
      assert body.model == %{providerID: "opencode", modelID: "gpt-5-nano"}
      emit(sid, :agent_completed, %{})

      assert_receive {:timeline, %{event_type: "agent_turn_completed", payload: payload}}, 2_000
      assert payload["model"] == "opencode/gpt-5-nano"
      assert payload["model_source"] == "default"

      # changing the default between turns changes the next prompt, no reset
      {:ok, _} =
        Canopy.Settings.put_default_model("opencode", %{
          model_provider: "opencode",
          model_id: "big-pickle"
        })

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "three")
      assert_receive {:prompted, ^sid, body}, 2_000
      assert body.model == %{providerID: "opencode", modelID: "big-pickle"}
    end

    test "compaction summarizes with the Canopy default when the agent has no model", ctx do
      test_pid = self()
      sid = ctx.session.engine_session_id

      {:ok, _} =
        Canopy.Settings.put_default_model("opencode", %{
          model_provider: "opencode",
          model_id: "gpt-5-nano"
        })

      stub(OC, :prompt_async, fn _dir, _sid, _body, _opts -> {:ok, ""} end)

      expect(OC, :summarize, fn _dir, ^sid, model, _opts ->
        send(test_pid, {:compacted, model})
        {:ok, true}
      end)

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
      big_turn(sid)

      assert_receive {:compacted, %{providerID: "opencode", modelID: "gpt-5-nano"}}, 2_000
    end

    test "with no model, no default, and no server default, compaction is skipped", ctx do
      test_pid = self()
      sid = ctx.session.engine_session_id

      stub(OC, :prompt_async, fn _dir, _sid, _body, _opts -> {:ok, ""} end)
      stub(OC, :providers, fn _opts -> {:ok, %{"providers" => [], "default" => %{}}} end)

      stub(OC, :summarize, fn _dir, _sid, _model, _opts ->
        send(test_pid, :compacted)
        {:ok, true}
      end)

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
      big_turn(sid)

      assert_receive {:timeline, %{event_type: "agent_turn_completed"}}, 2_000
      settle()
      refute_receive :compacted, 20
      settle()
      refute_receive {:timeline, %{event_type: "session_compacted"}}, 20
    end
  end

  describe "team mentions" do
    # The reviewer plus three more agents, all in the channel with a session
    # each; the owner is not on the team.
    setup ctx do
      extra =
        for n <- ~w(a b c),
            do: Fixtures.agent_fixture(%{name: "#{n}-#{Fixtures.unique_suffix()}"})

      Enum.each(extra, &({:ok, _} = Canopy.Channels.add_agent(ctx.channel, &1)))
      members = Enum.sort_by([ctx.reviewer | extra], & &1.name)
      team = Fixtures.team_fixture(members, name: "crew-#{Fixtures.unique_suffix()}")

      sids =
        Map.new(members, fn agent ->
          session = Fixtures.session_fixture(%{channel: ctx.channel, agent_id: agent.id})
          {agent.id, session.engine_session_id}
        end)

      test_pid = self()

      stub(OC, :prompt_async, fn _dir, sid, _body, _opts ->
        send(test_pid, {:prompted, sid})
        {:ok, ""}
      end)

      %{team: team, team_members: members, sids: sids}
    end

    test "a user's team mention wakes every member and counts as one turn", ctx do
      {:ok, _} =
        Canopy.Settings.update(%{serialize_turns: false, chatter_pause: true, chatter_limit: 2})

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.team.name} look at #42")

      for agent <- ctx.team_members do
        sid = ctx.sids[agent.id]
        assert_receive {:prompted, ^sid}, 2_000
      end

      assert :sys.get_state(ctx.pid).chatter == 1
      Enum.each(ctx.team_members, &emit(ctx.sids[&1.id], :agent_completed, %{}))

      # the second turn of the budget is still free: a member's post wakes the owner
      owner_sid = ctx.session.engine_session_id
      {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "found it")
      assert_receive {:prompted, ^owner_sid}, 2_000
      refute Runtime.paused?(ctx.channel.id)

      # the third pauses
      a = List.last(ctx.team_members)
      {:ok, _} = Messages.post_agent_message(ctx.channel.id, a.id, "@#{ctx.agent.name} and this")
      assert_receive {:chatter, :paused}, 2_000
    end

    test "an agent's team mention is one turn; an agent also named is charged on its own",
         ctx do
      {:ok, _} =
        Canopy.Settings.update(%{serialize_turns: false, chatter_pause: true, chatter_limit: 3})

      owner_sid = ctx.session.engine_session_id

      # the owner wakes as a named agent, the team (minus the sender) as one turn
      {:ok, _} =
        Messages.post_agent_message(
          ctx.channel.id,
          ctx.reviewer.id,
          "@#{ctx.team.name} and @#{ctx.agent.name}: plan attached"
        )

      assert_receive {:prompted, ^owner_sid}, 2_000

      for agent <- ctx.team_members, agent.id != ctx.reviewer.id do
        sid = ctx.sids[agent.id]
        assert_receive {:prompted, ^sid}, 2_000
      end

      reviewer_sid = ctx.sids[ctx.reviewer.id]
      refute_received {:prompted, ^reviewer_sid}
      assert :sys.get_state(ctx.pid).chatter == 2

      # one more turn fits, the next mention of the team pauses before anyone wakes
      emit(owner_sid, :agent_completed, %{})

      {:ok, _} =
        Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "@#{ctx.reviewer.name} ok")

      assert_receive {:prompted, ^reviewer_sid}, 2_000
      emit(reviewer_sid, :agent_completed, %{})

      {:ok, _} =
        Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "@#{ctx.team.name} again")

      assert_receive {:chatter, :paused}, 2_000
      settle()
      refute_receive {:prompted, _}, 20
    end

    test "with turns serialized, team wakes queue in order and never pause the team", ctx do
      {:ok, _} =
        Canopy.Settings.update(%{serialize_turns: true, chatter_pause: true, chatter_limit: 1})

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@#{ctx.team.name} look at #42")

      for agent <- ctx.team_members do
        sid = ctx.sids[agent.id]
        assert_receive {:prompted, ^sid}, 2_000
        settle()
        refute_receive {:prompted, _}, 20
        emit(sid, :agent_completed, %{})
      end

      refute_received {:chatter, :paused}
      assert :sys.get_state(ctx.pid).chatter == 1
    end
  end

  describe "@here" do
    # The owner, the reviewer and three more agents, all in the channel with a
    # session each.
    setup ctx do
      extra =
        for n <- ~w(a b c),
            do: Fixtures.agent_fixture(%{name: "#{n}-#{Fixtures.unique_suffix()}"})

      Enum.each(extra, &({:ok, _} = Canopy.Channels.add_agent(ctx.channel, &1)))

      sids =
        Map.new([ctx.reviewer | extra], fn agent ->
          session = Fixtures.session_fixture(%{channel: ctx.channel, agent_id: agent.id})
          {agent.id, session.engine_session_id}
        end)
        |> Map.put(ctx.agent.id, ctx.session.engine_session_id)

      test_pid = self()

      stub(OC, :prompt_async, fn _dir, sid, _body, _opts ->
        send(test_pid, {:prompted, sid})
        {:ok, ""}
      end)

      %{extra: extra, sids: sids}
    end

    # Each prompted agent posts an unaddressed answer and ends its turn, until
    # nobody else is prompted. Returns the session ids that were prompted.
    defp answer_all(ctx, by_sid, seen) do
      receive do
        {:prompted, sid} ->
          {:ok, _} = Messages.post_agent_message(ctx.channel.id, by_sid[sid], "on it")
          emit(sid, :agent_completed, %{})
          answer_all(ctx, by_sid, MapSet.put(seen, sid))
      after
        1_000 -> seen
      end
    end

    defp assert_prompted(ctx, agents) do
      for agent <- agents do
        sid = ctx.sids[agent.id]
        assert_receive {:prompted, ^sid}, 2_000
      end
    end

    test "an agent's @here wakes everyone else and costs one turn", ctx do
      {:ok, _} =
        Canopy.Settings.update(%{serialize_turns: false, chatter_pause: true, chatter_limit: 5})

      {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "@here plan ready")

      assert_prompted(ctx, [ctx.agent | ctx.extra])
      reviewer_sid = ctx.sids[ctx.reviewer.id]
      refute_received {:prompted, ^reviewer_sid}
      assert :sys.get_state(ctx.pid).chatter == 1
    end

    test "chatter_spent?/1 forecasts a held wake; at the limit @here's wakes wait together",
         ctx do
      {:ok, _} =
        Canopy.Settings.update(%{serialize_turns: false, chatter_pause: true, chatter_limit: 2})

      [a | _] = ctx.extra
      owner_sid = ctx.sids[ctx.agent.id]
      reviewer_sid = ctx.sids[ctx.reviewer.id]

      # no server, no spend; a fresh server has its whole budget
      refute Runtime.chatter_spent?(Fixtures.channel_fixture().id)
      refute Runtime.chatter_spent?(ctx.channel.id)

      {:ok, _} =
        Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "@#{ctx.agent.name} go")

      assert_receive {:prompted, ^owner_sid}, 2_000
      emit(owner_sid, :agent_completed, %{})
      refute Runtime.chatter_spent?(ctx.channel.id)

      {:ok, _} =
        Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "@#{ctx.reviewer.name} back")

      assert_receive {:prompted, ^reviewer_sid}, 2_000
      emit(reviewer_sid, :agent_completed, %{})
      settle()

      # spent, though nothing is held yet
      assert Runtime.chatter_spent?(ctx.channel.id)
      refute Runtime.paused?(ctx.channel.id)

      {:ok, _} = Messages.post_agent_message(ctx.channel.id, a.id, "@here all of you")
      assert_receive {:chatter, :paused}, 2_000
      settle()
      refute_receive {:prompted, _}, 20
      assert Runtime.chatter_spent?(ctx.channel.id)

      # released together, against a fresh budget, as one turn
      :ok = Runtime.continue(ctx.channel.id)
      assert_prompted(ctx, [ctx.agent, ctx.reviewer | ctx.extra -- [a]])
      assert :sys.get_state(ctx.pid).chatter == 1
      refute Runtime.chatter_spent?(ctx.channel.id)
    end

    test "a user's post resets a spent budget, and a user's @here wakes everyone", ctx do
      {:ok, _} =
        Canopy.Settings.update(%{serialize_turns: false, chatter_pause: true, chatter_limit: 1})

      owner_sid = ctx.sids[ctx.agent.id]

      {:ok, _} =
        Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "@#{ctx.agent.name} go")

      assert_receive {:prompted, ^owner_sid}, 2_000
      emit(owner_sid, :agent_completed, %{})
      settle()
      assert Runtime.chatter_spent?(ctx.channel.id)

      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@here standup")
      assert_prompted(ctx, [ctx.agent, ctx.reviewer | ctx.extra])
      refute_received {:chatter, :paused}
      assert :sys.get_state(ctx.pid).chatter == 1
    end

    test "an agent's @name plus @here costs two turns: one for the name, one for @here", ctx do
      {:ok, _} =
        Canopy.Settings.update(%{serialize_turns: false, chatter_pause: true, chatter_limit: 9})

      [a | _] = ctx.extra

      {:ok, _} =
        Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "@#{a.name} and @here")

      assert_prompted(ctx, [ctx.agent | ctx.extra])
      settle()
      assert :sys.get_state(ctx.pid).chatter == 2
    end

    test "with everyone also named directly, @here adds no turn", ctx do
      {:ok, _} =
        Canopy.Settings.update(%{serialize_turns: false, chatter_pause: true, chatter_limit: 9})

      others = [ctx.agent | ctx.extra]
      names = Enum.map_join(others, " ", &("@" <> &1.name))

      {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, names <> " @here")

      assert_prompted(ctx, others)
      settle()
      assert :sys.get_state(ctx.pid).chatter == length(others)
    end

    test "a user's @here reaches everyone even when their answers spend the budget", ctx do
      # Serialized turns, a small limit: each woken agent answers unaddressed,
      # which wakes the owner. Those owner turns count; the @here was the
      # user's and must still reach every member.
      {:ok, _} =
        Canopy.Settings.update(%{serialize_turns: true, chatter_pause: true, chatter_limit: 2})

      by_sid = Map.new(ctx.sids, fn {agent_id, sid} -> {sid, agent_id} end)
      {:ok, _} = Runtime.post_user_message(ctx.channel.id, "@here standup")

      prompted = answer_all(ctx, by_sid, MapSet.new())

      everyone = MapSet.new([ctx.agent, ctx.reviewer | ctx.extra], &ctx.sids[&1.id])

      assert MapSet.subset?(everyone, prompted),
             "never woken: #{inspect(MapSet.difference(everyone, prompted) |> Enum.map(&by_sid[&1]))}"
    end

    test "a wake merged into an @here wake in line keeps @here's charge", ctx do
      # Serialized turns. The reviewer's @here starts @a-… first (name order)
      # and pays for itself; the owner waits in line with @here's key. When
      # @a's turn ends, its unaddressed answer wakes the owner, which merges
      # into that entry. The merged turn is still the one @here paid for: it
      # costs nothing more, and a spent budget would not hold it.
      {:ok, _} =
        Canopy.Settings.update(%{serialize_turns: true, chatter_pause: true, chatter_limit: 2})

      [a | _] = ctx.extra
      a_sid = ctx.sids[a.id]
      owner_sid = ctx.sids[ctx.agent.id]

      {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "@here plan ready")
      assert_receive {:prompted, ^a_sid}, 2_000

      {:ok, _} = Messages.post_agent_message(ctx.channel.id, a.id, "on it")
      emit(a_sid, :agent_completed, %{})

      assert_receive {:prompted, ^owner_sid}, 2_000
      state = :sys.get_state(ctx.pid)
      assert state.chatter == 1
      refute List.keymember?(state.waiting ++ List.wrap(state.paused), {:root, ctx.agent.id}, 0)
    end

    test "with turns serialized, a wake an answer causes waits behind @here's line", ctx do
      # The reviewer's @here lines up @a-…, the owner, @b-… and @c-… (name
      # order). @a names the reviewer mid-turn; that wake goes out when @a's
      # turn ends, at the end of the line, not ahead of the owner.
      {:ok, _} = Canopy.Settings.update(%{serialize_turns: true, chatter_pause: false})

      [a, b, c] = ctx.extra
      a_sid = ctx.sids[a.id]

      {:ok, _} = Messages.post_agent_message(ctx.channel.id, ctx.reviewer.id, "@here plan ready")
      assert_receive {:prompted, ^a_sid}, 2_000

      {:ok, _} =
        Messages.post_agent_message(ctx.channel.id, a.id, "@#{ctx.reviewer.name} a question")

      emit(a_sid, :agent_completed, %{})

      for agent <- [ctx.agent, b, c, ctx.reviewer] do
        sid = ctx.sids[agent.id]
        assert_receive {:prompted, ^sid}, 2_000
        settle()
        refute_received {:prompted, _}
        emit(sid, :agent_completed, %{})
      end
    end

    test "@here in an agent's final text wakes nobody and costs nothing", ctx do
      {:ok, _} =
        Canopy.Settings.update(%{serialize_turns: false, chatter_pause: true, chatter_limit: 9})

      {:ok, _} = Messages.post_agent_reply(ctx.channel.id, ctx.reviewer.id, "told them @here")

      settle()
      refute_receive {:prompted, _}, 100
      assert :sys.get_state(ctx.pid).chatter == 0
    end
  end
end

defmodule Canopy.Runtime.ChannelServerReconcileTest do
  use Canopy.DataCase, async: false

  import Mox

  alias Canopy.{AgentSessions, Fixtures, PermissionRequests, Runtime, Settings, Timeline}
  alias Canopy.OpenCode.ClientMock, as: OC
  alias Canopy.OpenCode.EventStream

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    scenario = Fixtures.scenario()
    Timeline.subscribe(scenario.channel.id)
    stub(OC, :mcp_status, fn _dir, _opts -> {:ok, %{"canopy" => %{"status" => "connected"}}} end)
    stub(OC, :pending_questions, fn _dir, _opts -> {:ok, []} end)
    Canopy.MCP.mark_registered(scenario.repository.id)
    {:ok, pid} = Runtime.ensure_channel(scenario.channel.id, start_stream: false)
    on_exit(fn -> Runtime.stop_channel(scenario.channel.id) end)
    {:ok, Map.put(scenario, :pid, pid)}
  end

  # the first connect after start is ignored (nothing to reconcile); a second one reconciles
  defp reconnect(repo_id) do
    for _ <- 1..2 do
      Phoenix.PubSub.broadcast(
        Canopy.PubSub,
        EventStream.repository_topic(repo_id),
        {:engine_stream, :connected, repo_id}
      )
    end
  end

  test "after a reconnect the next prompt re-registers the MCP server OpenCode lost", ctx do
    test_pid = self()

    expect(OC, :prompt_async, 2, fn _dir, _sid, _body, _opts ->
      send(test_pid, :prompted)
      {:ok, ""}
    end)

    stub(OC, :session_status, fn _dir, _opts -> {:ok, %{}} end)
    stub(OC, :pending_permissions, fn _dir, _opts -> {:ok, []} end)

    # first prompt: registration checked and cached
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "one")
    assert_receive :prompted, 2_000
    emit_idle(ctx.session.engine_session_id)

    # OpenCode restarts: the registration is gone and the stream reconnects
    stub(OC, :mcp_status, fn _dir, _opts -> {:ok, %{}} end)

    expect(OC, :add_mcp, fn _dir, "canopy", _config, _opts ->
      send(test_pid, :registered)
      {:ok, %{"canopy" => %{"status" => "connected"}}}
    end)

    reconnect(ctx.repository.id)
    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "two")
    assert_receive :registered, 2_000
    assert_receive :prompted, 2_000
  end

  # Ages the channel's turns past the reconciliation grace period.
  defp age_turns(pid) do
    :sys.replace_state(pid, fn st ->
      %{
        st
        | turns: Map.new(st.turns, fn {k, t} -> {k, %{t | started_at: t.started_at - 60_000}} end)
      }
    end)
  end

  defp start_turn(ctx) do
    test_pid = self()

    expect(OC, :prompt_async, fn _dir, _sid, _body, _opts ->
      send(test_pid, :prompted)
      {:ok, ""}
    end)

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive :prompted, 2_000
    ctx.session.engine_session_id
  end

  test "a reconnect finishes a turn OpenCode no longer reports as busy", ctx do
    start_turn(ctx)
    age_turns(ctx.pid)

    expect(OC, :session_status, fn _dir, _opts -> {:ok, %{}} end)
    expect(OC, :pending_permissions, fn _dir, _opts -> {:ok, []} end)

    reconnect(ctx.repository.id)

    assert_receive {:timeline, %{event_type: "agent_turn_completed"}}, 2_000
    assert %{status: "idle"} = AgentSessions.get!(ctx.session.id)
    assert Runtime.status(ctx.channel.id) == %{ctx.agent.id => :idle}
  end

  test "a reconnect records permissions raised while disconnected, and leaves the blocked turn in flight",
       ctx do
    sid = start_turn(ctx)
    age_turns(ctx.pid)

    # OpenCode reports nothing busy, but still holds a permission for our
    # session: the turn is blocked on the prompt, not orphaned. Finishing it
    # would drain the queue into a session still holding an open tool call.
    expect(OC, :session_status, fn _dir, _opts -> {:ok, %{}} end)

    expect(OC, :pending_permissions, fn _dir, _opts ->
      {:ok,
       [
         %{
           "id" => "per_missed",
           "sessionID" => sid,
           "permission" => "edit",
           "patterns" => ["x.ex"],
           "metadata" => %{}
         }
       ]}
    end)

    reconnect(ctx.repository.id)

    assert_receive {:timeline, %{event_type: "permission_requested"}}, 2_000

    assert [%{opencode_permission_id: "per_missed", status: "pending"}] =
             PermissionRequests.pending_for_channel(ctx.channel.id)

    refute_received {:timeline, %{event_type: "agent_turn_completed"}}
    # the replayed prompt marks the turn as waiting on the user
    assert Runtime.status(ctx.channel.id) == %{ctx.agent.id => :awaiting_user}
  end

  test "a reconnect leaves a turn alone when OpenCode still reports it busy and tolerates a 400 on permissions",
       ctx do
    test_pid = self()

    expect(OC, :prompt_async, fn _dir, _sid, _body, _opts ->
      send(test_pid, :prompted)
      {:ok, ""}
    end)

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive :prompted, 2_000
    sid = ctx.session.engine_session_id

    expect(OC, :session_status, fn _dir, _opts -> {:ok, %{sid => %{"type" => "busy"}}} end)

    expect(OC, :pending_permissions, fn _dir, _opts ->
      {:error, {:http, 400, %{"name" => "BadRequest"}}}
    end)

    reconnect(ctx.repository.id)
    Process.sleep(100)
    assert Runtime.status(ctx.channel.id) == %{ctx.agent.id => :busy}
    refute_received {:timeline, %{event_type: "agent_turn_completed"}}
  end

  test "rotating the MCP token makes the next prompt re-register", ctx do
    test_pid = self()

    expect(OC, :prompt_async, 2, fn _dir, _sid, _body, _opts ->
      send(test_pid, :prompted)
      {:ok, ""}
    end)

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "one")
    assert_receive :prompted, 2_000
    emit_idle(ctx.session.engine_session_id)

    {:ok, _} = Settings.rotate_mcp_token()
    new_token = Settings.mcp_token()
    stub(OC, :mcp_status, fn _dir, _opts -> {:ok, %{}} end)

    expect(OC, :add_mcp, fn _dir, "canopy", config, _opts ->
      assert config.headers["Authorization"] == "Bearer " <> new_token
      {:ok, %{"canopy" => %{"status" => "connected"}}}
    end)

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "two")
    assert_receive :prompted, 2_000
  end

  defp emit_idle(sid) do
    Phoenix.PubSub.broadcast(
      Canopy.PubSub,
      EventStream.session_topic(sid),
      {:engine_event, %Canopy.Engine.Event{type: :agent_completed, session_id: sid, data: %{}}}
    )

    Process.sleep(50)
  end
end

defmodule Canopy.Runtime.ChannelServerErrorsTest do
  use Canopy.DataCase, async: false

  import Mox
  import Canopy.RuntimeHelpers, only: [settle: 0]

  alias Canopy.{Fixtures, Runtime, Timeline}
  alias Canopy.OpenCode.ClientMock, as: OC
  alias Canopy.Engine.Event
  alias Canopy.OpenCode.EventStream

  setup :set_mox_global
  setup :verify_on_exit!

  setup do
    scenario = Fixtures.scenario()
    Timeline.subscribe(scenario.channel.id)
    stub(OC, :mcp_status, fn _dir, _opts -> {:ok, %{"canopy" => %{"status" => "connected"}}} end)
    Canopy.MCP.mark_registered(scenario.repository.id)
    {:ok, _} = Runtime.ensure_channel(scenario.channel.id, start_stream: false)
    on_exit(fn -> Runtime.stop_channel(scenario.channel.id) end)
    {:ok, scenario}
  end

  defp emit(session_id, type, data) do
    Phoenix.PubSub.broadcast(
      Canopy.PubSub,
      EventStream.session_topic(session_id),
      {:engine_event, %Event{type: type, session_id: session_id, data: data, raw_type: "test"}}
    )
  end

  test "activity after session.idle and empty diffs do not reopen telemetry", ctx do
    test_pid = self()

    expect(OC, :prompt_async, fn _dir, _sid, _body, _opts ->
      send(test_pid, :prompted)
      {:ok, ""}
    end)

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive :prompted, 2_000
    sid = ctx.session.engine_session_id
    # An empty session.diff during the turn is noise, not a telemetry entry.
    emit(sid, :diff, %{files: []})
    emit(sid, :tool_started, %{call_id: "c1", tool: "read", status: :running, input: %{}})
    assert_receive {:telemetry, _, %Event{type: :tool_started}}, 1_000
    refute_received {:telemetry, _, %Event{type: :diff}}

    emit(sid, :agent_completed, %{})
    assert_receive {:agent_status, agent_id, :idle}, 2_000

    # OpenCode keeps talking after idle: none of it may resurrect the working card.
    emit(sid, :diff, %{files: [%{"file" => "a.ex"}]})
    emit(sid, :tool_completed, %{call_id: "c2", tool: "read", status: :ok, input: %{}})
    emit(sid, :text_delta, %{delta: "late", message_id: "m", part_id: "p"})

    settle()
    refute_receive {:telemetry, _, _}, 20
    assert Runtime.telemetry(ctx.channel.id, agent_id).entries == []
  end

  test "repeated session errors record one concise agent_error per turn", ctx do
    test_pid = self()

    expect(OC, :prompt_async, fn _dir, _sid, _body, _opts ->
      send(test_pid, :prompted)
      {:ok, ""}
    end)

    {:ok, _} = Runtime.post_user_message(ctx.channel.id, "go")
    assert_receive :prompted, 2_000
    sid = ctx.session.engine_session_id

    error = %{
      "name" => "ProviderModelNotFoundError",
      "data" => %{
        "message" =>
          "Model not found: anthropic/claude-sonnet-4-5. Did you mean: claude-sonnet-4-5?\n    at SessionPrompt.getModel (/chunk.js:1085:11482)\n    at more (/chunk.js:1)"
      }
    }

    for _ <- 1..4 do
      Phoenix.PubSub.broadcast(
        Canopy.PubSub,
        EventStream.session_topic(sid),
        {:engine_event, %Event{type: :agent_error, session_id: sid, data: %{error: error}}}
      )
    end

    assert_receive {:timeline, %{event_type: "agent_error", payload: %{"reason" => reason}}},
                   2_000

    assert reason ==
             "Model not found: anthropic/claude-sonnet-4-5. Did you mean: claude-sonnet-4-5? (check the agent's model on the Agents page, or the default model in Settings)"

    refute reason =~ "at SessionPrompt"

    assert_receive {:timeline,
                    %{event_type: "agent_turn_completed", payload: %{"outcome" => "error"}}},
                   2_000

    settle()
    refute_receive {:timeline, %{event_type: "agent_error"}}, 20
    settle()
    refute_receive {:timeline, %{event_type: "agent_turn_completed"}}, 20
  end
end
