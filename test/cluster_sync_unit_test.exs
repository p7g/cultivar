defmodule Molt.ClusterSyncUnitTest do
  use ExUnit.Case

  alias Molt.Cluster.Sync

  test "outside a cluster the promotion lock is nothing, and there is nothing to release twice" do
    assert Sync.lock() == {:ok, nil}
    assert Sync.release(nil) == :ok
  end

  test "describe says what happened to each peer" do
    for {result, outcome, words} <- [
          {{:ok, :took}, "took", "loaded it"},
          {{:ok, :already}, "already", "already has"},
          {{:error, :not_connected}, "not_connected", "not connected"},
          {{:error, :timeout}, "timeout", "did not answer"},
          {{:error, :older_code}, "older_code", "older code"},
          {{:error, :diverged}, "diverged", "diverged"},
          {{:error, {:tests_failed, "1 failure"}}, "refused", "tests_failed"}
        ] do
      assert {^outcome, text} = Sync.describe("b", "0123456789abcdef", result, "promotion")
      assert text =~ words
      assert text =~ "0123456789ab"
    end
  end

  test "a peer's note is shown to the console and to the model, and does not wake a loop" do
    event = Molt.Event.new("l", "promoter", "peer_promotion", %{"text" => "peer b took it"})
    refute Molt.Event.wake?(event)
    assert Molt.Console.render(event) == "[cluster] peer b took it"
    assert [%{role: "user", text: "[the cluster: peer b took it]"}] = Molt.Context.messages([event])

    diverged = Molt.Event.new("l", "promoter", "event", %{"kind" => "cluster_diverged", "text" => "they differ"})
    assert Molt.Console.render(diverged) == "[cluster] they differ"
  end
end
