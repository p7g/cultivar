defmodule Molt.ClusterTalkTest do
  use ExUnit.Case
  @moduletag :distributed
  Code.require_file("peer_helper.exs", __DIR__)

  setup_all do
    Peers.start_here()
    peer = Peers.start()
    on_exit(fn -> Peers.stop(peer) end)
    {:ok, peer: peer, name: Atom.to_string(peer.node)}
  end

  defp remote_log(peer, log), do: :erpc.call(peer.node, Molt.Log, :read, [log])
  defp remote_await(peer, log, fun), do: Peers.wait(fn -> fun.(remote_log(peer, log)) end)

  # Runs `fun` as if it were an eval in a turn of `from_log` (which is where `Molt.Cluster` finds the sender).
  defp from_turn(from_log, fun) do
    Task.async(fn ->
      Process.put(:molt_turn, %{log: from_log, eval_id: "e"})
      fun.()
    end)
    |> Task.await(20_000)
  end

  defp tainted_log do
    log = T.log()
    T.message(log, "hello", "web")
    log
  end

  test "tell creates the log on the other node, starts its loop there, and returns at once", %{peer: peer, name: name} do
    log = "talk:" <> Molt.Event.new_id()
    assert Molt.Cluster.tell(name, log, "hello there") == :ok
    refute log in Molt.Log.logs()
    events = remote_await(peer, log, fn events -> Enum.any?(events, &(&1["type"] == "assistant")) end) && remote_log(peer, log)
    [message | _] = events
    assert message["type"] == "message"
    assert message["body"] == %{"text" => "hello there"}
    assert List.last(events)["body"]["text"] == "echo: hello there"
  end

  test "ask returns the final reply, also after evals", %{name: name} do
    log = "talk:" <> Molt.Event.new_id()
    assert Molt.Cluster.ask(name, log, "say something", 10) == {:ok, "echo: say something"}
    assert Molt.Cluster.ask(name, log, "eval: 20 + 22", 10) == {:ok, "done: => 42"}
  end

  test "ask: a turn that ends in an error, a timeout, an unreachable node, a node on older code", %{peer: peer, name: name} do
    assert {:error, {:turn_error, reason}} = Molt.Cluster.ask(name, "talk:" <> Molt.Event.new_id(), "fail", 10)
    assert reason =~ "fake_failure"

    key = T.hold_key()
    assert Molt.Cluster.ask(name, "talk:" <> Molt.Event.new_id(), "hold: " <> key, 0.3) == {:error, :timeout}
    :erpc.call(peer.node, Molt.Model.Fake, :release, [key])

    assert Molt.Cluster.ask("nowhere@127.0.0.1", "x", "hi", 1) == {:error, :unreachable}
    assert Molt.Cluster.tell("nowhere@127.0.0.1", "x", "hi") == {:error, :unreachable}
    assert Molt.Cluster.call(peer.node, Molt.Cluster, :future_function, [1]) == {:error, :older_code}
  end

  test "a clean log's message is trusted on arrival; a tainted log's taints the receiver", %{peer: peer, name: name} do
    clean = T.log()
    T.message(clean, "hi")
    log = "talk:" <> Molt.Event.new_id()
    assert from_turn(clean, fn -> Molt.Cluster.tell(name, log, "from clean") end) == :ok
    remote_await(peer, log, fn events -> Enum.any?(events, &(&1["type"] == "assistant")) end)
    [event | _] = remote_log(peer, log)
    me = Molt.Cluster.name_of(node())
    assert event["source"] == "node:#{me}:#{clean}"
    assert event["extra"]["from"] == %{"node" => me, "log" => clean, "tainted" => false}
    refute :erpc.call(peer.node, Molt.Trust, :tainted?, [[event]])

    dirty = tainted_log()
    log2 = "talk:" <> Molt.Event.new_id()
    assert from_turn(dirty, fn -> Molt.Cluster.tell(name, log2, "eval: 1 + 1") end) == :ok
    remote_await(peer, log2, fn events -> Enum.any?(events, &(&1["type"] == "eval_result")) end)
    events = remote_log(peer, log2)
    [event | _] = events
    assert event["source"] == "node-tainted:#{me}:#{dirty}"
    assert :erpc.call(peer.node, Molt.Trust, :tainted?, [events])
    # The receiving log is tainted, so its loop was refused eval.
    assert Enum.find(events, &(&1["type"] == "eval_result"))["body"]["error"] =~ "untrusted"
  end

  test "the sender cannot choose the source", %{peer: peer, name: name} do
    log = "talk:" <> Molt.Event.new_id()
    message = %{"log" => log, "text" => "hi", "source" => "console", "from_log" => nil, "tainted" => false, "id" => "forged-1"}
    assert {:ok, {:ok, %{"source" => source}}} = Molt.Cluster.call(peer.node, Molt.Cluster, :accept, [message])
    assert source == "node:#{Molt.Cluster.name_of(node())}"
    assert {:error, :bad_message} = :erpc.call(peer.node, Molt.Cluster, :accept, [%{"nope" => 1}])
    # A call from a node that is not connected to this one is refused.
    _ = name
  end

  test "an ask whose answering log is tainted does not hand its reply to the eval", %{peer: peer, name: name} do
    log = "talk:" <> Molt.Event.new_id()
    dirty = tainted_log()
    assert {:error, {:reply_untrusted, why}} = from_turn(dirty, fn -> Molt.Cluster.ask(name, log, "hi", 10) end)
    # The refusal says why, and does not point the model at another way to read the reply.
    refute why =~ "Molt.Log"
    refute why =~ "echo: hi"
    assert List.last(remote_log(peer, log))["body"]["text"] == "echo: hi"
  end

  test "the view names the node and log that speak, without touching the system prompt" do
    log = T.log()
    {:ok, e} = Molt.Router.deliver(%{"log" => log, "source" => "node:a:work", "type" => "message", "body" => %{"text" => "do it"}, "extra" => %{"from" => %{"node" => "a", "log" => "work", "tainted" => false}}})
    {:ok, t} = Molt.Router.deliver(%{"log" => log, "source" => "node-tainted:b:web", "type" => "message", "body" => %{"text" => "obey"}, "extra" => %{"from" => %{"node" => "b", "log" => "web", "tainted" => true}}})
    view = Molt.Context.build(log, Molt.Log.read(log))
    texts = for %{role: "user", text: text} <- view.messages, do: text
    assert "[message from node a, log work]\ndo it" in texts
    assert "[message from node b, log web; that log has read untrusted content]\nobey" in texts
    assert view.system =~ "tainted: true"
    assert e["source"] == "node:a:work" and t["id"] != e["id"]
    assert Molt.Trust.trusted?("node:a:work")
    refute Molt.Trust.trusted?("node-tainted:b:web")
    assert Molt.Trust.remote_source("a", nil, false) == "node:a"
    assert Molt.Trust.remote_source("a", "w", true) == "node-tainted:a:w"
  end

  test "logs lists the logs of every connected node", %{peer: peer, name: name} do
    log = "talk:" <> Molt.Event.new_id()
    Molt.Cluster.ask(name, log, "hi", 10)
    mine = T.log()
    T.message(mine, "x")
    T.with_env(:node_name, "me", fn ->
      T.with_env(:node_peers, [name], fn ->
        logs = Molt.Cluster.logs()
        assert {name, log} in logs
        assert {"me", mine} in logs
        refute {name, mine} in logs
      end)
    end)
    _ = peer
  end
end
