defmodule Canopy.Engine.AssistantToolsTest do
  use ExUnit.Case, async: true

  alias Canopy.Agents.Agent
  alias Canopy.Engine.{ClaudeCode, OpenCode}
  alias Canopy.MCP.Server

  @pa %Agent{kind: "assistant", name: "pa"}
  @agent %Agent{kind: "agent", name: "backend"}

  describe "Claude Code (EN-01, EN-03)" do
    test "other agents never see the assistant's tools" do
      disallowed = ClaudeCode.disallowed_tools(@agent)
      for name <- Server.assistant_only_tools(), do: assert("mcp__canopy__#{name}" in disallowed)
      refute "Bash" in disallowed
    end

    test "the assistant sees its tools, and asks in text, not with code tools" do
      disallowed = ClaudeCode.disallowed_tools(@pa)
      refute Enum.any?(disallowed, &String.starts_with?(&1, "mcp__canopy__"))
      assert Enum.sort(disallowed) == Enum.sort(~w(AskUserQuestion Bash Edit Write NotebookEdit))
    end

    test "a tool allowed on its page is let through, except on a decision turn" do
      pa = %{@pa | allowed_tools: "Bash, WebFetch"}
      refute "Bash" in ClaudeCode.disallowed_tools(pa)

      read_only = ClaudeCode.disallowed_tools(pa, :read_only)
      for tool <- ~w(Bash Edit Write NotebookEdit WebFetch), do: assert(tool in read_only)
    end
  end

  describe "OpenCode (EN-02, EN-03)" do
    test "hides the assistant's tools from other agents" do
      tools = OpenCode.tools(@agent)
      assert tools["canopy_*"] == true
      for name <- Server.assistant_only_tools(), do: assert(tools["canopy_#{name}"] == false)
    end

    test "the assistant keeps them; a decision turn edits nothing" do
      assert OpenCode.tools(@pa) == %{"canopy_*" => true}

      read_only = OpenCode.tools(@pa, :read_only)
      for tool <- ~w(bash edit write patch webfetch), do: assert(read_only[tool] == false)
    end
  end
end
