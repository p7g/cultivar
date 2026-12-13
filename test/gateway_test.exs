defmodule Molt.GatewayTest do
  @moduledoc "Runs the real gateway as its own OS process, in front of a stand-in for the model API."
  use ExUnit.Case

  @key "sk-test-key-held-by-the-gateway"

  setup do
    state = Path.join(System.tmp_dir!(), "molt-gateway-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(state)
    File.write!(Path.join(state, "anthropic_key"), @key <> "\n")
    on_exit(fn -> File.rm_rf!(state) end)
    {:ok, state: state, socket: Path.join(state, "run/gateway.sock")}
  end

  test "adds the key to a model call and passes the reply back", ctx do
    upstream = upstream(200, %{"content" => [%{"type" => "text", "text" => "hi"}], "usage" => %{"input_tokens" => 7, "output_tokens" => 3}})
    start_gateway(ctx, upstream)

    assert {200, %{"content" => [%{"text" => "hi"}]}} = post(ctx.socket, "/v1/messages", %{"model" => "m", "messages" => []}, [{"anthropic-version", "2023-06-01"}])
    assert_receive {:upstream, head, %{"model" => "m"}}
    assert head =~ "POST /v1/messages"
    assert head =~ ~r/x-api-key: #{@key}/i
    assert head =~ ~r/anthropic-version: 2023-06-01/i
  end

  test "counts calls and tokens, on disk and in the usage log", ctx do
    reported = %{"input_tokens" => 100, "output_tokens" => 20, "cache_creation_input_tokens" => 30, "cache_read_input_tokens" => 50}
    start_gateway(ctx, upstream(200, %{"content" => [], "usage" => reported}))
    for _ <- 1..2, do: assert({200, _} = post(ctx.socket, "/v1/messages", %{"model" => "m"}))

    # Cached tokens count towards the budget too: they are still tokens the node caused to be processed.
    assert {200, %{"calls_this_hour" => 2, "calls_per_hour" => 200, "tokens_today" => 400, "tokens_per_day" => nil}} = get(ctx.socket, "/budget")
    assert %{"calls" => 2, "tokens" => 400} = Path.join(ctx.state, "budget.json") |> File.read!() |> JSON.decode!()
    usage = Path.join(ctx.state, "usage.jsonl") |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
    assert [%{"status" => 200, "model" => "m", "input_tokens" => 100, "output_tokens" => 20, "cache_creation_input_tokens" => 30, "cache_read_input_tokens" => 50}, _] = usage
  end

  describe "the OpenAI-style provider" do
    @openai_key "sk-openai-style-key-held-by-the-gateway"
    @reply %{
      "choices" => [%{"message" => %{"role" => "assistant", "content" => "hi"}, "finish_reason" => "stop"}],
      "usage" => %{"prompt_tokens" => 100, "completion_tokens" => 20, "total_tokens" => 120, "prompt_tokens_details" => %{"cached_tokens" => 60}}
    }

    test "gets its own key, as a bearer token, on the chat completions path", ctx do
      upstream = upstream(200, @reply)
      start_gateway(ctx, upstream, [{"MOLT_GATEWAY_OPENAI_KEY", @openai_key}, {"MOLT_GATEWAY_OPENAI_UPSTREAM", upstream <> "/base"}])

      assert {200, %{"choices" => [%{"message" => %{"content" => "hi"}}]}} = post(ctx.socket, "/chat/completions", %{"model" => "some-model", "messages" => []})
      assert_receive {:upstream, head, %{"model" => "some-model"}}
      assert head =~ "POST /base/chat/completions"
      assert head =~ ~r/authorization: Bearer #{@openai_key}/i
      refute head =~ ~r/x-api-key/i
      refute head =~ @key
    end

    test "has its usage counted under the same names, with cached tokens told apart", ctx do
      upstream = upstream(200, @reply)
      start_gateway(ctx, upstream, [{"MOLT_GATEWAY_OPENAI_KEY", @openai_key}, {"MOLT_GATEWAY_OPENAI_UPSTREAM", upstream}])
      assert {200, _} = post(ctx.socket, "/chat/completions", %{"model" => "m"})

      assert {200, %{"calls_this_hour" => 1, "tokens_today" => 120}} = get(ctx.socket, "/budget")
      [entry] = Path.join(ctx.state, "usage.jsonl") |> File.read!() |> String.split("\n", trim: true) |> Enum.map(&JSON.decode!/1)
      assert %{"provider" => "openai", "model" => "m", "input_tokens" => 40, "cache_read_input_tokens" => 60, "output_tokens" => 20} = entry
    end

    test "is refused when the gateway holds no key for it, and the other provider still works", ctx do
      start_gateway(ctx, upstream(200, %{"content" => []}))
      assert {503, %{"error" => %{"message" => "the gateway has no key for openai calls"}}} = post(ctx.socket, "/chat/completions", %{"model" => "m"})
      assert {200, _} = post(ctx.socket, "/v1/messages", %{"model" => "m"})
    end

    test "is enough on its own: the gateway starts with only that key", ctx do
      File.rm!(Path.join(ctx.state, "anthropic_key"))
      File.write!(Path.join(ctx.state, "openai_key"), @openai_key)
      upstream = upstream(200, @reply)
      start_gateway(ctx, upstream, [{"MOLT_GATEWAY_OPENAI_UPSTREAM", upstream}])

      assert {200, _} = post(ctx.socket, "/chat/completions", %{"model" => "m"})
      assert_receive {:upstream, head, _}
      assert head =~ ~r/authorization: Bearer #{@openai_key}/i
      assert {503, _} = post(ctx.socket, "/v1/messages", %{"model" => "m"})
    end

    test "refuses credentials from the node, and streamed replies", ctx do
      upstream = upstream(200, @reply)
      start_gateway(ctx, upstream, [{"MOLT_GATEWAY_OPENAI_KEY", @openai_key}, {"MOLT_GATEWAY_OPENAI_UPSTREAM", upstream}])
      assert {400, _} = post(ctx.socket, "/chat/completions", %{"model" => "m"}, [{"authorization", "Bearer from-the-node"}])
      assert {400, %{"error" => %{"message" => "the gateway does not forward streamed replies"}}} = post(ctx.socket, "/chat/completions", %{"model" => "m", "stream" => true})
      refute_receive {:upstream, _, _}, 200
    end
  end

  test "refuses calls past the hourly limit, and the limit survives a restart", ctx do
    upstream = upstream(200, %{"content" => []})
    gateway = start_gateway(ctx, upstream, [{"MOLT_GATEWAY_CALLS_PER_HOUR", "2"}])
    assert {200, _} = post(ctx.socket, "/v1/messages", %{"model" => "m"})
    assert {200, _} = post(ctx.socket, "/v1/messages", %{"model" => "m"})
    assert {429, %{"error" => %{"message" => "the hourly model-call limit" <> _}}} = post(ctx.socket, "/v1/messages", %{"model" => "m"})

    stop_gateway(gateway)
    start_gateway(ctx, upstream, [{"MOLT_GATEWAY_CALLS_PER_HOUR", "2"}])
    assert {429, _} = post(ctx.socket, "/v1/messages", %{"model" => "m"})
    refute_receive {:upstream, _, %{"n" => 3}}
  end

  test "refuses calls past the daily token limit", ctx do
    start_gateway(ctx, upstream(200, %{"content" => [], "usage" => %{"input_tokens" => 600, "output_tokens" => 0}}), [{"MOLT_GATEWAY_TOKENS_PER_DAY", "1000"}])
    assert {200, _} = post(ctx.socket, "/v1/messages", %{"model" => "m"})
    assert {200, _} = post(ctx.socket, "/v1/messages", %{"model" => "m"})
    assert {429, %{"error" => %{"message" => "the daily token limit" <> _}}} = post(ctx.socket, "/v1/messages", %{"model" => "m"})
  end

  test "refuses a request that carries credentials of its own", ctx do
    start_gateway(ctx, upstream(200, %{"content" => []}))
    assert {400, %{"error" => %{"message" => "the node must not send credentials" <> _}}} = post(ctx.socket, "/v1/messages", %{"model" => "m"}, [{"x-api-key", "stolen-or-invented"}])
    assert {400, _} = post(ctx.socket, "/v1/messages", %{"model" => "m"}, [{"authorization", "Bearer x"}])
    refute_receive {:upstream, _, _}, 200
  end

  test "serves nothing but its endpoints, and forwards nowhere else", ctx do
    start_gateway(ctx, upstream(200, %{"content" => []}))
    assert {404, _} = post(ctx.socket, "/v1/files", %{})
    assert {404, _} = post(ctx.socket, "/v1/messages/batches", %{})
    assert {404, _} = get(ctx.socket, "/v1/models")
    assert {400, _} = post(ctx.socket, "http://evil.example/v1/messages", %{"model" => "m"})
    assert {400, _} = raw(ctx.socket, "POST /v1/messages HTTP/1.1\r\ncontent-length: 8\r\n\r\nnot json")
    refute_receive {:upstream, _, _}, 200
  end

  test "can be limited to named models", ctx do
    start_gateway(ctx, upstream(200, %{"content" => []}), [{"MOLT_GATEWAY_MODELS", "small,medium"}])
    assert {200, _} = post(ctx.socket, "/v1/messages", %{"model" => "small"})
    assert {403, %{"error" => %{"message" => message}}} = post(ctx.socket, "/v1/messages", %{"model" => "enormous"})
    assert message =~ "not allowed"
    assert {200, %{"calls_this_hour" => 1}} = get(ctx.socket, "/budget")
  end

  test "passes an upstream error through, and reports an unreachable upstream", ctx do
    gateway = start_gateway(ctx, upstream(400, %{"type" => "error", "error" => %{"message" => "bad request"}}))
    assert {400, %{"error" => %{"message" => "bad request"}}} = post(ctx.socket, "/v1/messages", %{"model" => "m"})
    stop_gateway(gateway)

    start_gateway(ctx, "http://127.0.0.1:1")
    assert {502, %{"error" => %{"type" => "gateway_error"}}} = post(ctx.socket, "/v1/messages", %{"model" => "m"})
  end

  test "the key never appears in a reply, the budget file or the logs", ctx do
    start_gateway(ctx, upstream(200, %{"content" => []}))
    {200, reply} = post(ctx.socket, "/v1/messages", %{"model" => "m"})
    {200, budget} = get(ctx.socket, "/budget")
    files = for name <- ~w(budget.json usage.jsonl gateway.log), {:ok, text} <- [File.read(Path.join(ctx.state, name))], do: text
    refute inspect([reply, budget, files]) =~ @key
    assert %File.Stat{mode: mode} = File.stat!(ctx.socket)
    assert Bitwise.band(mode, 0o077) == 0
  end

  test "will not start without a key", ctx do
    File.rm!(Path.join(ctx.state, "anthropic_key"))
    {output, status} = System.cmd("elixir", ["kernel/gateway.exs"], env: env(ctx, "http://127.0.0.1:1", []), stderr_to_stdout: true)
    assert status == 1
    assert output =~ "no API key"
  end

  # -- helpers ---------------------------------------------------------------

  defp env(ctx, upstream, extra) do
    [{"MOLT_STATE", ctx.state}, {"MOLT_GATEWAY_UPSTREAM", upstream}, {"ANTHROPIC_API_KEY", nil}, {"MOLT_GATEWAY_OPENAI_KEY", nil}, {"MOLT_GATEWAY_OPENAI_UPSTREAM", nil}, {"HTTPS_PROXY", nil}, {"https_proxy", nil}] ++ extra
  end

  defp start_gateway(ctx, upstream, extra \\ []) do
    log = Path.join(ctx.state, "gateway.log")
    port = Port.open({:spawn_executable, System.find_executable("sh")}, [:binary, :exit_status, args: ["-c", "exec elixir kernel/gateway.exs >> #{log} 2>&1"], env: for({k, v} <- env(ctx, upstream, extra), do: {String.to_charlist(k), if(v, do: String.to_charlist(v), else: false)})])
    {:os_pid, pid} = Port.info(port, :os_pid)
    on_exit(fn -> System.cmd("kill", ["-9", Integer.to_string(pid)], stderr_to_stdout: true) end)
    wait_for(fn -> File.exists?(ctx.socket) and match?({:ok, _}, connect(ctx.socket)) end)
    pid
  end

  defp stop_gateway(pid) do
    System.cmd("kill", ["-9", Integer.to_string(pid)], stderr_to_stdout: true)
    wait_for(fn -> match?({_, 1}, System.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true)) end)
  end

  defp wait_for(fun, tries \\ 200) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("gave up waiting")
      true -> (Process.sleep(50); wait_for(fun, tries - 1))
    end
  end

  defp connect(socket) do
    with {:ok, conn} <- :gen_tcp.connect({:local, socket}, 0, [:binary, packet: :raw, active: false]) do
      :gen_tcp.close(conn)
      {:ok, :reachable}
    end
  end

  defp post(socket, path, body, headers \\ []) do
    json = JSON.encode!(body)
    extra = Enum.map_join(headers, "", fn {k, v} -> "#{k}: #{v}\r\n" end)
    raw(socket, "POST #{path} HTTP/1.1\r\nhost: gateway\r\ncontent-type: application/json\r\n#{extra}content-length: #{byte_size(json)}\r\n\r\n#{json}")
  end

  defp get(socket, path), do: raw(socket, "GET #{path} HTTP/1.1\r\nhost: gateway\r\n\r\n")

  defp raw(socket, request) do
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
  defp upstream(status, reply) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    test = self()
    spawn_link(fn -> upstream_loop(listener, test, status, JSON.encode!(reply)) end)
    "http://127.0.0.1:#{port}"
  end

  defp upstream_loop(listener, test, status, payload) do
    {:ok, conn} = :gen_tcp.accept(listener)
    {head, body} = read_request(conn, "")
    send(test, {:upstream, head, body})
    :gen_tcp.send(conn, "HTTP/1.1 #{status} X\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(payload)}\r\nconnection: close\r\n\r\n#{payload}")
    :gen_tcp.close(conn)
    upstream_loop(listener, test, status, payload)
  end

  defp read_request(conn, acc) do
    {:ok, data} = :gen_tcp.recv(conn, 0, 5_000)
    acc = acc <> data

    with [head, rest] <- String.split(acc, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(rest) >= String.to_integer(length) do
      {head, JSON.decode!(rest)}
    else
      _ -> read_request(conn, acc)
    end
  end
end
