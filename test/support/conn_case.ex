defmodule CanopyWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use CanopyWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # The default endpoint for testing
      @endpoint CanopyWeb.Endpoint

      use CanopyWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import CanopyWeb.ConnCase
      import Canopy.VaultHelpers
    end
  end

  setup tags do
    Canopy.DataCase.setup_sandbox(tags)

    # An existing install, as e2e/bin/server.sh makes the e2e one: pages open
    # without the first-run setup modal unless a test clears `onboarded_at`
    # (a fresh test database has no settings row, so it would be first run).
    unless tags[:async], do: {:ok, _} = Canopy.Settings.mark_onboarded()

    # the Refresher is global: no test sees a previous one's sharing status
    unless tags[:async], do: Canopy.Playbooks.Sharing.Refresher.reset()

    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end
end
