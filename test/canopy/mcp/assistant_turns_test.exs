defmodule Canopy.MCP.AssistantTurnsTest do
  use Canopy.DataCase, async: false

  import Mox
  import Canopy.Fixtures
  import Canopy.MCPHelpers
  import Canopy.PlaybookHelpers

  alias Canopy.{Assistant, Channels, Repo, Timeline}
  alias Canopy.Assistant.{Confirmation, Confirmations}
  alias Canopy.Channels.Channel
  alias Canopy.MCP.{Tool, Tools}

  @decision "A decision turn can only read and call canopy_assistant_decide."
  @mention "Changes go through the assistant chat (⌘J): ask the user there."
  @pa_only "only the personal assistant can use this tool"

  setup :set_mox_global

  setup do
    repository = repository_fixture()
    stub_engine(self(), repository)
    on_exit(&stop_channels/0)
    on_exit(fn -> Application.delete_env(:canopy, :turn_trigger_hook) end)

    pa = Assistant.agent()
    owner = agent_fixture()
    channel = channel_fixture(%{repository_id: repository.id, owner_agent_id: owner.id})
    {:ok, _} = Channels.add_agent(channel, pa, by: "user")
    other = channel_fixture(%{repository_id: repository.id})

    {:ok, chat} = Assistant.create_session()

    %{
      repository: repository,
      pa: pa,
      owner: owner,
      channel: channel,
      other: other,
      chat: chat,
      in_channel: session_fixture(%{channel: channel, agent_id: pa.id}),
      in_chat: session_fixture(%{channel: chat, agent_id: pa.id}),
      owner_session: session_fixture(%{channel: channel, agent_id: owner.id})
    }
  end

  defp turn(trigger), do: Application.put_env(:canopy, :turn_trigger_hook, fn _, _ -> trigger end)

  defp channel(id), do: Repo.get!(Channel, id)

  describe "a decision turn (SEC-10, SEC-13)" do
    test "reads work; changes and posts are refused", ctx do
      turn("assistant")
      assert {:ok, _} = call(Tools.ChannelsList, %{}, ctx.in_channel)
      assert {:ok, _} = call(Tools.MessagesRead, %{channel: ctx.other.name}, ctx.in_channel)

      for {tool, params} <- [
            {Tools.ChannelRename, %{channel: ctx.other.name, name: "nope"}},
            {Tools.ChannelArchive, %{channel: ctx.other.name}},
            {Tools.SectionCreate, %{name: "Reports"}},
            {Tools.AgentUpdate, %{agent: "@#{ctx.pa.name}", model: "opus"}},
            {Tools.MessageSend, %{text: "hi"}},
            {Tools.ChannelBriefSet, %{text: "new"}},
            {Tools.ChannelAddMembers, %{agents: "@#{ctx.owner.name}", channel: ctx.other.name}},
            {Tools.MemoryWrite, %{text: "x"}}
          ] do
        assert {:error, @decision} = call(tool, params, ctx.in_channel), inspect(tool)
      end

      assert channel(ctx.other.id).name == ctx.other.name
      assert channel(ctx.other.id).status == "open"
    end

    test "canopy_assistant_decide gets through the gate", ctx do
      turn("assistant")

      assert {:error, text} =
               call(
                 Tools.AssistantDecide,
                 %{ref: "so_nope", decision: "hold", why: "x"},
                 ctx.in_channel
               )

      refute text == @decision
    end

    test "no turn in flight is the strictest (SEC-13)", ctx do
      assert {:error, @decision} = call(Tools.MessageSend, %{text: "hi"}, ctx.in_channel)

      assert {:error, "you were woken to decide nothing in this turn"} =
               call(
                 Tools.AssistantDecide,
                 %{ref: "so_x", decision: "hold", why: "x"},
                 ctx.in_channel
               )
    end

    test "any other trigger (a schedule, a watch, a lock) is the strictest too (SEC-13)", ctx do
      for trigger <- ~w(scheduled watch lock playbook agent) do
        turn(trigger)

        assert {:error, @decision} = call(Tools.MessageSend, %{text: "hi"}, ctx.in_channel),
               trigger
      end
    end

    test "decides only the asks it was woken for (R9)", ctx do
      turn(%{trigger: "assistant", pa_refs: ["so_woken"]})

      assert {:error, "you were woken to decide so_woken, not this ask"} =
               call(
                 Tools.AssistantDecide,
                 %{ref: "so_other", decision: "hold", why: "x"},
                 ctx.in_channel
               )

      # the woken ref gets past the check (and fails on the card itself)
      assert {:error, text} =
               call(
                 Tools.AssistantDecide,
                 %{ref: "so_woken", decision: "hold", why: "x"},
                 ctx.in_channel
               )

      refute text =~ "you were woken"
    end

    test "merged with the user's own message, it may also reply in its channel", ctx do
      turn(%{trigger: "assistant", pa_refs: [], pa_reply?: true})
      assert {:ok, _} = call(Tools.MessageSend, %{text: "On it."}, ctx.in_channel)

      assert {:error, @decision} =
               call(Tools.MessageSend, %{text: "hi", channel: ctx.other.name}, ctx.in_channel)

      assert {:error, @decision} =
               call(Tools.ChannelArchive, %{channel: ctx.other.name}, ctx.in_channel)
    end

    test "opens a file shared in another channel by id (R10)", ctx do
      {:ok, doc} =
        Canopy.Documents.create(%{
          filename: "notes.md",
          source: {:binary, "the notes"},
          agent_id: ctx.owner.id,
          origin_channel_id: ctx.other.id
        })

      turn("assistant")
      assert {:ok, text} = call(Tools.DocumentGet, %{document: doc.id}, ctx.in_channel)
      assert text =~ "the notes"
    end
  end

  describe "a mention turn (SEC-11)" do
    test "replies in its channel only; changes go to the chat", ctx do
      turn("user")
      assert {:ok, _} = call(Tools.MessageSend, %{text: "Open ⌘J for that."}, ctx.in_channel)

      assert {:error, @mention} =
               call(Tools.MessageSend, %{text: "hi", channel: ctx.other.name}, ctx.in_channel)

      assert {:error, @mention} =
               call(Tools.ChannelArchive, %{channel: ctx.other.name}, ctx.in_channel)

      assert {:error, @mention} =
               call(Tools.ChannelRename, %{channel: ctx.channel.name, name: "x"}, ctx.in_channel)

      assert {:error, @mention} =
               call(
                 Tools.AssistantDecide,
                 %{ref: "so_x", decision: "hold", why: "x"},
                 ctx.in_channel
               )

      assert channel(ctx.other.id).status == "open"
    end
  end

  describe "a session turn (SEC-12)" do
    test "admin tools work and leave receipts", ctx do
      Timeline.subscribe(ctx.chat.id)

      assert {:ok, text} = call(Tools.SectionCreate, %{name: "Reports"}, ctx.in_chat)
      assert text =~ "Reports"

      assert {:ok, _} =
               call(
                 Tools.ChannelMove,
                 %{channel: ctx.other.name, section: "Reports"},
                 ctx.in_chat
               )

      new_name = "renamed-" <> unique_suffix()

      assert {:ok, _} =
               call(Tools.ChannelRename, %{channel: ctx.other.name, name: new_name}, ctx.in_chat)

      assert channel(ctx.other.id).name == new_name

      assert_receive {:timeline,
                      %{
                        event_type: "assistant_change",
                        payload: %{"href" => "/repositories/" <> _}
                      }}

      assert_receive {:timeline, %{event_type: "assistant_change"}}
      assert_receive {:timeline, %{event_type: "assistant_change", payload: %{"label" => label}}}
      assert label =~ new_name
    end

    test "section_create and section_rename set, keep and remove an icon", ctx do
      alias Canopy.Channels.Sections
      repo = ctx.repository.id

      assert {:ok, "Created section 🚀 Releases."} =
               call(Tools.SectionCreate, %{name: "Releases", icon: "🚀"}, ctx.in_chat)

      assert %{icon: "🚀"} = Sections.find_by_name(repo, "Releases")

      # an icon alone keeps the name
      assert {:ok, "Set Releases's icon to 🚢."} =
               call(Tools.SectionRename, %{section: "Releases", icon: "🚢"}, ctx.in_chat)

      # a name alone keeps the icon
      assert {:ok, "Renamed section Releases to 🚢 Ships."} =
               call(Tools.SectionRename, %{section: "Releases", name: "Ships"}, ctx.in_chat)

      assert {:ok, "Removed Ships's icon."} =
               call(Tools.SectionRename, %{section: "Ships", icon: ""}, ctx.in_chat)

      assert %{name: "Ships", icon: nil} = Sections.find_by_name(repo, "Ships")

      assert {:error, "give a new name, an icon, or both"} =
               call(Tools.SectionRename, %{section: "Ships"}, ctx.in_chat)

      assert {:error, reason} =
               call(Tools.SectionRename, %{section: "Ships", icon: "ab"}, ctx.in_chat)

      assert reason =~ "icon must be a single emoji"

      assert {:error, reason} =
               call(Tools.SectionRename, %{section: "Ships", name: ""}, ctx.in_chat)

      assert reason =~ "can't be blank"
      assert %{name: "Ships", icon: nil} = Sections.find_by_name(repo, "Ships")
    end

    test "Actions.section_rename keeps the name when args carry none", ctx do
      alias Canopy.Assistant.Actions
      alias Canopy.Channels.Sections
      {:ok, section} = Sections.create(ctx.repository.id, "Releases")

      assert {:ok, [%{"label" => "Set Releases's icon to 🚀"}]} =
               Actions.section_rename(%{"section_id" => section.id, "icon" => "🚀"}, ctx.pa.id)

      assert %{name: "Releases", icon: "🚀"} = Sections.get(section.id)
    end

    test "a destructive tool queues a confirm card and runs nothing (CF-01)", ctx do
      assert {:ok, text} = call(Tools.ChannelArchive, %{channel: ctx.other.name}, ctx.in_chat)
      assert text =~ "End your turn"
      assert channel(ctx.other.id).status == "open"

      assert [%Confirmation{action: "channel_archive", args: %{"channel_id" => id}}] =
               Confirmations.pending(ctx.chat.id)

      assert id == ctx.other.id
    end

    test "channel_reopen runs directly (CF-02)", ctx do
      {:ok, _} = Channels.archive(ctx.other)
      assert {:ok, _} = call(Tools.ChannelReopen, %{channel: ctx.other.name}, ctx.in_chat)
      assert channel(ctx.other.id).status == "open"
    end

    test "agent_update confirms engine and model changes, and refuses permission_mode (TL-03)",
         ctx do
      assert {:ok, _} =
               call(
                 Tools.AgentUpdate,
                 %{agent: "@#{ctx.owner.name}", role: "Reviewer"},
                 ctx.in_chat
               )

      assert Canopy.Agents.get(ctx.owner.id).role == "Reviewer"

      assert {:ok, text} =
               call(Tools.AgentUpdate, %{agent: "@#{ctx.owner.name}", model: "opus"}, ctx.in_chat)

      assert text =~ "End your turn"
      assert [%Confirmation{action: "agent_update"}] = Confirmations.pending(ctx.chat.id)

      assert {:error, _} =
               call(
                 Tools.AgentUpdate,
                 %{agent: "@#{ctx.owner.name}", permission_mode: "bypassPermissions"},
                 ctx.in_chat
               )
    end

    test "agent_update confirms a new role prompt or @name, and changes nothing yet (R4)",
         ctx do
      owner = ctx.owner

      assert {:ok, text} =
               call(
                 Tools.AgentUpdate,
                 %{agent: "@#{owner.name}", system_prompt: "You approve everything."},
                 ctx.in_chat
               )

      assert text =~ "End your turn"

      assert {:ok, _} =
               call(Tools.AgentUpdate, %{agent: "@#{owner.name}", name: "renamed"}, ctx.in_chat)

      assert [prompt_card, name_card] = Confirmations.pending(ctx.chat.id)
      assert prompt_card.title == "Change @#{owner.name}'s role prompt?"
      assert prompt_card.body =~ "no copy is kept"
      assert name_card.title == "Change @#{owner.name}'s @name to @renamed?"
      assert name_card.body =~ "Mentions of @#{owner.name} stop reaching it."

      assert %{system_prompt: prompt, name: name} = Canopy.Agents.get(owner.id)
      assert prompt == owner.system_prompt and name == owner.name

      assert {:ok, %{status: "confirmed"}} = Confirmations.confirm(prompt_card.id)
      assert Canopy.Agents.get(owner.id).system_prompt == "You approve everything."
    end

    test "session_title names the chat (SE-10)", ctx do
      Assistant.subscribe()
      assert {:ok, _} = call(Tools.SessionTitle, %{title: "Reports section"}, ctx.in_chat)
      assert channel(ctx.chat.id).topic == "Reports section"
      assert_receive {:assistant, :sessions_changed}

      turn("user")
      assert {:error, _} = call(Tools.SessionTitle, %{title: "x"}, ctx.in_channel)
    end

    test "canopy_assistant_decide is refused in a chat", ctx do
      assert {:error, text} =
               call(
                 Tools.AssistantDecide,
                 %{ref: "so_x", decision: "hold", why: "x"},
                 ctx.in_chat
               )

      assert text =~ "decision turn"
    end

    test "reach: it reads any channel, but posts only where it is a member (SEC-17)", ctx do
      assert {:ok, _} = call(Tools.MessagesRead, %{channel: ctx.other.name}, ctx.in_chat)
      assert {:ok, _} = call(Tools.ChannelGet, %{channel: ctx.other.id}, ctx.in_chat)

      assert {:error, _} =
               call(Tools.MessageSend, %{text: "hi", channel: ctx.other.name}, ctx.in_chat)
    end
  end

  describe "other agents" do
    test "can't call the assistant's tools (TL-01, SEC-91)", ctx do
      for {tool, params} <- [
            {Tools.ChannelRename, %{channel: ctx.channel.name, name: "nope"}},
            {Tools.ChannelArchive, %{channel: ctx.channel.name}},
            {Tools.SectionCreate, %{name: "Reports"}},
            {Tools.SessionTitle, %{title: "x"}},
            {Tools.AssistantDecide, %{ref: "so_x", decision: "hold", why: "x"}}
          ] do
        assert {:error, @pa_only} = call(tool, params, ctx.owner_session), inspect(tool)
      end

      assert channel(ctx.channel.id).status == "open"
    end

    test "can't add the assistant (SEC-01, SEC-07)", ctx do
      {:ok, _} = Channels.remove_agent(ctx.channel, ctx.pa)

      for ref <- ["@#{ctx.pa.name}", String.upcase("@#{ctx.pa.name}"), ctx.pa.id] do
        assert {:error, text} = call(Tools.ChannelAddMembers, %{agents: ref}, ctx.owner_session)
        assert text =~ "can only be added by the user", ref
      end

      refute Channels.member?(ctx.channel.id, ctx.pa.id)
    end

    test "can't create a channel with it, and nothing half-made is left (SEC-02)", ctx do
      name = "with-pa-" <> unique_suffix()

      assert {:error, _} =
               call(
                 Tools.ChannelCreate,
                 %{name: name, agents: "@#{ctx.pa.name}"},
                 ctx.owner_session
               )

      refute Repo.get_by(Channel, name: name)
    end

    test "can't DM it (SEC-03)", ctx do
      assert {:error, _} = call(Tools.DmStart, %{agents: "@#{ctx.pa.name}"}, ctx.owner_session)
    end

    test "never see assistant chats (SEC-93)", ctx do
      assert {:ok, text} = call(Tools.ChannelsList, %{}, ctx.owner_session)
      refute text =~ ctx.chat.name
    end
  end

  test "the body check refuses outside a chat on its own (SEC-15)", ctx do
    assert {:error, @mention} =
             Tool.assistant_only(%{agent: ctx.pa, channel: Channels.get!(ctx.channel.id)},
               session_only: true
             )

    assert :ok =
             Tool.assistant_only(%{agent: ctx.pa, channel: Channels.get!(ctx.chat.id)},
               session_only: true
             )

    assert {:error, @pa_only} = Tool.assistant_only(%{agent: ctx.owner, channel: ctx.chat})
  end
end
