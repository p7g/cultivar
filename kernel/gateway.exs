# The gateway. Kernel file: the promoter refuses changes to it.
#
# A separate OS process that sits between the node and the outside world. It
# holds the API key so the node never does, adds the key to model calls, and
# enforces a budget the node cannot raise. It runs outside the sandbox; the
# node reaches it through a socket file and can reach nothing else.
#
# Run:  elixir kernel/gateway.exs        (kernel/run.sh does this for you)
#
# Environment (read by the gateway only; none of it is passed to the node):
#   MOLT_STATE                     state directory, outside the checkout   (default ~/.molt)
#   ANTHROPIC_API_KEY              the key, or put it in $MOLT_STATE/anthropic_key
#   MOLT_GATEWAY_LISTEN            unix:<path> or tcp:<port> on localhost  (default unix:$MOLT_STATE/run/gateway.sock)
#   MOLT_GATEWAY_UPSTREAM          where calls are sent                    (default https://api.anthropic.com)
#   MOLT_GATEWAY_CALLS_PER_HOUR    model calls allowed per clock hour      (default 200)
#   MOLT_GATEWAY_TOKENS_PER_DAY    input+output tokens allowed per UTC day (default: no limit)
#   MOLT_GATEWAY_MODELS            comma-separated model ids allowed       (default: any)
#   HTTPS_PROXY, SSL_CERT_FILE     honoured for the upstream connection
#
# Endpoints:
#   POST /v1/messages   forwarded upstream with the key added
#   GET  /budget        what has been used and what is allowed
#
# State, in $MOLT_STATE: budget.json (counters, so limits survive a restart)
# and usage.jsonl (one line per call).

defmodule Gateway.Config do
  def state, do: Path.expand(System.get_env("MOLT_STATE") || "~/.molt")
  def upstream, do: System.get_env("MOLT_GATEWAY_UPSTREAM") || "https://api.anthropic.com"
  def calls_per_hour, do: int("MOLT_GATEWAY_CALLS_PER_HOUR") || 200
  def tokens_per_day, do: int("MOLT_GATEWAY_TOKENS_PER_DAY")
  def listen, do: System.get_env("MOLT_GATEWAY_LISTEN") || "unix:" <> Path.join(state(), "run/gateway.sock")

  def models do
    case System.get_env("MOLT_GATEWAY_MODELS") do
      empty when empty in [nil, ""] -> nil
      list -> String.split(list, ",", trim: true)
    end
  end

  def key do
    with nil <- present(System.get_env("ANTHROPIC_API_KEY")),
         nil <- present(read(Path.join(state(), "anthropic_key"))) do
      IO.puts(:stderr, "gateway: no API key. Set ANTHROPIC_API_KEY or put the key in #{Path.join(state(), "anthropic_key")}.")
      System.halt(1)
    end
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

defmodule Gateway do
  @max_body 32 * 1_048_576

  def main do
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)
    File.mkdir_p!(Gateway.Config.state())
    :persistent_term.put(:gateway_key, Gateway.Config.key())
    proxy()
    {:ok, _} = Gateway.Budget.start_link()
    listener = listen(Gateway.Config.listen())
    log("listening on #{Gateway.Config.listen()}, forwarding to #{Gateway.Config.upstream()}")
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

  defp handle(:POST, "/v1/messages", headers, body) do
    with :ok <- no_credentials(headers),
         {:ok, request} <- decode(body),
         :ok <- allowed_model(request["model"]),
         :ok <- reserve() do
      forward(headers, body, request["model"])
    end
  end

  defp handle(_method, _path, _headers, _body), do: {404, error("the gateway only serves POST /v1/messages and GET /budget")}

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

  defp forward(headers, body, model) do
    url = String.to_charlist(Gateway.Config.upstream() <> "/v1/messages")

    sent =
      [{~c"x-api-key", String.to_charlist(:persistent_term.get(:gateway_key))}] ++
        for name <- ["anthropic-version", "anthropic-beta"], value = headers[name], do: {String.to_charlist(name), String.to_charlist(value)}

    case :httpc.request(:post, {url, sent, ~c"application/json", body}, [timeout: 600_000, connect_timeout: 15_000] ++ tls(url), body_format: :binary) do
      {:ok, {{_, status, _}, _headers, response}} ->
        usage = with {:ok, %{"usage" => %{} = usage}} <- JSON.decode(response), do: usage, else: (_ -> %{})
        tokens = usage |> Map.take(~w(input_tokens output_tokens cache_creation_input_tokens cache_read_input_tokens)) |> Map.values() |> Enum.filter(&is_integer/1) |> Enum.sum()
        Gateway.Budget.record(tokens)
        # With prompt caching, input_tokens counts only what was not cached, so the cache fields are logged too.
        counts = Map.take(usage, ~w(input_tokens output_tokens cache_creation_input_tokens cache_read_input_tokens))
        entry = Map.merge(%{"ts" => DateTime.utc_now() |> DateTime.to_iso8601(), "status" => status, "model" => model, "input_tokens" => nil, "output_tokens" => nil}, counts)
        File.write!(Path.join(Gateway.Config.state(), "usage.jsonl"), JSON.encode!(entry) <> "\n", [:append])
        log("#{status} #{model} in=#{usage["input_tokens"]} cache_write=#{usage["cache_creation_input_tokens"]} cache_read=#{usage["cache_read_input_tokens"]} out=#{usage["output_tokens"]}")
        {status, response}

      {:error, reason} ->
        log("upstream request failed: #{inspect(reason, limit: 20)}")
        {502, error("the gateway could not reach the model API: #{inspect(reason, limit: 10)}")}
    end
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
