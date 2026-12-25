defmodule Canopy.MCP.Tools.ChannelsTest do
  use Canopy.DataCase, async: false

  import Canopy.Fixtures
  import Canopy.MCPHelpers

  alias Canopy.{Channels, Handoffs, Messages}
  alias Canopy.MCP.Tools.{AgentsList, ChannelGet, ChannelsList}

  setup do
    other = agent_fixture(name: "reviewer-" <> unique_suffix())
    ctx = scenario(members: [other])

    outsider_channel =
      channel_fixture(%{
        repository_id: ctx.repository.id,
        owner_agent_id: other.id,
        name: "private-" <> unique_suffix()
      })

    Map.merge(ctx, %{other: other, outsider_channel: outsider_channel})
  end

  describe "channels_list" do
    test "lists only channels the caller belongs to and marks the current one", ctx do
      assert {:ok, text} = call(ChannelsList, %{}, ctx)
      assert text =~ "##{ctx.channel.name} [#{ctx.channel.id}] (current)"
      assert text =~ "owner @#{ctx.agent.name}"
      assert text =~ "task open — #{ctx.task.title}"
      refute text =~ ctx.outsider_channel.name
      assert text =~ "Sections in #{ctx.repository.name}: none yet"
    end

    test "shows each channel's section and the project's sections", ctx do
      alias Canopy.Channels.Sections
      {:ok, releases} = Sections.create(ctx.repository.id, "Releases")
      {:ok, _} = Sections.create(ctx.repository.id, "Bugs")
      {:ok, _} = Canopy.Channels.Sections.move_channel(ctx.channel, releases)

      assert {:ok, text} = call(ChannelsList, %{}, ctx)
      assert text =~ "task open — #{ctx.task.title}, section Releases"
      assert text =~ "Sections in #{ctx.repository.name}: Bugs, Releases"
    end

    test "puts a section's icon after its name, so agents copy the bare name", ctx do
      alias Canopy.Channels.Sections
      {:ok, releases} = Sections.create(ctx.repository.id, "Releases", "🚀")
      {:ok, _} = Sections.create(ctx.repository.id, "Bugs")
      {:ok, _} = Sections.move_channel(ctx.channel, releases)

      assert {:ok, text} = call(ChannelsList, %{}, ctx)
      assert text =~ "task open — #{ctx.task.title}, section Releases (icon 🚀)"
      assert text =~ "Sections in #{ctx.repository.name}: Bugs, Releases (icon 🚀)"
      refute text =~ "🚀 Releases"
    end
  end

  describe "channel_get" do
    test "returns the state of the caller's channel by default", ctx do
      {:ok, m1} = Messages.post_agent_message(ctx.channel.id, ctx.agent.id, "first finding")
      {:ok, m2} = Messages.post_user_message(ctx.channel.id, ctx.user.id, "thanks")

      assert {:ok, text} = call(ChannelGet, %{}, ctx)
      assert text =~ "##{ctx.channel.name} [#{ctx.channel.id}] open in #{ctx.repository.name}"
      assert text =~ "branch main"
      assert text =~ "Owner: @#{ctx.agent.name}"
      assert text =~ "Task: [#{ctx.task.id}] open — #{ctx.task.title} (owner @#{ctx.agent.name})"
      assert text =~ "Members: @#{ctx.agent.name}, @#{ctx.other.name}"
      assert text =~ "Last handoff: none"
      assert text =~ "[#{m1.id}] @#{ctx.agent.name}"
      assert text =~ "[#{m2.id}] #{ctx.user.display_name}"
    end

    test "shows the spend against a limit when the channel has one", ctx do
      assert {:ok, text} = call(ChannelGet, %{}, ctx)
      refute text =~ "Spend:"

      {:ok, _} = Canopy.Channels.set_spend_limit(ctx.channel, 2.0)

      {:ok, _} =
        Canopy.Timeline.record(%{
          channel_id: ctx.channel.id,
          agent_id: ctx.agent.id,
          event_type: "agent_turn_completed",
          payload: %{"outcome" => "ok", "cost" => 2.5, "tools" => 0, "duration_ms" => 1}
        })

      assert {:ok, text} = call(ChannelGet, %{}, ctx)
      assert text =~ "Spend: $2.50 of a $2.00 limit set by the user (reached: agents are held"
    end

    test "prints another channel's brief in full and only points to your own", ctx do
      assert {:ok, text} = call(ChannelGet, %{}, ctx)
      refute text =~ "Brief"

      {:ok, _} = Channels.set_brief(ctx.channel, "Goal: own channel goal.", "user")
      assert {:ok, text} = call(ChannelGet, %{}, ctx)
      assert text =~ "Brief: set by the user"
      assert text =~ "(it is in your instructions)"
      refute text =~ "Goal: own channel goal."

      other =
        channel_fixture(%{
          repository_id: ctx.repository.id,
          owner_agent_id: ctx.other.id,
          agent_ids: [ctx.agent.id],
          name: "other-" <> unique_suffix()
        })

      {:ok, _} = Channels.set_brief(other, "Line one.\nDon't touch vendor/.", ctx.other.id)
      assert {:ok, text} = call(ChannelGet, %{channel: other.name}, ctx)
      assert text =~ "Brief (set by @#{ctx.other.name}"
      assert text =~ "Line one.\nDon't touch vendor/."
    end

    test "accepts a channel name or id the caller is a member of", ctx do
      assert {:ok, by_name} = call(ChannelGet, %{channel: "#" <> ctx.channel.name}, ctx)
      assert {:ok, by_id} = call(ChannelGet, %{channel: ctx.channel.id}, ctx)
      assert by_name == by_id
    end

    test "refuses channels the caller is not a member of", ctx do
      assert {:error, message} = call(ChannelGet, %{channel: ctx.outsider_channel.name}, ctx)
      assert message == "not a member of ##{ctx.outsider_channel.name}"

      assert {:error, message} = call(ChannelGet, %{channel: ctx.outsider_channel.id}, ctx)
      assert message == "not a member of ##{ctx.outsider_channel.name}"

      assert {:error, "unknown channel #nope"} = call(ChannelGet, %{channel: "nope"}, ctx)
    end

    test "shows the pending handoff", ctx do
      {:ok, handoff} =
        Handoffs.request(%{
          channel_id: ctx.channel.id,
          task_id: ctx.task.id,
          from_agent_id: ctx.agent.id,
          to_agent_id: ctx.other.id,
          summary: "Retry logic isolated",
          packet: %{}
        })

      assert {:ok, text} = call(ChannelGet, %{}, ctx)

      assert text =~
               "Pending handoff: [#{handoff.id}] @#{ctx.agent.name} → @#{ctx.other.name}: Retry logic isolated"

      {:ok, _} = Handoffs.accept(handoff)
      assert {:ok, text} = call(ChannelGet, %{}, ctx)
      assert text =~ "Owner: @#{ctx.other.name}"
      assert text =~ "Last handoff: [#{handoff.id}] accepted"
    end
  end

  describe "agents_list" do
    test "lists agents with roles and marks channel members", ctx do
      stranger = agent_fixture(name: "stranger-" <> unique_suffix(), role: "Watches from afar")
      {:ok, _} = Canopy.Agents.deactivate(stranger)
      assert Channels.member?(ctx.channel, ctx.other)

      assert {:ok, text} = call(AgentsList, %{}, ctx)
      assert text =~ "@#{ctx.agent.name} (you, in ##{ctx.channel.name}): Test agent"
      assert text =~ "@#{ctx.other.name} (in ##{ctx.channel.name}): Test agent"
      assert text =~ "@#{stranger.name} (inactive): Watches from afar"
      refute text =~ "Teams"
    end

    test "appends the teams, with lead, members, and whether the channel holds them", ctx do
      whole =
        team_fixture([ctx.agent, ctx.other],
          name: "pair-" <> unique_suffix(),
          description: "Pairs up"
        )

      outsider = agent_fixture(name: "outsider-" <> unique_suffix())
      partial = team_fixture([outsider, ctx.agent], name: "mixed-" <> unique_suffix())

      assert {:ok, text} = call(AgentsList, %{}, ctx)
      assert text =~ "\nTeams (a team name stands for its active members"

      members =
        [ctx.agent, ctx.other]
        |> Enum.sort_by(& &1.name)
        |> Enum.map_join(", ", &("@" <> &1.name))

      assert text =~
               "@#{whole.name} (lead @#{ctx.agent.name}, in ##{ctx.channel.name}): Pairs up — #{members}"

      assert text =~ "@#{partial.name} (lead @#{outsider.name}): #{partial.name} — "
    end
  end
end
