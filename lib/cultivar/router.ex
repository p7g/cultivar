defmodule Cultivar.Router do
  @moduledoc """
  Decides which log an incoming event belongs to and makes sure a loop is
  running for it. `route/1` is the one place that maps sources to logs.
  """

  @doc """
  The log id for an event. An explicit `"log"` wins. Otherwise the id is the
  source, joined with the source's own natural key when it has one (for a chat
  thread, something like `"slack:workspace:channel:thread"`).
  """
  def route(%{"log" => log}) when is_binary(log) and log != "", do: log
  def route(%{"source" => source, "key" => key}) when is_binary(key), do: source <> ":" <> key
  def route(%{"source" => source}), do: source

  @doc """
  Appends an incoming event to its log and wakes that log's loop.

  `attrs` needs `"source"` and `"type"`; `"body"`, `"id"`, `"key"`, `"log"` and
  `"extra"` are optional. Pass the source's own delivery id as `"id"` so that
  retries are ignored.
  """
  def deliver(%{"source" => source, "type" => type} = attrs) do
    log = route(attrs)
    event = Cultivar.Event.new(log, source, type, attrs["body"] || %{}, attrs)
    result = Cultivar.Log.append(event)
    ensure_loop(log)
    result
  end

  @doc "Starts the loop for a log if it is not already running. The `notices` log has no loop."
  def ensure_loop("notices"), do: :ignore

  def ensure_loop(log) do
    case DynamicSupervisor.start_child(Cultivar.LoopSup, {Cultivar.Loop, log}) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      other -> other
    end
  end

  @doc "Starts a loop for every log that has unfinished work, or follow-ups waiting to be delivered. Called at boot."
  def resume_all do
    for log <- Cultivar.Log.logs(), Cultivar.Loop.work?(Cultivar.Log.read(log)), do: ensure_loop(log)
    :ok
  end
end
