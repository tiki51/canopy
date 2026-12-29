defmodule Canopy.VaultHelpers do
  @moduledoc """
  Test helpers for the memory vault (`Canopy.Vault`), imported by `DataCase`
  and `ConnCase`.

    * `setup :vault` gives the test a vault dir of its own and turns the
      vault on (it's experimental and off by default) in the test's settings
      row. Processes the test starts (LiveViews, tool calls) find the dir
      through `$callers` and the row through the sandbox, so vault tests stay
      `async: true`. Without it the vault is off: a test reads an empty vault
      and any write raises.
    * `note_fixture/1` writes a note through `Canopy.Vault.write/4`.
    * `write_note_file!/3` edits a file behind Canopy's back, the way
      Obsidian or an agent's shell would, and bumps its mtime.
  """

  import ExUnit.Callbacks

  alias Canopy.Vault
  alias Canopy.Vault.Location

  @doc "A vault dir of the test's own, and the vault on: `%{vault_dir: dir}`."
  def vault(_context \\ %{}) do
    vault_on()
    base = Application.fetch_env!(:canopy, :vault_dir)
    dir = Path.join(base, "v#{System.unique_integer([:positive])}")
    File.rm_rf!(dir)
    File.mkdir_p!(dir)
    Location.own(dir)
    pid = self()

    on_exit(fn ->
      Location.disown(pid)
      File.rm_rf(dir)
    end)

    %{vault_dir: dir}
  end

  @doc """
  A note written through `Canopy.Vault.write/4`. Defaults: scope `:team`, a
  unique slug, author `:user`. Any of `:body, :title, :description, :tags,
  :pinned, :superseded_by` is passed on.
  """
  def note_fixture(attrs \\ %{}) do
    attrs = Map.new(attrs)
    scope = Map.get(attrs, :scope, :team)
    slug = Map.get_lazy(attrs, :slug, fn -> "note-#{System.unique_integer([:positive])}" end)
    author = Map.get(attrs, :author, :user)

    fields =
      attrs
      |> Map.take([:body, :title, :description, :tags, :pinned, :superseded_by])
      |> Map.put_new(:title, slug)

    {:ok, %{note: note}} = Vault.write(scope, slug, fields, mode: :create, author: author)
    note
  end

  @doc """
  Writes a note file directly (an edit outside Canopy) and moves its mtime
  past the indexed one, so the next sweep sees it. `slug_or_relpath` is a
  slug in `scope`'s folder, or a path relative to the vault.
  """
  def write_note_file!(scope, slug_or_relpath, content) do
    dir = Vault.dir()

    relpath =
      if String.contains?(slug_or_relpath, "/") do
        slug_or_relpath
      else
        {:ok, folder} = Location.scope_folder(scope)
        "#{folder}/#{slug_or_relpath}.md"
      end

    path = Path.join(dir, relpath)
    before = File.stat(path, time: :posix)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)

    mtime =
      case before do
        {:ok, %{mtime: old}} -> max(old + 1, System.os_time(:second))
        _ -> System.os_time(:second)
      end

    File.touch!(path, mtime)
    path
  end

  @doc """
  `setup :vault_on`: the experimental vault switched on in this test's
  settings row, with no import, lock or broadcast (`Canopy.Vault.set_enabled/1`
  does those, and its broadcast reaches every test's pages).
  """
  def vault_on(_context \\ %{}), do: put_vault(true)

  @doc "`setup :vault_off`: the vault switched off in this test's settings row, quietly."
  def vault_off(_context \\ %{}), do: put_vault(false)

  defp put_vault(on?) do
    Canopy.Settings.get()
    |> Ecto.Changeset.change(memory_vault: on?)
    |> Canopy.Repo.update!()

    :ok
  end
end
