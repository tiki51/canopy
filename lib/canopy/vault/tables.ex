defmodule Canopy.Vault.Tables do
  @moduledoc """
  Owns the vault's ETS tables for the node's lifetime: sweep throttles,
  the revs each session last read, recent recalls, and (in tests) which
  process owns which vault dir.
  """

  use GenServer

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    Canopy.Vault.init_tables()
    {:ok, nil, :hibernate}
  end
end
