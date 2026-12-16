defmodule Cultivar.Model.Anthropic do
  @moduledoc """
  The Anthropic Messages API backend, over plain `:httpc`.

  `to_wire/1` and `from_wire/1` are the only places that know the provider's
  format. The raw content blocks of each reply are kept in the reply's `extra`
  and sent back unchanged on later calls, which is what the API expects for
  blocks such as reasoning.

  Settings (see `Cultivar.Config`): `:model_id`, `:cache_ttl` ("5m" or "1h": the lifetime asked of every cache breakpoint;
  the breakdown by lifetime is in `usage.cache_creation`), and one of two ways to reach the API.

    * `:api_socket` — the gateway's socket file. This is the normal setup: the
      gateway holds the key and adds it, and the node never sees it.
    * `:api_base` and `:api_key` — a direct connection, for running without a
      gateway. With no key set, no key header is sent.
  """
  @behaviour Cultivar.Model

  @eval_tool %{
    "name" => "eval",
    "description" =>
      "Evaluate Elixir code inside the running cultivar node and return its output and value. " <>
        "Each call starts with no variables.",
    "input_schema" => %{
      "type" => "object",
      "properties" => %{
        "code" => %{"type" => "string", "description" => "Elixir code to evaluate."},
        "timeout_s" => %{"type" => "integer", "description" => "Time limit in seconds. Defaults to 300."}
      },
      "required" => ["code"]
    }
  }

  @tools [@eval_tool]

  @impl true
  def complete(view), do: complete(view, [])

  @doc """
  Asks for the next reply. Options: `:max_tokens` and `:model_id` override the settings for this one call,
  which lets a check (a tiny output limit, say) run without touching the node's settings.
  """
  def complete(view, opts) do
    body = to_wire(view, opts)

    with {:ok, response, clean?} <- send_messages(body) do
      # Remember which system prompt and tools this reply was made under, and whether the request was sent as built.
      # A reply's reasoning is bound to the exact prefix it was made under, so one made by the fallback
      # (which drops all reasoning) must never have its own reasoning sent later. See `wire_message/2`.
      extra = %{"system_sha" => system_sha(view.system), "tools_sha" => tools_sha(body["tools"]), "reasoning_ok" => clean?}
      {:ok, response |> from_wire() |> update_in([:extra], &Map.merge(&1, extra))}
    end

  end

  # The API ties each reasoning block to the conversation it was made in, and
  # rejects the whole request if one no longer fits. `wire_message/2` drops the
  # blocks it knows are stale. This is the fallback for any it did not know
  # about: send once more with no reasoning blocks at all.
  defp send_messages(body) do
    case post("/v1/messages", body) do
      {:ok, response} ->
        {:ok, response, true}

      {:error, {:http, 400, reason}} = error ->
        if reason =~ "thinking" and reason =~ "bound to a different conversation" do
          with {:ok, response} <- post("/v1/messages", Map.update!(body, "messages", &Enum.map(&1, fn m -> %{m | "content" => without_thinking(m["content"])} end))),
               do: {:ok, response, false}
        else
          error
        end

      other ->
        other
    end

  end

  # The breakpoint marker. Every breakpoint gets the same lifetime: the API requires longer ones to
  # come before shorter ones, and one setting (`:cache_ttl`, "5m" or "1h") is simpler than mixing.
  defp cache_control do
    case Cultivar.Config.get(:cache_ttl) do
      "1h" -> %{"type" => "ephemeral", "ttl" => "1h"}
      _ -> %{"type" => "ephemeral"}
    end
  end

  @doc """
  Translates a view into a Messages API request body, with prompt caching.

  The API builds the cached prefix in the order tools, system, messages, so two
  explicit breakpoints (of the four allowed) are placed:

    1. On the part of the system prompt shared by all loops (`system_shared`).
       That entry covers the tool definition and the shared prompt, and is read
       by every loop. The loop-specific block comes after it, so it never
       disturbs this entry.
    2. On the last block of the last message that can carry one. Each request's
       prefix then contains the previous request's breakpoint, so the
       conversation so far is read from the cache and only what is new is paid
       for in full.

  Breakpoints are added only here, on the way out; the raw blocks kept in a
  reply's `extra` never contain one. Prefixes shorter than the model's minimum
  are simply not cached by the API, which is not an error.

  Keep anything that differs per loop out of `system_shared`, or the cross-loop
  cache is lost. Keep anything that differs between the live node and the canary
  (such as the root path) out of the whole prompt: the canary's reply must be
  made under the same prompt (`system_sha`), or the promoting conversation loses
  its cache on its next call. To check a change, compare
  `cache_creation_input_tokens` and `cache_read_input_tokens` in the `extra["usage"]`
  of the first assistant event after a promotion with the one before it.
  """
  def to_wire(%{system: system, messages: messages} = view, opts \\ []) do
    %{
      "model" => opts[:model_id] || Cultivar.Config.get(:model_id),
      "max_tokens" => opts[:max_tokens] || Cultivar.Config.get(:max_output_tokens) || 16_000,
      "system" => system_blocks(system, view[:system_shared]),
      "tools" => @tools,
      "messages" => messages |> Enum.map(&wire_message(&1, {system_sha(system), tools_sha(@tools)})) |> merge_turns() |> mark_last_message()
    }
  end

  # [shared (cached), loop-specific]. Without a shared part the whole prompt is one cached block.
  defp system_blocks(system, shared) when is_binary(shared) and shared != "" do
    case String.split(system, shared, parts: 2) do
      ["", rest] ->
        rest = String.trim(rest)
        [%{"type" => "text", "text" => shared, "cache_control" => cache_control()}] ++ if(rest == "", do: [], else: [%{"type" => "text", "text" => rest}])

      _ ->
        system_blocks(system, nil)
    end
  end

  defp system_blocks(system, _), do: [%{"type" => "text", "text" => non_empty(system), "cache_control" => cache_control()}]

  # Thinking blocks cannot carry a breakpoint; use the last block that can.
  defp mark_last_message([]), do: []

  defp mark_last_message(messages) do
    {init, [last]} = Enum.split(messages, -1)
    blocks = last["content"]
    eligible = blocks |> Enum.with_index() |> Enum.filter(fn {b, _} -> b["type"] not in ["thinking", "redacted_thinking"] end)

    case List.last(eligible) do
      nil -> messages
      {_, i} -> init ++ [%{last | "content" => List.update_at(blocks, i, &Map.put(&1, "cache_control", cache_control()))}]
    end
  end

  @doc "Translates a Messages API response into a reply."
  def from_wire(%{"content" => content} = response) do
    text = for(%{"type" => "text", "text" => text} <- content, do: text) |> Enum.join("\n")

    evals =
      for %{"type" => "tool_use", "name" => "eval", "id" => id, "input" => input} <- content do
        %{"id" => id, "code" => input["code"] || ""}
        |> then(&if(is_integer(input["timeout_s"]), do: Map.put(&1, "timeout_s", input["timeout_s"]), else: &1))
      end

    extra = %{"content" => content, "stop_reason" => response["stop_reason"], "usage" => response["usage"]}
    # The backend-neutral flag (see `Cultivar.Model.truncated?/1`); left out of ordinary replies.
    extra = if response["stop_reason"] == "max_tokens", do: Map.put(extra, "truncated", true), else: extra
    %{text: text, evals: evals, extra: extra}
  end

  defp wire_message(%{role: "user", text: text}, _sha), do: {"user", [text_block(text)]}

  defp wire_message(%{role: "result", id: id, ok: ok, text: text}, _sha) do
    {"user", [%{"type" => "tool_result", "tool_use_id" => id, "content" => non_empty(text), "is_error" => not ok}]}
  end

  # Replies that came from this API go back exactly as they arrived, with one
  # exception. A reasoning block is only valid under the prefix it was made with:
  # the tools and the system prompt, which change only when a promotion changes them.
  # Blocks made under a different prompt or different tools (or before either was recorded) are left out.
  # Also left out: a reply made by the fallback (`reasoning_ok` false), whose reasoning is bound to a request that had none.
  # The same for a reply made before the latest compaction (`stale_reasoning`, set by `Cultivar.Context`): it was
  # made under the whole earlier conversation, which the request no longer holds. Sending it would be refused
  # with "bound to a different conversation" and cost a call.
  # A reply that was cut off (`extra["truncated"]`) is sent without its reasoning and without blank text: a block cut
  # in the middle may have no valid signature, and a reply of reasoning only would leave an assistant turn with
  # nothing the API accepts. What is left is its text, or "(empty)", and any tool calls (which are answered by
  # failed results, so they must stay).
  defp wire_message(%{role: "assistant", extra: %{"content" => [_ | _] = content, "truncated" => true}}, _sha) do
    kept = Enum.reject(without_thinking(content), &(&1["type"] == "text" and String.trim(&1["text"] || "") == ""))
    {"assistant", if(kept == [], do: [text_block("")], else: kept)}
  end

  defp wire_message(%{role: "assistant", extra: %{"content" => [_ | _] = content} = extra} = message, {system_sha, tools_sha}) do
    same_prefix? = extra["system_sha"] == system_sha and extra["tools_sha"] == tools_sha
    {"assistant", if(same_prefix? and message[:stale_reasoning] != true and extra["reasoning_ok"] != false, do: content, else: without_thinking(content))}
  end

  defp wire_message(%{role: "assistant", text: text, evals: evals}, _sha) do
    uses = for eval <- evals, do: %{"type" => "tool_use", "id" => eval["id"], "name" => "eval", "input" => Map.take(eval, ["code", "timeout_s"])}
    {"assistant", if(text == "" and uses != [], do: uses, else: [text_block(text) | uses])}
  end

  defp without_thinking(blocks) when is_list(blocks) do
    case Enum.reject(blocks, &(&1["type"] in ["thinking", "redacted_thinking"])) do
      [] -> [text_block("")]
      kept -> kept
    end
  end

  defp without_thinking(other), do: other

  @doc "A short fingerprint of a system prompt, stored with each reply made under it."
  def system_sha(system), do: :crypto.hash(:sha256, system) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  @doc "A short fingerprint of a list of tool definitions, stored with each reply made under it. Defaults to the tools this backend sends."
  def tools_sha(tools \\ @tools), do: :crypto.hash(:sha256, :erlang.term_to_binary(tools, [:deterministic])) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  # The API wants alternating turns, with tool results first in a user turn.
  defp merge_turns(turns) do
    turns
    |> Enum.chunk_by(fn {role, _} -> role end)
    |> Enum.map(fn [{role, _} | _] = chunk ->
      blocks = Enum.flat_map(chunk, fn {_, blocks} -> blocks end)
      {results, rest} = Enum.split_with(blocks, &(&1["type"] == "tool_result"))
      %{"role" => role, "content" => results ++ rest}
    end)
  end

  defp text_block(text), do: %{"type" => "text", "text" => non_empty(text)}
  defp non_empty(text), do: if(String.trim(text) == "", do: "(empty)", else: text)

  defp post(path, body, attempt \\ 1) do
    case request(path, JSON.encode!(body)) do
      {:ok, {{_, 200, _}, _headers, response}} ->
        {:ok, JSON.decode!(response)}

      {:ok, {{_, status, _}, _headers, _response}} when status in [500, 502, 503, 529] and attempt < 4 ->
        Process.sleep(Cultivar.Model.retry_pause(attempt))
        post(path, body, attempt + 1)

      {:ok, {{_, status, _}, _headers, response}} ->
        {:error, {:http, status, response}}

      {:error, reason} ->
        {:error, {:request_failed, reason}}
    end
  end

  @version {~c"anthropic-version", ~c"2023-06-01"}
  @profile :cultivar_gateway

  defp request(path, json) do
    case Cultivar.Config.get(:api_socket) do
      nil ->
        url = String.to_charlist(Cultivar.Config.get(:api_base) <> path)
        key = Cultivar.Config.get(:api_key)
        headers = [@version] ++ if(key, do: [{~c"x-api-key", String.to_charlist(key)}], else: [])
        :httpc.request(:post, {url, headers, ~c"application/json", json}, [timeout: 600_000, connect_timeout: 15_000] ++ tls(url), body_format: :binary)

      socket ->
        # The host name is ignored: the connection goes to the socket file.
        :inets.start(:httpc, profile: @profile)
        :ok = :httpc.set_options([ipfamily: :local, unix_socket: String.to_charlist(socket)], @profile)
        :httpc.request(:post, {String.to_charlist("http://gateway" <> path), [@version], ~c"application/json", json}, [timeout: 600_000, connect_timeout: 15_000], [body_format: :binary], @profile)
    end
  end

  # :httpc does not verify certificates unless told to.
  defp tls(~c"https" ++ _) do
    [
      ssl: [
        verify: :verify_peer,
        cacerts: :public_key.cacerts_get(),
        depth: 4,
        customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
      ]
    ]
  end

  defp tls(_), do: []
end
