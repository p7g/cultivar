defmodule Cultivar.Model.OpenAI do
  @moduledoc """
  The Chat Completions backend, for APIs that follow OpenAI's format (the first
  target is DeepSeek, model id `deepseek-flash`). Select it with backend `"openai"`.

  `to_wire/2` and `from_wire/1` are the only places that know the provider's
  format. Each reply's raw assistant message is kept in the reply's `extra`
  (under `"message"`) and sent back exactly as it arrived. That matters: DeepSeek
  thinks by default, and when a request carries tools it answers 400 ("The
  reasoning_content in the thinking mode must be passed back to the API") unless
  the `reasoning_content` of every earlier assistant message is sent back unchanged.

  Settings (see `Cultivar.Config`): `:model_id`, and one of two ways to reach the API.

    * `:api_socket` — the gateway's socket file. The request goes to
      `/chat/completions` on it with no credentials; the gateway adds them.
    * `:api_base` and `:openai_api_key` (environment: `CULTIVAR_API_BASE`,
      `CULTIVAR_API_KEY`) — a direct connection. The request goes to
      `<api_base>/chat/completions` with `Authorization: Bearer <key>`.

  `max_tokens` is sent only if the `:max_output_tokens` setting is given (or the `:max_tokens` option of `complete/2`),
  and nothing is streamed. Caching is automatic on this
  API, so there are no breakpoints. The arguments of a tool call arrive as a JSON
  string and may be malformed; a call that cannot be understood becomes an eval
  that fails with an explanation, so that the model hears about it in the normal way.

  Never rebuild, trim or reorder the keys of a kept raw message. A conversation
  begun under another backend has no raw messages, so switching backends in the
  middle of one can trigger that 400: start a new log. To try this backend for real
  without changing the node's settings, call `complete(view, model_id: "deepseek-flash")`
  directly; the gateway counts every call, tests included.
  """
  @behaviour Cultivar.Model

  @eval_tool %{
    "type" => "function",
    "function" => %{
      "name" => "eval",
      "description" =>
        "Evaluate Elixir code inside the running cultivar node and return its output and value. " <>
          "Each call starts with no variables.",
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "code" => %{"type" => "string", "description" => "Elixir code to evaluate."},
          "timeout_s" => %{"type" => "integer", "description" => "Time limit in seconds. Defaults to 300."}
        },
        "required" => ["code"]
      }
    }
  }

  @doc """
  Asks for the next reply. Options: `:model_id` overrides the configured model
  for this one call, which lets a check use another model without touching the
  node's settings.
  """
  @impl true
  def complete(view), do: complete(view, [])

  def complete(view, opts) do
    {body, owner} = wire(view, opts)
    with {:ok, response} <- post("/chat/completions", body, owner), do: from_wire(response)
  end

  @doc "Translates a view into a Chat Completions request body."
  def to_wire(view, opts \\ []), do: view |> wire(opts) |> elem(0)

  # Marks a message as the owner's while the request is built; `wire/2` takes it off again.
  @owner_key "__owner"

  @doc """
  Returns `{body, owner}`: the request body `to_wire/2` gives, and where in it
  the owner's own messages are, as `[message index, 0]` pairs (a message here is
  one block). The gateway's judge reads the pairs from the x-cultivar-owner header.
  """
  def wire(%{system: system, messages: messages}, opts \\ []) do
    wired = [%{"role" => "system", "content" => non_empty(system)} | messages |> Enum.map(&wire_message/1) |> arrange()]
    owner = for {message, i} <- Enum.with_index(wired), message[@owner_key], do: [i, 0]

    body = %{
      "model" => opts[:model_id] || Cultivar.Config.get(:model_id),
      "messages" => Enum.map(wired, &Map.delete(&1, @owner_key)),
      "tools" => [@eval_tool]
    }

    body =
      case opts[:max_tokens] || Cultivar.Config.get(:max_output_tokens) do
        nil -> body
        limit -> Map.put(body, "max_tokens", limit)
      end

    {body, owner}
  end

  # A reply that came from this API goes back exactly as it arrived.
  # The one exception: a reply cut off at the limit (`finish_reason` "length") with no tool calls and no content
  # (it was still reasoning) gets "(empty)" as its content, since an assistant message with neither is refused.
  # Its `reasoning_content`, and every other key, stay as they arrived.
  defp wire_message(%{role: "assistant", extra: %{"message" => %{"role" => "assistant"} = raw, "truncated" => true}}) do
    raw = if List.wrap(raw["tool_calls"]) == [] and not (is_binary(raw["content"]) and String.trim(raw["content"]) != ""), do: Map.put(raw, "content", "(empty)"), else: raw
    {:assistant, raw, for(%{"id" => id} <- List.wrap(raw["tool_calls"]), do: id)}
  end

  defp wire_message(%{role: "assistant", extra: %{"message" => %{"role" => "assistant"} = raw}}) do
    {:assistant, raw, for(%{"id" => id} <- List.wrap(raw["tool_calls"]), do: id)}
  end

  # A reply from anywhere else (another backend, a script) is rebuilt from what cultivar kept.
  defp wire_message(%{role: "assistant", text: text, evals: evals}) do
    calls =
      for eval <- evals do
        %{"id" => eval["id"], "type" => "function", "function" => %{"name" => "eval", "arguments" => JSON.encode!(Map.take(eval, ["code", "timeout_s"]))}}
      end

    message =
      case calls do
        [] -> %{"role" => "assistant", "content" => non_empty(text)}
        _ -> %{"role" => "assistant", "content" => text, "tool_calls" => calls}
      end

    {:assistant, message, Enum.map(evals, & &1["id"])}
  end

  defp wire_message(%{role: "user", text: text} = message) do
    wired = %{"role" => "user", "content" => non_empty(text)}
    {:user, if(message[:owner], do: Map.put(wired, @owner_key, true), else: wired)}
  end
  defp wire_message(%{role: "result", id: id, text: text}), do: {:tool, id, %{"role" => "tool", "tool_call_id" => id, "content" => non_empty(text)}}

  # The API wants the results of an assistant message's tool calls directly after
  # it, one per call, in the order of the calls. A message that arrived while the
  # evals were running is moved after them. A call with no result gets a
  # placeholder, and a result that answers no call is left out; either would be refused.
  defp arrange([]), do: []

  defp arrange([{:user, message} | rest]), do: [message | arrange(rest)]
  defp arrange([{:tool, _, _} | rest]), do: arrange(rest)

  defp arrange([{:assistant, message, ids} | rest]) do
    {tools, rest} =
      Enum.map_reduce(ids, rest, fn id, rest ->
        case Enum.split_while(rest, &(not match?({:tool, ^id, _}, &1))) do
          {before, [{:tool, _, tool} | after_]} -> {tool, before ++ after_}
          _ -> {%{"role" => "tool", "tool_call_id" => id, "content" => "(no result)"}, rest}
        end
      end)

    [message | tools] ++ arrange(rest)
  end

  @doc "Translates a Chat Completions response into a reply."
  def from_wire(%{"choices" => [%{"message" => %{} = message} = choice | _]} = response) do
    text = if is_binary(message["content"]), do: message["content"], else: ""
    evals = for call <- List.wrap(message["tool_calls"]), do: eval(call)
    extra = %{"message" => message, "finish_reason" => choice["finish_reason"], "usage" => response["usage"]}
    # The backend-neutral flag (see `Cultivar.Model.truncated?/1`); left out of ordinary replies.
    extra = if choice["finish_reason"] == "length", do: Map.put(extra, "truncated", true), else: extra
    {:ok, %{text: text, evals: evals, extra: extra}}
  end

  def from_wire(other), do: {:error, {:bad_response, inspect(other, limit: 20, printable_limit: 500)}}

  defp eval(%{"id" => id, "function" => %{"name" => "eval", "arguments" => arguments}}) when is_binary(arguments) do
    case JSON.decode(arguments) do
      {:ok, %{"code" => code} = input} when is_binary(code) ->
        %{"id" => id, "code" => code}
        |> then(&if(is_integer(input["timeout_s"]), do: Map.put(&1, "timeout_s", input["timeout_s"]), else: &1))

      {:ok, _} ->
        failing(id, "the arguments of the eval call must be a JSON object with a string \"code\"; got: " <> excerpt(arguments))

      {:error, _} ->
        failing(id, "the arguments of the eval call were not valid JSON (cut off or malformed): " <> excerpt(arguments))
    end
  end

  defp eval(%{"id" => id} = call), do: failing(id, "there is no tool like this; the only tool is eval. Call was: " <> excerpt(inspect(call)))
  defp eval(call), do: failing("call-" <> Cultivar.Event.new_id(), "a tool call without an id could not be understood: " <> excerpt(inspect(call)))

  # Every tool call must be answered, so one that cannot run becomes an eval that fails with the reason.
  defp failing(id, reason), do: %{"id" => id, "code" => "raise " <> inspect("tool call refused: " <> reason)}

  defp excerpt(text), do: String.slice(text, 0, 300)
  defp non_empty(text), do: if(String.trim(text) == "", do: "(empty)", else: text)

  # A 429 (rate limited) and the transient 5xx answers are tried again, up to four
  # attempts, with pauses of 2s, 8s and 18s (`Cultivar.Model.retry_pause/1`; tests shorten them with the
  # `:retry_base_ms` setting). Every other status is returned at once.
  defp post(path, body, owner, attempt \\ 1) do
    case request(path, JSON.encode!(body), owner) do
      {:ok, {{_, 200, _}, _headers, response}} ->
        case JSON.decode(response) do
          {:ok, decoded} -> {:ok, decoded}
          {:error, _} -> {:error, {:bad_response, String.slice(response, 0, 500)}}
        end

      {:ok, {{_, status, _}, _headers, _response}} when status in [429, 500, 502, 503] and attempt < 4 ->
        Process.sleep(Cultivar.Model.retry_pause(attempt))
        post(path, body, owner, attempt + 1)

      {:ok, {{_, status, _}, _headers, response}} ->
        {:error, {:http, status, response}}

      {:error, reason} ->
        {:error, {:request_failed, reason}}
    end
  end

  @profile :cultivar_gateway

  # The x-cultivar-owner header goes only to the gateway, which reads it and does not pass it on.
  defp request(path, json, owner) do
    case Cultivar.Config.get(:api_socket) do
      nil ->
        url = String.to_charlist(Cultivar.Config.get(:api_base) <> path)
        key = Cultivar.Config.get(:openai_api_key)
        headers = if(key, do: [{~c"authorization", String.to_charlist("Bearer " <> key)}], else: [])
        :httpc.request(:post, {url, headers, ~c"application/json", json}, [timeout: 600_000, connect_timeout: 15_000] ++ tls(url), body_format: :binary)

      socket ->
        # The host name is ignored: the connection goes to the socket file. No credentials: the gateway adds them.
        :inets.start(:httpc, profile: @profile)
        :ok = :httpc.set_options([ipfamily: :local, unix_socket: String.to_charlist(socket)], @profile)
        headers = [{~c"x-cultivar-owner", String.to_charlist(JSON.encode!(owner))}]
        :httpc.request(:post, {String.to_charlist("http://gateway" <> path), headers, ~c"application/json", json}, [timeout: 600_000, connect_timeout: 15_000], [body_format: :binary], @profile)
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
