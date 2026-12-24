defmodule CanopyWeb.PageController do
  use CanopyWeb, :controller

  alias Canopy.Channels
  alias CanopyWeb.OnboardingLive

  @doc """
  Home: the first open channel, or the repositories screen when there is
  none. First-run setup opens over whichever it is (`CanopyWeb.Nav`); a
  `?setup=<step>` is passed on so it opens at that step, and a `?pa=` so the
  assistant's window opens.
  """
  def home(conn, params) do
    path =
      case Enum.reject(Channels.list(), &(&1.kind in ["dm", "pa"])) do
        [channel | _] -> ~p"/channels/#{channel.id}"
        [] -> ~p"/repositories"
      end

    # `?pa=` (an assistant chat's address, or a DM link to the assistant)
    # rides along so the window opens over the channel.
    query =
      %{"setup" => OnboardingLive.step_for(params["setup"]), "pa" => pa_param(params["pa"])}
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)

    case query do
      [] -> redirect(conn, to: path)
      query -> redirect(conn, to: path <> "?" <> URI.encode_query(query))
    end
  end

  defp pa_param(value) when is_binary(value) and value != "", do: value
  defp pa_param(_value), do: nil

  @doc """
  The old first-run setup page: home, with the setup modal open (at the step
  an old `?step=` link names).
  """
  def welcome(conn, params) do
    step = OnboardingLive.step_for(params["step"]) || "you"
    redirect(conn, to: ~p"/?#{[setup: step]}")
  end
end
