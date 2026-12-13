defmodule Molt.Model.AnthropicTest do
  use ExUnit.Case
  alias Molt.Model.Anthropic

  @view %{
    system: "sys",
    messages: [
      %{role: "user", text: "a"},
      %{role: "user", text: "b"},
      %{role: "assistant", text: "thinking aloud", evals: [%{"id" => "t1", "code" => "1 + 1", "timeout_s" => 30}], extra: %{}},
      %{role: "result", id: "t1", ok: true, text: "=> 2"},
      %{role: "user", text: "arrived mid-turn"},
      %{role: "assistant", text: "", evals: [], extra: %{"content" => [%{"type" => "thinking", "thinking" => "..", "signature" => "s"}, %{"type" => "text", "text" => "done"}]}}
    ]
  }

  test "the request has the model, the system prompt and the single eval tool" do
    wire = Anthropic.to_wire(@view)
    assert wire["model"] == Molt.Config.get(:model_id)
    assert wire["system"] == "sys"
    assert [%{"name" => "eval", "input_schema" => %{"required" => ["code"]}}] = wire["tools"]
    assert is_integer(wire["max_tokens"])
  end

  test "turns alternate, with consecutive messages merged and tool results first" do
    assert [
             %{"role" => "user", "content" => [%{"type" => "text", "text" => "a"}, %{"type" => "text", "text" => "b"}]},
             %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "thinking aloud"}, %{"type" => "tool_use", "id" => "t1", "name" => "eval", "input" => %{"code" => "1 + 1", "timeout_s" => 30}}]},
             %{"role" => "user", "content" => [%{"type" => "tool_result", "tool_use_id" => "t1", "content" => "=> 2", "is_error" => false}, %{"type" => "text", "text" => "arrived mid-turn"}]},
             %{"role" => "assistant", "content" => [%{"type" => "thinking", "signature" => "s"}, %{"type" => "text", "text" => "done"}]}
           ] = Anthropic.to_wire(@view)["messages"]
  end

  test "empty text never reaches the API" do
    view = %{system: "s", messages: [%{role: "user", text: " "}, %{role: "assistant", text: "", evals: [], extra: %{}}, %{role: "result", id: "x", ok: false, text: ""}]}
    json = JSON.encode!(Anthropic.to_wire(view))
    refute json =~ ~s("text":"")
    refute json =~ ~s("content":"")
  end

  test "a response becomes a reply, keeping the raw blocks" do
    content = [
      %{"type" => "text", "text" => "let me check"},
      %{"type" => "tool_use", "id" => "toolu_1", "name" => "eval", "input" => %{"code" => "1", "timeout_s" => 300}},
      %{"type" => "tool_use", "id" => "toolu_2", "name" => "eval", "input" => %{"code" => "2"}}
    ]

    reply = Anthropic.from_wire(%{"content" => content, "stop_reason" => "tool_use", "usage" => %{"input_tokens" => 5}})
    assert reply.text == "let me check"
    assert reply.evals == [%{"id" => "toolu_1", "code" => "1", "timeout_s" => 300}, %{"id" => "toolu_2", "code" => "2"}]
    assert reply.extra == %{"content" => content, "stop_reason" => "tool_use", "usage" => %{"input_tokens" => 5}}
  end

  describe "over HTTP" do
    # A one-request stand-in for the API (and for the gateway that will sit in front of it).
    defp serve(status, body) do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listener)
      test = self()

      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        send(test, {:request, read_request(socket, "")})
        payload = JSON.encode!(body)
        :gen_tcp.send(socket, "HTTP/1.1 #{status} X\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(payload)}\r\nconnection: close\r\n\r\n#{payload}")
        :gen_tcp.close(socket)
      end)

      "http://127.0.0.1:#{port}"
    end

    defp read_request(socket, acc) do
      {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
      acc = acc <> data

      with [head, rest] <- String.split(acc, "\r\n\r\n", parts: 2),
           [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
           true <- byte_size(rest) >= String.to_integer(length) do
        {head, JSON.decode!(rest)}
      else
        _ -> read_request(socket, acc)
      end
    end

    defp with_api(base, key, fun) do
      T.with_env(:api_base, base, fn -> T.with_env(:api_key, key, fun) end)
    end

    test "posts the request with the key and version headers and parses the reply" do
      base = serve(200, %{"content" => [%{"type" => "text", "text" => "hello"}], "stop_reason" => "end_turn", "usage" => %{}})

      with_api(base, "test-key", fn ->
        assert {:ok, %{text: "hello", evals: []}} = Anthropic.complete(%{system: "s", messages: [%{role: "user", text: "hi"}]})
      end)

      assert_receive {:request, {head, body}}
      assert head =~ "POST /v1/messages"
      assert head =~ ~r/x-api-key: test-key/i
      assert head =~ ~r/anthropic-version: 2023-06-01/i
      assert head =~ ~r/content-type: application\/json/i
      assert %{"messages" => [%{"role" => "user"}], "tools" => [_], "system" => "s"} = body
    end

    test "sends no key header when no key is set, as it will behind the gateway" do
      base = serve(200, %{"content" => [%{"type" => "text", "text" => "ok"}]})
      with_api(base, nil, fn -> assert :ok = Anthropic.ping() end)
      assert_receive {:request, {head, body}}
      refute head =~ ~r/x-api-key/i
      refute Map.has_key?(body, "tools")
    end

    test "an error status is returned, not raised" do
      base = serve(400, %{"type" => "error", "error" => %{"message" => "bad"}})

      with_api(base, "k", fn ->
        assert {:error, {:http, 400, body}} = Anthropic.complete(%{system: "s", messages: [%{role: "user", text: "hi"}]})
        assert body =~ "bad"
      end)
    end

    test "an unreachable server is returned as an error" do
      with_api("http://127.0.0.1:1", "k", fn ->
        assert {:error, {:request_failed, _}} = Anthropic.complete(%{system: "s", messages: [%{role: "user", text: "hi"}]})
      end)
    end
  
    test "talks to the gateway over a socket file and never sends a key, even if it has one" do
      path = Path.join(System.tmp_dir!(), "molt-gw-#{System.pid()}-#{System.unique_integer([:positive])}.sock")
      {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ifaddr: {:local, path}])
      test = self()

      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        send(test, {:request, read_request(socket, "")})
        payload = JSON.encode!(%{"content" => [%{"type" => "text", "text" => "via the gateway"}]})
        :gen_tcp.send(socket, "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(payload)}\r\nconnection: close\r\n\r\n#{payload}")
        :gen_tcp.close(socket)
      end)

      T.with_env(:api_socket, path, fn ->
        with_api("http://127.0.0.1:1", "a-key-that-must-not-leave", fn ->
          assert {:ok, %{text: "via the gateway"}} = Anthropic.complete(%{system: "s", messages: [%{role: "user", text: "hi"}]})
        end)
      end)

      assert_receive {:request, {head, %{"messages" => [_]}}}
      assert head =~ "POST /v1/messages"
      assert head =~ ~r/anthropic-version: 2023-06-01/i
      refute head =~ ~r/x-api-key/i
      refute head =~ "a-key-that-must-not-leave"
      File.rm(path)
    end
  end
end
