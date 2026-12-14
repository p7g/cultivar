defmodule Cultivar.ClusterNodesTest do
  use ExUnit.Case
  @moduletag :distributed
  Code.require_file("peer_helper.exs", __DIR__)

  setup_all do
    if not Peers.available?(), do: raise("epmd is needed for the :distributed tests")
    Peers.start_here()
    :ok
  end

  setup do
    on_exit(fn -> Cultivar.Config.get(:node_name) end)
    :ok
  end

  defp with_cluster(name, peers, fun) do
    T.with_env(:node_name, name, fn -> T.with_env(:node_peers, peers, fn -> T.with_env(:cluster_retry_ms, 50, fun) end) end)
  end

  test "outside a cluster there is no process and /nodes says so" do
    assert Cultivar.Cluster.name() == nil
    assert Process.whereis(Cultivar.Cluster) == nil
    assert Cultivar.Console.handle_line("/nodes") == {:info, "not in a cluster (no CULTIVAR_NODE_NAME)"}
    assert Cultivar.Cluster.status().connected == []
  end

  test "node names" do
    assert Cultivar.Cluster.node_for("a") == :"cultivar@a.cultivar"
    assert Cultivar.Cluster.node_for("x@127.0.0.1") == :"x@127.0.0.1"
    assert Cultivar.Cluster.name_of(:"cultivar@a.cultivar") == "a"
    assert Cultivar.Cluster.name_of(:"x@127.0.0.1") == "x@127.0.0.1"
  end

  test "connects to its peers, reconnects, shows /nodes with each peer's commit" do
    peer = Peers.start()
    other = Atom.to_string(peer.node)

    with_cluster("me", [other, "ghost@127.0.0.1"], fn ->
      {:ok, pid} = Cultivar.Cluster.start_link(nil)
      Process.unlink(pid)
      Peers.wait(fn -> other in Cultivar.Cluster.connected() end)
      refute "ghost@127.0.0.1" in Cultivar.Cluster.connected()

      status = Cultivar.Cluster.status()
      assert status.name == "me"
      assert status.commits[other] == status.commits["me"]
      assert status.commits["me"] =~ ~r/^[0-9a-f]{40}$/

      {:info, text} = Cultivar.Console.handle_line("/nodes")
      assert text =~ "this node: me"
      assert text =~ "#{other}: connected, commit #{String.slice(status.commits["me"], 0, 12)}"
      assert text =~ "ghost@127.0.0.1: not connected"

      # The peer goes away: noticed, and connected again when it is back.
      Node.disconnect(peer.node)
      Peers.wait(fn -> other not in Cultivar.Cluster.connected() end)
      Peers.wait(fn -> other in Cultivar.Cluster.connected() end)

      Peers.stop(peer)
      Peers.wait(fn -> other not in Cultivar.Cluster.connected() end)
      assert Cultivar.Cluster.call(peer.node, Cultivar.Cluster, :commit, [], 500) == {:error, :unreachable}
      GenServer.stop(pid)
    end)
  end

  test "calls tolerate a peer lacking the function, a crash and a timeout" do
    peer = Peers.start()
    assert Cultivar.Cluster.call(peer.node, Cultivar.Cluster, :no_such_function, []) == {:error, :older_code}
    assert Cultivar.Cluster.call(peer.node, NoSuchModule, :f, []) == {:error, :older_code}
    assert {:error, {:crashed, _}} = Cultivar.Cluster.call(peer.node, Kernel, :div, [1, 0])
    assert Cultivar.Cluster.call(peer.node, Process, :sleep, [2_000], 100) == {:error, :timeout}
    Peers.stop(peer)
  end
end
