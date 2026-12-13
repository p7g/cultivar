defmodule Molt.Model.Anthropic do
  @moduledoc """
  The Anthropic Messages API backend, over plain `:httpc`.

  `to_wire/1` and `from_wire/1` are the only places that know the provider's
  format. The raw content blocks of each reply are kept in the reply's `extra`
  and sent back unchanged on later calls, which is what the API expects for
  blocks such as reasoning.

  Settings (see `Molt.Config`): `:model_id`, and one of two ways to reach the API.

    * `:api_socket` — the gateway's socket file. This is the normal setup: the
      gateway holds the key and adds it, and the node never sees it.
    * `:api_base` and `:api_key` — a direct connection, for running without a
      gateway. With no key set, no key header is sent.
  """
  @behaviour Molt.Model

  @eval_tool %{
    "name" => "eval",
    "description" =>
      "Evaluate Elixir code inside the running molt node and return its output and value. " <>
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

  @impl true
  def complete(view) do
    with {:ok, response} <- post("/v1/messages", to_wire(view)), do: {:ok, from_wire(response)}
  end

  @impl true
  def ping do
    view = %{system: "Reply with the single word ok.", messages: [%{role: "user", text: "ping"}]}
    body = %{"model" => Molt.Config.get(:model_id), "max_tokens" => 16, "system" => view.system, "messages" => [%{"role" => "user", "content" => [text_block("ping")]}]}

    case post("/v1/messages", body) do
      {:ok, _} -> :ok
      error -> error
    end
  end

  @cache %{"type" => "ephemeral"}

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
  """
  def to_wire(%{system: system, messages: messages} = view) do
    %{
      "model" => Molt.Config.get(:model_id),
      "max_tokens" => 8_192,
      "system" => system_blocks(system, view[:system_shared]),
      "tools" => [@eval_tool],
      "messages" => messages |> Enum.map(&wire_message/1) |> merge_turns() |> mark_last_message()
    }
  end

  # [shared (cached), loop-specific]. Without a shared part the whole prompt is one cached block.
  defp system_blocks(system, shared) when is_binary(shared) and shared != "" do
    case String.split(system, shared, parts: 2) do
      ["", rest] ->
        rest = String.trim(rest)
        [%{"type" => "text", "text" => shared, "cache_control" => @cache}] ++ if(rest == "", do: [], else: [%{"type" => "text", "text" => rest}])

      _ ->
        system_blocks(system, nil)
    end
  end

  defp system_blocks(system, _), do: [%{"type" => "text", "text" => non_empty(system), "cache_control" => @cache}]

  # Thinking blocks cannot carry a breakpoint; use the last block that can.
  defp mark_last_message([]), do: []

  defp mark_last_message(messages) do
    {init, [last]} = Enum.split(messages, -1)
    blocks = last["content"]
    eligible = blocks |> Enum.with_index() |> Enum.filter(fn {b, _} -> b["type"] not in ["thinking", "redacted_thinking"] end)

    case List.last(eligible) do
      nil -> messages
      {_, i} -> init ++ [%{last | "content" => List.update_at(blocks, i, &Map.put(&1, "cache_control", @cache))}]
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
    %{text: text, evals: evals, extra: extra}
  end

  defp wire_message(%{role: "user", text: text}), do: {"user", [text_block(text)]}

  defp wire_message(%{role: "result", id: id, ok: ok, text: text}) do
    {"user", [%{"type" => "tool_result", "tool_use_id" => id, "content" => non_empty(text), "is_error" => not ok}]}
  end

  # Replies that came from this API go back exactly as they arrived.
  defp wire_message(%{role: "assistant", extra: %{"content" => [_ | _] = content}}), do: {"assistant", content}

  defp wire_message(%{role: "assistant", text: text, evals: evals}) do
    uses = for eval <- evals, do: %{"type" => "tool_use", "id" => eval["id"], "name" => "eval", "input" => Map.take(eval, ["code", "timeout_s"])}
    {"assistant", if(text == "" and uses != [], do: uses, else: [text_block(text) | uses])}
  end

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
        Process.sleep(attempt * attempt * 2_000)
        post(path, body, attempt + 1)

      {:ok, {{_, status, _}, _headers, response}} ->
        {:error, {:http, status, response}}

      {:error, reason} ->
        {:error, {:request_failed, reason}}
    end
  end

  @version {~c"anthropic-version", ~c"2023-06-01"}
  @profile :molt_gateway

  defp request(path, json) do
    case Molt.Config.get(:api_socket) do
      nil ->
        url = String.to_charlist(Molt.Config.get(:api_base) <> path)
        key = Molt.Config.get(:api_key)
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
