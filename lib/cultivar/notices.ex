defmodule Cultivar.Notices do
  @moduledoc """
  The `notices` log: notes for the owner that belong to no conversation (two nodes that have diverged, a catch-up
  note about a peer, a turn that failed after a promotion). An event here never starts a model turn: there is no loop
  for this log (`Cultivar.Router` and `Cultivar.Event.wake?/1` leave it alone), so a notice costs no model call.

  What the owner has been shown is derived from the log: the console writes a `notices_shown` event
  (`body.through` is the id of the newest notice shown) when it has shown notices. `unseen/0` is every notice after
  the furthest `through`. Nothing is held in memory.
  """

  @log "notices"
  @shown "notices_shown"

  @doc "The id of the notices log."
  def log, do: @log

  @doc """
  Writes a notice: an `event` from the promoter with `body` `%{"kind" => kind, "text" => text}` plus `extra_body`.
  `opts[:id]` makes it idempotent (a second notice with that id is ignored). Never starts a turn.
  """
  def add(kind, text, extra_body \\ %{}, opts \\ []) do
    body = Map.merge(extra_body, %{"kind" => kind, "text" => text})
    Cultivar.Log.append(Cultivar.Event.new(@log, "promoter", "event", body, %{"id" => opts[:id]}))
  end

  @doc "The notices (not the markers), oldest first."
  def all, do: notices(Cultivar.Log.read(@log))

  @doc "The newest `n` notices, oldest first."
  def recent(n \\ 20), do: all() |> Enum.take(-n)

  @doc "The notices the owner has not been shown yet, oldest first."
  def unseen, do: unseen(Cultivar.Log.read(@log))

  @doc false
  def unseen(events) do
    index = events |> Enum.with_index() |> Map.new(fn {e, i} -> {e["id"], i} end)
    last_shown = for(%{"type" => @shown, "body" => %{"through" => id}} <- events, i = index[id], do: i) |> Enum.max(fn -> -1 end)
    events |> Enum.drop(last_shown + 1) |> notices()
  end

  defp notices(events), do: Enum.reject(events, &(&1["type"] == @shown))

  @doc "Records that these notices have been shown (through the newest of them). Safe to repeat."
  def mark_shown([]), do: :ok

  def mark_shown(shown) do
    through = List.last(shown)["id"]
    Cultivar.Log.append(Cultivar.Event.new(@log, "console", @shown, %{"through" => through}, %{"id" => "shown-" <> through}))
    :ok
  end

  @doc "Marks everything in the log as shown."
  def mark_all_shown, do: mark_shown(all())
end
