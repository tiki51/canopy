defmodule Canopy.Assistant.Working do
  @moduledoc """
  Which channels have a personal-assistant turn running, for the bubble's
  working ring (`Canopy.Assistant.bubble/0`). The ChannelServer writes here
  before it broadcasts `{:assistant, {:status, …}}`, so a subscriber that
  re-reads `bubble/0` on that message never sees the old value. The table is
  created by `Canopy.Runtime.Supervisor` and outlives any one channel.
  """

  @table __MODULE__

  @doc false
  def init do
    if :ets.whereis(@table) == :undefined,
      do: :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])

    :ok
  end

  @doc "Marks the assistant working (true) or idle (false) in a channel."
  def put(channel_id, true), do: safely(fn -> :ets.insert(@table, {channel_id, true}) end)
  def put(channel_id, false), do: safely(fn -> :ets.delete(@table, channel_id) end)

  @doc "True when an assistant turn runs in any channel."
  def any? do
    case :ets.whereis(@table) do
      :undefined -> false
      _ -> :ets.first(@table) != :"$end_of_table"
    end
  end

  @doc "True when an assistant turn runs in the channel."
  def working?(channel_id) do
    case :ets.whereis(@table) do
      :undefined -> false
      _ -> :ets.member(@table, channel_id)
    end
  end

  defp safely(fun) do
    if :ets.whereis(@table) != :undefined, do: fun.()
    :ok
  end
end
