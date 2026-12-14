defmodule Molt.ClusterEnvTest do
  use ExUnit.Case

  # A test must not depend on the environment of the machine it runs on. A clustered node has MOLT_NODE_NAME,
  # MOLT_NODE_PEERS and so on in its environment, and the promoter's test VM inherits them unless something stops it.
  # (To see this test do its work: run `MOLT_NODE_NAME=a MOLT_NODE_PEERS=b mix test` and remove the cleaning from test_helper.exs.)
  test "the suite is not in a cluster, whatever the environment it was started from" do
    assert Molt.Config.get(:node_name) == nil
    assert Molt.Config.get(:node_peers) == []
    assert Molt.Cluster.name() == nil
    assert Enum.filter(System.get_env(), fn {name, _} -> String.starts_with?(name, ["MOLT_NODE_", "MOLT_CLUSTER_"]) end) == []
  end

  test "the promoter unsets every cluster variable for the VMs it starts, and nothing else" do
    environment = %{
      "MOLT_NODE_NAME" => "a",
      "MOLT_NODE_PEERS" => "b",
      "MOLT_NODE_TICK" => "5",
      "MOLT_NODE_COOKIE_FILE" => "/x",
      "MOLT_CLUSTER_RETRY_MS" => "1",
      "MOLT_DATA" => "/d",
      "MOLT_BACKEND" => "openai",
      "PATH" => "/bin"
    }

    assert Molt.Promoter.cluster_env_unset(environment) |> Enum.sort() ==
             [{"MOLT_CLUSTER_RETRY_MS", nil}, {"MOLT_NODE_COOKIE_FILE", nil}, {"MOLT_NODE_NAME", nil}, {"MOLT_NODE_PEERS", nil}, {"MOLT_NODE_TICK", nil}]

    assert Molt.Promoter.cluster_env_unset(%{}) == []
  end
end
