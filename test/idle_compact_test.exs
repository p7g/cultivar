defmodule Cultivar.IdleCompactTest do
  # Idle compaction (see `Cultivar.Loop`): a quiet loop compacts shortly before the prompt cache expires.
  # Lifetimes are injected as a few hundred milliseconds through settings.
  use ExUnit.Case

  # The timer fires 150 ms after the start of the last call (see `fast/1`). The tests that wait for it to fire wait for the
  # compaction itself, with a long limit. The ones that prove it does NOT fire wait `quiet` ms after the reply, which is
  # more than twice the timer's delay: the timer would have fired by then, and a longer wait would only slow the suite.
  # (If the machine is so loaded that the timer is later than that, these tests pass without proving much; they never fail
  # for it.)
  @quiet 400

  defp big(n), do: String.duplicate("x", n)

  # Cache lifetime 600 ms, margin 450 ms: the timer fires 150 ms after the start of the last call.
  defp fast(extra \\ []) do
    Keyword.merge([fake_usage: true, idle_compact: true, cache_ttl_ms: 600, idle_compact_margin_ms: 450, idle_compact_floor_tokens: 100, compact_keep_tokens: 20, compact_at: 1_000_000], extra)
  end

  defp with_settings(settings, fun), do: Enum.reduce(settings, fun, fn {k, v}, inner -> fn -> T.with_env(k, v, inner) end end).()
  defp compactions(log), do: Enum.filter(Cultivar.Log.read(log), &(&1["type"] in ["compacted", "compact_skipped"]))

  test "fires when the loop is idle and the last size is above the floor" do
    with_settings(fast(), fn ->
      log = T.log()
      T.message(log, "first " <> big(2_000))
      events = T.await(log, fn events -> Enum.find(events, &(&1["type"] == "compacted")) && events end, 3_000)
      assert %{"body" => %{"trigger" => "idle"}, "extra" => %{"context_size_before" => size}} = Enum.find(events, &(&1["type"] == "compacted"))
      assert size > 100
      # It is derived from the log and nothing is left outstanding; the next turn starts from the summary.
      assert [%{text: "[The earlier part" <> _} | _] = Cultivar.Context.build(log, events).messages
      assert length(compactions(log)) == 1
      Process.sleep(300)
      # The size is not reported again until a new call, so it does not repeat.
      assert length(compactions(log)) == 1
    end)
  end

  test "the call's own start is recorded and the timer counts from it" do
    with_settings(fast(), fn ->
      log = T.log()
      before = System.os_time(:millisecond)
      T.message(log, "first " <> big(2_000))
      events = T.await(log, &(Enum.find(&1, fn e -> e["type"] == "assistant" end) && &1))
      %{"extra" => %{"call_started_ms" => started}} = Enum.find(events, &(&1["type"] == "assistant"))
      assert started >= before and started <= System.os_time(:millisecond)
      assert %{started_ms: ^started, size: size} = Cultivar.Compact.last_call(events)
      assert size > 100
    end)
  end

  test "does not fire when the last size is below the floor" do
    with_settings(fast(idle_compact_floor_tokens: 100_000), fn ->
      log = T.log()
      T.message(log, "first " <> big(2_000))
      T.await(log, &(length(T.texts(&1)) == 1))
      Process.sleep(@quiet)
      assert compactions(log) == []
    end)
  end

  test "does not fire when idle compaction is off" do
    with_settings(fast(idle_compact: false), fn ->
      log = T.log()
      T.message(log, "first " <> big(2_000))
      T.await(log, &(length(T.texts(&1)) == 1))
      Process.sleep(@quiet)
      assert compactions(log) == []
    end)
  end

  test "does not fire when a turn started meanwhile" do
    with_settings(fast(), fn ->
      log = T.log()
      T.message(log, "first " <> big(2_000))
      T.await(log, &(length(T.texts(&1)) == 1))
      # The timer is set for 150 ms after that call. This turn starts at once and its eval is held open past it.
      key = T.hold_key()
      T.message(log, ~s|eval: Cultivar.Model.Fake.await_release("#{key}")|)
      T.await_held(key)
      Process.sleep(250)
      events = Cultivar.Log.read(log)
      refute Enum.any?(events, &(&1["type"] == "eval_result")), "the eval should still be running"
      assert compactions(log) == []
      T.release(key)
      T.await(log, &(length(T.texts(&1)) == 2))
    end)
  end

  # A loop that starts later (after a restart, say) rebuilds the timer from the log alone.
  defp log_with_call(started_ms) do
    log = T.log()
    {:ok, m} = Cultivar.Log.append(Cultivar.Event.new(log, "console", "message", %{"text" => "hello " <> big(400)}))
    extra = %{"usage" => %{"input_tokens" => 5_000, "output_tokens" => 5}, "call_started_ms" => started_ms}
    {:ok, _} = Cultivar.Log.append(Cultivar.Event.new(log, "model", "assistant", %{"text" => "hi", "evals" => [], "seen" => m["id"]}, %{"extra" => extra}))
    log
  end

  test "a restarted loop does not compact for a call whose cache has already run out" do
    with_settings(fast(), fn ->
      log = log_with_call(System.os_time(:millisecond) - 10_000)
      {:ok, _} = Cultivar.Router.ensure_loop(log)
      Process.sleep(250)
      assert compactions(log) == []
    end)
  end

  test "a restarted loop sets the timer again for a call whose cache is still good" do
    with_settings(fast(), fn ->
      log = log_with_call(System.os_time(:millisecond) - 300)
      {:ok, _} = Cultivar.Router.ensure_loop(log)
      events = T.await(log, fn events -> Enum.find(events, &(&1["type"] == "compacted")) && events end, 2_000)
      assert %{"body" => %{"trigger" => "idle"}} = Enum.find(events, &(&1["type"] == "compacted"))
    end)
  end

  test "a request is not left behind and a follow-up that is waiting stops it" do
    with_settings(fast(), fn ->
      log = T.log()
      T.message(log, "first " <> big(2_000))
      T.await(log, &(length(T.texts(&1)) == 1))
      {:ok, _} = Cultivar.Log.append(Cultivar.Event.new(log, "console", "queued", %{"text" => "later"}))
      # The queued follow-up is delivered at once by an idle loop; its turn answers it.
      T.await(log, &("echo: later" in T.texts(&1)))
    end)
  end

  describe "settings" do
    test "the lifetime is 5m by default and idle compaction is then off" do
      T.with_env(:cache_ttl, nil, fn ->
        Application.delete_env(:cultivar, :cache_ttl)
        assert Cultivar.Config.get(:cache_ttl) == "5m"
        assert Cultivar.Config.get(:cache_ttl_ms) == 300_000
        refute Cultivar.Config.get(:idle_compact)
      end)
    end

    test "with 1h it is on, except for the openai backend, and the floor and margin have defaults" do
      T.with_env(:cache_ttl, "1h", fn ->
        Application.delete_env(:cultivar, :idle_compact)
        assert Cultivar.Config.get(:cache_ttl_ms) == 3_600_000
        assert Cultivar.Config.get(:idle_compact)
        T.with_env(:backend, "openai", fn -> refute Cultivar.Config.get(:idle_compact) end)
        assert Cultivar.Config.get(:idle_compact_floor_tokens) == 30_000
        assert Cultivar.Config.get(:idle_compact_margin_ms) == 120_000
      end)
    end
  end

  describe "the 1h request shape" do
    @view %{system: "shared part\n\nloop part", system_shared: "shared part", messages: [%{role: "user", text: "a"}, %{role: "user", text: "b"}]}

    test "every breakpoint carries ttl 1h, and there are as many as with the default" do
      count = fn wire, pattern -> length(Regex.scan(pattern, JSON.encode!(wire))) end
      plain = Cultivar.Model.Anthropic.to_wire(@view)
      assert count.(plain, ~r/"cache_control":\{"type":"ephemeral"\}/) == 2
      refute JSON.encode!(plain) =~ "ttl"

      T.with_env(:cache_ttl, "1h", fn ->
        wire = Cultivar.Model.Anthropic.to_wire(@view)
        assert count.(wire, ~r/"cache_control":\{"(ttl":"1h","type":"ephemeral|type":"ephemeral","ttl":"1h)"\}/) == 2
        assert count.(wire, ~r/"cache_control"/) == 2
        assert [%{"cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}}, %{"text" => "loop part"}] = wire["system"]
        assert %{"cache_control" => %{"type" => "ephemeral", "ttl" => "1h"}} = wire["messages"] |> List.last() |> Map.fetch!("content") |> List.last()
      end)
    end
  end
end
