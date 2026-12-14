defmodule Cultivar.ClusterSyncUnitTest do
  use ExUnit.Case

  alias Cultivar.Cluster.Sync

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

  test "which refusals are not offered again by themselves, and which are retried" do
    permanent = [{:tests_failed, "x"}, {:smoke_test_failed, "x"}, {:kernel_touched, ["kernel/a"]}, {:failed_after_loading_and_was_rolled_back, "x"}, :diverged, {:canary_failed, "x"}]
    transient = [:not_connected, :unreachable, :timeout, :older_code, {:bundle_failed, "x"}, {:promoter_crashed, "x"}, {:crashed, :x}, :unknown_sender, {:unexpected, 1}, :no_commit]

    for reason <- permanent, do: assert(Sync.permanent_result?({:error, reason}), inspect(reason))
    for reason <- transient, do: refute(Sync.permanent_result?({:error, reason}), inspect(reason))
    refute Sync.permanent_result?({:ok, :took})
    assert Sync.permanent?(%{"outcome" => "refused"})
    refute Sync.permanent?(%{"outcome" => "not_connected"})
  end

  test "the pause before a failure that can change by itself is tried again grows, and stops growing" do
    assert Enum.map(1..4, &Cultivar.Cluster.backoff_ms(&1, 60_000)) == [120_000, 240_000, 480_000, 960_000]
    assert Cultivar.Cluster.backoff_ms(40, 60_000) == 3_600_000
    assert Cultivar.Cluster.backoff_ms(1, 7_200_000) == 7_200_000
    assert Enum.map(0..3, &Cultivar.Cluster.resync_ms(&1, 5_000, 60_000)) == [5_000, 10_000, 20_000, 40_000]
    assert Cultivar.Cluster.resync_ms(10, 5_000, 60_000) == 60_000
  end

  test "a peer's note is shown to the console and to the model, and does not wake a loop" do
    event = Cultivar.Event.new("l", "promoter", "peer_promotion", %{"text" => "peer b took it"})
    refute Cultivar.Event.wake?(event)
    assert Cultivar.Console.render(event) == "[cluster] peer b took it"
    assert [%{role: "user", text: "[the cluster: peer b took it]"}] = Cultivar.Context.messages([event])

    diverged = Cultivar.Event.new("l", "promoter", "event", %{"kind" => "cluster_diverged", "text" => "they differ"})
    assert Cultivar.Console.render(diverged) == "[cluster] they differ"
  end
end
