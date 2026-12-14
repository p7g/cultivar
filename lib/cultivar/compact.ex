defmodule Cultivar.Compact do
  @moduledoc """
  Context compaction: replacing the old part of a conversation, in the view the
  model sees, with a summary the model wrote. The log is never rewritten.

  Compaction is an event. A `compacted` event carries

    * `body.summary` — the model's text;
    * `body.covers` — the id of the last event the summary covers (in log order);
    * `body.facts` — worked out by code from the covered events, not by the model:
      `events`, `messages`, `replies`, `evals`, `files` (named in `code_changed`
      events) and `commits` (`%{"commit", "summary"}`);
    * `body.trigger` — `"request"`, `"size"` or `"too_long"`;
    * `extra.usage` (the usage of the call that wrote the summary) and
      `extra.context_size_before` (reported, or estimated from characters).

  `Cultivar.Context` starts its view from the latest `compacted` event, so the view
  is a function of the log alone (the canary builds the same one from disk).

  ## Requests

  A `compact_request` event (body `focus`, optional) asks for a compaction. It
  is outstanding until a later `compacted` or `compact_skipped` event: that is
  derived from the log (`requested?/1`). `request/2` only appends the event, so
  it is safe to call from inside an eval; the loop performs it at the next safe
  point: between the steps of a turn, or at once when idle.

  `compact_skipped` (body `reason`, `failed`) records that a compaction was
  attempted and did nothing: there was nothing worth cutting, or the summary
  call failed. The log stays usable either way.

  ## Triggers

    * a request (console `/compact [focus]`, or `request/2` from eval);
    * size: before a model call, if the last reported context size is above
      the threshold of `Cultivar.Window` (`:compact_at`: tokens or a share of the context window). "Last reported" means the newest `assistant` event after
      the latest `compacted` or `compact_skipped` event, so a stale size from before a
      compaction never triggers another one, and a failed attempt is not repeated
      until a new call has reported;
    * the model call fails because the prompt is too long: compact, retry once (the summary is then written from a reduced request, see below);
    * idle (trigger `"idle"`): see `Cultivar.Loop`. A loop that has gone quiet sets a timer for a little before
      the prompt cache's lifetime ends, counted from the start of its last model call; if it is still idle
      then and the last size is above `:idle_compact_floor_tokens`, it compacts, so the summary call still
      reads the old prefix from the cache. Only if `:idle_compact` is on (default: only with `:cache_ttl` "1h").

  ## When the view does not fit

  A summary is normally asked for by sending the whole view plus an instruction. If the prompt was too long
  (trigger `"too_long"`), or that call is itself refused as too long, the summary is written from a reduced
  request instead: the system prompt, the earlier summary (if there is one), and only the covered part of the
  conversation, shortened to `:compact_summary_budget_tokens` (`reduce/2`): each message's text and each eval's code
  and result keep their first and last lines and say how much was left out; the oldest are cut hardest. Reasoning
  blocks are not sent. The `compacted` event is recorded as usual, with `body.reduced` true. If the reduced
  request is refused too, `compact_skipped` says so (`failed` true) and nothing is retried: the turn ends with one error.

  ## The cut

  The newest part stays verbatim, up to `:compact_keep_tokens` (the newest message is always kept). Tokens are
  estimated from what is actually sent: the text of messages, the code of eval calls and the reasoning blocks of
  replies (`message_chars/1`), converted at the rate the last model call showed (`tokens_per_char/1`; four
  characters per token if no call has reported a size yet). The cut then moves
  back (keeping more) to a place that is valid: everything before it is a prefix
  of the view order (see `Cultivar.Context.ordered/1`), and no reply is separated from
  the results of its evals. A cut in the middle of a turn is allowed. If no valid
  cut leaves anything new to cover, nothing is done.
  """

  @prefix "[context compaction] "
  # Tokens per character when no call has reported a size (four characters per token), and the range a calibration may give.
  @default_ratio 0.25
  @ratio_range {0.125, 1.0}
  # A reported size below this says little about characters per token (the fixed part of the prompt dominates).
  @calibrate_from 1_000
  @max_listed 200

  @doc "The start of the instruction that asks for a summary. The fake model keys on it."
  def instruction_prefix, do: @prefix

  @doc """
  Asks for a compaction. `request(focus)` is for calling from eval: it names the log of
  the turn the eval belongs to. `request(log, focus)` names the log. Either way it only
  appends a `compact_request` event, so it cannot deadlock with the loop that will perform
  it, and it returns at once. `focus` (or nil) is added to the instruction for the summary.
  """
  def request(focus \\ nil) do
    case Process.get(:cultivar_turn) do
      %{log: log} -> request(log, focus)
      _ -> raise ArgumentError, "not inside a turn: call request(log, focus)"
    end
  end

  def request(log, focus) when is_binary(log) do
    body = if focus in [nil, ""], do: %{}, else: %{"focus" => focus}
    Cultivar.Router.deliver(%{"log" => log, "source" => "console", "type" => "compact_request", "body" => body})
  end

  @resolving ["compacted", "compact_skipped"]

  @doc "The `compact_request` events that no later `compacted` or `compact_skipped` event has answered."
  def outstanding(events) do
    events
    |> Enum.reverse()
    |> Enum.take_while(&(&1["type"] not in @resolving))
    |> Enum.filter(&(&1["type"] == "compact_request"))
    |> Enum.reverse()
  end

  def requested?(events), do: outstanding(events) != []

  @doc """
  The context size the last model call reported, if it was made after the latest
  compaction attempt; otherwise nil.
  """
  def last_size(events) do
    events
    |> Enum.reverse()
    |> Enum.take_while(&(&1["type"] not in @resolving))
    |> Enum.find_value(fn
      %{"type" => "assistant", "extra" => extra} -> Cultivar.Model.context_size(extra)
      _ -> nil
    end)
  end

  @doc """
  The newest model call after the latest compaction attempt that reported a size, as
  `%{size: tokens, started_ms: unix_ms}`, or nil. `started_ms` is when the call began, which
  is when the prompt cache's lifetime for what it read or wrote began (recorded by the loop in
  `extra["call_started_ms"]`; older events fall back to the time they were written).
  """
  def last_call(events) do
    events
    |> Enum.reverse()
    |> Enum.take_while(&(&1["type"] not in @resolving))
    |> Enum.find_value(fn
      %{"type" => "assistant", "extra" => extra} = e ->
        if size = Cultivar.Model.context_size(extra), do: %{size: size, started_ms: started_ms(e)}

      _ ->
        nil
    end)
  end

  defp started_ms(%{"extra" => %{"call_started_ms" => ms}}) when is_integer(ms), do: ms

  defp started_ms(%{"ts" => ts}) do
    case DateTime.from_iso8601(ts) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> System.os_time(:millisecond)
    end
  end

  @doc "True if the last reported size is above the threshold (`Cultivar.Window.threshold/1`: the `:compact_at` setting against the model's window)."
  def size_due?(events) do
    case last_size(events) do
      nil -> false
      size -> size > Cultivar.Window.tokens()
    end
  end

  @doc "True if a model error means the prompt did not fit."
  def too_long?({:http, status, body}) when status in [400, 413] and is_binary(body), do: body =~ ~r/prompt is too long|context.length|context_length|too many tokens|request_too_large|too long/i
  def too_long?(_), do: false

  @doc """
  Works out where to cut. Returns `{:ok, plan}` with `covers` (the id of the last
  covered event), `index`, `kept` (messages left verbatim) and `covered_chars`, or
  `{:nothing, reason}`. Options: `:keep_tokens`. `covered_chars` and the kept part are counted as `message_chars/1`,
  and turned into tokens at `tokens_per_char/1`.
  """
  def plan(events, opts \\ []) do
    ratio = tokens_per_char(events)
    keep_chars = round((opts[:keep_tokens] || Cultivar.Config.get(:compact_keep_tokens)) / ratio)
    n = length(events)
    results = Cultivar.Context.results(events)
    start = case Cultivar.Context.compaction(events), do: ({_, i} -> i; nil -> -1)
    sizes = Enum.map(events, fn e -> e |> Cultivar.Context.event_messages(results) |> Enum.map(&chars/1) |> Enum.sum() end)
    first_excluded = excluded(Enum.reverse(sizes), n - 1, start, keep_chars, 0, false)
    candidates = valid_cuts(events)

    with {:ok, j} <- first_excluded |> wrap(:fits),
         k when is_integer(k) and k > start <- candidates |> Enum.filter(&(&1 <= j and &1 > start)) |> Enum.max(fn -> nil end),
         covered when covered > 0 <- sizes |> Enum.slice((start + 1)..k//1) |> Enum.sum() do
      kept = events |> Enum.drop(k + 1) |> Enum.flat_map(&Cultivar.Context.event_messages(&1, results))
      {:ok, %{covers: Enum.at(events, k)["id"], index: k, kept: length(kept), covered_chars: covered, tokens_per_char: ratio}}
    else
      :fits -> {:nothing, "everything after the previous compaction fits in the part that is kept verbatim"}
      _ -> {:nothing, "no place to cut that leaves anything new to summarise (replies and their eval results cannot be separated)"}
    end
  end

  defp wrap(nil, tag), do: tag
  defp wrap(j, _), do: {:ok, j}

  # Walks back from the newest event. Returns the index of the first event that no
  # longer fits in the budget, or nil if everything after `start` fits. The newest
  # message is always kept, however large.
  defp excluded([], _, _, _, _, _), do: nil
  defp excluded(_, i, start, _, _, _) when i <= start, do: nil

  defp excluded([size | rest], i, start, budget, acc, kept?) do
    if kept? and acc + size > budget, do: i, else: excluded(rest, i - 1, start, budget, acc + size, kept? or size > 0)
  end

  # Log indexes k such that "events 0..k are covered" is a clean cut.
  defp valid_cuts(events) do
    n = length(events)
    order = events |> Cultivar.Context.ordered() |> Enum.map(&elem(&1, 1))

    prefix =
      order
      |> Enum.with_index()
      |> Enum.reduce({-1, MapSet.new()}, fn {i, pos}, {max, ok} -> max = max(max, i); {max, if(max == pos, do: MapSet.put(ok, pos), else: ok)} end)
      |> elem(1)

    result_at = for {%{"type" => "eval_result", "body" => %{"id" => id}}, i} <- Enum.with_index(events), into: %{}, do: {id, i}

    # A reply covers the range from its own index up to its last result (or the end, if a result is missing).
    spans =
      for {%{"type" => "assistant", "body" => %{"evals" => [_ | _] = evals}}, a} <- Enum.with_index(events) do
        last = evals |> Enum.map(&Map.get(result_at, &1["id"], n)) |> Enum.max()
        {a, last}
      end

    for k <- 0..(n - 1)//1, MapSet.member?(prefix, k), not Enum.any?(spans, fn {a, last} -> a <= k and k < last end), do: k
  end

  @doc """
  The characters a message adds to a request: its text, the code of its eval calls and, for a reply, the reasoning
  blocks that go back with it (their text and signatures; a reply that was cut off sends none). This is what is
  counted for "kept verbatim", so that reasoning is not free.
  """
  def message_chars(%{role: "assistant", text: text, evals: evals} = message) do
    String.length(text) + Enum.sum(for e <- evals, do: String.length(e["code"] || "")) + reasoning_chars(Map.get(message, :extra))
  end

  def message_chars(%{text: text}), do: String.length(text)
  def message_chars(_), do: 0

  defp chars(message), do: message_chars(message)

  defp reasoning_chars(%{"truncated" => true}), do: 0

  defp reasoning_chars(%{"content" => blocks}) when is_list(blocks) do
    Enum.sum(for %{"type" => type} = b <- blocks, type in ["thinking", "redacted_thinking"], key <- ["thinking", "signature", "data"], is_binary(b[key]), do: String.length(b[key]))
  end

  defp reasoning_chars(%{"message" => %{"reasoning_content" => text}}) when is_binary(text), do: String.length(text)
  defp reasoning_chars(_), do: 0

  @doc """
  How many tokens a character is worth in this conversation, from the size the newest model call reported: that
  size over the characters of the view that call was made on (system prompt and messages, counted as `message_chars/1`).
  Four characters per token if no call has reported a size, or if the size is small (below #{@calibrate_from} tokens, where
  the fixed part of the prompt makes the ratio meaningless); always within #{inspect(@ratio_range)}.
  """
  def tokens_per_char(events) do
    with {j, size} when size >= @calibrate_from <- newest_reported(events),
         log when is_binary(log) <- Enum.at(events, j)["log"],
         view = Cultivar.Context.build(log, Enum.take(events, j)),
         chars when chars > 0 <- String.length(view.system) + Enum.sum(Enum.map(view.messages, &message_chars/1)) do
      {low, high} = @ratio_range
      (size / chars) |> max(low) |> min(high)
    else
      _ -> @default_ratio
    end
  end

  defp newest_reported(events) do
    events
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(fn
      {%{"type" => "assistant", "extra" => extra}, i} -> if size = Cultivar.Model.context_size(extra), do: {i, size}
      _ -> nil
    end)
  end

  @doc """
  Shortens a list of view messages to about `budget` characters, for the reduced summary request. An earlier summary
  (the first message, if it is one) is kept unless it alone is over a third of the budget. Every other message keeps
  the first and last lines of its text, of each eval's code and of each result, with a note of how much was left
  out. The limit per message grows from the oldest (the hardest cut) to the newest (four times as generous); it is
  the largest that fits the budget, so nothing is cut if everything fits. Replies lose their reasoning blocks.
  """
  def reduce(messages, budget) do
    {pinned, rest} =
      case messages do
        [%{role: "user", text: "[The earlier part of this conversation was compacted" <> _} = summary | rest] -> {[cut_message(summary, div(budget, 3))], rest}
        _ -> {[], messages}
      end

    available = budget - Enum.sum(Enum.map(pinned, &message_chars/1))
    n = length(rest)
    weight = fn i -> 1 + 3 * i / max(n - 1, 1) end
    cost = fn base -> rest |> Enum.with_index() |> Enum.map(fn {m, i} -> cut_cost(m, round(base * weight.(i))) end) |> Enum.sum() end
    longest = rest |> Enum.map(&longest_field/1) |> Enum.max(fn -> 0 end)

    base =
      if cost.(longest) <= available do
        longest
      else
        # The largest base whose result fits (or 0, if even the notes alone do not).
        Enum.reduce(1..24, {0, longest}, fn _, {lo, hi} ->
          mid = div(lo + hi, 2)
          if cost.(mid) <= available, do: {mid, hi}, else: {lo, mid}
        end)
        |> elem(0)
      end

    pinned ++ (rest |> Enum.with_index() |> Enum.map(fn {m, i} -> cut_message(m, round(base * weight.(i))) end))
  end

  @note_chars 90

  defp fields(%{role: "assistant", text: text, evals: evals}), do: [text | Enum.map(evals, &(&1["code"] || ""))]
  defp fields(%{text: text}), do: [text]
  defp fields(_), do: []

  defp longest_field(m), do: m |> fields() |> Enum.map(&String.length/1) |> Enum.max(fn -> 0 end)

  defp cut_cost(m, cap), do: m |> fields() |> Enum.map(fn f -> len = String.length(f); if len <= cap, do: len, else: cap + @note_chars end) |> Enum.sum()

  defp cut_message(%{role: "assistant", text: text, evals: evals} = m, cap) do
    %{m | text: cut_text(text, cap), evals: Enum.map(evals, &Map.put(&1, "code", cut_text(&1["code"] || "", cap))), extra: %{}}
  end

  defp cut_message(%{text: text} = m, cap), do: %{m | text: cut_text(text, cap)}
  defp cut_message(m, _), do: m

  @doc """
  Keeps about `cap` characters of `text`: whole lines from the start and from the end (half each), or pieces of
  the first and last lines if they are longer than that, and a note between them saying how many lines and
  characters were left out. Text of `cap` characters or fewer is returned as it is.
  """
  def cut_text(text, cap) do
    len = String.length(text)

    if len <= cap do
      text
    else
      lines = String.split(text, "\n")
      half = div(cap, 2)
      {head, rest} = take_lines(lines, half, :front)
      {tail_reversed, _} = take_lines(Enum.reverse(rest), cap - half, :back)
      tail = Enum.reverse(tail_reversed)
      kept = String.length(Enum.join(head, "\n")) + String.length(Enum.join(tail, "\n"))
      left_lines = max(length(lines) - length(head) - length(tail), 0)
      note = "[... #{left_lines} line(s), #{len - kept} of #{len} characters left out ...]"
      Enum.join(head ++ [note] ++ tail, "\n")
    end
  end

  defp take_lines(lines, limit, side), do: take_lines(lines, limit, side, [])

  defp take_lines([], _, _, acc), do: {Enum.reverse(acc), []}

  defp take_lines([line | rest] = all, limit, side, acc) do
    len = String.length(line) + 1

    cond do
      len <= limit -> take_lines(rest, limit - len, side, [line | acc])
      # A line longer than the limit: its first (or last) `limit` characters; the front piece leaves the rest of the line for the tail.
      acc == [] and limit > 0 and side == :front -> {[String.slice(line, 0, limit)], [String.slice(line, limit..-1//1) | rest]}
      acc == [] and limit > 0 -> {[String.slice(line, -limit, limit)], rest}
      true -> {Enum.reverse(acc), all}
    end
  end

  @doc """
  The mechanical facts about the events covered, filled in by code from the events.
  `events` are the covered events only.
  """
  def facts(events) do
    commits = for %{"type" => "code_changed", "body" => b} <- events, do: %{"commit" => b["commit"], "summary" => b["summary"]}
    files = for(%{"type" => "code_changed", "body" => %{"files" => [_ | _] = files}} <- events, file <- files, do: file) |> Enum.uniq()

    %{
      "events" => length(events),
      "messages" => Enum.count(events, &(&1["type"] in ["message", "event"])),
      "replies" => Enum.count(events, &(&1["type"] == "assistant")),
      "evals" => Enum.count(events, &(&1["type"] == "eval_result")),
      "files" => Enum.take(files, @max_listed),
      "commits" => Enum.take(commits, @max_listed)
    }
  end

  @doc """
  The instruction that asks the model for a summary. `kept` is the number of
  messages that stay verbatim after the summary; `update?` is true if the view
  already starts with an earlier summary; `focus` is optional text from whoever
  asked.
  """
  def instruction(kept, update?, focus, reduced? \\ false) do
    @prefix <>
      "Write a summary of this conversation so far. It will replace the older part of the conversation in your context, " <>
      "so write it for yourself: everything you will need to carry on must be in it. " <>
      "Answer in text only. Do not call eval and do not do anything else.\n\n" <>
      "Use exactly these headings:\n" <>
      "## Goal\n## Constraints and preferences\n(what the owner asked for and how they want it done)\n" <>
      "## Progress\n(done; in progress)\n## Decisions and why\n## Open items and next step\n\n" <>
      "Keep names, paths, ids and commands that matter, and leave out chatter. " <>
      "The last #{kept} message(s) of the conversation stay in your context as they are, after the summary, so do not repeat them; " <>
      "summarise what came before them, and note in the last heading anything they depend on.\n" <>
      if(reduced?,
        do: "The conversation you are shown is shortened to fit: long messages, calls and results keep only their first and last lines (a note says how much was left out), and the oldest are cut hardest. Summarise what you can see, and say in the Progress heading where details were left out.\n",
        else: ""
      ) <>
      if(update?,
        do: "The conversation already starts with an earlier summary of yours: update it with what has happened since, rather than starting over, and keep the same headings.\n",
        else: ""
      ) <>
      if(focus in [nil, ""], do: "", else: "FOCUS: #{focus}\n")
  end

  @doc """
  Compacts the log now. Returns `{:ok, compacted_event}` or `{:skipped, reason}`;
  either way the outcome is in the log (a `compacted` or a `compact_skipped` event),
  which also answers any outstanding request. Never raises: a failed model call, or a crash anywhere in
  the compaction (a bad setting, say), becomes a `compact_skipped` event with `failed` true, which also
  stops the size trigger until a new model call reports a size, so it is not retried on every step.

  Options: `:trigger` (`"request"`, `"size"`, `"too_long"`), `:keep_tokens`. For `"too_long"`, and when the summary call
  is refused as too long, the summary is written from a reduced request (see "When the view does not fit").
  The focus comes from the outstanding requests.
  """
  def perform(log, events, opts \\ []) do
    do_perform(log, events, opts)
  catch
    kind, reason ->
      reason = "compaction crashed: " <> Exception.format(kind, reason) |> String.slice(0, 1_000)
      trigger = opts[:trigger] || "request"
      # The last line of defence: if even this cannot be written, the turn still goes on.
      ids = try(do: Enum.map(outstanding(events), & &1["id"]), catch: (_, _ -> []))

      try do
        skipped(log, reason, true, trigger, ids)
      catch
        _, _ -> {:skipped, reason}
      end
  end

  defp do_perform(log, events, opts) do
    trigger = opts[:trigger] || "request"
    requests = outstanding(events)

    focus = requests |> Enum.map(& &1["body"]["focus"]) |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join("; ")
    ids = Enum.map(requests, & &1["id"])
    size_before = last_size(events) || estimate(log, events)

    case plan(events, keep_tokens: opts[:keep_tokens]) do
      {:nothing, reason} ->
        skipped(log, reason, false, trigger, ids)

      {:ok, plan} ->
        view = Cultivar.Context.build(log, events)
        update? = Cultivar.Context.compaction(events) != nil
        ask = %{role: "user", text: instruction(plan.kept, update?, focus)}

        {reduced?, outcome} =
          if trigger == "too_long" do
            reduced_call(log, events, plan, view, update?, focus)
          else
            case safe_complete(%{view | messages: view.messages ++ [ask]}) do
              {:error, reason} = failed -> if too_long?(reason), do: reduced_call(log, events, plan, view, update?, focus), else: {false, failed}
              other -> {false, other}
            end
          end

        case outcome do
          {:ok, %{text: text} = reply} when is_binary(text) ->
            cond do
              String.trim(text) == "" ->
                skipped(log, "the model gave no summary text", true, trigger, ids)

              Cultivar.Model.truncated?(reply.extra) ->
                skipped(log, "the summary was cut off at the output limit, so it was not used", true, trigger, ids)

              true ->
              covered = Enum.take(events, plan.index + 1)

              body = %{"summary" => String.trim(text), "covers" => plan.covers, "facts" => facts(covered), "trigger" => trigger, "requests" => ids}
              body = if reduced?, do: Map.put(body, "reduced", true), else: body
              extra = %{"usage" => reply.extra["usage"], "context_size_before" => size_before}
              {:ok, event} = Cultivar.Log.append(Cultivar.Event.new(log, "loop", "compacted", body, %{"extra" => extra}))
              {:ok, event}
            end

          {:error, reason} ->
            what = if reduced? and too_long?(reason), do: "the summary request was refused as too long even after it was reduced to about #{Cultivar.Config.get(:compact_summary_budget_tokens)} tokens, so nothing was compacted: ", else: "the summary call failed: "
            skipped(log, what <> inspect(reason, limit: 30, printable_limit: 500), true, trigger, ids)
        end
    end
  end

  # The summary request when the whole view cannot be sent: the system prompt, and the covered part of the
  # conversation (with the earlier summary, if there is one) shortened to the budget. Returns `{true, outcome}`.
  defp reduced_call(log, events, plan, view, update?, focus) do
    covered = Cultivar.Context.messages(Enum.take(events, plan.index + 1))
    budget = round(Cultivar.Config.get(:compact_summary_budget_tokens) / plan.tokens_per_char)
    ask = %{role: "user", text: instruction(plan.kept, update?, focus, true)}
    _ = log
    {true, safe_complete(%{view | messages: reduce(covered, budget) ++ [ask]})}
  end

  defp safe_complete(view) do
    Cultivar.Model.complete(view)
  catch
    kind, reason -> {:error, Exception.format(kind, reason)}
  end

  defp skipped(log, reason, failed, trigger, ids) do
    body = %{"reason" => reason, "failed" => failed, "trigger" => trigger, "requests" => ids}
    {:ok, _} = Cultivar.Log.append(Cultivar.Event.new(log, "loop", "compact_skipped", body))
    {:skipped, reason}
  end

  defp estimate(log, events) do
    view = Cultivar.Context.build(log, events)
    round((String.length(view.system) + Enum.sum(for m <- view.messages, do: chars(m))) * tokens_per_char(events))
  end
end
