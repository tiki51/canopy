defmodule CanopyWeb.ChannelNoteChipsLiveTest do
  use CanopyWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest

  alias Canopy.{Fixtures, Messages, Runtime}
  alias Canopy.OpenCode.ClientMock, as: OC
  alias CanopyWeb.MemoryLive

  setup :set_mox_global
  setup :verify_on_exit!
  setup [:vault, :vault_on]

  setup do
    scenario = Fixtures.scenario()
    stub(OC, :mcp_status, fn _dir, _opts -> {:ok, %{"canopy" => %{"status" => "connected"}}} end)
    stub(OC, :messages, fn _dir, _sid, _query, _opts -> {:ok, []} end)
    on_exit(fn -> Runtime.stop_channel(scenario.channel.id) end)
    scenario
  end

  test "[[note]] in a message is a chip: the author's vault, the repo's, then team", ctx do
    %{channel: channel, agent: agent, repository: repo} = ctx
    mine = note_fixture(%{scope: {:agent, agent.id}, slug: "gotchas", title: "My gotchas"})
    _team = note_fixture(%{slug: "gotchas", title: "Team gotchas"})
    repo_note = note_fixture(%{scope: {:repo, repo.id}, slug: "test-lock", title: "Test lock"})
    shared = note_fixture(%{slug: "release-flow", title: "Release flow"})

    {:ok, _} =
      Messages.post_agent_message(
        channel.id,
        agent.id,
        "See [[gotchas]], [[test-lock]], [[team/release-flow|the flow]], `[[gotchas]]` and [[nope]]."
      )

    {:ok, view, _html} = live(ctx.conn, ~p"/channels/#{channel.id}")

    chip = fn note ->
      ~s(#timeline a.note-chip[href="#{MemoryLive.note_path(note.scope, note.slug)}"])
    end

    # the agent's own note wins over the team's of the same name
    assert has_element?(view, chip.(mine), "My gotchas")
    refute has_element?(view, "#timeline a.note-chip", "Team gotchas")
    assert has_element?(view, chip.(repo_note), "Test lock")
    assert has_element?(view, chip.(shared), "the flow")
    assert has_element?(view, "#timeline code", "[[gotchas]]")
    assert has_element?(view, ~s(#timeline span[title="No note [[nope]]"]), "nope")
  end
end
