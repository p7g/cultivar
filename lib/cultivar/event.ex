defmodule Cultivar.Event do
  @moduledoc """
  The event envelope. Everything the system knows is one of these in a log.

  Events are plain maps with string keys, the same in memory as on disk:

      %{"v" => 1, "id" => _, "ts" => _, "log" => _, "source" => _,
        "type" => _, "body" => %{}, "extra" => %{}}

  `source` is the trust label. `extra` is an opaque slot for whoever wrote the
  event. Readers must ignore keys they do not know.
  """

  @version 1

  @doc "Builds an event. `attrs` may supply `id`, `ts` and `extra`."
  def new(log, source, type, body \\ %{}, attrs \\ %{}) do
    %{
      "v" => @version,
      "id" => attrs["id"] || new_id(),
      "ts" => attrs["ts"] || DateTime.utc_now() |> DateTime.to_iso8601(),
      "log" => log,
      "source" => source,
      "type" => type,
      "body" => body,
      "extra" => attrs["extra"] || %{}
    }
  end

  @doc "A fresh id that sorts roughly by time."
  def new_id do
    stamp = System.os_time(:millisecond) |> Integer.to_string(36)
    random = :crypto.strong_rand_bytes(6) |> Base.encode32(case: :lower, padding: false)
    stamp <> "-" <> random
  end

  @doc """
  True for event types that give a loop something to respond to. Nothing in the `notices` log does: those are notes
  for the owner (see `Cultivar.Notices`), and a model call for each one is a cost nobody wanted.
  """
  def wake?(%{"log" => "notices"}), do: false
  def wake?(%{"type" => type}), do: type in ["message", "event"]
end
