defmodule Cultivar.Model.Fake do
  @moduledoc """
  A scripted stand-in for a model, used by the tests and the frozen smoke test.

  It looks only at the last message in the view, skipping the system's own
  bracketed notes (such as "[the system's code changed ...]"):

    * an eval result            -> replies `done: <the result text>`
    * `eval: <code>`            -> asks for that code to be evaluated
    * `sleep: <ms>`             -> waits, then replies `slept`
    * `hold: <key>`            -> waits until a test calls `release(key)` (or 30 s pass), then replies `held`; `holding?(key)` is true meanwhile.
                                  Holds a turn open without a fixed sleep. `await_release/1` does the same from inside an eval
    * `fail`                    -> returns an error
    * `websearch-eval: <code>`  -> a reply that carries a provider-run web search (its raw blocks in `extra`, as the
                                  Anthropic backend keeps them) and asks for that code to be evaluated
    * `cutoff`                  -> a reply cut off at the output limit with nothing in it; `cutoff-twice` is cut off again after the note that follows; `cutoff-eval: <code>` is cut off with an eval call
    * the note that follows a cut-off reply -> `continued` (or a second cut-off, see `cutoff-twice`)
    * `toolong...`              -> a "prompt is too long" error, until the view starts with a compaction summary
    * a compaction request (see `Cultivar.Compact`) -> a summary; `FAKE_FAIL`, `FAKE_EVAL` and `FAKE_TOO_LONG` in its focus text make it fail, ask for an eval anyway, or say the prompt is too long
    * with the `:fake_usage` setting on, every reply reports a usage (the view's characters over four); `{:full, n}` counts the system prompt and
      reasoning blocks too, at `n` characters per token, so a test can give a conversation a rate other than four
    * with the `:fake_max_prompt` setting (characters of message text and eval code, system prompt not counted), a request above it is refused
      with the API's "prompt is too long" error, summary requests included
    * anything else             -> replies `echo: <the text>`
  """
  @behaviour Cultivar.Model

  @impl true
  def complete(%{messages: messages} = view) do
    max = Application.get_env(:cultivar, :fake_max_prompt)

    if is_integer(max) and chars(messages) > max do
      {:error, {:http, 400, ~s({"error":{"message":"prompt is too long: #{chars(messages)} characters > #{max} maximum"}})}}
    else
      with_usage(view, complete_(view))
    end
  end

  defp chars(messages), do: Enum.sum(for m <- messages, do: String.length(Map.get(m, :text, "")) + Enum.sum(for e <- Map.get(m, :evals, []), do: String.length(e["code"])))

  defp with_usage(%{messages: messages} = view, reply) do
    # Reports a usage only when asked to (`:fake_usage`), so that most tests see an empty `extra`.
    # The size is the view's characters over four, which is what compaction estimates with.
    case Application.get_env(:cultivar, :fake_usage) do
      {:full, per_token} ->
        with {:ok, r} <- reply do
          total = String.length(view.system) + Enum.sum(Enum.map(messages, &Cultivar.Compact.message_chars/1))
          {:ok, %{r | extra: Map.put(r.extra, "usage", %{"input_tokens" => round(total / per_token), "output_tokens" => 5})}}
        end

      on when on in [nil, false] ->
        reply

      _ ->
        with {:ok, r} <- reply do
          {:ok, %{r | extra: Map.put(r.extra, "usage", %{"input_tokens" => div(chars(messages), 4) + 10, "output_tokens" => 5})}}
        end
    end
  end

  defp complete_(%{messages: messages}) do
    compacted? = match?([%{role: "user", text: "[The earlier part of this conversation was compacted" <> _} | _], messages)

    # A message from another source arrives with a header line; the script ignores it.
    last =
      case messages |> Enum.reverse() |> Enum.find(&(not match?(%{role: "user", text: "[the " <> _}, &1))) do
        %{role: "user", text: text} = message -> %{message | text: String.replace(text, ~r/\A\[message from [^\]]*\]\n/, "")}
        other -> other
      end

    case last do
      # The request for a compaction summary (see `Cultivar.Compact`). `FAKE_FAIL` and `FAKE_EVAL` in the focus text steer it.
      %{role: "user", text: "[context compaction] " <> instruction} ->
        cond do
          instruction =~ "FAKE_FAIL" -> {:error, :fake_failure}
          instruction =~ "FAKE_TOO_LONG" -> {:error, {:http, 400, ~s({"error":{"message":"prompt is too long: 999999 tokens > 200000 maximum"}})}}
          instruction =~ "FAKE_EVAL" -> reply("Summary text.", [%{"id" => "fake-" <> Cultivar.Event.new_id(), "code" => "raise \"must not run\""}])
          true -> reply("## Goal\nfake summary" <> if(instruction =~ "update", do: " (updated)", else: "") <> "\n" <> (instruction |> String.split("\n") |> Enum.filter(&(&1 =~ "FOCUS:")) |> Enum.join("\n")))
        end

      # The note `Cultivar.Context` puts after a cut-off reply (it starts "[your", so it is the last message here).
      %{role: "user", text: "[your previous reply was cut off" <> _} ->
        if Enum.any?(messages, &match?(%{role: "user", text: "cutoff-twice" <> _}, &1)), do: cut_off(), else: reply("continued")

      %{role: "user", text: "cutoff-eval: " <> code} -> cut_off([%{"id" => "fake-" <> Cultivar.Event.new_id(), "code" => code}])
      %{role: "user", text: "cutoff" <> _} -> cut_off()
      %{role: "result", text: text} -> reply("done: " <> text)
      %{role: "user", text: "eval: " <> code} -> reply("", [%{"id" => "fake-" <> Cultivar.Event.new_id(), "code" => code}])
      %{role: "user", text: "websearch-eval: " <> code} -> web_search_reply(code)
      %{role: "user", text: "sleep: " <> ms} -> (Process.sleep(String.to_integer(String.trim(ms))); reply("slept"))
      %{role: "user", text: "hold: " <> key} -> (await_release(String.trim(key)); reply("held"))
      %{role: "user", text: "fail"} -> {:error, :fake_failure}
      # Refuses until the view starts with a compaction summary.
      %{role: "user", text: "toolong" <> _} when not compacted? -> {:error, {:http, 400, ~s({"error":{"message":"prompt is too long: 999999 tokens > 200000 maximum"}})}}
      %{role: "user", text: text} -> reply("echo: " <> text)
      _ -> reply("echo:")
    end
  end

  @doc "Blocks until `release(key)` is called, for at most `timeout_ms`. While it waits, `holding?(key)` is true."
  def await_release(key, timeout_ms \\ 30_000) do
    :persistent_term.put({__MODULE__, :holding, key}, true)
    poll_release(key, System.monotonic_time(:millisecond) + timeout_ms)
  end

  defp poll_release(key, deadline) do
    cond do
      :persistent_term.get({__MODULE__, :released, key}, false) -> :ok
      System.monotonic_time(:millisecond) > deadline -> :timeout
      true -> (Process.sleep(5); poll_release(key, deadline))
    end
  end

  @doc "Lets everything waiting on `key` (now or later) go on."
  def release(key), do: :persistent_term.put({__MODULE__, :released, key}, true)

  @doc "True once something has started waiting on `key`."
  def holding?(key), do: :persistent_term.get({__MODULE__, :holding, key}, false)

  # A reply that stopped at the output limit: with nothing in it (it was reasoning), or with an eval call that may be incomplete.
  defp cut_off(evals \\ []), do: {:ok, %{text: "", evals: evals, extra: %{"truncated" => true, "stop_reason" => "max_tokens"}}}

  defp web_search_reply(code) do
    id = "fake-" <> Cultivar.Event.new_id()

    content = [
      %{"type" => "server_tool_use", "id" => "srv-" <> id, "name" => "web_search", "input" => %{"query" => "q"}},
      %{"type" => "web_search_tool_result", "tool_use_id" => "srv-" <> id, "content" => [%{"type" => "web_search_result", "title" => "t", "url" => "https://example.com/"}]},
      %{"type" => "tool_use", "id" => id, "name" => "eval", "input" => %{"code" => code}}
    ]

    {:ok, %{text: "", evals: [%{"id" => id, "code" => code}], extra: %{"content" => content}}}
  end

  defp reply(text, evals \\ []), do: {:ok, %{text: text, evals: evals, extra: %{}}}
end
