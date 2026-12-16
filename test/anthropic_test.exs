defmodule Cultivar.Model.AnthropicTest do
  use ExUnit.Case
  alias Cultivar.Model.Anthropic

  @view %{
    system: "sys",
    messages: [
      %{role: "user", text: "a"},
      %{role: "user", text: "b"},
      %{role: "assistant", text: "thinking aloud", evals: [%{"id" => "t1", "code" => "1 + 1", "timeout_s" => 30}], extra: %{}},
      %{role: "result", id: "t1", ok: true, text: "=> 2"},
      %{role: "user", text: "arrived mid-turn"},
      %{
        role: "assistant",
        text: "",
        evals: [],
        extra: %{"system_sha" => Anthropic.system_sha("sys"), "tools_sha" => Anthropic.tools_sha(), "content" => [%{"type" => "thinking", "thinking" => "..", "signature" => "s"}, %{"type" => "text", "text" => "done"}]}
      }
    ]
  }

  test "the request has the model, the system prompt and the single eval tool" do
    wire = Anthropic.to_wire(@view)
    assert wire["model"] == Cultivar.Config.get(:model_id)
    assert [%{"type" => "text", "text" => "sys"}] = wire["system"]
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

  describe "prompt caching" do
    defp breakpoints(wire) do
      length(Regex.scan(~r/"cache_control":\{"type":"ephemeral"\}/, JSON.encode!(wire)))
    end

    test "the shared system prompt and the last message carry breakpoints, the loop block does not" do
      view = %{@view | system: "shared part\n\nloop part"} |> Map.put(:system_shared, "shared part")
      wire = Anthropic.to_wire(view)

      assert [
               %{"text" => "shared part", "cache_control" => %{"type" => "ephemeral"}},
               %{"text" => "loop part"} = specific
             ] = wire["system"]

      refute Map.has_key?(specific, "cache_control")
      refute Enum.any?(wire["tools"], &Map.has_key?(&1, "cache_control"))
      assert breakpoints(wire) == 2
    end

    test "two loops with different loop blocks send an identical cached prefix" do
      a = Anthropic.to_wire(%{system: "shared\n\n# This loop\n- log: a", system_shared: "shared", messages: [%{role: "user", text: "hi"}]})
      b = Anthropic.to_wire(%{system: "shared\n\n# This loop\n- log: b", system_shared: "shared", messages: [%{role: "user", text: "yo"}]})
      assert a["tools"] == b["tools"]
      assert hd(a["system"]) == hd(b["system"])
      assert a["system"] != b["system"]
    end

    test "without a shared part the whole prompt is one cached block" do
      assert [%{"text" => "all", "cache_control" => _}] = Anthropic.to_wire(%{system: "all", messages: [%{role: "user", text: "hi"}]})["system"]
    end

    test "a shared part that is not a prefix of the system prompt falls back to one block" do
      wire = Anthropic.to_wire(%{system: "abc", system_shared: "zzz", messages: [%{role: "user", text: "hi"}]})
      assert [%{"text" => "abc", "cache_control" => _}] = wire["system"]
    end

    test "the breakpoint is on the last block of the last message, and only there" do
      messages = Anthropic.to_wire(Map.put(@view, :messages, Enum.take(@view.messages, 4)))["messages"]
      last = List.last(messages)
      assert %{"type" => "tool_result", "tool_use_id" => "t1", "cache_control" => %{"type" => "ephemeral"}} = List.last(last["content"])
      assert messages |> Enum.drop(-1) |> breakpoints() == 0
      assert breakpoints(messages) == 1
    end

    test "a trailing thinking block is skipped, since it cannot carry a breakpoint" do
      content = [%{"type" => "text", "text" => "t"}, %{"type" => "thinking", "thinking" => "..", "signature" => "s"}]
      extra = %{"content" => content, "system_sha" => Anthropic.system_sha("s"), "tools_sha" => Anthropic.tools_sha()}
      view = %{system: "s", messages: [%{role: "user", text: "q"}, %{role: "assistant", text: "", evals: [], extra: extra}]}
      assert [_, %{"content" => [%{"text" => "t", "cache_control" => _}, %{"type" => "thinking"} = thinking]}] = Anthropic.to_wire(view)["messages"]
      refute Map.has_key?(thinking, "cache_control")
    end

    test "breakpoints never end up in the stored raw blocks" do
      content = [%{"type" => "text", "text" => "t"}]
      view = %{system: "s", messages: [%{role: "assistant", text: "", evals: [], extra: %{"content" => content}}]}
      assert [%{"content" => [%{"cache_control" => _}]}] = Anthropic.to_wire(view)["messages"]
      assert content == [%{"type" => "text", "text" => "t"}]
    end

    test "the live context supplies a shared part that leaves out the loop section" do
      {shared, specific} = Cultivar.Context.system_parts("some-log", [])
      view = Cultivar.Context.build("some-log", [])
      assert view.system_shared == shared
      assert view.system == shared <> "\n\n" <> specific
      assert specific =~ "# This loop"
      refute shared =~ "# This loop"
      assert Cultivar.Context.system("other", []) =~ shared
      assert elem(Cultivar.Context.system_parts("other", []), 0) == shared

      [shared_block, loop_block] = Anthropic.to_wire(view)["system"]
      assert shared_block["text"] == shared
      assert loop_block["text"] == specific
    end
  end

  describe "reasoning blocks and a changing system prompt or tools" do
    # The API rejects a request that carries a reasoning block made under a different system
    # prompt, and this system's prompt changes when a promotion edits priv/prompt.md. The first
    # promotion that changed the prompt broke its own conversation.
    @thinking %{"type" => "thinking", "thinking" => "..", "signature" => "sig"}
    @redacted %{"type" => "redacted_thinking", "data" => "opaque"}
    @use %{"type" => "tool_use", "id" => "t1", "name" => "eval", "input" => %{"code" => "1"}}

    defp reply_under(system, content, tools \\ nil) do
      extra = %{"content" => content, "system_sha" => system && Anthropic.system_sha(system), "tools_sha" => Anthropic.tools_sha(tools || Anthropic.to_wire(%{system: "", messages: []})["tools"])}
      %{role: "assistant", text: "", evals: [], extra: extra}
    end
    defp assistant_blocks(view), do: Enum.find(Anthropic.to_wire(view)["messages"], &(&1["role"] == "assistant"))["content"] |> Enum.map(&Map.delete(&1, "cache_control"))

    test "are sent back unchanged while the system prompt is the one they were made under" do
      view = %{system: "prompt v1", messages: [%{role: "user", text: "q"}, reply_under("prompt v1", [@thinking, @redacted, @use])]}
      assert assistant_blocks(view) == [@thinking, @redacted, @use]
    end

    test "are left out once the tools have changed, and the rest of the reply is kept" do
      other_tools = [%{"name" => "eval", "description" => "an earlier definition", "input_schema" => %{"type" => "object"}}]
      view = %{system: "prompt v1", messages: [%{role: "user", text: "q"}, reply_under("prompt v1", [@thinking, @use], other_tools)]}
      assert assistant_blocks(view) == [@use]
    end

    test "are left out when the reply recorded no tools, as replies from before tools were recorded did not" do
      reply = reply_under("prompt v1", [@thinking, @use]) |> update_in([:extra], &Map.delete(&1, "tools_sha"))
      assert assistant_blocks(%{system: "prompt v1", messages: [%{role: "user", text: "q"}, reply]}) == [@use]
    end

    test "are left out once the system prompt has changed, and the rest of the reply is kept" do
      view = %{system: "prompt v2", messages: [%{role: "user", text: "q"}, reply_under("prompt v1", [@thinking, @redacted, @use])]}
      assert assistant_blocks(view) == [@use]
    end

    test "are left out of replies stored before the prompt was being recorded" do
      view = %{system: "prompt v1", messages: [%{role: "user", text: "q"}, reply_under(nil, [@thinking, @use])]}
      assert assistant_blocks(view) == [@use]
    end

    test "a reply that was nothing but reasoning becomes a placeholder, never an empty turn" do
      view = %{system: "prompt v2", messages: [%{role: "user", text: "q"}, reply_under("prompt v1", [@thinking])]}
      assert assistant_blocks(view) == [%{"type" => "text", "text" => "(empty)"}]
    end

    test "only the stale replies lose theirs" do
      messages = [%{role: "user", text: "q"}, reply_under("old", [@thinking, @use]), %{role: "result", id: "t1", ok: true, text: "1"}, reply_under("new", [@thinking, %{"type" => "text", "text" => "done"}])]
      assert [_, %{"content" => [%{"type" => "tool_use"}]}, _, %{"content" => [%{"type" => "thinking"}, %{"type" => "text"}]}] = Anthropic.to_wire(%{system: "new", messages: messages})["messages"]
    end
  end

  describe "over HTTP" do
    # A one-request stand-in for the API (and for the gateway that will sit in front of it).
    defp serve(status, body) do
      {:ok, listener} = T.loopback_listen([:binary, packet: :raw, active: false, reuseaddr: true])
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
      assert %{"messages" => [%{"role" => "user"}], "tools" => [_], "system" => [%{"text" => "s"}]} = body
    end

    test "sends no key header when no key is set" do
      base = serve(200, %{"content" => [%{"type" => "text", "text" => "ok"}]})
      with_api(base, nil, fn -> assert {:ok, %{text: "ok"}} = Anthropic.complete(%{system: "s", messages: [%{role: "user", text: "hi"}]}) end)
      assert_receive {:request, {head, _body}}
      refute head =~ ~r/x-api-key/i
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
  
    # Answers each request in turn with the next {status, body}, and reports what it saw.
    defp serve_in_turn(replies) do
      {:ok, listener} = T.loopback_listen([:binary, packet: :raw, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      test = self()

      spawn_link(fn ->
        for {status, body} <- replies do
          {:ok, socket} = :gen_tcp.accept(listener, 5_000)
          send(test, {:request, read_request(socket, "")})
          payload = JSON.encode!(body)
          :gen_tcp.send(socket, "HTTP/1.1 #{status} X\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(payload)}\r\nconnection: close\r\n\r\n#{payload}")
          :gen_tcp.close(socket)
        end
      end)

      "http://127.0.0.1:#{port}"
    end

    test "a reply records the system prompt and tools it was made under" do
      base = serve(200, %{"content" => [%{"type" => "text", "text" => "hello"}]})

      with_api(base, "k", fn ->
        assert {:ok, %{extra: %{"system_sha" => sha, "tools_sha" => tools_sha}}} = Anthropic.complete(%{system: "the prompt", messages: [%{role: "user", text: "hi"}]})
        assert sha == Anthropic.system_sha("the prompt")
        assert tools_sha == Anthropic.tools_sha()
      end)
    end

    test "if the API still says a reasoning block belongs to another conversation, it retries once without any" do
      refusal = %{"type" => "error", "error" => %{"message" => "messages.1.content.0: Invalid `signature` in `thinking` block. The block is bound to a different conversation."}}
      base = serve_in_turn([{400, refusal}, {200, %{"content" => [%{"type" => "text", "text" => "recovered"}]}}])
      blocks = [%{"type" => "thinking", "thinking" => "..", "signature" => "sig"}, %{"type" => "text", "text" => "earlier"}]
      view = %{system: "p", messages: [%{role: "user", text: "q"}, %{role: "assistant", text: "", evals: [], extra: %{"content" => blocks, "system_sha" => Anthropic.system_sha("p"), "tools_sha" => Anthropic.tools_sha()}}, %{role: "user", text: "next"}]}

      with_api(base, "k", fn -> assert {:ok, %{text: "recovered"}} = Anthropic.complete(view) end)

      assert_receive {:request, {_, %{"messages" => [_, %{"content" => [%{"type" => "thinking"}, _]}, _]}}}
      assert_receive {:request, {_, %{"messages" => [_, %{"content" => [%{"type" => "text", "text" => "earlier"}]}, _]}}}
    end

    test "any other refusal is returned as it is, with no retry" do
      base = serve_in_turn([{400, %{"type" => "error", "error" => %{"message" => "something else about thinking"}}}])
      with_api(base, "k", fn -> assert {:error, {:http, 400, _}} = Anthropic.complete(%{system: "p", messages: [%{role: "user", text: "q"}]}) end)
      assert_receive {:request, _}
      refute_receive {:request, _}, 200
    end

    test "an overloaded or failing API (500, 502, 503, 529) is retried, and the fourth failure is returned" do
      err = %{"type" => "error", "error" => %{"message" => "overloaded"}}
      ok = %{"content" => [%{"type" => "text", "text" => "back"}]}
      view = %{system: "p", messages: [%{role: "user", text: "q"}]}

      base = serve_in_turn([{529, err}, {503, err}, {200, ok}])
      with_api(base, "k", fn -> assert {:ok, %{text: "back"}} = Anthropic.complete(view) end)
      for _ <- 1..3, do: assert_receive({:request, _})
      refute_receive {:request, _}, 100

      base = serve_in_turn([{500, err}, {502, err}, {529, err}, {529, err}])
      with_api(base, "k", fn -> assert {:error, {:http, 529, _}} = Anthropic.complete(view) end)
      for _ <- 1..4, do: assert_receive({:request, _})
    end

    test "talks to the gateway over a socket file and never sends a key, even if it has one" do
      path = Path.join(System.tmp_dir!(), "cultivar-gw-#{System.pid()}-#{System.unique_integer([:positive])}.sock")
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
