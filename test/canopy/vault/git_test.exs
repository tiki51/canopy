defmodule Canopy.Vault.GitTest do
  @moduledoc "The vault's history, with real git. Not async: it turns git on for the app."
  use Canopy.DataCase, async: false

  import Canopy.Fixtures

  alias Canopy.Vault
  alias Canopy.Vault.Git

  setup :vault

  setup do
    Application.put_env(:canopy, :vault_git, true)
    Git.reset_available()

    on_exit(fn ->
      Application.put_env(:canopy, :vault_git, false)
      Application.delete_env(:canopy, :vault_git_bin)
      Application.delete_env(:canopy, :vault_git_timeout)
      Git.reset_available()
    end)

    :ok
  end

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-C", dir | args], env: [{"GIT_DIR", nil}, {"GIT_WORK_TREE", nil}])

    out
  end

  test "a commit per write with the author's id in the email; history and diff", %{vault_dir: dir} do
    agent = agent_fixture(%{name: "historian"})

    {:ok, %{note: note}} =
      Vault.write(:team, "x", %{body: "One."}, mode: :create, author: {:agent, agent.id})

    {:ok, _} =
      Vault.write(:team, "x", %{body: "Two."}, mode: :replace, base_rev: note.rev, author: :user)

    log = git!(dir, ["log", "--format=%an <%ae> %s"])
    assert log =~ "@historian <agent+#{agent.id}@canopy.local> @historian: create x"
    assert log =~ "<user@canopy.local>"
    assert log =~ ": update x"

    assert {:ok, [newest, oldest]} = Vault.history(:team, "x")
    assert newest.author == :user
    assert oldest.author == {:agent, agent.id}
    # the body line and the updated_by line, and `updated:` when the second turned
    assert newest.added == newest.removed and newest.added in 2..3
    assert {:ok, diff} = Vault.diff(:team, "x", newest.sha)
    assert diff =~ "-One."
    assert diff =~ "+Two."
    assert {:error, :not_found} = Vault.diff(:team, "x", "not-a-sha")
  end

  test "an existing vault's first commit is the import; outside edits commit as outside Canopy",
       %{vault_dir: dir} do
    File.mkdir_p!(Path.join(dir, "team"))
    File.write!(Path.join(dir, "team/old.md"), "Before git.\n")
    Vault.sweep([:team])
    Git.init(dir)
    assert git!(dir, ["log", "--format=%s"]) =~ "import: existing vault"

    write_note_file!(:team, "old", "Edited in Obsidian.\n")
    Vault.sweep([:team])
    assert git!(dir, ["log", "-1", "--format=%an %s"]) =~ "Outside Canopy outside Canopy: 1 note"
    assert {:ok, [%{author: :outside} | _]} = Vault.history(:team, "old")
  end

  test "a vault with no .git inside another repository never commits to the outer one", %{
    vault_dir: dir
  } do
    outer = Path.dirname(dir) |> Path.join("outer-#{System.unique_integer([:positive])}")
    inner = Path.join(outer, "vault")
    File.mkdir_p!(inner)
    git!(outer, ["init", "-q"])
    File.write!(Path.join(outer, "staged.txt"), "staged")
    git!(outer, ["add", "staged.txt"])
    on_exit(fn -> File.rm_rf(outer) end)

    # .git can't be made: a file stands in its place
    File.write!(Path.join(inner, ".git"), "not a repo")
    Vault.Location.own(inner)
    {:ok, _} = Vault.write(:team, "x", %{body: "x"}, mode: :create)

    {_, status} = System.cmd("git", ["-C", outer, "rev-parse", "HEAD"], stderr_to_stdout: true)
    refute status == 0
    assert Enum.any?(Vault.stats().warnings, &(&1 =~ ".git isn't a repository"))
  end

  test "inherited GIT_* vars, global signing and hooks change nothing", %{vault_dir: dir} do
    home = Path.join(dir, "home")
    hooks = Path.join(home, "hooks")
    File.mkdir_p!(hooks)
    File.write!(Path.join(hooks, "pre-commit"), "#!/bin/sh\nexit 1\n")
    File.chmod!(Path.join(hooks, "pre-commit"), 0o755)

    File.write!(Path.join(home, ".gitconfig"), """
    [commit]
      gpgsign = true
    [core]
      hooksPath = #{hooks}
    """)

    previous = for k <- ~w(HOME GIT_DIR GIT_INDEX_FILE), into: %{}, do: {k, System.get_env(k)}
    System.put_env("HOME", home)
    System.put_env("GIT_DIR", "/nonexistent/.git")
    System.put_env("GIT_INDEX_FILE", "/nonexistent/index")

    on_exit(fn ->
      Enum.each(previous, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)

    {:ok, _} = Vault.write(:team, "x", %{body: "x"}, mode: :create)
    System.delete_env("GIT_DIR")
    System.delete_env("GIT_INDEX_FILE")
    assert git!(dir, ["log", "--format=%s"]) =~ "create x"
  end

  test "a hung git times out and the write still succeeds", %{vault_dir: dir} do
    fake = Path.join(dir, "slow-git")

    File.write!(fake, """
    #!/bin/sh
    for a in "$@"; do [ "$a" = "--version" ] && { echo 'git version 2'; exit 0; }; done
    exec sleep 30
    """)

    File.chmod!(fake, 0o755)
    Application.put_env(:canopy, :vault_git_bin, fake)
    Application.put_env(:canopy, :vault_git_timeout, 200)
    Git.reset_available()

    assert {:error, :timeout} = Git.run(dir, ["status"])
    assert {:ok, _} = Vault.write(:team, "x", %{body: "x"}, mode: :create)
  end

  test "a timed-out git's children are killed with it", %{vault_dir: dir} do
    fake = Path.join(dir, "forking-git")
    marker = "30.#{System.unique_integer([:positive])}"

    # a child, not exec: killing git alone would leave the sleep running
    File.write!(fake, """
    #!/bin/sh
    for a in "$@"; do [ "$a" = "--version" ] && { echo 'git version 2'; exit 0; }; done
    sleep #{marker}
    """)

    File.chmod!(fake, 0o755)
    on_exit(fn -> System.cmd("pkill", ["-9", "-f", "sleep #{marker}"]) end)
    Application.put_env(:canopy, :vault_git_bin, fake)
    Application.put_env(:canopy, :vault_git_timeout, 300)
    Git.reset_available()

    assert {:error, :timeout} = Git.run(dir, ["status"])
    # a killed child can still be listed until it is reaped
    assert Enum.any?(1..20, fn _ ->
             match?({_, 1}, System.cmd("pgrep", ["-f", "sleep #{marker}"])) or
               (Process.sleep(50) && false)
           end)
  end

  test "a killed git's index.lock is cleared, so history doesn't stop", %{vault_dir: dir} do
    {:ok, _} = Vault.write(:team, "x", %{body: "One."}, mode: :create)
    lock = Path.join([dir, ".git", "index.lock"])
    File.write!(lock, "")
    # as old as a timed-out git's would be
    File.touch!(lock, System.os_time(:second) - 10)

    {:ok, %{note: note}} = Vault.write(:team, "x", %{body: "Two."}, mode: :append)
    refute File.exists?(lock)
    assert {:ok, [_, _]} = Vault.history(:team, note.slug)
  end

  test "git missing: writes still succeed and history is off" do
    Application.put_env(:canopy, :vault_git_bin, "/nonexistent/git")
    Git.reset_available()
    assert {:ok, _} = Vault.write(:team, "x", %{body: "x"}, mode: :create)
    assert {:error, :no_git} = Vault.history(:team, "x")
    refute Vault.stats().git?
  end
end
