defmodule CanopyWeb.RevealStub do
  @moduledoc """
  `CanopyWeb.Reveal` in tests (`config :canopy, :reveal`): opens nothing, and
  tells the test process (the LiveView's `$callers`) `{:revealed, path}`.
  """
  @behaviour CanopyWeb.Reveal

  @impl true
  def reveal(path) do
    for pid <- Process.get(:"$callers", []), do: send(pid, {:revealed, path})
    :ok
  end
end
