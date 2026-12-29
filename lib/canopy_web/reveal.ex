defmodule CanopyWeb.Reveal do
  @moduledoc """
  Shows a folder in the Finder (`open -R`), for Settings' "Reveal in Finder".
  Canopy runs on the user's own Mac (it binds to 127.0.0.1), so the server
  can open it. Tests swap the implementation with `config :canopy, :reveal`
  (a module with `reveal/1`).
  """

  @callback reveal(String.t()) :: :ok | {:error, term}

  @doc "Reveals `path` in the Finder."
  @spec reveal(String.t()) :: :ok | {:error, term}
  def reveal(path) when is_binary(path) do
    case Application.get_env(:canopy, :reveal) do
      nil -> open(path)
      module -> module.reveal(path)
    end
  end

  defp open(path) do
    case System.find_executable("open") do
      nil ->
        {:error, :no_open}

      open ->
        case System.cmd(open, ["-R", path], stderr_to_stdout: true) do
          {_, 0} -> :ok
          {output, _} -> {:error, String.trim(output)}
        end
    end
  end
end
