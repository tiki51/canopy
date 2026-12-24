defmodule Canopy.AssistantTest do
  use Canopy.DataCase, async: false

  import Ecto.Query
  import Mox
  import Canopy.Fixtures
  import Canopy.PlaybookHelpers

  alias Canopy.{Agents, Assistant, Channels, Messages, Repo, Teams, Timeline, Unread, Users}
  alias Canopy.Agents.Agent
  alias Canopy.Assistant.Confirmation

  setup :set_mox_global

  setup do
    repository = repository_fixture()
    stub_engine(self(), repository)
    on_exit(&stop_channels/0)
    %{repository: repository}
  end

  defp session!(opts \\ []) do
    {:ok, session} = Assistant.create_session(opts)
    session
  end

  defp at(hours_ago), do: DateTime.add(DateTime.utc_now(), -hours_ago * 3600, :second)

  describe "agent/0" do
    test "creates the assistant once (AG-01)" do
      pa = Assistant.agent()

      assert %Agent{kind: "assistant", name: "pa", engine: "claude_code", model_id: "sonnet"} = pa
      assert pa.active
      assert pa.system_prompt == Assistant.default_prompt()
      assert Assistant.agent().id == pa.id
      assert Repo.aggregate(from(a in Agent, where: a.kind == "assistant"), :count) == 1
    end

    test "falls back to another name when pa is taken (AG-02)" do
      agent_fixture(%{name: "pa"})
      assert Assistant.agent().name == "assistant"
    end

    test "and to pa-2 when assistant is taken too (AG-02)" do
      agent_fixture(%{name: "pa"})
      agent_fixture(%{name: "assistant"})
      assert Assistant.agent().name == "pa-2"
    end

    test "the index refuses a second assistant row (AG-03)" do
      Assistant.agent()

      changeset =
        %Agent{}
        |> Agent.changeset(%{name: "pa-other", role: "x", system_prompt: "x"})
        |> Ecto.Changeset.put_change(:kind, "assistant")

      assert_raise Ecto.ConstraintError, fn -> Repo.insert(changeset) end
    end

    test "can't be deactivated (AG-05)" do
      pa = Assistant.agent()
      assert {:error, :assistant} = Agents.deactivate(pa)
      assert {:error, _} = Agents.update(pa, %{active: false})
      assert Agents.get(pa.id).active
    end

    test "can be renamed and retuned (AG-06)" do
      pa = Assistant.agent()

      assert {:ok, pa} =
               Agents.update(pa, %{
                 name: "helpful",
                 display_name: "Helper",
                 model_id: "opus",
                 effort: "high"
               })

      assert %{name: "helpful", model_id: "opus", effort: "high", kind: "assistant"} = pa
      assert Assistant.agent().id == pa.id
    end

    test "kind can't be set or cleared through the changeset (AG-07)" do
      {:ok, agent} =
        Agents.create(%{
          "name" => "sneaky",
          "role" => "x",
          "system_prompt" => "x",
          "kind" => "assistant"
        })

      assert agent.kind == "agent"
      assert {:ok, agent} = Agents.update(agent, %{"kind" => "assistant"})
      assert agent.kind == "agent"

      pa = Assistant.agent()
      assert {:ok, pa} = Agents.update(pa, %{"kind" => "agent"})
      assert pa.kind == "assistant"
    end

    test "assistant?/1 takes a struct or an id (AG-09)" do
      pa = Assistant.agent()
      other = agent_fixture()
      assert Agents.assistant?(pa)
      assert Agents.assistant?(pa.id)
      refute Agents.assistant?(other)
      refute Agents.assistant?(other.id)
    end

    test "can't join a team (AG-12)" do
      pa = Assistant.agent()
      other = agent_fixture()

      assert {:error, changeset} =
               Teams.create(%{
                 name: "t-" <> unique_suffix(),
                 lead_agent_id: other.id,
                 agent_ids: [other.id, pa.id]
               })

      assert "the personal assistant can't join a team" in errors_on(changeset).agent_ids
    end
  end

  describe "sessions" do
    test "create_session/1 makes a pa channel the assistant owns (SE-01, AG-13)", %{repository: r} do
      session = session!()
      pa = Assistant.agent()

      assert %{kind: "pa", owner_agent_id: owner, repository_id: repo, topic: nil} = session
      assert owner == pa.id
      assert repo == r.id
      assert String.starts_with?(session.name, "pa-")
      assert Enum.map(Channels.members(session), & &1.id) == [pa.id]

      r2 = repository_fixture()
      assert session!(repository_id: r2.id).repository_id == r2.id
    end

    test "with no repository at all (SE-02)", %{repository: r} do
      Repo.delete!(r)
      assert {:error, :no_repository} = Assistant.create_session()
    end

    test "the assistant can't own a normal channel or join a DM (AG-13, ME-05)", %{repository: r} do
      pa = Assistant.agent()
      other = agent_fixture()

      assert {:error, _} =
               Channels.create(%{
                 repository_id: r.id,
                 name: "c-" <> unique_suffix(),
                 owner_agent_id: pa.id,
                 by: "user"
               })

      channel = channel_fixture(%{repository_id: r.id, owner_agent_id: other.id})
      assert {:ok, _} = Channels.add_agent(channel, pa, by: "user")
      assert {:error, _} = Channels.set_owner(channel, pa)

      assert {:error, :assistant} = Channels.ensure_dm(r.id, pa)
      assert {:error, :assistant} = Channels.ensure_dm(r.id, [other, pa])
    end

    test "list_sessions/1: newest first, with titles and last lines (SE-03)" do
      empty = session!()
      first = session!()
      second = session!()
      user = Users.local()
      pa = Assistant.agent()

      {:ok, _} =
        Messages.post_user_message(first.id, user.id, String.duplicate("long words ", 10))

      {:ok, _} = Messages.post_agent_message(first.id, pa.id, "Sure.\nMore detail")
      {:ok, _} = Messages.post_user_message(second.id, user.id, "Rename #x")
      {:ok, second} = Channels.update(second, %{topic: "Renaming x"})

      assert [s2, s1] = Assistant.list_sessions()
      assert s2.id == second.id and s2.title == "Renaming x"
      assert s1.id == first.id
      assert String.length(s1.title) == 60 and String.ends_with?(s1.title, "…")
      assert s1.last_line == "Sure."
      refute Enum.any?(Assistant.list_sessions(), &(&1.id == empty.id))
      assert [_] = Assistant.list_sessions(limit: 1)
    end

    test "list_sessions(search:) finds sessions only (SE-04)", %{repository: r} do
      session = session!()
      user = Users.local()
      {:ok, _} = Messages.post_user_message(session.id, user.id, "the zebra migration")
      channel = channel_fixture(%{repository_id: r.id})
      {:ok, _} = Messages.post_user_message(channel.id, user.id, "the zebra migration")

      assert [%{id: id}] = Assistant.list_sessions(search: "zebra")
      assert id == session.id
      assert Assistant.list_sessions(search: "giraffe") == []
    end

    test "waiting? tracks a fresh pending confirm card (SE-05)" do
      session = session!()
      {:ok, _} = Messages.post_user_message(session.id, Users.local().id, "archive #x")

      {:ok, card} =
        %Confirmation{}
        |> Confirmation.changeset(%{
          session_id: session.id,
          action: "channel_archive",
          args: %{"channel_id" => "ch_x"},
          title: "Archive #x",
          confirm_label: "Archive"
        })
        |> Repo.insert()

      assert [%{waiting?: true}] = Assistant.list_sessions()

      Repo.update_all(from(c in Confirmation, where: c.id == ^card.id),
        set: [inserted_at: at(25)]
      )

      assert [%{waiting?: false}] = Assistant.list_sessions()

      Repo.update_all(from(c in Confirmation, where: c.id == ^card.id),
        set: [inserted_at: at(0), status: "cancelled"]
      )

      assert [%{waiting?: false}] = Assistant.list_sessions()
    end

    test "get_session/1 is for pa channels only (SE-06)", %{repository: r} do
      session = session!()
      assert Assistant.get_session(session.id).id == session.id
      assert Assistant.get_session(channel_fixture(%{repository_id: r.id}).id) == nil
      assert Assistant.get_session(nil) == nil
    end

    test "a session's confirm cards go with it (SE-12)" do
      session = session!()

      {:ok, _} =
        %Confirmation{}
        |> Confirmation.changeset(%{
          session_id: session.id,
          action: "channel_archive",
          args: %{},
          title: "Archive",
          confirm_label: "Archive"
        })
        |> Repo.insert()

      Repo.delete!(Repo.get!(Channels.Channel, session.id))
      assert Repo.aggregate(Confirmation, :count) == 0
    end
  end

  describe "send_message/3" do
    test "stores the screen snapshot on the message event (SE-07)", %{repository: r} do
      session = session!()
      channel = channel_fixture(%{repository_id: r.id})
      Timeline.subscribe(session.id)

      screen = %{"screen" => "channel", "id" => channel.id, "path" => "/channels/#{channel.id}"}
      assert {:ok, _message} = Assistant.send_message(session.id, "what's this?", screen: screen)

      assert_receive {:timeline, %{event_type: "message", payload: payload}}
      assert %{"screen" => snap} = payload
      assert Map.keys(snap) |> Enum.sort() == ~w(attached id path prompt screen title)
      assert snap["id"] == channel.id
      assert snap["prompt"] =~ channel.id

      assert {:ok, _} = Assistant.send_message(session.id, "and now?", screen: nil)
      assert_receive {:timeline, %{event_type: "message", payload: payload}}
      refute Map.has_key?(payload, "screen")
    end

    test "error reasons (SE-08, FE7)", %{repository: r} do
      assert {:error, :not_found} = Assistant.send_message("ch_nope", "hi")

      assert {:error, :not_found} =
               Assistant.send_message(channel_fixture(%{repository_id: r.id}).id, "hi")

      session = session!()
      assert {:error, text} = Assistant.send_message(session.id, "/i @someone")
      assert is_binary(text)

      {:ok, _} = Channels.archive(session)

      assert {:error, "this channel is archived; reopen it to post"} =
               Assistant.send_message(session.id, "hi")
    end

    test "announces sessions_changed (BU-10)" do
      Assistant.subscribe()
      session = session!()
      assert_receive {:assistant, :sessions_changed}
      {:ok, _} = Assistant.send_message(session.id, "hello")
      assert_receive {:assistant, :sessions_changed}
    end
  end

  describe "bubble/0" do
    test "a fresh install (BU-01)" do
      assert Assistant.bubble() == %{working: false, unread: 0, held: 0}
    end

    test "unread counts PA replies in sessions only (BU-03)", %{repository: r} do
      pa = Assistant.agent()
      session = session!()
      other = agent_fixture()
      channel = channel_fixture(%{repository_id: r.id, owner_agent_id: other.id})

      {:ok, _} = Messages.post_agent_message(session.id, pa.id, "Done.")
      {:ok, _} = Messages.post_agent_message(channel.id, other.id, "Elsewhere.")
      assert Assistant.bubble().unread == 1

      Unread.mark_read(session.id, Users.local())
      assert Assistant.bubble().unread == 0
    end

    test "sessions stay out of the channel lists (SE-11)", %{repository: r} do
      session = session!()
      {:ok, _} = Messages.post_agent_message(session.id, Assistant.agent().id, "hi")
      user = Users.local()

      refute Enum.any?(Canopy.Repositories.list_with_channels(), fn repo ->
               Enum.any?(repo.channels, &(&1.id == session.id))
             end)

      refute Map.has_key?(Unread.summary(user), session.id)
      assert {:error, :dm} = Canopy.Channels.Sections.move_channel(session, nil)
      _ = r
    end
  end

  describe "membership" do
    setup %{repository: r} do
      owner = agent_fixture()

      %{
        channel: channel_fixture(%{repository_id: r.id, owner_agent_id: owner.id}),
        owner: owner,
        pa: Assistant.agent()
      }
    end

    test "only the user or the assistant itself adds it (ME-01, ME-03)", %{
      channel: channel,
      owner: owner,
      pa: pa
    } do
      assert {:error, changeset} = Channels.add_agent(channel, pa, by: owner.id)
      assert "@pa can only be added by the user" in errors_on(changeset).agent_id
      assert {:error, _} = Channels.add_agent(channel, pa)
      refute Channels.member?(channel.id, pa.id)

      assert {:ok, _} = Channels.add_agent(channel, pa, by: "user")
      assert Channels.added_by(channel)[pa.id] == "user"
      assert Map.has_key?(Channels.added_by(channel), owner.id)
    end

    test "the assistant adding itself", %{channel: channel, pa: pa} do
      assert {:ok, _} = Channels.add_agent(channel, pa, by: pa.id)
      assert Channels.added_by(channel)[pa.id] == pa.id
    end

    test "removing it turns the mode off (ME-04)", %{channel: channel, owner: owner, pa: pa} do
      {:ok, _} = Channels.set_pa_mode(channel, "safe")
      Timeline.subscribe(channel.id)

      assert {:ok, 1} = Channels.remove_agent(channel, pa, by: owner.id)
      assert Channels.get!(channel.id).pa_mode == "off"

      assert_receive {:timeline,
                      %{event_type: "pa_mode_changed", payload: %{"mode" => "off", "by" => by}}}

      assert by == owner.id
    end

    test "@here leaves the assistant out (ME-06)", %{channel: channel, pa: pa} do
      {:ok, _} = Channels.add_agent(channel, pa, by: "user")
      {active, skipped} = Messages.here_audience(channel.id)
      refute pa.id in Enum.map(active ++ skipped, & &1.id)
    end
  end

  describe "pa_mode" do
    setup %{repository: r} do
      %{channel: channel_fixture(%{repository_id: r.id})}
    end

    test "Safe adds the assistant and records the change (MO-01)", %{channel: channel} do
      Timeline.subscribe(channel.id)
      Channels.subscribe()
      assert {:ok, updated} = Channels.set_pa_mode(channel, "safe")
      pa = Assistant.agent()

      assert updated.pa_mode == "safe"
      assert Channels.member?(channel.id, pa.id)
      assert Channels.added_by(channel)[pa.id] == "user"
      assert_receive {:timeline, %{event_type: "member_added"}}

      assert_receive {:timeline,
                      %{
                        event_type: "pa_mode_changed",
                        payload: %{"mode" => "safe", "by" => "user"}
                      }}

      assert_receive {:channels, :changed}
    end

    test "Off keeps the membership (MO-02)", %{channel: channel} do
      {:ok, _} = Channels.set_pa_mode(channel, "all")
      {:ok, updated} = Channels.set_pa_mode(channel, "off")
      assert updated.pa_mode == "off"
      assert Channels.member?(channel.id, Assistant.agent().id)
    end

    test "only for channels, and only known modes (MO-03)", %{channel: channel} do
      assert {:error, changeset} = Channels.set_pa_mode(channel, "yolo")
      assert errors_on(changeset).pa_mode != []

      session = session!()
      assert {:error, changeset} = Channels.set_pa_mode(session, "safe")
      assert "is only for channels" in errors_on(changeset).pa_mode
    end

    test "no MCP tool writes pa_mode (MO-04)" do
      for path <- Path.wildcard("lib/canopy/mcp/**/*.ex") do
        refute File.read!(path) =~ ~r/set_pa_mode|pa_mode:/, "#{path} changes pa_mode"
      end
    end

    test "rename records channel_renamed and broadcasts (MO-05)", %{channel: channel} do
      Timeline.subscribe(channel.id)
      Channels.subscribe()
      old = channel.name
      assert {:ok, renamed} = Channels.rename(channel, "renamed-" <> unique_suffix(), "user")

      assert_receive {:timeline, %{event_type: "channel_renamed", payload: payload}}
      assert payload == %{"from" => old, "to" => renamed.name, "by" => "user"}
      assert_receive {:channels, :changed}
    end
  end
end
