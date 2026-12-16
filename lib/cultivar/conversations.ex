defmodule Cultivar.Conversations do
  @moduledoc """
  The conversations on this node, which the owner and agents talk to: start one, send it a message, wait for its reply,
  or list them. A console connection starts a new one unless it asks to continue an earlier one (see `Cultivar.Console`).
  A loop can hand work to another conversation with `tell/2` or `ask/3`, and the owner can open and follow it like any
  other.

  A conversation id is `YYYYMMDD-HHMMSS-xxxxxxxx`: the UTC time the first message was sent and eight random characters
  (a-z, 2-7), so ids sort by creation time and two started in the same second differ. The old fixed log `console`
  also counts as a conversation. No other log is one: `notices`, the logs of other nodes' messages and so on are not
  listed and cannot be attached to.

  "Last active" is the time of the newest event that is not an announcement made to every log (`code_changed`,
  `peer_promotion`), so a promotion does not make every conversation look recent.
  """

  # Eight random characters (40 bits). With four, two connections opened in the same second could be handed the
  # same id before either had sent a message (and so before a log existed to check against). Four are still accepted.
  @id ~r/\A\d{8}-\d{6}-[a-z2-7]{4,8}\z/
  @passive ~w(code_changed peer_promotion)

  @doc "A new, unused conversation id."
  def new_id do
    stamp = Calendar.strftime(DateTime.utc_now(), "%Y%m%d-%H%M%S")
    random = :crypto.strong_rand_bytes(5) |> Base.encode32(case: :lower, padding: false)
    id = stamp <> "-" <> random
    if Cultivar.Log.read(id) == [], do: id, else: new_id()
  end

  @doc """
  Appends `text` as a message to the conversation `id` on this node and returns `:ok` at once. A new id (from
  `new_id/0`) starts a conversation; an existing one gets the message as its next input. Returns
  `{:error, :not_a_conversation}` for an id that `conversation?/1` rejects, or an error from `Cultivar.Cluster.tell/3`.

  The message is labelled as coming from the log of the turn that calls this, never from the owner. If that log is
  clean, the receiving loop is trusted and has eval. If it is tainted, the receiving log is tainted too. To talk to a
  log on another node, use `Cultivar.Cluster.tell/3`.
  """
  def tell(id, text) when is_binary(id) and is_binary(text) do
    if conversation?(id), do: Cultivar.Cluster.tell(node(), id, text), else: {:error, :not_a_conversation}
  end

  @doc """
  Like `tell/2`, then waits at most `timeout_s` seconds for the turn the message started to finish. Returns
  `{:ok, text}` with the text of its final reply, or `{:error, reason}`: see `Cultivar.Cluster.ask/4`. A tainted
  conversation's reply is never returned.
  """
  def ask(id, text, timeout_s) when is_binary(id) and is_binary(text) and is_number(timeout_s) do
    if conversation?(id), do: Cultivar.Cluster.ask(node(), id, text, timeout_s), else: {:error, :not_a_conversation}
  end

  @doc "True if a log id is a console conversation."
  def conversation?(id) when is_binary(id), do: id == "console" or Regex.match?(@id, id)
  def conversation?(_), do: false

  @doc "The ids of the existing console conversations, in no particular order."
  def ids, do: Enum.filter(Cultivar.Log.logs(), &conversation?/1)

  @doc """
  What `/logs` shows, newest first: `%{id, last_at, last_ms, messages, first}` where `messages` counts the `message` events
  and `first` is the start of the first of them.
  """
  def list do
    for id <- ids(), events = Cultivar.Log.read(id), events != [] do
      summary(id, events)
    end
    |> Enum.sort_by(&{&1.last_ms, &1.id}, :desc)
  end

  @doc "The summary of one conversation's events (see `list/0`)."
  def summary(id, events) do
    messages = Enum.filter(events, &(&1["type"] == "message"))
    active = events |> Enum.reverse() |> Enum.find(List.last(events), &(&1["type"] not in @passive))
    first = with [%{"body" => %{"text" => text}} | _] when is_binary(text) <- messages, do: text, else: (_ -> "")
    %{id: id, last_at: active["ts"], last_ms: ms(active["ts"]), messages: length(messages), first: first}
  end

  defp ms(ts) do
    case DateTime.from_iso8601(ts || "") do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> 0
    end
  end

  @doc "The id of the conversation that was active most recently, or nil."
  def latest do
    case list() do
      [%{id: id} | _] -> id
      [] -> nil
    end
  end

  @doc "Finds a conversation by exact id, or by a prefix that only one id has. `{:ok, id}` or `{:error, text}`."
  def resolve(name) do
    name = String.trim(name)
    ids = ids()

    cond do
      name == "" -> {:error, "usage: /resume NAME (an id, or the start of one; /logs lists them)"}
      name in ids -> {:ok, name}
      true ->
        case Enum.filter(ids, &String.starts_with?(&1, name)) do
          [id] -> {:ok, id}
          [] -> {:error, "no conversation starts with #{name} (/logs lists them)"}
          several -> {:error, "#{name} starts #{length(several)} conversations: " <> Enum.join(Enum.sort(several, :desc), ", ")}
        end
    end
  end

  @doc "`/logs` as text: one line per conversation, newest first (at most `limit`)."
  def table(limit \\ 50) do
    case list() do
      [] ->
        "no conversations yet"

      all ->
        rows =
          for c <- Enum.take(all, limit) do
            when_ = if c.last_ms == 0, do: "?", else: c.last_ms |> DateTime.from_unix!(:millisecond) |> Calendar.strftime("%Y-%m-%d %H:%M")
            first = c.first |> String.replace(~r/\s+/, " ") |> String.slice(0, 60)
            "#{String.pad_trailing(c.id, 20)}  #{when_} UTC  #{String.pad_leading(Integer.to_string(c.messages), 4)} msgs  #{first}"
          end

        more = if length(all) > limit, do: ["(#{length(all) - limit} older ones not shown; /resume takes any id)"], else: []
        Enum.join(["conversations, newest first:" | rows] ++ more, "\n")
    end
  end
end
