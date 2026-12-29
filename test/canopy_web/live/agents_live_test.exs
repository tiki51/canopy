defmodule CanopyWeb.AgentsLiveTest do
  use CanopyWeb.ConnCase, async: false

  import Mox
  import Phoenix.LiveViewTest

  alias Canopy.Agents
  alias Canopy.Fixtures
  alias Canopy.OpenCode.ClientMock, as: OC

  setup :set_mox_global
  setup :verify_on_exit!

  @providers %{
    "providers" => [
      %{
        "id" => "opencode",
        "name" => "OpenCode Zen",
        "models" => %{
          "claude-haiku-4-5" => %{
            "cost" => %{"input" => 1, "output" => 5, "cache" => %{"read" => 0.1}}
          },
          "gpt-5-nano" => %{
            "cost" => %{"input" => 0.05, "output" => 0.4, "cache" => %{"read" => 0.005}}
          },
          "big-pickle" => %{"cost" => %{"input" => 0, "output" => 0}}
        }
      },
      %{
        "id" => "openai",
        "name" => "OpenAI",
        "models" => %{"gpt-5.4" => %{"cost" => %{"input" => 0, "output" => 0}}}
      }
    ],
    "default" => %{"opencode" => "gpt-5-nano"}
  }

  setup do
    stub(OC, :providers, fn _opts -> {:ok, @providers} end)
    :ok
  end

  describe "the list" do
    test "renders the empty state with a link to the new-agent page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/agents")

      assert has_element?(view, "#agents-empty")
      assert has_element?(view, "#new-agent[href='/agents/new']")
      refute has_element?(view, "#agent-form")
    end

    test "the table header has one cell per column, in the rows' order", %{conn: conn} do
      Fixtures.agent_fixture(%{name: "listed", role: "Lists things"})
      {:ok, view, _html} = live(conn, ~p"/agents")

      cells =
        view
        |> element("#agents-table-head")
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("#agents-table-head > *")
        |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))

      # the sr-only "Select" label sits inside its own cell, so it can't drop
      # out of the grid and shift every heading one column left
      assert cells == ["Select", "", "Agent", "Role", "Engine", "Model", "Sched.", ""]
      assert has_element?(view, "#agents-table-head > span > .sr-only", "Select")
    end

    test "lists active agents as links to their pages, and deactivated ones behind a toggle", %{
      conn: conn
    } do
      agent = Fixtures.agent_fixture(%{name: "listed", role: "Lists things"})
      sleepy = Fixtures.agent_fixture(%{name: "sleepy", active: false})

      {:ok, view, _html} = live(conn, ~p"/agents")

      # the row's link is stretched over the whole row, so the name sits beside
      # it rather than inside it
      assert has_element?(view, "#active-agents #agent-#{agent.id} a[href='/agents/#{agent.id}']")
      assert has_element?(view, "#active-agents #agent-#{agent.id}", "@listed")

      assert has_element?(view, "#agent-#{agent.id}", "Lists things")
      refute has_element?(view, "#active-agents #agent-#{sleepy.id}")

      assert has_element?(view, "#toggle-inactive", "1 deactivated")
      view |> element("#toggle-inactive") |> render_click()
      assert has_element?(view, "#inactive-agents #agent-#{sleepy.id}", "@sleepy")

      view |> element("#reactivate-agent-#{sleepy.id}") |> render_click()
      assert Agents.get!(sleepy.id).active
      assert has_element?(view, "#active-agents #agent-#{sleepy.id}")
      assert has_element?(view, "#sidebar-agent-#{sleepy.id}")
    end

    test "a Teams button and panel list the teams with their members", %{conn: conn} do
      lead = Fixtures.agent_fixture(%{name: "lead"})
      other = Fixtures.agent_fixture(%{name: "other"})

      {:ok, view, _html} = live(conn, ~p"/agents")
      assert has_element?(view, "#agents-teams[href='/teams']")
      assert has_element?(view, "#agents-teams-panel", "No teams yet")

      team = Fixtures.team_fixture([lead, other], name: "pair")
      {:ok, view, _html} = live(conn, ~p"/agents")

      assert has_element?(
               view,
               "#agents-team-#{team.id} a[href='/teams/#{team.id}/edit']",
               "@pair"
             )

      assert has_element?(view, "#agents-team-#{team.id}", "@other")
      # the same LEAD chip as on the Teams page, beside the lead only
      team = Canopy.Teams.get!(team.id)
      assert has_element?(view, "#agents-team-#{team.id}-member-#{team.lead_agent_id}", "lead")

      for member <- team.members, member.id != team.lead_agent_id do
        refute has_element?(view, "#agents-team-#{team.id}-member-#{member.id}", "lead")
      end

      {:ok, view, _html} = live(conn, ~p"/agents/#{lead.id}")
      assert has_element?(view, "#agent-team-#{team.id}", "lead")
      {:ok, view, _html} = live(conn, ~p"/agents/#{other.id}")
      assert has_element?(view, "#agent-team-#{team.id}", "@pair")
      refute has_element?(view, "#agent-team-#{team.id}", "lead")
    end

    test "the engine column names each agent's engine, and the OpenCode agent beside it", %{
      conn: conn
    } do
      oc = Fixtures.agent_fixture(%{name: "oc", engine: "opencode", opencode_agent: "build"})
      cc = Fixtures.agent_fixture(%{name: "cc", engine: "claude_code"})

      {:ok, view, html} = live(conn, ~p"/agents")

      refute html =~ "OpenCode agent"

      assert view |> element("#engine-#{oc.id}") |> render() =~
               ~r/OpenCode<\/span><span[^>]*> · build/

      assert has_element?(view, "#engine-#{cc.id}", "Claude Code")
      # their own engines: not muted as the default
      refute has_element?(view, "#engine-#{oc.id} [data-default-engine]")
      refute has_element?(view, "#engine-#{cc.id} [data-default-engine]")
    end

    test "an agent on the default engine shows the default's engine, muted", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "follower", opencode_agent: "plan"})

      {:ok, view, _html} = live(conn, ~p"/agents")
      assert has_element?(view, "#engine-#{agent.id} [data-default-engine]", "OpenCode")
      assert has_element?(view, "#engine-#{agent.id}", "plan")
      assert has_element?(view, "#default-engine-label", "OpenCode")

      # the default changes: the row follows, the agent itself still says nothing
      {:ok, _} = Canopy.Settings.put_default_engine("claude_code")
      assert has_element?(view, "#engine-#{agent.id} [data-default-engine]", "Claude Code")
      refute has_element?(view, "#engine-#{agent.id}", "plan")
      assert has_element?(view, "#default-engine-label", "Claude Code")
      assert Canopy.Agents.get!(agent.id).engine == nil
    end
  end

  describe "the agent page" do
    test "shows identity, channels, schedules, and the actions; sidebar row is marked", %{
      conn: conn
    } do
      %{channel: channel, agent: agent, repository: repository} = Fixtures.scenario()
      other = Fixtures.agent_fixture()
      {:ok, dm} = Canopy.Channels.ensure_dm(repository.id, agent)

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      assert page_title(view) =~ "@" <> agent.name
      assert has_element?(view, "#agent-page[data-agent-id='#{agent.id}']")
      assert has_element?(view, "#agent-about", agent.opencode_agent)
      assert has_element?(view, "#agent-about", "OpenCode default")
      assert has_element?(view, "#agent-system-prompt", "You are #{agent.name}.")

      assert has_element?(
               view,
               "#agent-channel-#{channel.id} a[href='/channels/#{channel.id}']",
               channel.name
             )

      assert has_element?(view, "#agent-channel-#{channel.id}", "owner")
      assert has_element?(view, "#agent-channel-#{dm.id}", "@#{agent.name}")

      assert has_element?(
               view,
               "#agent-channel-#{channel.id}-transcript[href='/channels/#{channel.id}/agents/#{agent.id}/transcript']",
               "Transcript"
             )

      assert has_element?(view, "#agent-schedules", "Nothing scheduled for this agent.")

      assert has_element?(view, "#message-agent-#{agent.id}[href='/dm/#{agent.id}']", "Message")

      assert has_element?(
               view,
               "#edit-agent-#{agent.id}[href='/agents/#{agent.id}/edit']",
               "Edit"
             )

      assert has_element?(view, "#back-to-agents[href='/agents']")
      assert has_element?(view, "#sidebar-agent-#{agent.id}[data-active]")
      refute has_element?(view, "#sidebar-agent-#{other.id}[data-active]")

      # an unknown id goes back to the list
      assert {:error, {:live_redirect, %{to: "/agents"}}} = live(conn, ~p"/agents/agt_nope")
    end

    test "the page shows the model's price and the agent's spend", %{conn: conn} do
      %{channel: channel, agent: agent} = Fixtures.scenario()

      {:ok, agent} =
        Canopy.Agents.update(agent, %{model_provider: "opencode", model_id: "claude-haiku-4-5"})

      {:ok, _} =
        Canopy.Timeline.record(%{
          channel_id: channel.id,
          agent_id: agent.id,
          event_type: "agent_turn_completed",
          payload: %{"outcome" => "ok", "cost" => 0.75, "tools" => 1, "duration_ms" => 10}
        })

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      render_async(view)
      assert has_element?(view, "#agent-model-price", "$1.00 in / $5.00 out per million tokens")
      assert has_element?(view, "#agent-model-price", "cached input $0.1")
      assert has_element?(view, "#agent-spend", "$0.75 today")

      # no override: OpenCode's default and its price
      plain = Fixtures.agent_fixture(%{name: "plain"})
      {:ok, view, _html} = live(conn, ~p"/agents/#{plain.id}")
      render_async(view)
      assert has_element?(view, "#agent-model-price", "(opencode/gpt-5-nano)")
      assert has_element?(view, "#agent-model-price", "$0.05 in / $0.4 out")
    end

    test "deactivate and reactivate from the page", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "sleepy"})
      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")

      view |> element("#deactivate-agent-#{agent.id}") |> render_click()
      refute Agents.get!(agent.id).active
      assert has_element?(view, "#agent-about", "deactivated")
      refute has_element?(view, "#message-agent-#{agent.id}")
      refute has_element?(view, "#sidebar-agent-#{agent.id}")

      view |> element("#reactivate-agent-#{agent.id}") |> render_click()
      assert Agents.get!(agent.id).active
      assert has_element?(view, "#agent-about", "active")
      assert has_element?(view, "#sidebar-agent-#{agent.id}")
    end

    test "schedules are listed across channels, cancellable, and live", %{conn: conn} do
      %{channel: channel, agent: agent, repository: repository} = Fixtures.scenario()
      other = Fixtures.channel_fixture(%{repository_id: repository.id, owner_agent_id: agent.id})

      {:ok, a} =
        Canopy.Schedules.create(%{
          channel_id: channel.id,
          agent_id: agent.id,
          instruction: "Here.",
          when: "1h"
        })

      {:ok, b} =
        Canopy.Schedules.create(%{
          channel_id: other.id,
          agent_id: agent.id,
          instruction: "There.",
          when: "0 9 * * 1-5"
        })

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      assert has_element?(view, "#agent-schedules-#{a.id}", "Here.")

      assert has_element?(
               view,
               "#agent-schedules-#{a.id} a[href='/channels/#{channel.id}']",
               "##{channel.name}"
             )

      assert has_element?(view, "#agent-schedules-#{b.id}", "every weekday at 09:00")
      assert has_element?(view, "#schedules-#{agent.id}", "2")

      view |> element("#cancel-schedule-#{a.id}") |> render_click()
      refute has_element?(view, "#agent-schedules-#{a.id}")
      assert has_element?(view, "#schedules-#{agent.id}", "1")

      # a change made elsewhere shows up without a reload
      {:ok, _} = Canopy.Schedules.cancel(Canopy.Schedules.get!(b.id), "elsewhere")
      refute has_element?(view, "#agent-schedules-#{b.id}")
      assert has_element?(view, "#agent-schedules", "Nothing scheduled for this agent.")
      refute has_element?(view, "#schedules-#{agent.id}")
    end

    test "the channel's check-in cadence isn't listed, so the list and the count agree", %{
      conn: conn
    } do
      %{channel: channel, agent: agent} = Fixtures.scenario()
      {:ok, cadence} = Canopy.CheckIn.Cadence.set(channel.id, "15m")
      assert cadence.agent_id == agent.id

      {:ok, a} =
        Canopy.Schedules.create(%{
          channel_id: channel.id,
          agent_id: agent.id,
          instruction: "Here.",
          when: "1h"
        })

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      assert has_element?(view, "#agent-schedules-#{a.id}", "Here.")
      refute has_element?(view, "#agent-schedules-#{cadence.id}")
      refute has_element?(view, "#cancel-schedule-#{cadence.id}")
      assert has_element?(view, "#schedules-#{agent.id}", "1")

      # with only the cadence left, the page says nothing is scheduled
      view |> element("#cancel-schedule-#{a.id}") |> render_click()
      assert has_element?(view, "#agent-schedules", "Nothing scheduled for this agent.")
      refute has_element?(view, "#schedules-#{agent.id}")

      # and a forged Cancel leaves the cadence on
      render_click(view, "cancel_schedule", %{"id" => cadence.id})
      assert %{every: "15m"} = Canopy.CheckIn.Cadence.get(channel.id)
    end
  end

  describe "global permissions" do
    alias Canopy.GlobalPermissions

    test "the panel is empty until a tool is allowed globally", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "careful"})
      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")

      assert has_element?(view, "#agent-global-permissions #agent-grants-empty", "@careful")
      refute has_element?(view, "#agent-grants")
    end

    test "grants list where and when, how often they were used, and follow changes", %{
      conn: conn
    } do
      %{channel: channel, agent: agent} = Fixtures.scenario()
      {:ok, bash} = GlobalPermissions.grant(agent.id, "Bash", channel_id: channel.id)
      # its channel is gone
      {:ok, edit} = GlobalPermissions.grant(agent.id, "Edit")

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      today = Calendar.strftime(Date.utc_today(), "%b %-d")

      assert has_element?(view, "#grant-#{bash.id}", "Bash")
      assert has_element?(view, "#grant-#{bash.id}-meta", "Allowed #{today}")

      assert has_element?(
               view,
               "#grant-#{bash.id}-meta a[href='/channels/#{channel.id}']",
               "##{channel.name}"
             )

      assert has_element?(view, "#grant-#{bash.id}-meta", "not used since")
      assert has_element?(view, "#grant-#{edit.id}-meta", "in a deleted channel")

      # bash and Edit sort together, by the tool
      assert render(view) =~ ~r/grant-#{bash.id}.*grant-#{edit.id}/s

      # an auto-approval moves the counts without a reload
      for _ <- 1..2 do
        {:ok, _} =
          GlobalPermissions.record_use(GlobalPermissions.get(agent.id, "bash"), %{
            channel_id: channel.id,
            agent_id: agent.id,
            permission: "Bash",
            patterns: ["ls"]
          })
      end

      assert has_element?(view, "#grant-#{bash.id}-meta", "2 auto-approvals · last")

      # another agent's grant changes nothing here
      other = Fixtures.agent_fixture()
      {:ok, _} = GlobalPermissions.grant(other.id, "Read")
      refute has_element?(view, "#agent-grants", "Read")
    end

    test "Remove takes the grant away, and Undo brings back the same one", %{conn: conn} do
      %{channel: channel, agent: agent} = Fixtures.scenario()
      {:ok, grant} = GlobalPermissions.grant(agent.id, "Bash", channel_id: channel.id)

      {:ok, _} =
        GlobalPermissions.record_use(grant, %{
          channel_id: channel.id,
          agent_id: agent.id,
          permission: "Bash",
          patterns: []
        })

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      assert has_element?(view, "#grant-#{grant.id}-meta", "1 auto-approval · last")

      view |> element("#remove-grant-#{grant.id}") |> render_click()
      refute has_element?(view, "#grant-#{grant.id}")
      assert has_element?(view, "#agent-grants-empty")

      assert has_element?(
               view,
               "#undo-toast",
               "Removed Bash from @#{agent.name}'s global permissions."
             )

      assert GlobalPermissions.get(agent.id, "bash") == nil

      view |> element("#undo-delete") |> render_click()
      refute has_element?(view, "#undo-toast")
      assert has_element?(view, "#grant-#{grant.id}-meta", "1 auto-approval")
      assert %{id: id, granted_at: at} = GlobalPermissions.get(agent.id, "bash")
      assert {id, at} == {grant.id, grant.granted_at}

      # dismissed, it stays removed
      view |> element("#remove-grant-#{grant.id}") |> render_click()
      view |> element("#undo-toast button[aria-label=Dismiss]") |> render_click()
      refute has_element?(view, "#undo-toast")
      assert GlobalPermissions.get(agent.id, "bash") == nil
    end

    test "Remove takes only a grant of the agent on the page", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "mine"})
      other = Fixtures.agent_fixture(%{name: "theirs"})
      {:ok, theirs} = GlobalPermissions.grant(other.id, "Bash")

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      render_click(view, "remove_grant", %{"id" => theirs.id})

      refute has_element?(view, "#undo-toast")
      assert GlobalPermissions.get(other.id, "bash")
    end

    test "a Claude Code agent's Permissions row counts its grants", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "claudey", engine: "claude_code"})
      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      refute has_element?(view, "#agent-grants-link")

      {:ok, _} = GlobalPermissions.grant(agent.id, "Bash")
      {:ok, _} = GlobalPermissions.grant(agent.id, "WebFetch")

      assert has_element?(
               view,
               "#agent-permissions #agent-grants-link[href='#agent-global-permissions']",
               "+ 2 global"
             )
    end
  end

  describe "creating" do
    test "creates an agent and lands on its page", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/agents/new")
      assert has_element?(view, "#cancel-edit[href='/agents']")

      view
      |> form("#agent-form",
        agent: %{
          name: "Backend",
          display_name: "Backend engineer",
          role: "Owns the Phoenix backend",
          system_prompt: "You are the backend engineer.",
          opencode_agent: "build"
        }
      )
      |> render_submit()

      assert %{display_name: "Backend engineer", role: "Owns the Phoenix backend", model_id: nil} =
               agent = Agents.get_by_name("backend")

      assert_redirect(view, ~p"/agents/#{agent.id}")
    end

    test "shows validation errors inline", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/agents/new")

      view
      |> form("#agent-form", agent: %{name: "has spaces"})
      |> render_submit()

      assert has_element?(view, "#agent-form", "must be lowercase letters")
      assert Agents.list() == []
    end

    test "fills the OpenCode agent datalist from the server when a repository exists", %{
      conn: conn
    } do
      repository = Fixtures.repository_fixture()

      stub(OC, :agents, fn dir, _opts ->
        assert dir == repository.path

        {:ok,
         [
           %{"name" => "plan", "mode" => "primary"},
           %{"name" => "build", "mode" => "primary"},
           %{"name" => "custom-reviewer", "mode" => "primary"},
           %{"name" => "title", "mode" => "primary", "hidden" => true},
           %{"name" => "explore", "mode" => "subagent"},
           %{"mode" => "no-name"}
         ]}
      end)

      {:ok, view, _html} = live(conn, ~p"/agents/new")
      render_async(view)

      assert has_element?(view, "#opencode-agents option[value='build']")
      assert has_element?(view, "#opencode-agents option[value='plan']")
      assert has_element?(view, "#opencode-agents option[value='custom-reviewer']")
      refute has_element?(view, "#opencode-agents option[value='title']")
      refute has_element?(view, "#opencode-agents option[value='explore']")

      assert has_element?(view, "#agent-form select[name='agent[opencode_agent]']")
    end

    test "offers the built-in agents when the OpenCode server is unreachable", %{conn: conn} do
      Fixtures.repository_fixture()
      stub(OC, :agents, fn _dir, _opts -> {:error, {:transport, %{reason: :econnrefused}}} end)

      {:ok, view, _html} = live(conn, ~p"/agents/new")
      render_async(view)

      assert has_element?(view, "#opencode-agents option[value='build']")
      assert has_element?(view, "#opencode-agents option[value='plan']")

      assert has_element?(view, "#agent-form select[name='agent[opencode_agent]']")
    end

    test "offers the built-in agents with no repository registered", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/agents/new")
      assert has_element?(view, "#opencode-agents option[value='build']")
      assert has_element?(view, "#opencode-agents option[value='plan']")
    end
  end

  describe "groups" do
    test "the sidebar and the list show group headings, and the form saves a group", %{conn: conn} do
      eng = Fixtures.agent_fixture(%{name: "builder", group: "Engineering"})
      loose = Fixtures.agent_fixture(%{name: "loose"})

      {:ok, view, _html} = live(conn, ~p"/agents")
      assert has_element?(view, "#sidebar-group-engineering", "Engineering")
      assert has_element?(view, "#agents-group-engineering", "Engineering")
      assert has_element?(view, "#sidebar-agent-#{eng.id}")
      assert has_element?(view, "#sidebar-agent-#{loose.id}")

      {:ok, view, _html} = live(conn, ~p"/agents/#{loose.id}/edit")
      assert has_element?(view, "#agent-groups option[value='Engineering']")
      view |> form("#agent-form", agent: %{group: "Product"}) |> render_submit()
      assert Canopy.Agents.get!(loose.id).group == "Product"
    end
  end

  describe "editing" do
    test "edits an existing agent and returns to its page", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "reviewer", role: "Reviews"})
      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}/edit")
      render_async(view)

      assert page_title(view) =~ "@reviewer"
      assert has_element?(view, "#agent-form input[name='agent[name]'][value='reviewer']")
      assert has_element?(view, "#cancel-edit[href='/agents/#{agent.id}']")

      # picking a provider enables the model select, as in the browser
      view |> form("#agent-form", agent: %{model_provider: "opencode"}) |> render_change()

      view
      |> form("#agent-form",
        agent: %{
          role: "Reviews every diff",
          model_provider: "opencode",
          model_id: "gpt-5-nano"
        }
      )
      |> render_submit()

      assert %{role: "Reviews every diff", model_provider: "opencode"} = Agents.get!(agent.id)
      assert_redirect(view, ~p"/agents/#{agent.id}")

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      assert has_element?(view, "#agent-about", "Reviews every diff")
      assert has_element?(view, "#agent-about", "opencode/gpt-5-nano")
    end
  end

  describe "the model picker" do
    test "the badge opens a modal and picking a model saves it", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "picky"})
      {:ok, view, _html} = live(conn, ~p"/agents")

      refute has_element?(view, "#model-picker")
      assert has_element?(view, "#model-#{agent.id}", "default")

      view |> element("#model-#{agent.id}") |> render_click()

      assert has_element?(view, "#model-picker", "Model for @picky")
      assert has_element?(view, "#model-option-default")
      assert has_element?(view, "#model-option-opencode-gpt-5-nano")
      assert has_element?(view, "#model-option-openai-gpt-5-4")

      view |> element("#model-option-opencode-gpt-5-nano") |> render_click()

      assert %{model_provider: "opencode", model_id: "gpt-5-nano"} = Agents.get!(agent.id)
      refute has_element?(view, "#model-picker")
      assert has_element?(view, "#model-#{agent.id}", "opencode/gpt-5-nano")
      assert render(view) =~ "now runs on opencode/gpt-5-nano"
    end

    test "the current model is marked and can be cleared back to the default", %{conn: conn} do
      agent =
        Fixtures.agent_fixture(%{
          name: "setagent",
          model_provider: "openai",
          model_id: "gpt-5.4"
        })

      {:ok, view, _html} = live(conn, ~p"/agents")
      view |> element("#model-#{agent.id}") |> render_click()

      assert has_element?(view, "#model-option-openai-gpt-5-4.bg-primary\\/10")
      refute has_element?(view, "#model-option-default.bg-primary\\/10")

      view |> element("#model-option-default") |> render_click()

      assert %{model_provider: nil, model_id: nil} = Agents.get!(agent.id)
      assert has_element?(view, "#model-#{agent.id}", "default")
      assert render(view) =~ "back on its OpenCode default model"
    end

    test "closing leaves the model alone", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "untouched"})
      {:ok, view, _html} = live(conn, ~p"/agents")

      view |> element("#model-#{agent.id}") |> render_click()
      view |> element("#close-model-picker") |> render_click()

      refute has_element?(view, "#model-picker")
      assert %{model_provider: nil, model_id: nil} = Agents.get!(agent.id)
    end

    test "says so when OpenCode offered no models", %{conn: conn} do
      stub(OC, :providers, fn _opts -> {:error, {:transport, %{reason: :econnrefused}}} end)
      agent = Fixtures.agent_fixture(%{name: "offline"})

      {:ok, view, _html} = live(conn, ~p"/agents")
      view |> element("#model-#{agent.id}") |> render_click()

      assert has_element?(view, "#model-picker-empty", "OpenCode did not answer")
    end
  end

  describe "model override" do
    test "offers providers and models from OpenCode and validates the pair", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/agents/new")
      render_async(view)

      assert has_element?(
               view,
               "#agent-form select[name='agent[model_provider]'] option[value='opencode']"
             )

      assert has_element?(
               view,
               "#agent-form select[name='agent[model_provider]'] option[value='openai']"
             )

      # picking a provider fills the model list
      html =
        view
        |> form("#agent-form",
          agent: %{name: "picky", display_name: "Picky", model_provider: "opencode"}
        )
        |> render_change()

      assert html =~ "claude-haiku-4-5"
      assert html =~ "gpt-5-nano"
      refute html =~ "gpt-5.4</option>"

      # saving with a provider but no model is refused
      html =
        view
        |> form("#agent-form",
          agent: %{name: "picky", display_name: "Picky", model_provider: "opencode", model_id: ""}
        )
        |> render_submit()

      assert html =~ "pick a model from opencode"
      assert Agents.get_by_name("picky") == nil

      # a valid pair saves
      view
      |> form("#agent-form",
        agent: %{
          name: "picky",
          display_name: "Picky",
          model_provider: "opencode",
          model_id: "gpt-5-nano"
        }
      )
      |> render_submit()

      assert %{model_provider: "opencode", model_id: "gpt-5-nano"} = Agents.get_by_name("picky")
    end

    test "the form shows the price of the chosen model, and the default's when none is chosen", %{
      conn: conn
    } do
      {:ok, view, _html} = live(conn, ~p"/agents/new")
      render_async(view)
      assert has_element?(view, "#model-price", "opencode/gpt-5-nano")
      assert has_element?(view, "#model-price", "(OpenCode's default)")
      assert has_element?(view, "#model-price", "$0.05 in / $0.4 out")

      view |> form("#agent-form", agent: %{model_provider: "opencode"}) |> render_change()

      view
      |> form("#agent-form", agent: %{model_provider: "opencode", model_id: "claude-haiku-4-5"})
      |> render_change()

      assert has_element?(view, "#model-price", "$1.00 in / $5.00 out per million tokens")

      view |> form("#agent-form", agent: %{model_provider: "openai"}) |> render_change()

      view
      |> form("#agent-form", agent: %{model_provider: "openai", model_id: "gpt-5.4"})
      |> render_change()

      # a provider whose every model is $0 is unpriced, not free
      assert has_element?(view, "#model-price", "no per-token price reported")
      refute has_element?(view, "#model-price", "free")

      # a $0 model among priced ones really is free
      view |> form("#agent-form", agent: %{model_provider: "opencode"}) |> render_change()

      view
      |> form("#agent-form", agent: %{model_provider: "opencode", model_id: "big-pickle"})
      |> render_change()

      assert has_element?(view, "#model-price", "big-pickle — free")
    end

    test "an existing override for an unconfigured provider is shown and flagged", %{conn: conn} do
      agent =
        Fixtures.agent_fixture(%{
          name: "legacy",
          model_provider: "anthropic",
          model_id: "claude-sonnet-4-5"
        })

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}/edit")
      render_async(view)
      assert render(view) =~ "anthropic (not configured)"

      html =
        view
        |> form("#agent-form",
          agent: %{model_provider: "anthropic", model_id: "claude-sonnet-4-5"}
        )
        |> render_submit()

      assert html =~ "is not configured in OpenCode"
      assert Agents.get!(agent.id).model_provider == "anthropic"
    end

    test "falls back to text inputs when the provider list is unavailable", %{conn: conn} do
      stub(OC, :providers, fn _opts -> {:error, {:transport, %{reason: :econnrefused}}} end)
      {:ok, view, _html} = live(conn, ~p"/agents/new")
      render_async(view)

      assert has_element?(view, "#agent-form input[name='agent[model_provider]']")
      assert has_element?(view, "#agent-form input[name='agent[model_id]']")
    end
  end

  describe "default models" do
    alias Canopy.Settings

    defp set_defaults do
      {:ok, _} =
        Settings.put_default_model("opencode", %{
          model_provider: "opencode",
          model_id: "claude-haiku-4-5"
        })

      {:ok, _} = Settings.put_default_model("claude_code", %{model_id: "sonnet"})
      {:ok, _} = Settings.put_default_effort("claude_code", "high")
    end

    test "the list labels inherited models and names the defaults", %{conn: conn} do
      oc = Fixtures.agent_fixture(%{name: "oc"})
      cc = Fixtures.agent_fixture(%{name: "cc", engine: "claude_code", model_id: nil})
      own = Fixtures.agent_fixture(%{name: "own", engine: "claude_code", model_id: "opus"})

      {:ok, view, _html} = live(conn, ~p"/agents")
      assert has_element?(view, "#model-#{oc.id}", "default")
      assert has_element?(view, "#default-model-claude_code", "Claude Code's own default")
      assert has_element?(view, "#default-model-codex", "Codex's own default")
      assert has_element?(view, "#default-model-opencode", "OpenCode's own default")
      # the words aren't set like a model id
      refute has_element?(view, "#default-model-codex .font-mono")

      set_defaults()
      # the page follows Settings without a reload
      assert has_element?(view, "#model-#{oc.id}", "default · opencode/claude-haiku-4-5")
      assert has_element?(view, "#model-#{cc.id}", "default · sonnet")
      refute has_element?(view, "#model-#{cc.id}.badge")
      assert has_element?(view, "#model-#{own.id}.badge", "opus")
      assert has_element?(view, "#default-model-claude_code", "sonnet")
      assert has_element?(view, "#default-model-opencode", "opencode/claude-haiku-4-5")
      assert has_element?(view, "#default-model-claude_code .font-mono", "sonnet")
      assert has_element?(view, "#default-models-settings[href='/settings']")
    end

    test "the picker's default option names the default and clears the agent's own", %{
      conn: conn
    } do
      set_defaults()

      agent =
        Fixtures.agent_fixture(%{name: "chosen", model_provider: "openai", model_id: "gpt-5.4"})

      {:ok, view, _html} = live(conn, ~p"/agents")
      render_async(view)
      view |> element("#model-#{agent.id}") |> render_click()

      assert has_element?(view, "#model-option-default", "Default (opencode/claude-haiku-4-5)")
      assert has_element?(view, "#model-option-default", "Canopy's OpenCode default")

      view |> element("#model-option-default") |> render_click()

      assert %{model_provider: nil, model_id: nil} = Agents.get!(agent.id)
      assert render(view) =~ "@chosen now uses the default model (opencode/claude-haiku-4-5)."
    end

    test "Claude Code rows get a picker with the default and the aliases", %{conn: conn} do
      set_defaults()
      agent = Fixtures.agent_fixture(%{name: "claudy", engine: "claude_code", model_id: nil})

      {:ok, view, _html} = live(conn, ~p"/agents")
      view |> element("#model-#{agent.id}") |> render_click()

      assert has_element?(view, "#model-option-default.bg-primary\\/10", "Default (sonnet)")
      assert has_element?(view, "#model-option-claude-opus")
      refute has_element?(view, "#model-picker-empty")
      refute has_element?(view, "#model-option-opencode-gpt-5-nano")

      view |> element("#model-option-claude-opus") |> render_click()
      assert Agents.get!(agent.id).model_id == "opus"
      assert has_element?(view, "#model-#{agent.id}.badge", "opus")

      view |> element("#model-#{agent.id}") |> render_click()
      view |> element("#model-option-default") |> render_click()
      assert Agents.get!(agent.id).model_id == nil
      assert has_element?(view, "#model-#{agent.id}", "default · sonnet")
    end

    test "the form's Default option saves nil, and the page links the default", %{conn: conn} do
      set_defaults()

      agent =
        Fixtures.agent_fixture(%{
          name: "formed",
          engine: "claude_code",
          model_id: "haiku",
          effort: "low"
        })

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}/edit")
      assert has_element?(view, "select#claude-model option[value='']", "Default (sonnet)")
      assert has_element?(view, "select#claude-effort option[value='']", "Default (high)")

      view
      |> form("#agent-form", agent: %{model_id: "", effort: ""})
      |> render_submit()

      assert %{model_id: nil, effort: nil} = Agents.get!(agent.id)

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      assert has_element?(view, "#agent-model", "sonnet")
      assert has_element?(view, "#agent-model-default[href='/settings#claude-panel']", "default")
      assert has_element?(view, "#agent-permissions", "effort high (default)")
    end

    test "switching the engine drops the old engine's model", %{conn: conn} do
      agent =
        Fixtures.agent_fixture(%{
          name: "switcher",
          model_provider: "opencode",
          model_id: "gpt-5-nano"
        })

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}/edit")
      render_async(view)

      view |> form("#agent-form", agent: %{engine: "claude_code"}) |> render_change()
      assert has_element?(view, "select#claude-model")
      refute has_element?(view, "select#claude-model option[selected]")

      view |> form("#agent-form", agent: %{engine: "claude_code"}) |> render_submit()

      assert %{engine: "claude_code", model_provider: nil, model_id: nil} = Agents.get!(agent.id)
    end

    test "the engine select offers the default first; a new agent follows it", %{conn: conn} do
      {:ok, _} = Settings.put_default_engine("claude_code")

      {:ok, view, _html} = live(conn, ~p"/agents/new")

      assert has_element?(
               view,
               "select#agent-engine-select option:first-child[value='']",
               "Default (Claude Code)"
             )

      # the form shows the fields of the engine the agent will run on
      assert has_element?(view, "select#claude-model")

      view
      |> form("#agent-form",
        agent: %{name: "follower", system_prompt: "You follow.", engine: ""}
      )
      |> render_submit()

      agent = Agents.get_by_name("follower")
      assert agent.engine == nil

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      assert has_element?(view, "#agent-engine", "Claude Code")
      assert has_element?(view, "#agent-engine-default a[href='/settings#engine-panel']")
      assert has_element?(view, "#agent-permissions")
    end

    test "switching between the default and its own engine keeps the model", %{conn: conn} do
      agent =
        Fixtures.agent_fixture(%{
          name: "keeper",
          model_provider: "opencode",
          model_id: "gpt-5-nano"
        })

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}/edit")
      render_async(view)

      # OpenCode is the default, so naming it changes nothing the agent runs on
      view |> form("#agent-form", agent: %{engine: "opencode"}) |> render_change()
      view |> form("#agent-form", agent: %{engine: "opencode"}) |> render_submit()

      assert %{engine: "opencode", model_provider: "opencode", model_id: "gpt-5-nano"} =
               Agents.get!(agent.id)

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}/edit")
      render_async(view)
      view |> form("#agent-form", agent: %{engine: ""}) |> render_change()
      view |> form("#agent-form", agent: %{engine: ""}) |> render_submit()

      assert %{engine: nil, model_id: "gpt-5-nano"} = Agents.get!(agent.id)
    end

    test "a model left from the old default shows the new default, and saves away", %{
      conn: conn
    } do
      set_defaults()

      agent =
        Fixtures.agent_fixture(%{
          name: "left",
          model_provider: "opencode",
          model_id: "gpt-5-nano"
        })

      {:ok, _} = Settings.put_default_engine("claude_code")

      {:ok, view, _html} = live(conn, ~p"/agents")
      assert has_element?(view, "#model-#{agent.id}", "default · sonnet")
      refute has_element?(view, "#model-#{agent.id}.badge")

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}/edit")
      view |> form("#agent-form", agent: %{role: "Still here"}) |> render_submit()

      assert %{role: "Still here", model_provider: nil, model_id: nil, engine: nil} =
               Agents.get!(agent.id)
    end

    test "the price lines price the default model", %{conn: conn} do
      set_defaults()

      {:ok, view, _html} = live(conn, ~p"/agents/new")
      render_async(view)
      assert has_element?(view, "#model-price", "opencode/claude-haiku-4-5 (default)")
      assert has_element?(view, "#model-price", "$1.00 in / $5.00 out")

      assert has_element?(
               view,
               "#agent-form select[name='agent[model_provider]'] option[value='']",
               "Default (opencode/claude-haiku-4-5)"
             )

      plain = Fixtures.agent_fixture(%{name: "plain"})
      {:ok, view, _html} = live(conn, ~p"/agents/#{plain.id}")
      render_async(view)
      assert has_element?(view, "#agent-model", "opencode/claude-haiku-4-5")
      assert has_element?(view, "#agent-model-default[href='/settings#opencode-panel']")
      assert has_element?(view, "#agent-model-price", "$1.00 in / $5.00 out")
      refute has_element?(view, "#agent-model-price", "(opencode/")
    end
  end

  describe "sharing" do
    test "the list links to Import and the Gallery", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/agents")
      assert has_element?(view, "#agents-import[href='/agents/import']")
      assert has_element?(view, "#agents-gallery[href='/agents/gallery']")
    end

    test "selected rows export as one zip", %{conn: conn} do
      a = Fixtures.agent_fixture(%{name: "pick-a"})
      b = Fixtures.agent_fixture(%{name: "pick-b"})
      {:ok, view, _html} = live(conn, ~p"/agents")
      refute has_element?(view, "#agents-export-bar")

      view |> element("#select-agent-#{a.id}") |> render_click()
      view |> element("#select-agent-#{b.id}") |> render_click()
      assert has_element?(view, "#agents-export-bar[action='/agents/export'][method=get]")
      assert has_element?(view, "#agents-export-selected", "Export selected (2)")

      assert has_element?(
               view,
               "#agents-export-bar input[type=hidden][name='ids[]'][value=#{a.id}]"
             )

      assert has_element?(view, "#agents-export-bar input[type=checkbox][name=memory]")

      view |> element("#select-agent-#{a.id}") |> render_click()
      assert has_element?(view, "#agents-export-selected", "Export selected (1)")
      view |> element("#agents-clear-selection") |> render_click()
      refute has_element?(view, "#agents-export-bar")
    end

    test "an agent's page has Export, with memory left out unless ticked", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "exportable"})
      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")

      assert has_element?(
               view,
               "#export-agent-form[action='/agents/#{agent.id}/export'][method=get]"
             )

      assert has_element?(view, "#export-agent-memory[name=memory]:not([checked])")
      assert has_element?(view, "#export-agent-download", "Download exportable.md")
    end
  end

  describe "fallback model" do
    test "Default follows Settings for the form's engine", %{conn: conn} do
      {:ok, _} = Canopy.Settings.update(%{claude_fallback: "codex:gpt-5-codex"})
      {:ok, view, _html} = live(conn, ~p"/agents/new")
      render_async(view)

      # the default engine (OpenCode) has no fallback set
      assert has_element?(
               view,
               "#agent-fallback option[value='']",
               "Default (none: wait for the reset)"
             )

      assert has_element?(
               view,
               "#agent-fallback option[value='none']",
               "None: wait for the reset"
             )

      assert has_element?(view, "#agent-fallback-help", "when OpenCode reports a usage limit")

      assert has_element?(
               view,
               "#agent-fallback option[value='opencode:opencode/big-pickle']",
               "opencode/big-pickle (pauses with OpenCode)"
             )

      view |> form("#agent-form", agent: %{engine: "claude_code"}) |> render_change()
      render_async(view)

      assert has_element?(
               view,
               "#agent-fallback option[value='']",
               "Default (Codex › gpt-5-codex)"
             )

      assert has_element?(
               view,
               "#agent-fallback option[value='claude_code:sonnet']",
               "sonnet (pauses with Claude Code)"
             )

      assert has_element?(
               view,
               "#agent-fallback option[value='codex:gpt-5-codex']",
               "gpt-5-codex"
             )

      assert has_element?(
               view,
               "#agent-fallback-help",
               "A Claude Code model pauses along with Claude Code"
             )
    end

    test "None saves, and the agent page shows each choice", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "waiter", engine: "claude_code", model_id: "opus"})

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}/edit")
      render_async(view)
      # the agent's own model is left out
      refute has_element?(view, "#agent-fallback option[value='claude_code:opus']")

      view |> form("#agent-form", agent: %{fallback: "none"}) |> render_submit()
      assert Agents.get!(agent.id).fallback == "none"

      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      assert has_element?(view, "#agent-fallback-value", "None: waits for the reset")

      {:ok, _} = Agents.update(Agents.get!(agent.id), %{fallback: "codex:gpt-5-codex"})
      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      assert has_element?(view, "#agent-fallback-value", "Codex › gpt-5-codex")
      refute has_element?(view, "#agent-fallback-value", "default")

      {:ok, _} = Agents.update(Agents.get!(agent.id), %{fallback: nil})
      {:ok, _} = Canopy.Settings.update(%{claude_fallback: "opencode:opencode/big-pickle"})
      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      assert has_element?(view, "#agent-fallback-value", "OpenCode › opencode/big-pickle")

      assert has_element?(
               view,
               "#agent-fallback-value a[href='/settings#claude-panel']",
               "default"
             )
    end
  end

  describe "the agent page's memory panel" do
    setup [:vault, :vault_on]

    test "lists pinned notes, then the latest, and links into /memory", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "remember"})
      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      assert has_element?(view, "#agent-memory-empty", "No notes yet")
      assert has_element?(view, "#agent-memory-total", "0 notes")
      # the description sits under the header row, full width, not squeezed beside it
      assert has_element?(
               view,
               "#agent-memory-panel > div:last-child > #agent-memory-about",
               "ride in every prompt"
             )

      refute has_element?(view, "#agent-memory-panel > div:first-child", "ride in every prompt")

      assert has_element?(
               view,
               ~s(#agent-memory-open[href="/memory?scope=agent&agent=#{agent.id}"])
             )

      # the old editor is gone
      refute has_element?(view, "#edit-memory")
      refute has_element?(view, "#memory-form")

      pinned =
        note_fixture(%{
          scope: {:agent, agent.id},
          slug: "steven-prefs",
          title: "Steven prefers small PRs",
          body: "Small PRs.",
          pinned: true
        })

      for i <- 1..6 do
        note_fixture(%{scope: {:agent, agent.id}, slug: "note-#{i}", title: "Note #{i}"})
      end

      # the agent's writes reach the page through the vault's broadcasts
      assert has_element?(view, "#agent-memory", "Steven prefers small PRs")
      assert has_element?(view, "#agent-memory-total", "7 notes")
      # the pinned one, then the five latest
      assert view
             |> element("#agent-memory")
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query("li")
             |> Enum.count() == 6

      assert has_element?(
               view,
               ~s(#agent-note-#{pinned.id}[href="/memory?vault=agent%3A#{agent.id}&note=steven-prefs"])
             )

      # another agent's note doesn't show here
      other = Fixtures.agent_fixture(%{name: "elsewhere"})
      note_fixture(%{scope: {:agent, other.id}, slug: "theirs", title: "Not mine"})
      _ = render(view)
      refute has_element?(view, "#agent-memory", "Not mine")
    end
  end

  # The vault is experimental and off by default: the page is as before it.
  describe "the agent page's memory panel, vault off" do
    setup [:vault, :vault_off]

    test "the memory panel shows, edits, and follows the agent's own writes", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "remember"})
      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      assert has_element?(view, "#agent-memory-empty")
      refute has_element?(view, "#agent-memory-open")
      refute has_element?(view, "#agent-memory-total")

      view |> element("#edit-memory") |> render_click()

      view
      |> form("#memory-form", memory: "## 2026-09-10\n- **loves** small PRs")
      |> render_submit()

      assert has_element?(view, "#agent-memory strong", "loves")
      assert Canopy.Memory.get(agent.id) =~ "small PRs"
      refute has_element?(view, "#memory-form")

      # the agent writes through the context (as the tool does): the page follows
      {:ok, _} = Canopy.Memory.append(agent.id, "- payments.py is the worker")
      assert has_element?(view, "#agent-memory", "payments.py is the worker")
      assert has_element?(view, "#agent-memory-panel", "updated")
    end

    test "switching the vault on and off swaps the panel in place", %{conn: conn} do
      agent = Fixtures.agent_fixture(%{name: "swapper"})
      {:ok, _} = Canopy.Memory.put(agent.id, "- Old memory.")
      {:ok, view, _html} = live(conn, ~p"/agents/#{agent.id}")
      assert has_element?(view, "#agent-memory", "Old memory.")

      {:ok, _} = Canopy.Vault.set_enabled(true)
      assert has_element?(view, "#agent-memory-open")
      refute has_element?(view, "#edit-memory")

      {:ok, _} = Canopy.Vault.set_enabled(false)
      assert has_element?(view, "#edit-memory")
      assert has_element?(view, "#agent-memory", "Old memory.")
      refute has_element?(view, "#agent-memory-open")
    end
  end
end
