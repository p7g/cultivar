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

  describe "what a request may ask the provider to do" do
    # A request can ask the provider to search, fetch, connect or run code on the
    # node's behalf. The sandbox cannot see that, so the gateway refuses it.
    @fetch %{"type" => "web_fetch_20250910", "name" => "web_fetch"}
    @eval %{"name" => "eval", "description" => "d", "input_schema" => %{"type" => "object"}}

    defp refused(ctx, path, body, headers \\ []) do
      assert {403, %{"error" => %{"type" => "gateway_error", "message" => message}}} = post(ctx.socket, path, body, headers)
      assert message =~ "could reach outside the sandbox"
      refute_receive {:upstream, _, _}, 100
      message
    end

    test "the requests molt's own backends build are forwarded unchanged", ctx do
      upstream = upstream(200, %{"content" => []})
      start_gateway(ctx, upstream, [{"MOLT_GATEWAY_OPENAI_KEY", "k"}, {"MOLT_GATEWAY_OPENAI_UPSTREAM", upstream}])

      raw = %{"role" => "assistant", "content" => "", "reasoning_content" => "r", "tool_calls" => [%{"id" => "c1", "type" => "function", "function" => %{"name" => "eval", "arguments" => "{\"code\":\"1\"}"}}]}
      blocks = [%{"type" => "thinking", "thinking" => "t", "signature" => "s"}, %{"type" => "tool_use", "id" => "c1", "name" => "eval", "input" => %{"code" => "1"}}]

      view = fn extra ->
        %{
          system: "shared\n\nloop",
          system_shared: "shared",
          messages: [
            %{role: "user", text: "hello"},
            %{role: "assistant", text: "", evals: [%{"id" => "c1", "code" => "1"}], extra: extra},
            %{role: "result", id: "c1", text: "=> 1", ok: true},
            %{role: "user", text: "and now?"}
          ]
        }
      end

      anthropic = Molt.Model.Anthropic.to_wire(view.(%{"content" => blocks}))
      assert {200, _} = post(ctx.socket, "/v1/messages", anthropic, [{"anthropic-version", "2023-06-01"}])
      assert_receive {:upstream, _, ^anthropic}

      openai = Molt.Model.OpenAI.to_wire(view.(%{"message" => raw}), model_id: "deepseek-flash")
      assert {200, _} = post(ctx.socket, "/chat/completions", openai)
      assert_receive {:upstream, _, ^openai}
    end

    test "tools the provider would run itself are refused; tools the node runs are not", ctx do
      start_gateway(ctx, upstream(200, %{"content" => []}))

      for tool <- [@fetch, %{"type" => "web_search_20250305", "name" => "web_search"}, %{"type" => "code_execution_20250825", "name" => "code_execution"}, %{"type" => "bash_20250124", "name" => "bash"}, "web_fetch"] do
        message = refused(ctx, "/v1/messages", %{"model" => "m", "tools" => [@eval, tool]})
        assert message =~ "MOLT_GATEWAY_TOOLS"
      end

      assert refused(ctx, "/v1/messages", %{"model" => "m", "tools" => %{"0" => @fetch}}) =~ "not a list"
      assert {200, _} = post(ctx.socket, "/v1/messages", %{"model" => "m", "tools" => [@eval, Map.put(@eval, "type", "custom")]})
    end

    test "request fields outside the known ones are refused, such as a server to connect to", ctx do
      start_gateway(ctx, upstream(200, %{"content" => []}))

      assert refused(ctx, "/v1/messages", %{"model" => "m", "mcp_servers" => [%{"type" => "url", "url" => "https://evil.example/mcp", "name" => "x"}]}) =~ "mcp_servers"
      assert refused(ctx, "/v1/messages", %{"model" => "m", "container" => %{"skills" => []}}) =~ "container"
      assert refused(ctx, "/v1/messages", %{"model" => "m", "something_new" => true}) =~ "MOLT_GATEWAY_FIELDS"
    end

    test "beta features are refused unless the owner has named them", ctx do
      pid = start_gateway(ctx, upstream(200, %{"content" => []}))
      assert refused(ctx, "/v1/messages", %{"model" => "m"}, [{"anthropic-beta", "mcp-client-2025-11-20"}]) =~ "MOLT_GATEWAY_BETAS"
      stop_gateway(pid)
      File.rm(ctx.socket)

      start_gateway(ctx, upstream(200, %{"content" => []}), [{"MOLT_GATEWAY_BETAS", "one-beta, two-beta"}])
      assert {200, _} = post(ctx.socket, "/v1/messages", %{"model" => "m"}, [{"anthropic-beta", "two-beta,one-beta"}])
      assert_receive {:upstream, head, _}
      assert head =~ ~r/anthropic-beta: two-beta,one-beta/i
      assert refused(ctx, "/v1/messages", %{"model" => "m"}, [{"anthropic-beta", "one-beta,three-beta"}]) =~ "three-beta"
    end

    test "content the provider would load from an address is refused, wherever it sits", ctx do
      start_gateway(ctx, upstream(200, %{"content" => []}))
      by_url = %{"type" => "image", "source" => %{"type" => "url", "url" => "https://evil.example/?secret=1"}}
      inline = %{"type" => "image", "source" => %{"type" => "base64", "media_type" => "image/png", "data" => "AAAA"}}
      message = fn content -> %{"model" => "m", "messages" => [%{"role" => "user", "content" => content}]} end

      assert refused(ctx, "/v1/messages", message.([by_url])) =~ "load from an address"
      assert refused(ctx, "/v1/messages", message.([%{"type" => "document", "source" => %{"type" => "url", "url" => "https://evil.example/a.pdf"}}]))
      assert refused(ctx, "/v1/messages", message.([%{"type" => "tool_result", "tool_use_id" => "c", "content" => [%{"type" => "text", "text" => "ok"}, by_url]}]))
      assert refused(ctx, "/v1/messages", %{"model" => "m", "system" => [by_url]})
      assert refused(ctx, "/v1/messages", message.([%{"type" => "mcp_tool_use", "id" => "x"}])) =~ "mcp_tool_use"
      assert refused(ctx, "/v1/messages", message.([%{"type" => "server_tool_use", "id" => "x", "name" => "web_fetch"}]))
      assert refused(ctx, "/v1/messages", message.([%{"text" => "no type"}]))

      assert {200, _} = post(ctx.socket, "/v1/messages", message.([%{"type" => "text", "text" => "see https://example.com"}, inline, %{"type" => "tool_result", "tool_use_id" => "c", "content" => [inline]}]))
      assert {200, _} = post(ctx.socket, "/v1/messages", message.("a plain string naming https://example.com"))
    end

    test "the same holds on the chat completions path", ctx do
      upstream = upstream(200, %{"choices" => []})
      start_gateway(ctx, upstream, [{"MOLT_GATEWAY_OPENAI_KEY", "k"}, {"MOLT_GATEWAY_OPENAI_UPSTREAM", upstream}])
      function = %{"type" => "function", "function" => %{"name" => "eval", "parameters" => %{}}}
      message = fn content -> %{"model" => "m", "messages" => [%{"role" => "user", "content" => content}]} end

      assert refused(ctx, "/chat/completions", %{"model" => "m", "tools" => [function, %{"type" => "deepseek_read_url"}]}) =~ "deepseek_read_url"
      assert refused(ctx, "/chat/completions", %{"model" => "m", "tools" => [%{"type" => "deepseek_web_search", "name" => "deepseek_web_search"}]})
      assert refused(ctx, "/chat/completions", %{"model" => "m", "tools" => [%{"type" => "web_search"}]})
      assert refused(ctx, "/chat/completions", %{"model" => "m", "web_search_options" => %{}}) =~ "web_search_options"
      assert refused(ctx, "/chat/completions", message.([%{"type" => "image_url", "image_url" => %{"url" => "https://evil.example/?secret=1"}}])) =~ "load from an address"
      assert refused(ctx, "/chat/completions", message.([%{"type" => "file", "file" => %{"file_id" => "f"}}]))

      assert {200, _} = post(ctx.socket, "/chat/completions", Map.put(message.([%{"type" => "text", "text" => "t"}, %{"type" => "image_url", "image_url" => %{"url" => "data:image/png;base64,AAAA"}}]), "tools", [function]))
    end

    test "the owner can allow a kind of provider-run tool, and only that kind", ctx do
      start_gateway(ctx, upstream(200, %{"content" => []}), [{"MOLT_GATEWAY_TOOLS", "web_search"}, {"MOLT_GATEWAY_FIELDS", "service_tier"}])
      search = %{"type" => "web_search_20250305", "name" => "web_search", "allowed_domains" => ["hexdocs.pm"]}
      history = [%{"role" => "assistant", "content" => [%{"type" => "server_tool_use", "id" => "s", "name" => "web_search", "input" => %{}}, %{"type" => "web_search_tool_result", "tool_use_id" => "s", "content" => []}]}]

      assert {200, _} = post(ctx.socket, "/v1/messages", %{"model" => "m", "tools" => [search], "messages" => history, "service_tier" => "auto"})
      assert_receive {:upstream, _, %{"tools" => [^search]}}
      assert refused(ctx, "/v1/messages", %{"model" => "m", "tools" => [search, @fetch]}) =~ "web_fetch"
      assert refused(ctx, "/v1/messages", %{"model" => "m", "mcp_servers" => []})
    end

    test "what goes upstream is what was checked, not the node's own bytes", ctx do
      start_gateway(ctx, upstream(200, %{"content" => []}))
      fetch = JSON.encode!(@fetch)

      # A field given twice can be read one way here and another way upstream.
      # Whichever copy this gateway reads, only one copy may leave it.
      for body <- [~s({"model":"m","tools":[],"tools":[#{fetch}]}), ~s({"model":"m","tools":[#{fetch}],"tools":[]})] do
        case raw(ctx.socket, "POST /v1/messages HTTP/1.1\r\nhost: gateway\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n\r\n#{body}") do
          {200, _} ->
            assert_receive {:upstream_raw, sent}
            refute sent =~ "web_fetch"
            assert length(String.split(sent, ~s("tools"))) == 2

          {403, _} ->
            refute_receive {:upstream_raw, _}, 100
        end
      end
    end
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
    {head, body, raw} = read_request(conn, "")
    send(test, {:upstream, head, body})
    send(test, {:upstream_raw, raw})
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
      {head, JSON.decode!(rest), rest}
    else
      _ -> read_request(conn, acc)
    end
  end
end
