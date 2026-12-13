defmodule Molt.Context do
  @moduledoc """
  Builds what the model sees from a log. The log is never rewritten; if the
  prompt needs to be shorter or different, this is the function to change.

  Events of type `queued` (follow-ups waiting for the turn to end) are never
  shown: the loop turns them into ordinary messages when it delivers them.
  """

  @doc """
  Returns the view of a log's events for `Molt.Model`.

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
    root = Molt.Config.get(:root)

    shared =
      join([
        read(root, "priv/prompt.md"),
        read(root, "kernel/INVARIANTS.md")
      ])

    specific =
      "# This loop\n\n- log: #{log}\n- tainted: #{Molt.Trust.tainted?(events)}" <>
        if(Molt.Trust.tainted?(events), do: " (eval is disabled for this loop)", else: "")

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
    Path.join(:code.lib_dir(:molt), "ebin/Elixir.Molt*.beam")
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
    results = for %{"type" => "eval_result", "body" => body} <- events, into: %{}, do: {body["id"], body}
    index = events |> Enum.with_index() |> Map.new(fn {event, i} -> {event["id"], i} end)

    events
    |> Enum.with_index()
    |> Enum.sort_by(fn {event, i} ->
      case index[event["body"]["seen"]] do
        nil -> {i, 0, i}
        seen -> {seen, 1, i}
      end
    end)
    |> Enum.flat_map(fn {event, _} -> message(event, results) end)
  end

  defp message(%{"type" => "assistant", "body" => body} = event, results) do
    evals = body["evals"] || []
    reply = %{role: "assistant", text: body["text"] || "", evals: evals, extra: event["extra"] || %{}}

    [reply | for(eval <- evals, do: result(eval["id"], results[eval["id"]]))]
  end

  defp message(%{"type" => "eval_result"}, _), do: []
  defp message(%{"type" => "cancel"}, _), do: []
  # A follow-up is shown only once it has been delivered, as an ordinary message (see `Molt.Loop`).
  defp message(%{"type" => "queued"}, _), do: []
  defp message(%{"type" => "message", "source" => "console", "body" => body}, _), do: [user(text(body))]
  defp message(%{"type" => "message", "source" => source, "body" => body}, _), do: [user("[message from #{source}]\n#{text(body)}")]
  defp message(%{"type" => "event", "source" => source, "body" => body}, _), do: [user("[event from #{source}]\n#{JSON.encode!(body)}")]
  defp message(%{"type" => "code_changed", "body" => body}, _), do: [user(code_changed(body))]
  defp message(%{"type" => "cancelled"}, _), do: [user("[the previous turn was cancelled]")]
  defp message(%{"type" => "error", "body" => body}, _), do: [user("[the previous turn ended with an error: #{body["reason"]}]")]
  # Unknown event types are skipped, so newer writers do not break older readers.
  defp message(_, _), do: []

  @max_files 40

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
    if Enum.any?(files, &String.starts_with?(&1, "lib/")), do: "Modules may have changed: see `Molt.Context.system_map/0`."
  end

  defp result(id, nil), do: %{role: "result", id: id, ok: false, text: "This eval was interrupted before it finished. Its effects are unknown."}
  defp result(id, body), do: %{role: "result", id: id, ok: body["ok"] == true, text: body["text"] || ""}

  defp user(text), do: %{role: "user", text: text}

  defp text(%{"text" => text}) when is_binary(text), do: text
  defp text(body), do: JSON.encode!(body)

  defp read(root, file) do
    case File.read(Path.join(root, file)) do
      {:ok, text} -> String.trim(text)
      _ -> ""
    end
  end
end
