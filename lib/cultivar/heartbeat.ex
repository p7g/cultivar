defmodule Cultivar.Heartbeat do
  @moduledoc """
  Touches `<data>/heartbeat` while the node is healthy. The watchdog, outside
  the node, restarts it from the last good commit when the file goes stale.
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The heartbeat file."
  def path, do: Path.join(Cultivar.Config.get(:data_dir), "heartbeat")

  @impl true
  def init(_) do
    send(self(), :beat)
    {:ok, nil}
  end

  @impl true
  def handle_info(:beat, state) do
    if Cultivar.Health.alive?(), do: File.write!(path(), DateTime.utc_now() |> DateTime.to_iso8601())
    Process.send_after(self(), :beat, Cultivar.Config.get(:heartbeat_ms))
    {:noreply, state}
  end
end
