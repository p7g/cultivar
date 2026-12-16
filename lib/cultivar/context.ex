defmodule Cultivar.Context do
  @moduledoc """
  Builds what the model sees from a log. The log is never rewritten; if the
  prompt needs to be shorter or different, this is the function to change.

  Events of type `queued` (follow-ups waiting for the turn to end) are never
  shown: the loop turns them into ordinary messages when it delivers them.

  If the log holds a `compacted` event (see `Cultivar.Compact`), the view starts from
  the latest one: its summary, with the facts code worked out and a pointer to the
  full log, as the first user message, then every event after the one it covers,
  as usual. The view stays a function of the log alone, which the canary relies on.
  """

  @max_files 40

  # Starts with "[your", not "[the": the scripted model reads "[the ..." notes as the system's and skips them, this one it answers.
  @cut_off_note "[your previous reply was cut off at the output limit, so nothing in it was run. Continue more briefly, splitting large writes across several evals.]"

  @doc "The note that follows a reply cut off at the output limit."
  def cut_off_note, do: @cut_off_note

  @doc """
  Returns the view of a log's events for `Cultivar.Model`.

  `system` is the whole system prompt. `system_shared` is its leading part that
  is the same in every loop (everything except the "This loop" section), so a
  backend can cache it once for all loops.

  The system prompt is made only of files that change rarely (`priv/prompt.md`
  and the frozen `kernel/INVARIANTS.md`). The system map changes
  with almost every promotion, so it is not in it: that would discard the
  prompt cache and the reasoning blocks each time. The model reads it with
  eval, and the `code_changed` note says when to read it again. Keep anything
  else that changes often out of it too.
  """
  def build(log, events) do
    {shared, specific} = system_parts(log, events)
    %{system: join([shared, specific]), system_shared: shared, messages: messages(events)}
  end

  @doc "The system prompt for a loop."
  def system(log, events) do
    {shared, specific} = system_parts(log, events)
    join([shared, specific])
  end

  @doc """
  The system prompt as `{shared, specific}`: the part every loop has in common,
  and the part about this loop (its log and trust). The root is left out on purpose:
  the canary runs from a worktree, and a different root would change the system
  prompt, and with it the cache and the reasoning blocks, for the promoting
  conversation. `priv/prompt.md` says how to find it.
  """
  def system_parts(log, events) do
    root = Cultivar.Config.get(:root)

    shared =
      join([
        read(root, "priv/prompt.md"),
        read(root, "kernel/INVARIANTS.md")
      ])

    specific =
      "# This loop\n\n- log: #{log}\n- tainted: #{Cultivar.Trust.tainted?(events)}" <>
        if(Cultivar.Trust.tainted?(events), do: " (eval is disabled for this loop)", else: "")

    {shared, specific}
  end

  defp join(parts), do: parts |> Enum.reject(&(&1 == "")) |> Enum.join("\n\n")

  @doc "One line per module in the node: its name and the first sentence of its documentation."
  def system_map do
    for module <- modules() do
      "- #{inspect(module)}: #{summary(module)}"
    end
    |> Enum.join("\n")
  end

  defp summary(module) do
    case Code.fetch_docs(module) do
      {:docs_v1, _, _, _, %{"en" => doc}, _, _} ->
        paragraph = doc |> String.split("\n\n", parts: 2) |> hd() |> String.replace(~r/\s+/, " ") |> String.trim()

        case Regex.run(~r/^.*?\.(?=\s|$)/, paragraph) do
          [sentence] -> sentence
          nil -> paragraph
        end

      _ ->
        ""
    end
  end

  @doc "The system's own modules, read from the compiled files on disk."
  def modules do
    Path.join(:code.lib_dir(:cultivar), "ebin/Elixir.Cultivar*.beam")
    |> Path.wildcard()
    |> Enum.map(&(&1 |> Path.basename(".beam") |> String.to_atom()))
    |> Enum.sort()
  end

  @doc """
  Turns events into messages, in the order the model experienced them, which is
  not always the order of the log:

    * A reply records `seen`, the last event it had read. Anything appended
      between that event and the reply arrived while the model was thinking, so
      it is shown after the reply, not before it.
    * Each eval result is placed directly after the reply that asked for it. An
      eval with no recorded result is shown as interrupted.
  """
  def messages(events) do
    results = results(events)

    case compaction(events) do
      nil ->
        events |> ordered() |> Enum.flat_map(fn {event, _} -> event_messages(event, results) end)

      {compacted, covered} ->
        # The order is worked out over the whole log, so that the part after the cut is
        # exactly what it would have been without a compaction; only then is the covered part dropped.
        kept = events |> ordered() |> Enum.filter(fn {_, i} -> i > covered end)
        # A reply made before the compaction was made under a different prefix (the whole conversation, not
        # the summary), so the API will not accept its reasoning blocks any more: they are marked, and the
        # backend leaves them out. So are those made after it by code that did not record `reasoning_ok` (see
        # `Cultivar.Model.Anthropic`): they went through the drop-all-reasoning fallback, so their reasoning is bound to
        # a request that had none. Replies made after it under a request sent as built keep theirs.
        at = events |> Enum.find_index(&(&1["id"] == compacted["id"]))
        [summary_message(compacted) | Enum.flat_map(kept, fn {event, i} -> event |> event_messages(results) |> Enum.map(&mark_stale(&1, i < at or event["extra"]["reasoning_ok"] != true)) end)]

    end
  end

  defp mark_stale(%{role: "assistant"} = message, true), do: Map.put(message, :stale_reasoning, true)
  defp mark_stale(message, _), do: message

  @doc "The eval results in a log, by eval id."
  def results(events), do: for(%{"type" => "eval_result", "body" => body} <- events, into: %{}, do: {body["id"], body})

  @doc """
  The events as `{event, log_index}`, in the order the model experienced them
  (see `messages/1`). Not shortened by any compaction.
  """
  def ordered(events) do
    index = events |> Enum.with_index() |> Map.new(fn {event, i} -> {event["id"], i} end)

    events
    |> Enum.with_index()
    |> Enum.sort_by(fn {event, i} ->
      case index[event["body"]["seen"]] do
        nil -> {i, 0, i}
        seen -> {seen, 1, i}
      end
    end)
  end

  @doc """
  The latest `compacted` event and the log index of the last event it covers, as
  `{event, index}`, or nil. A compaction whose covered event is not in the log is ignored.
  """
  def compaction(events) do
    with {compacted, _} <- events |> Enum.with_index() |> Enum.reverse() |> Enum.find(fn {e, _} -> e["type"] == "compacted" end),
         covered when is_integer(covered) <- Enum.find_index(events, &(&1["id"] == compacted["body"]["covers"])) do
      {compacted, covered}
    else
      _ -> nil
    end
  end

  # The summary is the first message of the view, followed by the facts that code
  # worked out from the covered events and a pointer to the full history.
  defp summary_message(compacted) do
    body = compacted["body"]
    facts = body["facts"] || %{}

    lines = [
      "[The earlier part of this conversation was compacted to save context. This is the summary of it that you wrote.]",
      "",
      String.trim(body["summary"] || ""),
      "",
      "[Facts worked out by code from the #{facts["events"] || "?"} events covered (not part of your summary): " <>
        "#{facts["messages"] || 0} messages received, #{facts["replies"] || 0} replies, #{facts["evals"] || 0} evals run" <>
        files_fact(facts["files"]) <> commits_fact(facts["commits"]) <> ".]",
      "[The full history is still in the log, which is never rewritten. Read it with eval: `Cultivar.Log.read(log)` " <>
        "(the log id is in the system prompt) returns every event; the last one the summary covers has id #{body["covers"]}.]"
    ]

    user(Enum.join(lines, "\n"))
  end

  defp files_fact([_ | _] = files) do
    {shown, rest} = Enum.split(files, @max_files)
    "; files changed by promotions: " <> Enum.join(shown, ", ") <> if(rest == [], do: "", else: ", and #{length(rest)} more")
  end

  defp files_fact(_), do: ""

  defp commits_fact([_ | _] = commits), do: "; commits promoted: " <> Enum.map_join(commits, "; ", fn c -> "#{c["commit"]} (#{c["summary"]})" end)
  defp commits_fact(_), do: ""

  @doc "The messages one event contributes to the view. `results` is `results/1`."
  def event_messages(event, results), do: message(event, results)

  defp message(%{"type" => "assistant", "body" => body} = event, results) do
    evals = body["evals"] || []
    reply = %{role: "assistant", text: body["text"] || "", evals: evals, extra: event["extra"] || %{}}

    # A reply cut off at the output limit is followed, where a user message would go, by a note that says so
    # (nothing in it was run; its evals were answered with failed results). Derived from the log alone.
    note = if Cultivar.Model.truncated?(reply.extra), do: [user(@cut_off_note)], else: []

    [reply | for(eval <- evals, do: result(eval["id"], results[eval["id"]]))] ++ note
  end

  defp message(%{"type" => "eval_result"}, _), do: []
  defp message(%{"type" => "cancel"}, _), do: []
  # Compaction bookkeeping: the summary is rendered by `messages/1` from the latest `compacted` event.
  defp message(%{"type" => type}, _) when type in ["compacted", "compact_request", "compact_skipped"], do: []
  # A follow-up is shown only once it has been delivered, as an ordinary message (see `Cultivar.Loop`).
  defp message(%{"type" => "queued"}, _), do: []
  defp message(%{"type" => "message", "source" => "console", "body" => body}, _), do: [owner(user(text(body)))]
  defp message(%{"type" => "message", "source" => source, "body" => body} = event, _) when is_binary(source) do
    cond do
      Cultivar.Trust.remote?(source) -> [user(remote_header(source, event["extra"]) <> "\n" <> text(body))]
      Cultivar.Trust.owner?(source) -> [owner(user("[message from #{source}]\n#{text(body)}"))]
      true -> [user("[message from #{source}]\n#{text(body)}")]
    end
  end

  defp message(%{"type" => "event", "source" => source, "body" => body}, _), do: [user("[event from #{source}]\n#{JSON.encode!(body)}")]
  defp message(%{"type" => "code_changed", "body" => body}, _), do: [user(code_changed(body))]
  # What the cluster did about a promotion on another node or this one (see `Cultivar.Cluster.Sync`). It never wakes a loop.
  defp message(%{"type" => "peer_promotion", "body" => %{"text" => text}}, _), do: [user("[the cluster: " <> text <> "]")]
  defp message(%{"type" => "cancelled"}, _), do: [user("[the previous turn was cancelled]")]
  defp message(%{"type" => "error", "body" => body}, _), do: [user("[the previous turn ended with an error: #{body["reason"]}]")]
  # Unknown event types are skipped, so newer writers do not break older readers.
  defp message(_, _), do: []

  # The header of a message from a log on another node: who is speaking, and whether that log is tainted. Starts "[message from ",
  # like the other headers. Built from `extra["from"]` (written by `Cultivar.Cluster`), or from the source label if that is missing.
  defp remote_header(source, extra) do
    case extra do
      %{"from" => %{"node" => node} = from} ->
        who = if from["log"], do: "node #{node}, log #{from["log"]}", else: "node #{node}"
        "[message from #{who}" <> if(from["tainted"], do: "; that log has read untrusted content", else: "") <> "]"

      _ ->
        "[message from #{source}]"
    end
  end

  # The note a promotion leaves in every conversation. Older notes have no "files".
  defp code_changed(body) do
    base = "the system's code changed: #{body["summary"]} (#{body["commit"]})"

    case body["files"] do
      files when is_list(files) and files != [] ->
        {shown, rest} = Enum.split(files, @max_files)
        more = if rest == [], do: "", else: ", and #{length(rest)} more"
        hints = Enum.join(Enum.filter([map_hint(files)], & &1), " ")
        "[" <> base <> ". Files changed: " <> Enum.join(shown, ", ") <> more <> "." <> if(hints == "", do: "", else: " " <> hints) <> "]"

      _ ->
        "[" <> base <> "]"
    end
  end

  defp map_hint(files) do
    if Enum.any?(files, &String.starts_with?(&1, "lib/")), do: "Modules may have changed: see `Cultivar.Context.system_map/0`."
  end

  defp result(id, nil), do: %{role: "result", id: id, ok: false, text: "This eval was interrupted before it finished. Its effects are unknown."}
  defp result(id, body), do: %{role: "result", id: id, ok: body["ok"] == true, text: body["text"] || ""}

  defp user(text), do: %{role: "user", text: text}

  # Marks a message as the owner's own words. Backends tell the gateway which parts of a request these are, so the
  # judge there can compare the model's actions with what the owner asked for (see `Cultivar.Trust.owner?/1`).
  defp owner(message), do: Map.put(message, :owner, true)

  defp text(%{"text" => text}) when is_binary(text), do: text
  defp text(body), do: JSON.encode!(body)

  defp read(root, file) do
    case File.read(Path.join(root, file)) do
      {:ok, text} -> String.trim(text)
      _ -> ""
    end
  end
end
