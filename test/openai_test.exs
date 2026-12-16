defmodule Cultivar.Model.OpenAITest do
  use ExUnit.Case
  alias Cultivar.Model.OpenAI

  # A reply as DeepSeek sends it, with reasoning and two tool calls.
  @raw %{
    "role" => "assistant",
    "content" => "",
    "reasoning_content" => "I should compute it.",
    "tool_calls" => [
      %{"index" => 0, "id" => "call_00_a", "type" => "function", "function" => %{"name" => "eval", "arguments" => ~s({"code": "6 * 7"})}},
      %{"index" => 1, "id" => "call_01_b", "type" => "function", "function" => %{"name" => "eval", "arguments" => ~s({"code": "1", "timeout_s": 9})}}
    ]
  }

  @response %{
    "choices" => [%{"finish_reason" => "tool_calls", "message" => @raw}],
    "usage" => %{"prompt_tokens" => 311, "completion_tokens" => 58, "total_tokens" => 369, "prompt_tokens_details" => %{"cached_tokens" => 0}, "completion_tokens_details" => %{"reasoning_tokens" => 18}}
  }

  defp reply_for(message, finish \\ "stop"), do: elem(OpenAI.from_wire(%{"choices" => [%{"finish_reason" => finish, "message" => message}]}), 1)

  defp assistant_view(reply), do: %{role: "assistant", text: reply.text, evals: reply.evals, extra: reply.extra}

  describe "the request" do
    test "has the model, the system prompt first, and the single eval tool, and nothing else" do
      wire = OpenAI.to_wire(%{system: "sys", messages: [%{role: "user", text: "hi"}]})
      assert Map.keys(wire) |> Enum.sort() == ["messages", "model", "tools"]
      assert wire["model"] == Cultivar.Config.get(:model_id)
      assert [%{"role" => "system", "content" => "sys"}, %{"role" => "user", "content" => "hi"}] = wire["messages"]

      assert [%{"type" => "function", "function" => %{"name" => "eval", "description" => _, "parameters" => %{"type" => "object", "required" => ["code"], "properties" => %{"code" => _, "timeout_s" => _}}}}] = wire["tools"]
    end

    test "a model id can be given for one call without touching the settings" do
      configured = Cultivar.Config.get(:model_id)
      assert OpenAI.to_wire(%{system: "s", messages: []}, model_id: "for-this-call-only")["model"] == "for-this-call-only"
      assert Cultivar.Config.get(:model_id) == configured
    end

    test "empty text never reaches the API" do
      view = %{system: "s", messages: [%{role: "user", text: " "}, %{role: "assistant", text: "", evals: [], extra: %{}}, %{role: "result", id: "x", ok: false, text: ""}]}
      assert [_, %{"content" => "(empty)"}, %{"content" => "(empty)"}] = OpenAI.to_wire(view)["messages"]
    end

    test "a reply made by this API goes back exactly as it arrived, reasoning included" do
      reply = reply_for(@raw, "tool_calls")

      view = %{
        system: "s",
        messages: [
          %{role: "user", text: "q"},
          assistant_view(reply),
          %{role: "result", id: "call_00_a", ok: true, text: "=> 42"},
          %{role: "result", id: "call_01_b", ok: true, text: "=> 1"}
        ]
      }

      assert [_, _, assistant, %{"role" => "tool", "tool_call_id" => "call_00_a", "content" => "=> 42"}, %{"role" => "tool", "tool_call_id" => "call_01_b"}] = OpenAI.to_wire(view)["messages"]
      assert assistant == @raw
    end

    test "the raw message survives being stored in the log and read back" do
      reply = reply_for(@raw, "tool_calls")
      assert reply.extra |> JSON.encode!() |> JSON.decode!() |> Map.fetch!("message") == @raw
    end

    test "a reply from elsewhere is rebuilt from text and evals" do
      view = %{
        system: "s",
        messages: [
          %{role: "user", text: "q"},
          %{role: "assistant", text: "checking", evals: [%{"id" => "t1", "code" => "1 + 1", "timeout_s" => 30}], extra: %{"content" => [%{"type" => "text", "text" => "x"}]}},
          %{role: "result", id: "t1", ok: true, text: "=> 2"}
        ]
      }

      assert [_, _, assistant, %{"role" => "tool", "tool_call_id" => "t1"}] = OpenAI.to_wire(view)["messages"]
      assert %{"role" => "assistant", "content" => "checking", "tool_calls" => [%{"id" => "t1", "type" => "function", "function" => %{"name" => "eval", "arguments" => arguments}}]} = assistant
      assert JSON.decode!(arguments) == %{"code" => "1 + 1", "timeout_s" => 30}
    end

    test "tool results come directly after the call, and a message that arrived meanwhile comes after them" do
      view = %{
        system: "s",
        messages: [
          %{role: "user", text: "q"},
          assistant_view(reply_for(@raw, "tool_calls")),
          %{role: "user", text: "arrived mid-turn"},
          %{role: "result", id: "call_01_b", ok: true, text: "second"},
          %{role: "result", id: "call_00_a", ok: true, text: "first"}
        ]
      }

      assert [
               %{"role" => "system"},
               %{"role" => "user", "content" => "q"},
               %{"role" => "assistant"},
               %{"role" => "tool", "tool_call_id" => "call_00_a", "content" => "first"},
               %{"role" => "tool", "tool_call_id" => "call_01_b", "content" => "second"},
               %{"role" => "user", "content" => "arrived mid-turn"}
             ] = OpenAI.to_wire(view)["messages"]
    end

    test "a call with no result gets a placeholder, and a result with no call is left out" do
      view = %{
        system: "s",
        messages: [
          %{role: "result", id: "orphan", ok: true, text: "stray"},
          %{role: "user", text: "q"},
          assistant_view(reply_for(@raw, "tool_calls")),
          %{role: "result", id: "call_00_a", ok: true, text: "first"}
        ]
      }

      messages = OpenAI.to_wire(view)["messages"]
      assert [%{"role" => "system"}, %{"role" => "user"}, %{"role" => "assistant"}, %{"tool_call_id" => "call_00_a"}, %{"tool_call_id" => "call_01_b", "content" => "(no result)"}] = messages
    end

    test "every tool call is answered by exactly one tool message" do
      view = %{system: "s", messages: [%{role: "user", text: "q"}, assistant_view(reply_for(@raw)), %{role: "result", id: "call_00_a", ok: true, text: "a"}, %{role: "result", id: "call_00_a", ok: true, text: "again"}]}
      assert OpenAI.to_wire(view)["messages"] |> Enum.count(&(&1["role"] == "tool")) == 2
    end
  end

  describe "the response" do
    test "becomes a reply, keeping the raw message" do
      assert {:ok, reply} = OpenAI.from_wire(@response)
      assert reply.text == ""
      assert reply.evals == [%{"id" => "call_00_a", "code" => "6 * 7"}, %{"id" => "call_01_b", "code" => "1", "timeout_s" => 9}]
      assert reply.extra == %{"message" => @raw, "finish_reason" => "tool_calls", "usage" => @response["usage"]}
    end

    test "content may be empty, null or missing, and tool calls may be absent" do
      for message <- [%{"role" => "assistant", "content" => ""}, %{"role" => "assistant", "content" => nil}, %{"role" => "assistant"}] do
        assert %{text: "", evals: []} = reply_for(message)
      end

      assert %{text: "done", evals: []} = reply_for(%{"role" => "assistant", "content" => "done", "tool_calls" => nil})
    end

    test "arguments that are not valid JSON become an eval that fails, so the model is told" do
      call = %{"id" => "call_x", "type" => "function", "function" => %{"name" => "eval", "arguments" => ~s({"code": "6 *)}}
      assert %{evals: [%{"id" => "call_x", "code" => code}]} = reply_for(%{"role" => "assistant", "content" => "", "tool_calls" => [call]}, "length")
      assert {:error, _} = Code.string_to_quoted(code) |> then(fn {:ok, ast} -> (try do Code.eval_quoted(ast); :ok rescue e -> {:error, Exception.message(e)} end); other -> other end)
      assert code =~ "not valid JSON"
    end

    test "arguments that are JSON but not an object with a code string, and unknown tools, fail the same way" do
      calls = [
        %{"id" => "a", "function" => %{"name" => "eval", "arguments" => "[1]"}},
        %{"id" => "b", "function" => %{"name" => "eval", "arguments" => ~s({"code": 5})}},
        %{"id" => "c", "function" => %{"name" => "eval", "arguments" => "{}"}},
        %{"id" => "d", "function" => %{"name" => "shell", "arguments" => ~s({"cmd": "ls"})}}
      ]

      assert %{evals: evals} = reply_for(%{"role" => "assistant", "tool_calls" => calls})
      assert Enum.map(evals, & &1["id"]) == ["a", "b", "c", "d"]
      assert Enum.all?(evals, &(&1["code"] =~ "raise"))
      for %{"code" => code} <- evals, do: assert({:ok, _} = Code.string_to_quoted(code))
    end

    test "a failing eval's text cannot break out of its string" do
      call = %{"id" => "q", "function" => %{"name" => "eval", "arguments" => ~S|{"code": "#{System.halt()}" "|}}
      %{evals: [%{"code" => code}]} = reply_for(%{"role" => "assistant", "tool_calls" => [call]})
      assert_raise RuntimeError, ~r/not valid JSON/, fn -> Code.eval_string(code) end
    end

    test "an answer without choices is an error, not a crash" do
      assert {:error, {:bad_response, _}} = OpenAI.from_wire(%{"error" => %{"message" => "nope"}})
      assert {:error, {:bad_response, _}} = OpenAI.from_wire(%{"choices" => []})
    end
  end

  test "the backend is selected with \"openai\"" do
    T.with_env(:backend, "openai", fn -> assert Cultivar.Model.backend() == Cultivar.Model.OpenAI end)
  end

  test "settings: the key comes from CULTIVAR_API_KEY and the base depends on the backend" do
    assert Cultivar.Config.get(:openai_api_key) == System.get_env("CULTIVAR_API_KEY")
    T.with_env(:backend, "openai", fn -> if System.get_env("CULTIVAR_API_BASE") == nil, do: assert(Cultivar.Config.get(:api_base) == "https://api.openai.com/v1") end)
  end

  describe "over HTTP" do
    defp serve(status, body) do
      {:ok, listener} = T.loopback_listen([:binary, packet: :raw, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      test = self()

      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        send(test, {:request, read_request(socket, "")})
        respond(socket, status, body)
      end)

      "http://127.0.0.1:#{port}"
    end

    # Serves one connection per `{status, body}`, in order, and reports each request.
    defp serve_each(turns) do
      {:ok, listener} = T.loopback_listen([:binary, packet: :raw, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      test = self()

      spawn_link(fn ->
        for {status, body} <- turns do
          {:ok, socket} = :gen_tcp.accept(listener, 10_000)
          send(test, {:request, read_request(socket, "")})
          respond(socket, status, body)
        end

        :gen_tcp.close(listener)
      end)

      "http://127.0.0.1:" <> Integer.to_string(port)
    end

    defp respond(socket, status, body) do
      payload = if is_binary(body), do: body, else: JSON.encode!(body)
      :gen_tcp.send(socket, "HTTP/1.1 #{status} X\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(payload)}\r\nconnection: close\r\n\r\n#{payload}")
      :gen_tcp.close(socket)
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

    defp direct(base, key, fun), do: T.with_env(:api_base, base, fn -> T.with_env(:openai_api_key, key, fun) end)
    @view %{system: "s", messages: [%{role: "user", text: "hi"}]}

    test "posts to <api_base>/chat/completions with a bearer key and parses the reply" do
      base = serve(200, @response)

      direct(base <> "/v1", "test-key", fn ->
        assert {:ok, %{text: "", evals: [%{"code" => "6 * 7"}, _]}} = OpenAI.complete(@view)
      end)

      assert_receive {:request, {head, body}}
      assert head =~ "POST /v1/chat/completions"
      assert head =~ ~r/authorization: Bearer test-key/i
      refute head =~ ~r/x-api-key|anthropic/i
      assert %{"messages" => [_, _], "tools" => [_], "model" => _} = body
      refute Map.has_key?(body, "max_tokens")
      refute Map.has_key?(body, "stream")
    end

    test "sends no authorization header when no key is set" do
      base = serve(200, @response)
      direct(base, nil, fn -> assert {:ok, _} = OpenAI.complete(@view) end)
      assert_receive {:request, {head, _}}
      refute head =~ ~r/authorization/i
    end

    test "uses the model id it is given" do
      base = serve(200, @response)
      direct(base, "k", fn -> assert {:ok, _} = OpenAI.complete(@view, model_id: "deepseek-flash") end)
      assert_receive {:request, {_, %{"model" => "deepseek-flash"}}}
    end

    test "an error status is returned, not raised" do
      base = serve(400, %{"error" => %{"message" => "The reasoning_content in the thinking mode must be passed back to the API"}})

      direct(base, "k", fn ->
        assert {:error, {:http, 400, body}} = OpenAI.complete(@view)
        assert body =~ "reasoning_content"
      end)
    end

    test "a 429 is retried like a 500, 502 or 503" do
      base = serve_each([{429, %{"error" => %{"message" => "rate limited"}}}, {200, @response}])

      direct(base, "k", fn -> assert {:ok, %{evals: [_, _]}} = OpenAI.complete(@view) end)

      assert_receive {:request, _}, 10_000
      assert_receive {:request, _}, 10_000
      refute_receive {:request, _}, 100
    end

    test "the pause before a retry grows with the attempt and comes from the :retry_base_ms setting" do
      T.with_env(:retry_base_ms, 7, fn -> assert Enum.map(1..3, &Cultivar.Model.retry_pause/1) == [7, 28, 63] end)
      # Unset (the suite sets it to a few milliseconds), the pauses are 2 s, 8 s and 18 s.
      T.with_env(:retry_base_ms, nil, fn ->
        Application.delete_env(:cultivar, :retry_base_ms)
        assert Enum.map(1..3, &Cultivar.Model.retry_pause/1) == [2_000, 8_000, 18_000]
      end)
    end

    test "a status that is not retried is returned after one attempt" do
      base = serve_each([{400, %{"error" => %{"message" => "bad request"}}}])
      direct(base, "k", fn -> assert {:error, {:http, 400, _}} = OpenAI.complete(@view) end)
      assert_receive {:request, _}
      # A retry would come after the pause of `retry_base_ms` (5 ms in the suite); 200 ms is far more than that.
      refute_receive {:request, _}, 200
    end

    test "a body that is not JSON is an error, not a crash" do
      base = serve(200, "<html>oops</html>")
      direct(base, "k", fn -> assert {:error, {:bad_response, _}} = OpenAI.complete(@view) end)
    end

    test "an unreachable server is returned as an error" do
      direct("http://127.0.0.1:1", "k", fn -> assert {:error, {:request_failed, _}} = OpenAI.complete(@view) end)
    end

    test "talks to the gateway over a socket file and never sends a key, even if it has one" do
      path = Path.join(System.tmp_dir!(), "cultivar-gw-oa-#{System.pid()}-#{System.unique_integer([:positive])}.sock")
      {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ifaddr: {:local, path}])
      test = self()

      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        send(test, {:request, read_request(socket, "")})
        respond(socket, 200, %{"choices" => [%{"message" => %{"role" => "assistant", "content" => "via the gateway"}}]})
      end)

      T.with_env(:api_socket, path, fn ->
        direct("http://127.0.0.1:1", "a-key-that-must-not-leave", fn ->
          assert {:ok, %{text: "via the gateway"}} = OpenAI.complete(@view)
        end)
      end)

      assert_receive {:request, {head, %{"messages" => [_, _]}}}
      assert head =~ "POST /chat/completions"
      refute head =~ ~r/authorization|x-api-key/i
      refute head =~ "a-key-that-must-not-leave"
      File.rm(path)
    end
  end

  test "says which messages of the request are the owner's, and leaves no mark in the body" do
    view = %{system: "sys", messages: [%{role: "user", text: "a", owner: true}, %{role: "user", text: "from a webhook"}, %{role: "user", text: "b", owner: true}]}

    {body, owner} = OpenAI.wire(view, model_id: "d")
    assert owner == [[1, 0], [3, 0]]
    assert ["sys", "a", "from a webhook", "b"] = Enum.map(body["messages"], & &1["content"])
    refute JSON.encode!(body) =~ "__owner"
  end
end
