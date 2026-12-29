defmodule Canopy.Vault.Git do
  @moduledoc """
  The vault's history: a local git repository in `<vault>/.git`, one commit
  per Canopy write, and one per batch of edits made outside Canopy.

  Every call is pinned to the vault and cut off from the user's git setup:
  `GIT_DIR`, `GIT_WORK_TREE` and `GIT_CEILING_DIRECTORIES` point at the
  vault (the dev vault lives inside the canopy checkout, and git must never
  walk up into it); global and system config are ignored, so no signing,
  hooks or identity of the user's apply; nothing prompts. Each call is an
  argument list (never a shell) run under a Port with a timeout, and the OS
  process is killed when it overruns.

  When git is missing (macOS without the Command Line Tools opens an install
  dialog instead of failing, so `xcode-select -p` is checked first) or off
  (`config :canopy, :vault_git, false`), history is off and every write
  still works.
  """

  require Logger

  @timeout 5_000
  @gitignore """
  .obsidian/workspace*.json
  .trash/
  .*.tmp-*
  .canopy.lock
  """

  @doc "True when history is on for `dir`."
  def enabled?(dir), do: available?() and not broken?(dir)

  @doc "True when git can run here (cached)."
  def available? do
    if Application.get_env(:canopy, :vault_git, true) == false do
      false
    else
      case :persistent_term.get({__MODULE__, :available}, nil) do
        nil ->
          available = detect()
          :persistent_term.put({__MODULE__, :available}, available)
          available

        available ->
          available
      end
    end
  end

  @doc false
  def reset_available, do: :persistent_term.erase({__MODULE__, :available})

  defp detect do
    bin = binary()

    with true <- xcode_ok?(bin),
         path when is_binary(path) <- System.find_executable(bin),
         {:ok, "git version" <> _} <- run_raw(nil, path, ["--version"], 3_000) do
      true
    else
      _ -> false
    end
  end

  # Only the system git under /usr/bin needs the Command Line Tools.
  defp xcode_ok?(bin) do
    if bin == "git" and match?({:unix, :darwin}, :os.type()) and
         System.find_executable("git") == "/usr/bin/git" do
      case System.cmd("xcode-select", ["-p"], stderr_to_stdout: true) do
        {_, 0} -> true
        _ -> false
      end
    else
      true
    end
  rescue
    _ -> false
  end

  defp binary, do: Application.get_env(:canopy, :vault_git_bin, "git")

  @doc "The warning when `<vault>/.git` exists but isn't a directory."
  def broken?(dir) do
    case File.lstat(Path.join(dir, ".git")) do
      {:ok, %{type: :directory}} -> false
      {:ok, _} -> true
      {:error, _} -> false
    end
  end

  @doc """
  Creates the repository when the vault has none. A vault that already holds
  notes gets them committed as `import: existing vault`; `except:` leaves out
  the note being written, which gets its own commit. Call under the lock.
  """
  def init(dir, opts \\ []) do
    with true <- available?(),
         false <- broken?(dir),
         false <- File.dir?(Path.join(dir, ".git")) do
      File.mkdir_p!(dir)
      ignore = Path.join(dir, ".gitignore")
      unless File.exists?(ignore), do: File.write!(ignore, @gitignore)

      with {:ok, _} <- run(dir, ["init", "-q"]) do
        paths = Enum.filter(~w(agents repos team), &File.dir?(Path.join(dir, &1)))
        run(dir, ["add", "-A", "--", ".gitignore" | paths])
        # the note being written gets its own commit, not the import's
        if except = opts[:except],
          do: run(dir, ["rm", "--cached", "-q", "--ignore-unmatch", "--", except])

        commit(dir, "import: existing vault", "Canopy <canopy@localhost>")
      end
    end

    :ok
  end

  @doc """
  Commits one note's change: `git add` (or `git rm --cached` for a delete),
  then `git commit`. A failure is retried once and logged; it never fails
  the write. Call under the lock.
  """
  def commit_note(dir, relpath, action, message, author) do
    if enabled?(dir) do
      init(dir, except: relpath)

      stage =
        if action == :delete,
          do: ["rm", "--cached", "-q", "--ignore-unmatch", "--", relpath],
          else: ["add", "--", relpath]

      attempt = fn ->
        with {:ok, _} <- run(dir, stage), do: commit(dir, message, author)
      end

      case attempt.() do
        {:ok, _} ->
          :ok

        _ ->
          case attempt.() do
            {:ok, _} -> :ok
            error -> Logger.warning("vault commit failed for #{relpath}: #{inspect(error)}")
          end
      end
    end

    :ok
  end

  @doc "Commits every change in the scope folders as an outside edit. Call under the lock."
  def commit_outside(dir, count) do
    if enabled?(dir) do
      init(dir)
      paths = Enum.filter(~w(agents repos team), &File.dir?(Path.join(dir, &1)))

      if paths != [] do
        run(dir, ["add", "-A", "--" | paths])
        note = if count == 1, do: "1 note", else: "#{count} notes"
        commit(dir, "outside Canopy: #{note}", "Outside Canopy <outside@canopy.local>")
      end
    end

    :ok
  end

  @doc "Commits everything as one change (reset). Call under the lock."
  def commit_all(dir, message) do
    if enabled?(dir) do
      init(dir)
      run(dir, ["add", "-A"])
      commit(dir, message, "Canopy <canopy@localhost>")
    end

    :ok
  end

  # nothing staged is not a failure
  defp commit(dir, message, author) do
    case run(dir, ["diff", "--cached", "--quiet"]) do
      {:ok, _} ->
        {:ok, :nothing}

      _ ->
        run(dir, ["commit", "-q", "--no-verify", "-m", message, "--author", author])
    end
  end

  @doc """
  The history of one note, newest first:
  `{:ok, [%{sha, author, at, added, removed}]}` or `{:error, :no_git}`.
  """
  def log(dir, relpath, limit) do
    if enabled?(dir) and File.dir?(Path.join(dir, ".git")) do
      format = "--format=%x1e%H%x1f%an%x1f%ae%x1f%aI"

      case run(dir, [
             "log",
             "--follow",
             "--numstat",
             format,
             "-n",
             to_string(limit),
             "--",
             relpath
           ]) do
        {:ok, out} -> {:ok, parse_log(out)}
        _ -> {:ok, []}
      end
    else
      {:error, :no_git}
    end
  end

  defp parse_log(out) do
    out
    |> String.split("\x1e", trim: true)
    |> Enum.flat_map(fn chunk ->
      case String.split(chunk, "\n", parts: 2) do
        [head | rest] ->
          case String.split(head, "\x1f") do
            [sha, _name, email, at] ->
              {added, removed} = numstat(List.first(rest) || "")

              at =
                case DateTime.from_iso8601(at) do
                  {:ok, dt, _} -> dt
                  _ -> nil
                end

              [%{sha: sha, author: author(email), at: at, added: added, removed: removed}]

            _ ->
              []
          end

        _ ->
          []
      end
    end)
  end

  defp numstat(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.reduce({0, 0}, fn line, {a, r} ->
      case String.split(line, "\t") do
        [add, rem | _] -> {a + to_int(add), r + to_int(rem)}
        _ -> {a, r}
      end
    end)
  end

  defp to_int(text) do
    case Integer.parse(text) do
      {n, _} -> n
      :error -> 0
    end
  end

  @doc "Who a commit's email names."
  def author("agent+" <> rest), do: {:agent, rest |> String.split("@") |> hd()}
  def author("user@" <> _), do: :user
  def author(_), do: :outside

  @doc "The author string for a commit by `who`."
  def author_line({:agent, id}, name), do: "@#{plain(name)} <agent+#{id}@canopy.local>"
  def author_line(:user, name), do: "#{plain(name)} <user@canopy.local>"
  def author_line(_, _), do: "Outside Canopy <outside@canopy.local>"

  # `<` and `>` (and newlines) would make `--author` invalid
  defp plain(name) do
    case name |> to_string() |> String.replace(~r/[<>\r\n]/, "") |> String.trim() do
      "" -> "Canopy"
      name -> name
    end
  end

  @doc "One commit's change to a note, as a unified diff."
  def show(dir, sha, relpath) do
    cond do
      not (enabled?(dir) and File.dir?(Path.join(dir, ".git"))) ->
        {:error, :no_git}

      not Regex.match?(~r/\A[0-9a-f]{7,40}\z/, sha) ->
        {:error, :not_found}

      true ->
        case run(dir, ["show", "--format=", sha, "--", relpath]) do
          {:ok, out} -> {:ok, out}
          _ -> {:error, :not_found}
        end
    end
  end

  # -- Running git ----------------------------------------------------------------

  @doc false
  def run(dir, args) do
    timeout = Application.get_env(:canopy, :vault_git_timeout, @timeout)

    case System.find_executable(binary()) do
      nil ->
        {:error, :no_git}

      path ->
        if dir, do: clear_index_lock(dir, timeout)

        with {:error, :timeout} = error <- run_raw(dir, path, args, timeout) do
          # the killed git leaves its lock behind, and every later commit fails on it
          if dir, do: clear_index_lock(dir, 0)
          error
        end
    end
  end

  # Calls run under the vault's Mutex, so no Canopy git is running: a lock
  # older than the timeout is a killed or crashed git's.
  defp clear_index_lock(dir, older_than_ms) do
    lock = Path.join([dir, ".git", "index.lock"])

    with {:ok, %{mtime: mtime}} <- File.lstat(lock, time: :posix),
         true <- System.os_time(:second) - mtime >= div(older_than_ms, 1000) do
      File.rm(lock)
      Logger.warning("vault: removed a stale #{lock}")
    end
  end

  defp run_raw(dir, path, args, timeout) do
    config = [
      "-c",
      "commit.gpgsign=false",
      "-c",
      "core.hooksPath=/dev/null",
      "-c",
      "user.name=Canopy",
      "-c",
      "user.email=canopy@localhost",
      "-c",
      "core.quotepath=false",
      # a detached auto gc outlives the timeout's tree kill; vault repos are small
      "-c",
      "gc.auto=0",
      "-c",
      "maintenance.auto=false"
    ]

    opts = [
      :binary,
      :exit_status,
      :stderr_to_stdout,
      :hide,
      args: config ++ args,
      env: env(dir)
    ]

    opts = if dir, do: [{:cd, String.to_charlist(dir)} | opts], else: opts
    port = Port.open({:spawn_executable, String.to_charlist(path)}, opts)
    os_pid = with {:os_pid, pid} <- Port.info(port, :os_pid), do: pid
    collect(port, os_pid, [], System.monotonic_time(:millisecond) + timeout)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp collect(port, os_pid, acc, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {^port, {:data, data}} ->
        collect(port, os_pid, [acc, data], deadline)

      {^port, {:exit_status, 0}} ->
        {:ok, IO.iodata_to_binary(acc)}

      {^port, {:exit_status, status}} ->
        {:error, {status, IO.iodata_to_binary(acc)}}
    after
      left ->
        if is_integer(os_pid), do: kill_tree(os_pid)
        Port.close(port)
        flush(port)
        {:error, :timeout}
    end
  catch
    :error, _ -> {:error, :timeout}
  end

  # git's own children (a helper, `gc --auto`) would outlive it and be
  # reparented, so the whole tree goes. It is stopped first, then looked at
  # again: a child forked while the first `ps` ran is caught, and nothing
  # stopped can fork or exit (and be reparented) before the kill.
  defp kill_tree(os_pid) do
    first = [os_pid | descendants([os_pid])]
    signal("-STOP", first)
    signal("-9", Enum.uniq(first ++ descendants(first)))
  end

  defp signal(sig, pids) do
    System.cmd("kill", [sig | Enum.map(pids, &to_string/1)], stderr_to_stdout: true)
  end

  defp descendants(roots) do
    {out, 0} = System.cmd("ps", ["-A", "-o", "pid=,ppid="])

    children =
      for line <- String.split(out, "\n", trim: true),
          [pid, ppid] <- [String.split(line)],
          reduce: %{} do
        acc -> Map.update(acc, String.to_integer(ppid), [pid], &[pid | &1])
      end

    walk(children, roots, [])
  rescue
    _ -> []
  end

  defp walk(_children, [], acc), do: acc

  defp walk(children, [pid | rest], acc) do
    kids = children |> Map.get(pid, []) |> Enum.map(&String.to_integer/1)
    walk(children, kids ++ rest, acc ++ kids)
  end

  defp flush(port) do
    receive do
      {^port, _} -> flush(port)
    after
      0 -> :ok
    end
  end

  # Inherited GIT_* variables are unset; the ones that pin git to the vault
  # and away from the user's config are set.
  defp env(dir) do
    inherited =
      System.get_env()
      |> Map.keys()
      |> Enum.filter(&String.starts_with?(&1, "GIT_"))
      |> Enum.map(&{String.to_charlist(&1), false})

    pinned =
      [
        {"GIT_CONFIG_GLOBAL", "/dev/null"},
        {"GIT_CONFIG_NOSYSTEM", "1"},
        {"GIT_TERMINAL_PROMPT", "0"},
        {"GIT_OPTIONAL_LOCKS", "0"}
      ] ++
        if dir,
          do: [
            {"GIT_DIR", Path.join(dir, ".git")},
            {"GIT_WORK_TREE", dir},
            {"GIT_CEILING_DIRECTORIES", Path.dirname(dir)}
          ],
          else: []

    pinned = Enum.map(pinned, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)
    names = MapSet.new(pinned, &elem(&1, 0))
    Enum.reject(inherited, &MapSet.member?(names, elem(&1, 0))) ++ pinned
  end
end
