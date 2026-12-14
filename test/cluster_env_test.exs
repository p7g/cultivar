defmodule Cultivar.ClusterEnvTest do
  use ExUnit.Case

  # A test must not depend on the environment of the machine it runs on. A clustered node has CULTIVAR_NODE_NAME,
  # CULTIVAR_NODE_PEERS and so on in its environment, and the promoter's test VM inherits them unless something stops it.
  # (To see this test do its work: run `CULTIVAR_NODE_NAME=a CULTIVAR_NODE_PEERS=b mix test` and remove the cleaning from test_helper.exs.)
  test "the suite is not in a cluster, whatever the environment it was started from" do
    assert Cultivar.Config.get(:node_name) == nil
    assert Cultivar.Config.get(:node_peers) == []
    assert Cultivar.Cluster.name() == nil
    assert Enum.filter(System.get_env(), fn {name, _} -> String.starts_with?(name, ["CULTIVAR_NODE_", "CULTIVAR_CLUSTER_"]) end) == []
  end

  test "the promoter unsets every cluster variable for the VMs it starts, and nothing else" do
    environment = %{
      "CULTIVAR_NODE_NAME" => "a",
      "CULTIVAR_NODE_PEERS" => "b",
      "CULTIVAR_NODE_TICK" => "5",
      "CULTIVAR_NODE_COOKIE_FILE" => "/x",
      "CULTIVAR_CLUSTER_RETRY_MS" => "1",
      "CULTIVAR_DATA" => "/d",
      "CULTIVAR_BACKEND" => "openai",
      "PATH" => "/bin"
    }

    assert Cultivar.Promoter.cluster_env_unset(environment) |> Enum.sort() ==
             [{"CULTIVAR_CLUSTER_RETRY_MS", nil}, {"CULTIVAR_NODE_COOKIE_FILE", nil}, {"CULTIVAR_NODE_NAME", nil}, {"CULTIVAR_NODE_PEERS", nil}, {"CULTIVAR_NODE_TICK", nil}]

    assert Cultivar.Promoter.cluster_env_unset(%{}) == []
  end
end
