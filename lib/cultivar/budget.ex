defmodule Cultivar.Budget do
  @moduledoc """
  Caps model calls per hour, because a system that can wake itself can spend
  without bound. The cap is `:max_calls_per_hour` in `Cultivar.Config`.

  This is an in-node convention. Real enforcement belongs in the gateway.
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Records one model call. Returns `:ok`, or an error once the hour's cap is reached."
  def spend, do: GenServer.call(__MODULE__, :spend)

  @doc "Calls made in the current hour."
  def used, do: GenServer.call(__MODULE__, :used)

  @doc "Model calls left in the current hour (never negative)."
  def remaining, do: max(Cultivar.Config.get(:max_calls_per_hour) - used(), 0)

  @impl true
  def init(_), do: {:ok, %{hour: hour(), count: 0}}

  @impl true
  def handle_call(:spend, _from, state) do
    state = roll(state)

    if state.count >= Cultivar.Config.get(:max_calls_per_hour) do
      {:reply, {:error, :model_call_budget_exhausted}, state}
    else
      {:reply, :ok, %{state | count: state.count + 1}}
    end
  end

  def handle_call(:used, _from, state), do: {:reply, roll(state).count, roll(state)}

  defp roll(state), do: if(state.hour == hour(), do: state, else: %{hour: hour(), count: 0})
  defp hour, do: div(System.os_time(:second), 3_600)
end
