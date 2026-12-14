# The gateway. Kernel file: the promoter refuses changes to it.
#
# A separate OS process that sits between the node and the outside world. It
# holds the API key so the node never does, adds the key to model calls, and
# enforces a budget the node cannot raise. It runs outside the sandbox; the
# node reaches it through a socket file and can reach nothing else.
#
# Run:  elixir kernel/gateway.exs        (kernel/run.sh does this for you)
#
# It speaks to two kinds of provider, and needs a key for at least one:
#   Anthropic's Messages API, and any API that follows OpenAI's Chat Completions
#   (OpenAI itself, DeepSeek and others).
#
# Environment (read by the gateway only; none of it is passed to the node):
#   CULTIVAR_STATE                     state directory, outside the checkout   (default ~/.cultivar)
#   ANTHROPIC_API_KEY              Anthropic key, or put it in $CULTIVAR_STATE/anthropic_key
#   CULTIVAR_GATEWAY_OPENAI_KEY        key for the OpenAI-style provider, or put it in $CULTIVAR_STATE/openai_key
#   CULTIVAR_GATEWAY_LISTEN            unix:<path> or tcp:<port> on localhost  (default unix:$CULTIVAR_STATE/run/gateway.sock)
#   CULTIVAR_GATEWAY_UPSTREAM          where Messages calls are sent           (default https://api.anthropic.com)
#   CULTIVAR_GATEWAY_OPENAI_UPSTREAM   base URL for Chat Completions calls     (default https://api.openai.com/v1;
#                                  for DeepSeek, https://api.deepseek.com)
#   CULTIVAR_GATEWAY_CALLS_PER_HOUR    model calls allowed per clock hour      (default 200)
#   CULTIVAR_GATEWAY_TOKENS_PER_DAY    input+output tokens allowed per UTC day (default: no limit)
#   CULTIVAR_GATEWAY_MODELS            comma-separated model ids allowed       (default: any)
#   CULTIVAR_GATEWAY_TOOLS             provider-run tool kinds allowed, e.g. web_search,web_fetch (default: none)
#   CULTIVAR_GATEWAY_BETAS             anthropic-beta values the node may ask for          (default: none)
#   CULTIVAR_GATEWAY_FIELDS            extra top-level request fields allowed              (default: none)
#   HTTPS_PROXY, SSL_CERT_FILE     honoured for the upstream connection
#
# Endpoints:
#   POST /v1/messages        forwarded to the Anthropic upstream with its key added
#   POST /chat/completions   forwarded to the OpenAI-style upstream with its key added
#   GET  /budget             what has been used and what is allowed
#
# It also answers GET /v1/models/MODEL with the context window and output limit
# the Anthropic API reports for that model, and nothing else about it.
#
# A model request can ask the provider to act for the node: search the web,
# fetch an address, connect to another server, run code. The sandbox cannot see
# any of that, so the gateway forwards only requests made of parts it knows
# (see Gateway.Policy) and refuses the rest unless the owner has allowed them.
#
# State, in $CULTIVAR_STATE: budget.json (counters, so limits survive a restart)
# and usage.jsonl (one line per call).


defmodule Gateway.Config do
  def state, do: Path.expand(System.get_env("CULTIVAR_STATE") || "~/.cultivar")
  def upstream(:anthropic), do: System.get_env("CULTIVAR_GATEWAY_UPSTREAM") || "https://api.anthropic.com"
  def upstream(:openai), do: System.get_env("CULTIVAR_GATEWAY_OPENAI_UPSTREAM") || "https://api.openai.com/v1"
  def calls_per_hour, do: int("CULTIVAR_GATEWAY_CALLS_PER_HOUR") || 200
  def tokens_per_day, do: int("CULTIVAR_GATEWAY_TOKENS_PER_DAY")
  def listen, do: System.get_env("CULTIVAR_GATEWAY_LISTEN") || "unix:" <> Path.join(state(), "run/gateway.sock")

  def models do
    case System.get_env("CULTIVAR_GATEWAY_MODELS") do
      empty when empty in [nil, ""] -> nil
      list -> String.split(list, ",", trim: true)
    end
  end

  @doc "A comma-separated setting as a list; empty when unset."
  def list(name), do: (System.get_env(name) || "") |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

  @doc "The keys that are configured, by provider. Stops the gateway if there are none."
  def keys do
    keys =
      %{
        anthropic: present(System.get_env("ANTHROPIC_API_KEY")) || present(read(Path.join(state(), "anthropic_key"))),
        openai: present(System.get_env("CULTIVAR_GATEWAY_OPENAI_KEY")) || present(read(Path.join(state(), "openai_key")))
      }
      |> Map.reject(fn {_provider, key} -> key == nil end)

    if keys == %{} do
      IO.puts(:stderr, "gateway: no API key. Put one in #{Path.join(state(), "anthropic_key")} or #{Path.join(state(), "openai_key")}, or set ANTHROPIC_API_KEY or CULTIVAR_GATEWAY_OPENAI_KEY.")
      System.halt(1)
    end

    keys
  end

  defp read(path), do: with({:ok, text} <- File.read(path), do: text, else: (_ -> nil))
  defp present(nil), do: nil
  defp present(text), do: if(String.trim(text) == "", do: nil, else: String.trim(text))
  defp int(name), do: with(text when text not in [nil, ""] <- System.get_env(name), do: String.to_integer(text), else: (_ -> nil))
end

defmodule Gateway.Budget do
  @moduledoc "Counters kept on disk: calls in the current hour and tokens in the current day."
  use Agent

  def start_link, do: Agent.start_link(&load/0, name: __MODULE__)

  @doc "Counts one call against the limits, or says which limit has been reached."
  def reserve do
    Agent.get_and_update(__MODULE__, fn counters ->
      counters = roll(counters)
      tokens_cap = Gateway.Config.tokens_per_day()

      cond do
        counters["calls"] >= Gateway.Config.calls_per_hour() -> {{:error, "the hourly model-call limit has been reached"}, counters}
        tokens_cap && counters["tokens"] >= tokens_cap -> {{:error, "the daily token limit has been reached"}, counters}
        true -> {:ok, save(%{counters | "calls" => counters["calls"] + 1})}
      end
    end)
  end

  @doc "Adds the tokens a finished call used."
  def record(tokens), do: Agent.update(__MODULE__, &save(%{roll(&1) | "tokens" => roll(&1)["tokens"] + tokens}))

  def report do
    counters = Agent.get(__MODULE__, &roll/1)

    %{
      "calls_this_hour" => counters["calls"],
      "calls_per_hour" => Gateway.Config.calls_per_hour(),
      "tokens_today" => counters["tokens"],
      "tokens_per_day" => Gateway.Config.tokens_per_day()
    }
  end

  defp path, do: Path.join(Gateway.Config.state(), "budget.json")
  defp hour, do: div(System.os_time(:second), 3_600)
  defp day, do: div(System.os_time(:second), 86_400)

  defp load do
    with {:ok, text} <- File.read(path()), {:ok, %{"hour" => _, "calls" => _, "day" => _, "tokens" => _} = counters} <- JSON.decode(text) do
      counters
    else
      _ -> %{"hour" => hour(), "calls" => 0, "day" => day(), "tokens" => 0}
    end
  end

  defp roll(counters) do
    counters = if counters["hour"] == hour(), do: counters, else: %{counters | "hour" => hour(), "calls" => 0}
    if counters["day"] == day(), do: counters, else: %{counters | "day" => day(), "tokens" => 0}
  end

  # Written to a temporary file and renamed, so a crash never leaves half a file.
  defp save(counters) do
    File.write!(path() <> ".tmp", JSON.encode!(counters))
    File.rename!(path() <> ".tmp", path())
    counters
  end
end

defmodule Gateway.Policy do
  @moduledoc """
  What a model request may contain.

  A request can ask the provider to act on the node's behalf: search the web,
  fetch an address, connect to another server, run code, load an image from a
  URL. Each of those is a way out of the sandbox that the sandbox cannot see.
  So a request is forwarded only if every part of it is of a kind listed here.
  Everything else is refused, including kinds that do not exist yet.

  The owner can widen the lists with CULTIVAR_GATEWAY_TOOLS, CULTIVAR_GATEWAY_BETAS and
  CULTIVAR_GATEWAY_FIELDS. The node cannot: it can change neither this file nor the
  gateway's environment.
  """

  # Top-level request fields. None of these makes the provider reach anything
  # but the model. Left out on purpose: mcp_servers, container, web_search_options.
  @fields %{
    anthropic: ~w(model messages system max_tokens tools tool_choice thinking output_config temperature top_p top_k stop_sequences metadata cache_control stream),
    openai:
      ~w(model messages tools tool_choice parallel_tool_calls max_tokens max_completion_tokens temperature top_p stop seed frequency_penalty presence_penalty response_format thinking reasoning_effort user stream)
  }

  # Content blocks of the Messages API, and where an image or document may come from.
  @blocks ~w(text tool_use tool_result thinking redacted_thinking image document)
  @sources ~w(base64 text content file)

  @doc "`:ok`, or `{:error, message}` saying what was refused and how the owner can allow it."
  def check(provider, headers, request) do
    with :ok <- fields(provider, request),
         :ok <- tools(provider, request["tools"]),
         :ok <- betas(provider, headers),
         :ok <- content(provider, request) do
      :ok
    end
  end

  defp fields(provider, request) do
    case Map.keys(request) -- (@fields[provider] ++ Gateway.Config.list("CULTIVAR_GATEWAY_FIELDS")) do
      [] -> :ok
      extra -> refuse("the request field #{Enum.join(Enum.sort(extra), ", ")}", "CULTIVAR_GATEWAY_FIELDS")
    end
  end

  defp tools(_provider, nil), do: :ok

  defp tools(provider, tools) when is_list(tools) do
    case Enum.find(tools, &(not own_tool?(provider, &1) and not allowed_tool?(&1))) do
      nil -> :ok
      tool -> refuse("the tool #{describe(tool)}, which the provider would run itself", "CULTIVAR_GATEWAY_TOOLS")
    end
  end

  defp tools(_provider, _other), do: refuse("a tools field that is not a list")

  # A tool the node runs itself: the provider only hands the call back.
  defp own_tool?(:anthropic, %{} = tool), do: Map.get(tool, "type", "custom") == "custom"
  defp own_tool?(:openai, %{"type" => "function"}), do: true
  defp own_tool?(_provider, _tool), do: false

  defp allowed_tool?(%{"type" => type}) when is_binary(type), do: kind(type) in Gateway.Config.list("CULTIVAR_GATEWAY_TOOLS")
  defp allowed_tool?(_tool), do: false

  # web_search_20250305 and web_search are the same kind of tool.
  defp kind(type), do: String.replace(type, ~r/_\d{8}$/, "")

  defp describe(%{"type" => type}) when is_binary(type), do: inspect(kind(type))
  defp describe(tool), do: inspect(tool, limit: 5, printable_limit: 60)

  defp betas(:anthropic, headers) do
    asked = (headers["anthropic-beta"] || "") |> to_string() |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

    case asked -- Gateway.Config.list("CULTIVAR_GATEWAY_BETAS") do
      [] -> :ok
      extra -> refuse("the beta #{Enum.join(extra, ", ")}", "CULTIVAR_GATEWAY_BETAS")
    end
  end

  defp betas(_provider, _headers), do: :ok

  defp content(:anthropic, request) do
    blocks = blocks(request["system"]) ++ Enum.flat_map(messages(request), &blocks(&1["content"]))
    Enum.find_value(blocks, :ok, &block/1)
  end

  defp content(:openai, request) do
    parts = for %{"content" => parts} <- messages(request), is_list(parts), part <- parts, do: part
    Enum.find_value(parts, :ok, &part/1)
  end

  defp messages(request), do: for(%{} = message <- List.wrap(request["messages"]), do: message)

  # Content is a string or a list of blocks. A string cannot ask for anything.
  defp blocks(list) when is_list(list), do: list
  defp blocks(_text), do: []

  # nil when the block is fine, so that the search goes on to the next one.
  defp block(%{"type" => type} = block) when is_binary(type) do
    cond do
      not block?(type) -> refuse("a content block of type #{inspect(type)}")
      is_map(block["source"]) and block["source"]["type"] not in @sources -> refuse("#{type} content that the provider would load from an address")
      type == "tool_result" -> Enum.find_value(blocks(block["content"]), &block/1)
      true -> nil
    end
  end

  defp block(_other), do: refuse("a content block without a type")

  # With provider-run tools allowed, their calls and results come back in the history.
  defp block?(type) do
    type in @blocks or (Gateway.Config.list("CULTIVAR_GATEWAY_TOOLS") != [] and (type == "server_tool_use" or String.ends_with?(type, "_tool_result")))
  end

  defp part(%{"type" => "text"}), do: nil
  defp part(%{"type" => "image_url", "image_url" => %{"url" => "data:" <> _}}), do: nil
  defp part(%{"type" => "image_url"}), do: refuse("an image that the provider would load from an address")
  defp part(%{"type" => type}) when is_binary(type), do: refuse("a content part of type #{inspect(type)}")
  defp part(_other), do: refuse("a content part without a type")

  defp refuse(what, setting \\ nil) do
    how = if setting, do: " Only the owner can allow it, with #{setting} in the gateway's environment.", else: ""
    {:error, "the gateway does not forward #{what}: it could reach outside the sandbox.#{how}"}
  end
end

defmodule Gateway do
  @max_body 32 * 1_048_576

  def main do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)
    File.mkdir_p!(Gateway.Config.state())
    :persistent_term.put(:gateway_keys, Gateway.Config.keys())
    proxy()
    {:ok, _} = Gateway.Budget.start_link()
    listener = listen(Gateway.Config.listen())
    for provider <- Map.keys(:persistent_term.get(:gateway_keys)), do: log("#{provider} calls go to #{Gateway.Config.upstream(provider)}")
    log("listening on #{Gateway.Config.listen()}")
    accept(listener)
  end

  defp listen("unix:" <> path) do
    File.mkdir_p!(Path.dirname(path))
    File.rm(path)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :http_bin, active: false, ifaddr: {:local, path}])
    File.chmod!(path, 0o600)
    listener
  end

  defp listen("tcp:" <> port) do
    {:ok, listener} = :gen_tcp.listen(String.to_integer(port), [:binary, packet: :http_bin, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    listener
  end

  defp proxy do
    with url when url not in [nil, ""] <- System.get_env("HTTPS_PROXY") || System.get_env("https_proxy"),
         %URI{host: host, port: port} when is_binary(host) <- URI.parse(url) do
      :ok = :httpc.set_options(https_proxy: {{String.to_charlist(host), port}, []})
    end
  end

  defp accept(listener) do
    {:ok, socket} = :gen_tcp.accept(listener)

    pid =
      spawn(fn ->
        receive do
          :ready -> serve(socket)
        end
      end)

    :gen_tcp.controlling_process(socket, pid)
    send(pid, :ready)
    accept(listener)
  end

  defp serve(socket) do
    {status, payload} =
      try do
        with {:ok, {:http_request, method, {:abs_path, path}, _version}} <- :gen_tcp.recv(socket, 0, 30_000),
             {:ok, headers} <- headers(socket, %{}),
             {:ok, body} <- body(socket, headers) do
          handle(method, path, headers, body)
        else
          {:error, :too_large} -> {413, error("the request body is too large")}
          _ -> {400, error("could not read the request")}
        end
      catch
        kind, reason ->
          log("crashed handling a request: #{Exception.format(kind, reason, __STACKTRACE__)}")
          {500, error("the gateway failed to handle the request")}
      end

    payload = if is_binary(payload), do: payload, else: JSON.encode!(payload)
    :gen_tcp.send(socket, "HTTP/1.1 #{status} #{reason(status)}\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(payload)}\r\nconnection: close\r\n\r\n#{payload}")
    :gen_tcp.close(socket)
  end

  defp headers(socket, acc) do
    case :gen_tcp.recv(socket, 0, 30_000) do
      {:ok, {:http_header, _, name, _, value}} -> headers(socket, Map.put(acc, name |> to_string() |> String.downcase(), value))
      {:ok, :http_eoh} -> {:ok, acc}
      _ -> :error
    end
  end

  defp body(socket, headers) do
    length = String.to_integer(headers["content-length"] || "0")

    cond do
      length > @max_body -> {:error, :too_large}
      length == 0 -> {:ok, ""}
      true -> (:inet.setopts(socket, packet: :raw); :gen_tcp.recv(socket, length, 60_000))
    end
  end

  defp handle(:GET, "/budget", _headers, _body), do: {200, Gateway.Budget.report()}

  defp handle(:POST, "/v1/messages", headers, body), do: call(:anthropic, headers, body)
  defp handle(:POST, "/chat/completions", headers, body), do: call(:openai, headers, body)
  defp handle(:GET, "/v1/models/" <> model, headers, _body), do: model_info(headers, model)

  defp handle(_method, _path, _headers, _body) do
    {404, error("the gateway only serves POST /v1/messages, POST /chat/completions, GET /v1/models/MODEL and GET /budget")}
  end

  # What the Anthropic API says about one model: how much it can read and write.
  # The node uses it to decide when a conversation has grown too long. Only
  # those figures are handed on, it costs nothing, and it is not counted as a call.
  defp model_info(headers, model) do
    with :ok <- no_credentials(headers),
         {:ok, key} <- key(:anthropic),
         true <- model =~ ~r/^[A-Za-z0-9._:-]{1,100}$/ || {400, error("not a model id")},
         :ok <- allowed_model(model) do
      url = String.to_charlist(Gateway.Config.upstream(:anthropic) <> "/v1/models/" <> model)
      request = {url, [{~c"x-api-key", String.to_charlist(key)}, {~c"anthropic-version", ~c"2023-06-01"}]}

      case :httpc.request(:get, request, [timeout: 30_000, connect_timeout: 15_000] ++ tls(url), body_format: :binary) do
        {:ok, {{_, 200, _}, _headers, response}} ->
          case JSON.decode(response) do
            {:ok, %{} = info} -> {200, Map.take(info, ["id", "max_input_tokens", "max_tokens"])}
            _ -> {502, error("the model API did not answer with a description of the model")}
          end

        {:ok, {{_, status, _}, _headers, _response}} ->
          log("#{status} anthropic model info #{model}")
          {status, error("the model API answered #{status} when asked about #{model}")}

        {:error, reason} ->
          {502, error("the gateway could not reach the model API: #{inspect(reason, limit: 10)}")}
      end
    end
  end

  defp call(provider, headers, body) do
    with :ok <- no_credentials(headers),
         {:ok, key} <- key(provider),
         {:ok, request} <- decode(body),
         :ok <- not_streaming(request),
         :ok <- allowed_model(request["model"]),
         :ok <- policy(provider, headers, request),
         :ok <- reserve() do
      # What is sent is the request as it was read and checked here, encoded
      # again, never the node's own bytes: a body with a field given twice
      # could otherwise be read one way here and another way upstream.
      forward(provider, key, headers, JSON.encode!(request), request["model"])
    end
  end

  defp policy(provider, headers, request) do
    case Gateway.Policy.check(provider, headers, request) do
      :ok -> :ok
      {:error, message} -> {403, error(message)}
    end
  end

  defp key(provider) do
    case :persistent_term.get(:gateway_keys) do
      %{^provider => key} -> {:ok, key}
      _ -> {503, error("the gateway has no key for #{provider} calls")}
    end
  end

  # A streamed reply could not be counted against the budget here.
  defp not_streaming(%{"stream" => true}), do: {400, error("the gateway does not forward streamed replies")}
  defp not_streaming(_), do: :ok

  # The node has no business holding a key. If it sends one, something is wrong.
  defp no_credentials(headers) do
    if Map.has_key?(headers, "x-api-key") or Map.has_key?(headers, "authorization"),
      do: {400, error("the node must not send credentials; the gateway adds them")},
      else: :ok
  end

  defp decode(body) do
    case JSON.decode(body) do
      {:ok, %{} = request} -> {:ok, request}
      _ -> {400, error("the request body is not a JSON object")}
    end
  end

  defp allowed_model(model) do
    case Gateway.Config.models() do
      nil -> :ok
      allowed -> if model in allowed, do: :ok, else: {403, error("model #{inspect(model)} is not allowed by the gateway")}
    end
  end

  defp reserve do
    case Gateway.Budget.reserve() do
      :ok -> :ok
      {:error, message} -> {429, error(message)}
    end
  end

  defp forward(provider, key, headers, body, model) do
    url = String.to_charlist(Gateway.Config.upstream(provider) <> path(provider))

    case :httpc.request(:post, {url, credentials(provider, key, headers), ~c"application/json", body}, [timeout: 600_000, connect_timeout: 15_000] ++ tls(url), body_format: :binary) do
      {:ok, {{_, status, _}, _headers, response}} ->
        counts = with {:ok, %{"usage" => %{} = usage}} <- JSON.decode(response), do: counts(provider, usage), else: (_ -> %{})
        Gateway.Budget.record(counts |> Map.values() |> Enum.filter(&is_integer/1) |> Enum.sum())
        entry = Map.merge(%{"ts" => DateTime.utc_now() |> DateTime.to_iso8601(), "status" => status, "provider" => to_string(provider), "model" => model, "input_tokens" => nil, "output_tokens" => nil}, counts)
        File.write!(Path.join(Gateway.Config.state(), "usage.jsonl"), JSON.encode!(entry) <> "\n", [:append])
        log("#{status} #{provider} #{model} in=#{counts["input_tokens"]} cache_write=#{counts["cache_creation_input_tokens"]} cache_read=#{counts["cache_read_input_tokens"]} out=#{counts["output_tokens"]}")
        {status, response}

      {:error, reason} ->
        log("upstream request failed: #{inspect(reason, limit: 20)}")
        {502, error("the gateway could not reach the model API: #{inspect(reason, limit: 10)}")}
    end
  end

  defp path(:anthropic), do: "/v1/messages"
  defp path(:openai), do: "/chat/completions"

  defp credentials(:anthropic, key, headers) do
    [{~c"x-api-key", String.to_charlist(key)}] ++
      for name <- ["anthropic-version", "anthropic-beta"], value = headers[name], do: {String.to_charlist(name), String.to_charlist(value)}
  end

  defp credentials(:openai, key, _headers), do: [{~c"authorization", String.to_charlist("Bearer " <> key)}]

  # What a call used, under the same four names for both providers, so the log
  # reads the same and the budget adds them up the same way. In the usage log,
  # input_tokens means tokens that were not read from a cache.
  defp counts(:anthropic, usage), do: Map.take(usage, ~w(input_tokens output_tokens cache_creation_input_tokens cache_read_input_tokens))

  defp counts(:openai, usage) do
    details = usage["prompt_tokens_details"] || %{}
    cached = details["cached_tokens"] || details["prompt_cache_hit_tokens"] || usage["prompt_cache_hit_tokens"] || 0
    prompt = usage["prompt_tokens"]

    %{"input_tokens" => is_integer(prompt) && is_integer(cached) && prompt - cached || prompt, "output_tokens" => usage["completion_tokens"], "cache_read_input_tokens" => cached}
  end

  defp tls(~c"https" ++ _) do
    trust =
      case System.get_env("SSL_CERT_FILE") do
        file when file not in [nil, ""] -> [cacertfile: String.to_charlist(file)]
        _ -> [cacerts: :public_key.cacerts_get()]
      end

    [ssl: [verify: :verify_peer, depth: 4, customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]] ++ trust]
  end

  defp tls(_), do: []

  defp error(message), do: %{"type" => "error", "error" => %{"type" => "gateway_error", "message" => message}}

  defp reason(status) do
    %{200 => "OK", 400 => "Bad Request", 403 => "Forbidden", 404 => "Not Found", 413 => "Payload Too Large", 429 => "Too Many Requests", 500 => "Internal Server Error", 502 => "Bad Gateway"}[status] || "Status"
  end

  defp log(message), do: IO.puts("[gateway #{DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()}] #{message}")
end

Gateway.main()
