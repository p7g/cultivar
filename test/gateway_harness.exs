defmodule Cultivar.GatewayHarness do
  @moduledoc """
  Runs the real gateway (`kernel/gateway.exs`) as its own OS process, in front of a stand-in for the model API.
  Shared by `Cultivar.GatewayTest` (tagged `:kernel`, left out of a promotion) and `Cultivar.GatewayContractTest` (always run).
  Loaded by test_helper.exs; call these from inside a test, since they use `on_exit` and send to `self()`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @key "sk-test-key-held-by-the-gateway"

  def key, do: @key

  @doc "A fresh state directory holding the Anthropic key. Returns what a test's context needs."
  def state do
    state = Path.join(System.tmp_dir!(), "cultivar-gateway-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(state)
    File.write!(Path.join(state, "anthropic_key"), @key <> "\n")
    on_exit(fn -> File.rm_rf!(state) end)
    {:ok, state: state, socket: Path.join(state, "run/gateway.sock")}
  end


  def env(ctx, upstream, extra) do
    [{"CULTIVAR_STATE", ctx.state}, {"CULTIVAR_GATEWAY_UPSTREAM", upstream}, {"ANTHROPIC_API_KEY", nil}, {"CULTIVAR_GATEWAY_OPENAI_KEY", nil}, {"CULTIVAR_GATEWAY_OPENAI_UPSTREAM", nil}, {"HTTPS_PROXY", nil}, {"https_proxy", nil}] ++ extra
  end

  def start_gateway(ctx, upstream, extra \\ []) do
    log = Path.join(ctx.state, "gateway.log")
    port = Port.open({:spawn_executable, System.find_executable("sh")}, [:binary, :exit_status, args: ["-c", "exec elixir kernel/gateway.exs >> #{log} 2>&1"], env: for({k, v} <- env(ctx, upstream, extra), do: {String.to_charlist(k), if(v, do: String.to_charlist(v), else: false)})])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-9", Integer.to_string(pid)], stderr_to_stdout: true) end)
    wait_for(fn -> File.exists?(ctx.socket) and match?({:ok, _}, connect(ctx.socket)) end)
    pid
  end

  def stop_gateway(pid) do
    System.cmd("kill", ["-9", Integer.to_string(pid)], stderr_to_stdout: true)
    wait_for(fn -> match?({_, 1}, System.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true)) end)
  end

  defp wait_for(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> ExUnit.Assertions.flunk("gave up waiting")
      true -> (Process.sleep(50); wait_for(fun, tries - 1))
    end
  end

  defp connect(socket) do
    with {:ok, conn} <- :gen_tcp.connect({:local, socket}, 0, [:binary, packet: :raw, active: false]) do
      :gen_tcp.close(conn)
      {:ok, :reachable}
    end
  end

  def post(socket, path, body, headers \\ []) do
    json = JSON.encode!(body)
    extra = Enum.map_join(headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)
    raw(socket, "POST #{path} HTTP/1.1\r\nhost: gateway\r\ncontent-type: application/json\r\n#{extra}content-length: #{byte_size(json)}\r\n\r\n#{json}")
  end

  def get(socket, path), do: raw(socket, "GET #{path} HTTP/1.1\r\nhost: gateway\r\n\r\n")

  def raw(socket, request) do
    {:ok, conn} = :gen_tcp.connect({:local, socket}, 0, [:binary, packet: :raw, active: false])
    :ok = :gen_tcp.send(conn, request)
    response = read_all(conn, "")
    [head, body] = String.split(response, "\r\n\r\n", parts: 2)
    [_, status] = Regex.run(~r/^HTTP\/1\.1 (\d+)/, head)
    {String.to_integer(status), JSON.decode!(body)}
  end

  defp read_all(conn, acc) do
    case :gen_tcp.recv(conn, 0, 10_000) do
      {:ok, data} -> read_all(conn, acc <> data)
      {:error, :closed} -> acc
    end
  end

  # A stand-in for the model API that answers every request the same way and reports what it saw.
  def upstream(status, reply) do
    {:ok, listener} = T.loopback_listen([:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    test = self()
    spawn_link(fn -> upstream_loop(listener, test, status, JSON.encode!(reply)) end)
    "http://127.0.0.1:#{port}"
  end

  defp upstream_loop(listener, test, status, payload) do
    upstream_loop(listener, test, fn _body -> {status, payload} end)
  end

  # Model calls (they declare tools) get `model_reply`; the judge's calls (they do not) get `judge_reply`. Both are reported.
  def upstream_with_judge(model_reply, judge_reply) do
    {:ok, listener} = T.loopback_listen([:binary, packet: :raw, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    test = self()
    answer = fn body -> {200, JSON.encode!(if(is_map(body) and Map.has_key?(body, "tools"), do: model_reply, else: judge_reply))} end
    spawn_link(fn -> upstream_loop(listener, test, answer) end)
    "http://127.0.0.1:#{port}"
  end

  defp upstream_loop(listener, test, answer) when is_function(answer) do
    {:ok, conn} = :gen_tcp.accept(listener)
    {head, body, raw} = read_request(conn, "")
    send(test, {:upstream, head, body})
    send(test, {:upstream_raw, raw})
    {status, payload} = answer.(body)
    :gen_tcp.send(conn, "HTTP/1.1 #{status} X\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(payload)}\r\nconnection: close\r\n\r\n#{payload}")
    :gen_tcp.close(conn)
    upstream_loop(listener, test, answer)
  end

  @doc "Waits until `file` holds at least `n` lines, and returns them decoded."
  def jsonl(file, n \\ 1) do
    wait_for(fn -> File.exists?(file) and length(File.read!(file) |> String.split("\n", trim: true)) >= n end)
    file |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
  end

  defp read_request(conn, acc) do
    {:ok, data} = :gen_tcp.recv(conn, 0, 5_000)
    acc = acc <> data

    with [head, rest] <- String.split(acc, "\r\n\r\n", parts: 2),
         false <- String.starts_with?(head, "GET ") and {head, nil, ""},
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(rest) >= String.to_integer(length) do
      {head, JSON.decode!(rest), rest}
    else
      {_head, nil, ""} = get -> get
      _ -> read_request(conn, acc)
    end
  end
end
