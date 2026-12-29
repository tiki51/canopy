defmodule Canopy.Vault.Location do
  @moduledoc """
  Where the vault is, and how its folders map to scopes.

      <vault>/agents/<agent name>/<slug>.md     {:agent, agent_id}
      <vault>/repos/<vault_folder>/<slug>.md    {:repo, repository_id}
      <vault>/team/<slug>.md                    :team

  The folder decides the scope, never the frontmatter. The vault defaults to
  a folder next to the database (`canopy_dev.db` → `canopy_dev_vault/`);
  `config :canopy, :vault_dir` (`CANOPY_VAULT_DIR`) moves it.

  Tests give each test its own vault (`own/1`, through
  `Canopy.VaultHelpers`): the dir is looked up for the calling process and
  its `$callers`, so LiveView and tool processes started by a test see it
  too. A test that owns none reads the configured dir (an empty vault) and
  may not write to it (`writable_dir!/0`).
  """

  import Ecto.Query, warn: false

  alias Canopy.Agents.Agent
  alias Canopy.Repo
  alias Canopy.Repositories.Repository
  alias Canopy.Vault.Slug

  @owners :canopy_vault_owners
  @agent_name ~r/\A[a-z0-9][a-z0-9_-]*\z/

  # -- The dir ----------------------------------------------------------------

  @doc "The vault's absolute dir for the calling process."
  def dir do
    case owned() do
      {:ok, dir} -> dir
      :none -> configured()
    end
  end

  @doc """
  The dir to write to. Raises in a test that owns no vault, so two such tests
  can never write into one shared folder.
  """
  def writable_dir! do
    case owned() do
      {:ok, dir} ->
        dir

      :none ->
        if Application.get_env(:canopy, :vault_owned_writes_only, false),
          do: raise("this test writes to the vault: add `setup :vault`"),
          else: configured()
    end
  end

  @doc "The configured (or derived) dir, ignoring test ownership."
  def configured do
    dir =
      (Application.get_env(:canopy, :vault_dir) ||
         derive_from_database(Repo.config()[:database]))
      |> Path.expand()

    case Application.get_env(:canopy, :vault_dir_guard) do
      nil ->
        dir

      prefix ->
        if String.starts_with?(dir, Path.expand(prefix)),
          do: dir,
          else: raise("the vault dir #{dir} must be under #{prefix} in this environment")
    end
  end

  defp derive_from_database(nil), do: Path.expand("canopy_vault")
  defp derive_from_database(database), do: Path.rootname(Path.expand(database), ".db") <> "_vault"

  @doc """
  Gives a process (the caller by default) and the processes it starts `dir`
  as its vault. Tests only; a long-lived server a test talks to (a channel
  server) can be given the test's vault this way.
  """
  def own(dir, pid \\ self()) do
    :ets.insert(@owners, {pid, Path.expand(dir)})
    :ok
  end

  @doc "Drops the calling process's vault."
  def disown(pid \\ self()) do
    if :ets.whereis(@owners) != :undefined, do: :ets.delete(@owners, pid)
    :ok
  end

  @doc "The table test ownership lives in; created once by the test helper."
  def create_owner_table do
    if :ets.whereis(@owners) == :undefined,
      do: :ets.new(@owners, [:named_table, :public, :set, read_concurrency: true])

    :ok
  end

  defp owned do
    if :ets.whereis(@owners) == :undefined do
      :none
    else
      [self() | Process.get(:"$callers", [])]
      |> Enum.find_value(:none, fn pid ->
        case :ets.lookup(@owners, pid) do
          [{_, dir}] -> {:ok, dir}
          [] -> nil
        end
      end)
    end
  end

  # -- Scopes and folders ---------------------------------------------------------

  @doc "The scope's folder relative to the vault, or :error for an unknown owner."
  def scope_folder(:team), do: {:ok, "team"}

  def scope_folder({:agent, id}) do
    case Repo.one(from a in Agent, where: a.id == ^id, select: a.name) do
      nil -> :error
      name -> {:ok, "agents/" <> name}
    end
  end

  def scope_folder({:repo, id}) do
    case Repo.get(Repository, id) do
      nil -> :error
      repository -> {:ok, "repos/" <> repo_folder(repository)}
    end
  end

  @doc """
  A repository's folder name, assigned on first use from its name (with
  `-2`, `-3` on a collision) and kept from then on.
  """
  def repo_folder(repository, opts \\ [])

  def repo_folder(%Repository{vault_folder: folder}, _opts) when is_binary(folder), do: folder

  def repo_folder(%Repository{} = repository, opts) do
    folder = proposed_folder(repository)

    if Keyword.get(opts, :assign, true),
      do: assign_folder(repository, folder, Keyword.get(opts, :attempts, 3)),
      else: folder
  end

  defp proposed_folder(repository) do
    taken = fn folder ->
      Repo.exists?(
        from r in Repository, where: r.vault_folder == ^folder and r.id != ^repository.id
      )
    end

    Slug.unique(Slug.normalize(repository.name) || "repo", taken)
  end

  # Only an unassigned row is set. Lost races are fine: the row assigned
  # meanwhile keeps its folder, a deleted one needs none, and a same-named
  # repository taking the folder first (the unique index) means another try.
  defp assign_folder(repository, folder, attempts) do
    query = from(r in Repository, where: r.id == ^repository.id and is_nil(r.vault_folder))

    case Repo.update_all(query, set: [vault_folder: folder]) do
      {1, _} ->
        folder

      {0, _} ->
        Repo.one(from r in Repository, where: r.id == ^repository.id, select: r.vault_folder) ||
          folder
    end
  rescue
    e in Exqlite.Error ->
      if attempts > 1,
        do: assign_folder(repository, proposed_folder(repository), attempts - 1),
        else: reraise(e, __STACKTRACE__)
  end

  @doc """
  The folder names the vault knows, for classifying paths and parsing refs:
  `%{agents: %{name => id}, repos: %{folder => id}}`.
  """
  def names do
    agents = Repo.all(from a in Agent, select: {a.name, a.id}) |> Map.new()

    repos =
      Repo.all(Repository)
      |> Map.new(fn r -> {repo_folder(r), r.id} end)

    %{agents: agents, repos: repos}
  end

  @doc """
  What a path relative to the vault is: `{:ok, scope, filename}` for a note
  file directly in a scope folder, `{:orphan, folder}` for an `agents/<x>/`
  with no such agent, `:ignore` for anything else.
  """
  def classify(relpath, names \\ names()) do
    case Path.split(relpath) do
      ["team", file] ->
        note_file(:team, file)

      ["agents", name, file] ->
        case Map.fetch(names.agents, name) do
          {:ok, id} -> note_file({:agent, id}, file)
          :error -> if note_file?(file), do: {:orphan, "agents/" <> name}, else: :ignore
        end

      ["repos", folder, file] ->
        case Map.fetch(names.repos, folder) do
          {:ok, id} -> note_file({:repo, id}, file)
          :error -> :ignore
        end

      _ ->
        :ignore
    end
  end

  defp note_file(scope, file), do: if(note_file?(file), do: {:ok, scope, file}, else: :ignore)

  @doc "True for a file name the indexer reads: `*.md`, not hidden, not a conflict copy."
  def note_file?(file) do
    String.ends_with?(file, ".md") and not String.starts_with?(file, ".") and
      not String.contains?(file, ".sync-conflict") and
      not Regex.match?(~r/ \(conflicted copy/, file)
  end

  @doc """
  Checks a relative path before it is joined to the vault: no `..`, no
  absolute path, no backslash or NUL, directly inside a scope folder.
  """
  def safe_relpath?(relpath) when is_binary(relpath) do
    parts = String.split(relpath, "/")

    shape? =
      match?(["team", _], parts) or match?(["agents", _, _], parts) or
        match?(["repos", _, _], parts)

    shape? and not String.starts_with?(relpath, "/") and
      not String.contains?(relpath, ["\\", <<0>>]) and
      Enum.all?(parts, &(&1 not in ["", ".", ".."]))
  end

  def safe_relpath?(_), do: false

  # -- `[[ref]]` parsing ---------------------------------------------------------

  @doc """
  Parses a note reference: the text inside `[[…]]` (before any `#` or `|`),
  `memory_get`'s `note`, or `resolve/2`'s argument.

    * `x` → `{:bare, x}`
    * `team/x` → `{:path, :team, x}`
    * `repos/<folder>/x` → `{:path, {:repo, id}, x}` for a known folder
    * `agents/<name>/x` → `{:path, {:agent, id}, x}` for an existing agent
    * anything else → `:error`

  `x` is a slug or a file name stem, an optional `.md` dropped; it is never
  joined into a path.
  """
  def parse_ref(ref, names \\ nil)

  def parse_ref(ref, names) when is_binary(ref) do
    ref = ref |> String.split(["#", "|"], parts: 2) |> hd() |> String.trim()
    ref = String.replace_suffix(ref, ".md", "")
    parts = String.split(ref, "/")

    cond do
      ref == "" or String.starts_with?(ref, "/") or String.contains?(ref, ["\\", <<0>>]) ->
        :error

      Enum.any?(parts, &(String.trim(&1) in ["", ".", ".."])) ->
        :error

      true ->
        case parts do
          [x] ->
            {:bare, x}

          ["team", x] ->
            {:path, :team, x}

          ["repos", folder, x] ->
            names = names || names()

            case Map.fetch(names.repos, folder) do
              {:ok, id} -> {:path, {:repo, id}, x}
              :error -> :error
            end

          ["agents", name, x] ->
            names = names || names()

            with true <- Regex.match?(@agent_name, name),
                 {:ok, id} <- Map.fetch(names.agents, name) do
              {:path, {:agent, id}, x}
            else
              _ -> :error
            end

          _ ->
            :error
        end
    end
  end

  def parse_ref(_, _), do: :error
end
