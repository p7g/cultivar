defmodule Molt.ClusterNodesTest do
  use ExUnit.Case
  @moduletag :distributed
  Code.require_file("peer_helper.exs", __DIR__)

  setup_all do
    if not Peers.available?(), do: raise("epmd is needed for the :distributed tests")
    Peers.start_here()
    :ok
  end

  setup do
    on_exit(fn -> Molt.Config.get(:node_name) end)
    :ok
  end

  defp with_cluster(name, peers, fun) do
    T.with_env(:node_name, name, fn -> T.with_env(:node_peers, peers, fn -> T.with_env(:cluster_retry_ms, 50, fun) end) end)
  end

  test "outside a cluster there is no process and /nodes says so" do
    assert Molt.Cluster.name() == nil
    assert Process.whereis(Molt.Cluster) == nil
    assert Molt.Console.handle_line("/nodes") == {:info, "not in a cluster (no MOLT_NODE_NAME)"}
    assert Molt.Cluster.status().connected == []
  end

  test "node names" do
    assert Molt.Cluster.node_for("a") == :"molt@a.molt"
    assert Molt.Cluster.node_for("x@127.0.0.1") == :"x@127.0.0.1"
    assert Molt.Cluster.name_of(:"molt@a.molt") == "a"
    assert Molt.Cluster.name_of(:"x@127.0.0.1") == "x@127.0.0.1"
  end

  test "connects to its peers, reconnects, shows /nodes with each peer's commit" do
    peer = Peers.start()
    other = Atom.to_string(peer.node)

    with_cluster("me", [other, "ghost@127.0.0.1"], fn ->
      {:ok, pid} = Molt.Cluster.start_link(nil)
      Process.unlink(pid)
      Peers.wait(fn -> other in Molt.Cluster.connected() end)
      refute "ghost@127.0.0.1" in Molt.Cluster.connected()

      status = Molt.Cluster.status()
      assert status.name == "me"
      assert status.commits[other] == status.commits["me"]
      assert status.commits["me"] =~ ~r/^[0-9a-f]{40}$/

      {:info, text} = Molt.Console.handle_line("/nodes")
      assert text =~ "this node: me"
      assert text =~ "#{other}: connected, commit #{String.slice(status.commits["me"], 0, 12)}"
      assert text =~ "ghost@127.0.0.1: not connected"

      # The peer goes away: noticed, and connected again when it is back.
      Node.disconnect(peer.node)
      Peers.wait(fn -> other not in Molt.Cluster.connected() end)
      Peers.wait(fn -> other in Molt.Cluster.connected() end)

      Peers.stop(peer)
      Peers.wait(fn -> other not in Molt.Cluster.connected() end)
      assert Molt.Cluster.call(peer.node, Molt.Cluster, :commit, [], 500) == {:error, :unreachable}
      GenServer.stop(pid)
    end)
  end

  test "calls tolerate a peer lacking the function, a crash and a timeout" do
    peer = Peers.start()
    assert Molt.Cluster.call(peer.node, Molt.Cluster, :no_such_function, []) == {:error, :older_code}
    assert Molt.Cluster.call(peer.node, NoSuchModule, :f, []) == {:error, :older_code}
    assert {:error, {:crashed, _}} = Molt.Cluster.call(peer.node, Kernel, :div, [1, 0])
    assert Molt.Cluster.call(peer.node, Process, :sleep, [2_000], 100) == {:error, :timeout}
    Peers.stop(peer)
  end
end
