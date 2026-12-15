defmodule Cultivar.RouterTest do
  use ExUnit.Case

  test "an explicit log wins; otherwise the source and its natural key decide" do
    assert Cultivar.Router.route(%{"log" => "x", "source" => "slack", "key" => "k"}) == "x"
    assert Cultivar.Router.route(%{"source" => "slack", "key" => "T1:C2:1699.5"}) == "slack:T1:C2:1699.5"
    assert Cultivar.Router.route(%{"source" => "console"}) == "console"
  end

  test "a delivery is appended once however often it is retried" do
    key = Cultivar.Event.new_id()
    attrs = %{"source" => "hook", "key" => key, "type" => "note", "id" => "delivery-9", "body" => %{"n" => 1}}
    assert {:ok, %{"log" => log, "id" => "delivery-9"}} = Cultivar.Router.deliver(attrs)
    assert {:duplicate, _} = Cultivar.Router.deliver(attrs)
    assert length(Cultivar.Log.read(log)) == 1
  end
end

defmodule Cultivar.TrustTest do
  use ExUnit.Case

  test "the owner's and the system's own sources are trusted; everything else taints a log" do
    ours = for source <- ~w(console ui model eval promoter loop), do: %{"source" => source}
    refute Cultivar.Trust.tainted?(ours)
    assert Cultivar.Trust.tainted?(ours ++ [%{"source" => "slack:T:C:1"}])
    assert Cultivar.Trust.tainted?([%{"source" => "consolex"}])
  end

  test "a model reply that carries what a provider-run tool fetched taints a log; the node's own eval calls do not" do
    reply = fn content -> %{"source" => "model", "type" => "assistant", "body" => %{}, "extra" => %{"content" => content}} end
    own = reply.([%{"type" => "text", "text" => "x"}, %{"type" => "tool_use", "name" => "eval"}])
    refute Cultivar.Trust.tainted?([own, %{"source" => "eval", "type" => "eval_result"}])
    refute Cultivar.Trust.tainted?([reply.([%{"type" => "tool_result"}])])

    for type <- ~w(server_tool_use web_search_tool_result web_fetch_tool_result mcp_tool_result code_execution_tool_result) do
      assert Cultivar.Trust.tainted?([own, reply.([%{"type" => "text"}, %{"type" => type}])]), type
    end

    # Chat Completions: web results show as annotations on the raw message.
    openai = fn annotations -> %{"source" => "model", "type" => "assistant", "extra" => %{"message" => %{"role" => "assistant", "annotations" => annotations}}} end
    refute Cultivar.Trust.tainted?([openai.([])])
    assert Cultivar.Trust.tainted?([openai.([%{"type" => "url_citation"}])])
  end
end

defmodule Cultivar.BudgetTest do
  use ExUnit.Case

  test "model calls are refused once the hour's cap is reached" do
    T.with_env(:max_calls_per_hour, Cultivar.Budget.used() + 1, fn ->
      assert {:ok, _} = Cultivar.Model.complete(%{system: "", messages: [%{role: "user", text: "hi"}]})
      assert {:error, :model_call_budget_exhausted} = Cultivar.Model.complete(%{system: "", messages: [%{role: "user", text: "hi"}]})
    end)
  end
end

defmodule Cultivar.ConsoleTest do
  use ExUnit.Case

  test "say sends a message and returns what a console would show" do
    assert Cultivar.Console.say("hello") == ["cultivar> echo: hello"]
    assert ["[eval] 1 + 1", "[result ok] => 2", "cultivar> done: => 2"] = Cultivar.Console.say("eval: 1 + 1")
  end

  test "multi-line text is indented so every entry starts with its tag" do
    assert Cultivar.Console.render(%{"type" => "assistant", "body" => %{"text" => "a\nb", "evals" => []}}) == ["cultivar> a\n      b"]
    assert Cultivar.Console.render(%{"type" => "message", "source" => "console", "body" => %{"text" => "x"}}) == nil
    assert Cultivar.Console.render(%{"type" => "code_changed", "body" => %{"summary" => "s", "commit" => "c"}}) == "[code changed] s (c)"
  end

  test "a TCP client can talk to the loop and cancel a turn" do
    {:ok, probe} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(probe)
    :gen_tcp.close(probe)

    T.with_env(:console_port, port, fn ->
      start_supervised!(Cultivar.Console)
      T.quiet_notices()
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: :line, active: false])
      assert {:ok, "cultivar console." <> _} = :gen_tcp.recv(socket, 0, 2_000)
      :gen_tcp.send(socket, "over tcp\n")
      assert {:ok, "cultivar> echo: over tcp\n"} = :gen_tcp.recv(socket, 0, 5_000)
      key = T.hold_key()
      :gen_tcp.send(socket, "hold: #{key}\n")
      T.await_held(key)
      :gen_tcp.send(socket, "/cancel\n")
      assert {:ok, "[cancelled]\n"} = :gen_tcp.recv(socket, 0, 5_000)
      :gen_tcp.close(socket)
    end)
  end

  test "a client can talk to the loop over a socket file that only its owner can use" do
    path = Path.join(System.tmp_dir!(), "cultivar-console-#{System.pid()}-#{System.unique_integer([:positive])}.sock")

    T.with_env(:console_socket, path, fn ->
      start_supervised!(Cultivar.Console)
      T.quiet_notices()
      assert %File.Stat{type: :other, mode: mode} = File.stat!(path)
      assert Bitwise.band(mode, 0o077) == 0
      {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false])
      assert {:ok, "cultivar console." <> _} = :gen_tcp.recv(socket, 0, 2_000)
      :gen_tcp.send(socket, "over a socket file\n")
      assert {:ok, "cultivar> echo: over a socket file\n"} = :gen_tcp.recv(socket, 0, 5_000)
      :gen_tcp.close(socket)
    end)

    File.rm(path)
  end
end

defmodule Cultivar.ConsoleLineTest do
  use ExUnit.Case

  # Issue 10: with `packet: :line` and the default 1,460-byte buffer a long line arrived in pieces.
  defp with_console(fun) do
    path = Path.join(System.tmp_dir!(), "cultivar-console-#{System.pid()}-#{System.unique_integer([:positive])}.sock")

    T.with_env(:console_socket, path, fn ->
      start_supervised!(Cultivar.Console)
      T.quiet_notices()
      {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, packet: :raw, active: false])
      assert {:ok, "cultivar console." <> _} = :gen_tcp.recv(socket, 0, 2_000)

      try do
        fun.(socket)
      after
        :gen_tcp.close(socket)
        File.rm(path)
      end
    end)
  end

  # Each connection starts a conversation of its own, so the message can be in any of them.
  defp messages_now(token) do
    for id <- Cultivar.Conversations.ids(),
        %{"type" => "message", "source" => "console", "body" => %{"text" => text}} <- Cultivar.Log.read(id),
        text =~ token,
        do: text
  end

  defp wait_for_messages(expected, token, deadline \\ System.monotonic_time(:millisecond) + 5_000) do
    cond do
      length(messages_now(token)) >= expected -> :ok
      System.monotonic_time(:millisecond) > deadline -> flunk("timed out waiting for #{expected} messages with #{token}")
      true -> (Process.sleep(20); wait_for_messages(expected, token, deadline))
    end
  end

  # The console messages whose text contains `token`: waits (up to 5 s) until `expected` of them are in the log, then
  # 100 ms more to see that no further one follows. With `expected` 0 it only waits that 100 ms (the caller has
  # already seen the console's reply to the line that must produce no message).
  defp messages(token, expected) do
    if expected > 0, do: wait_for_messages(expected, token)
    Process.sleep(100)
    messages_now(token)
  end

  defp token, do: "tok#{System.unique_integer([:positive])}x"

  test "a line of 10,000 bytes is one message with the whole text" do
    with_console(fn socket ->
      tok = token()
      text = tok <> String.duplicate("a", 10_000)
      :ok = :gen_tcp.send(socket, text <> "\n")
      assert messages(tok, 1) == [text]
    end)
  end

  test "a line of 200,000 bytes is one message with the whole text" do
    with_console(fn socket ->
      tok = token()
      text = tok <> String.duplicate("b", 200_000)
      :ok = :gen_tcp.send(socket, text <> "\n")
      assert messages(tok, 1) == [text]
    end)
  end

  test "two lines in one write are two messages, and a line in two writes is one" do
    with_console(fn socket ->
      tok = token()
      :ok = :gen_tcp.send(socket, "#{tok} one\n#{tok} two\n")
      assert messages(tok, 2) == ["#{tok} one", "#{tok} two"]

      tok2 = token()
      :ok = :gen_tcp.send(socket, tok2 <> " first half, ")
      Process.sleep(100)
      :ok = :gen_tcp.send(socket, "second half\n")
      assert messages(tok2, 1) == [tok2 <> " first half, second half"]
    end)
  end

  test "a line above the limit is refused with a reply and produces no message" do
    with_console(fn socket ->
      tok = token()
      :ok = :gen_tcp.send(socket, tok <> String.duplicate("d", Cultivar.Console.max_line + 10) <> "\n")
      assert {:ok, "error: that line is longer than" <> _} = :gen_tcp.recv(socket, 0, 5_000)
      assert messages(tok, 0) == []

      # the console carries on with the next line
      :ok = :gen_tcp.send(socket, "#{tok} after\n")
      assert messages(tok, 1) == ["#{tok} after"]
    end)
  end

  test "feed/3 keeps the unfinished tail and skips the rest of a refused line once" do
    assert Cultivar.Console.feed({"", false}, "ab\ncd") == {[{:line, "ab"}], {"cd", false}}
    assert Cultivar.Console.feed({"cd", false}, "e\n\nf\n") == {[{:line, "cde"}, {:line, ""}, {:line, "f"}], {"", false}}
    assert {[:too_long], {"", true}} = Cultivar.Console.feed({"", false}, "123456", 5)
    assert {[], {"", true}} = Cultivar.Console.feed({"", true}, "more")
    assert {[{:line, "ok"}], {"", false}} = Cultivar.Console.feed({"", true}, "rest\nok\n")
    assert {[:too_long, {:line, "ok"}], {"", false}} = Cultivar.Console.feed({"", false}, "123456\nok\n", 5)
  end
end
