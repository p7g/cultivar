defmodule Cultivar.CompactTest do
  use ExUnit.Case

  defp ev(type, body, extra \\ %{}, id \\ nil), do: %{"id" => id || Cultivar.Event.new_id(), "log" => "l", "type" => type, "source" => "console", "body" => body, "extra" => extra}
  defp msg(text, id \\ nil), do: ev("message", %{"text" => text}, %{}, id)
  defp reply(text, evals \\ [], seen \\ nil), do: ev("assistant", %{"text" => text, "evals" => evals, "seen" => seen}, %{}, nil)
  defp result(id, text), do: ev("eval_result", %{"id" => id, "ok" => true, "text" => text})
  defp e(id), do: %{"id" => id, "code" => "1"}
  defp compacted(covers, summary \\ "SUM", facts \\ %{}), do: ev("compacted", %{"summary" => summary, "covers" => covers, "facts" => facts})
  defp big(n), do: String.duplicate("x", n)

  defp wait(log), do: T.await(log, fn events -> Enum.find(events, &(&1["type"] in ["compacted", "compact_skipped"])) end)
  defp compactions(events), do: Enum.filter(events, &(&1["type"] in ["compacted", "compact_skipped"]))

  defp with_settings(settings, fun) do
    Enum.reduce(settings, fun, fn {k, v}, inner -> fn -> T.with_env(k, v, inner) end end).()
  end

  describe "the view" do
    test "is unchanged without a compacted event, and starts from the latest one with it" do
      [m1, a1, m2, a2, m3] = [msg("one", "m1"), reply("r1"), msg("two", "m2"), reply("r2"), msg("three", "m3")]
      assert ["one", "r1", "two", "r2", "three"] = Enum.map(Cultivar.Context.messages([m1, a1, m2, a2, m3]), & &1.text)

      c = compacted("m2", "THE SUMMARY", %{"events" => 3, "messages" => 2, "replies" => 1, "evals" => 0, "files" => ["lib/a.ex"], "commits" => [%{"commit" => "abc", "summary" => "did a"}]})
      [first | rest] = Cultivar.Context.messages([m1, a1, m2, c, a2, m3])
      assert %{role: "user", text: text} = first
      assert text =~ "THE SUMMARY"
      assert text =~ "2 messages received, 1 replies, 0 evals run"
      assert text =~ "files changed by promotions: lib/a.ex"
      assert text =~ "abc (did a)"
      assert text =~ "still in the log"
      assert text =~ "Cultivar.Log.read"
      assert text =~ "m2"
      assert ["r2", "three"] = Enum.map(rest, & &1.text)

      # Only the latest compaction counts.
      c2 = compacted("m3", "SECOND")
      assert [%{text: text}, %{text: "later"}] = Cultivar.Context.messages([m1, a1, m2, c, a2, m3, c2, msg("later")])
      assert text =~ "SECOND"
      refute text =~ "THE SUMMARY"
    end

    test "events after the cut keep the order they had, even when their reply saw an event that is covered" do
      m1 = msg("m1", "m1")
      a = reply("A", [e("e1")], "m1")
      r = result("e1", "R1")
      arrived = msg("arrived while thinking", "m2")
      b = reply("B", [], r["id"])
      events = [m1, a, r, arrived, b]
      assert ["m1", "A", "R1", "B", "arrived while thinking"] = Enum.map(Cultivar.Context.messages(events), & &1.text)
      c = compacted(r["id"])
      assert [_, %{text: "B"}, %{text: "arrived while thinking"}] = Cultivar.Context.messages(events ++ [c])
    end

    test "queued and the compaction bookkeeping events are never shown; a compaction that covers an unknown event is ignored" do
      events = [msg("a", "a"), ev("queued", %{"text" => "q"}), ev("compact_request", %{}), ev("compact_skipped", %{"reason" => "x"})]
      assert ["a"] = Enum.map(Cultivar.Context.messages(events), & &1.text)
      assert ["a"] = Enum.map(Cultivar.Context.messages(events ++ [compacted("nope")]), & &1.text)
    end

    test "the canary builds the same view from disk as the live node does" do
      log = T.log()
      T.message(log, "first " <> big(400))
      T.await(log, &(length(T.texts(&1)) == 1))
      T.message(log, "second")
      T.await(log, &(length(T.texts(&1)) == 2))
      with_settings([compact_keep_tokens: 20], fn ->
        Cultivar.Compact.request(log, "keep it short")
        assert %{"type" => "compacted"} = wait(log)
      end)

      T.message(log, "third")
      T.await(log, &(length(T.texts(&1)) == 3))

      live = Cultivar.Log.read(log)
      assert Enum.any?(live, &(&1["type"] == "compacted"))
      assert Cultivar.Context.build(log, live) == Cultivar.Context.build(log, Cultivar.Log.read_from_disk(log))
      assert [%{text: "[The earlier part" <> _} | _] = Cultivar.Context.build(log, live).messages

      # And the canary can carry on a compacted conversation.
      promoting = live ++ [ev("assistant", %{"text" => "", "evals" => [e("p1")], "seen" => List.last(live)["id"]})]
      assert {:ok, %{"results" => [%{"id" => "p1"}], "reply" => %{"text" => "done:" <> _}}} = Cultivar.Canary.run(log, promoting, "p1", "abc")
    end
  end

  describe "where to cut" do
    test "nothing to cut when everything fits in the kept part" do
      events = [msg("a"), reply("b"), msg("c")]
      assert {:nothing, _} = Cultivar.Compact.plan(events, keep_tokens: 1_000)
    end

    test "the newest part is kept, and the cut is after the last event that no longer fits" do
      events = [msg(big(400), "m1"), reply(big(400)), msg(big(400), "m3"), reply(big(400)), msg(big(400), "m5")]
      # 150 tokens = 600 chars: only the newest two messages' worth fits, so m3's reply is the last covered.
      assert {:ok, %{covers: covers, kept: 1}} = Cultivar.Compact.plan(events, keep_tokens: 150)
      assert covers == Enum.at(events, 3)["id"]
    end

    test "a cut never separates a reply from the results of its evals" do
      m1 = msg(big(400), "m1")
      a = reply("", [e("e1"), e("e2")], "m1")
      r1 = result("e1", big(400))
      r2 = result("e2", big(400))
      m2 = msg("last", "m2")
      events = [m1, a, r1, r2, m2]

      for keep <- [1, 50, 120, 200, 260] do
        case Cultivar.Compact.plan(events, keep_tokens: keep) do
          {:ok, %{index: k}} -> assert k in [0, 3, 4], "cut at #{k} with keep #{keep}"
          {:nothing, _} -> :ok
        end
      end

      # A reply whose results are not all there yet is never covered.
      open = [m1, a, r1]
      assert {:ok, %{index: 0}} = Cultivar.Compact.plan(open, keep_tokens: 1)
    end

    test "a message that arrived while the model was thinking is not cut away from the reply that saw an earlier event" do
      m1 = msg(big(400), "m1")
      a = reply("", [e("e1")], "m1")
      r = result("e1", big(400))
      arrived = msg(big(400), "arrived")
      b = reply("B", [], r["id"])
      events = [m1, a, r, arrived, b]
      # View order: m1 a r b arrived. Log index 3 (arrived) is not a clean cut: b is before it in the view.
      for keep <- [1, 30, 100, 150, 250] do
        case Cultivar.Compact.plan(events, keep_tokens: keep) do
          {:ok, %{index: k}} -> assert k in [0, 2, 4]
          {:nothing, _} -> :ok
        end
      end
    end

    test "a cut in the middle of a turn is allowed" do
      events = [msg("go", "m1"), reply("", [e("e1")], "m1"), result("e1", big(4_000)), reply("", [e("e2")]), result("e2", big(4_000)), reply("", [e("e3")]), result("e3", big(4_000))]
      assert {:ok, %{index: k}} = Cultivar.Compact.plan(events, keep_tokens: 1_500)
      assert k in [2, 4]
    end

    test "the second cut starts after the first and covers only what is new" do
      events = [msg(big(400), "m1"), reply(big(400)), msg(big(400), "m3"), compacted("m3"), reply(big(400)), msg(big(400), "m6")]
      assert {:ok, %{index: 4}} = Cultivar.Compact.plan(events, keep_tokens: 120)
      assert {:nothing, _} = Cultivar.Compact.plan(events, keep_tokens: 10_000)
    end
  end

  describe "mechanical facts" do
    test "come from the covered events" do
      events = [
        msg("a"),
        ev("event", %{"k" => 1}),
        reply("", [e("e1"), e("e2")]),
        result("e1", "x"),
        result("e2", "y"),
        ev("code_changed", %{"commit" => "c1", "summary" => "first", "files" => ["lib/a.ex", "test/a_test.exs"]}),
        ev("code_changed", %{"commit" => "c2", "summary" => "second", "files" => ["lib/a.ex", "README.md"]}),
        ev("code_changed", %{"commit" => "c3", "summary" => "old note without files"})
      ]

      assert %{"events" => 8, "messages" => 2, "replies" => 1, "evals" => 2, "files" => ["lib/a.ex", "test/a_test.exs", "README.md"], "commits" => [%{"commit" => "c1", "summary" => "first"}, %{"commit" => "c2"}, %{"commit" => "c3"}]} =
               Cultivar.Compact.facts(events)
    end
  end

  describe "usage and requests are derived from the log" do
    test "context size is one number for both backends" do
      assert 150 == Cultivar.Model.context_size(%{"usage" => %{"input_tokens" => 10, "cache_read_input_tokens" => 100, "cache_creation_input_tokens" => 40, "output_tokens" => 5}})
      assert 10 == Cultivar.Model.context_size(%{"usage" => %{"input_tokens" => 10}})
      assert 77 == Cultivar.Model.context_size(%{"usage" => %{"prompt_tokens" => 77, "completion_tokens" => 5}})
      assert nil == Cultivar.Model.context_size(%{})
      assert nil == Cultivar.Model.context_size(%{"usage" => nil})
    end

    test "a request is outstanding until a later compacted or compact_skipped event" do
      r = ev("compact_request", %{"focus" => "f"})
      assert Cultivar.Compact.requested?([msg("a"), r])
      refute Cultivar.Compact.requested?([r, ev("compacted", %{})])
      refute Cultivar.Compact.requested?([r, ev("compact_skipped", %{})])
      assert [%{"body" => %{"focus" => "g"}}] = Cultivar.Compact.outstanding([r, ev("compact_skipped", %{}), ev("compact_request", %{"focus" => "g"})])
    end

    test "the last reported size ignores calls from before the latest compaction attempt" do
      a = fn n -> ev("assistant", %{"text" => "", "evals" => []}, %{"usage" => %{"input_tokens" => n}}) end

      assert 500 == Cultivar.Compact.last_size([a.(100), a.(500)])
      assert nil == Cultivar.Compact.last_size([a.(500), ev("compacted", %{})])
      assert nil == Cultivar.Compact.last_size([a.(500), ev("compact_skipped", %{})])
      assert 7 == Cultivar.Compact.last_size([a.(500), ev("compacted", %{}), a.(7)])
      assert nil == Cultivar.Compact.last_size([msg("a")])
    end

    test "too-long errors are recognised" do
      assert Cultivar.Compact.too_long?({:http, 400, ~s({"error":{"message":"prompt is too long: 250000 tokens > 200000 maximum"}})})
      assert Cultivar.Compact.too_long?({:http, 400, ~s({"error":{"code":"context_length_exceeded"}})})
      refute Cultivar.Compact.too_long?({:http, 400, "bad request"})
      refute Cultivar.Compact.too_long?({:http, 500, "prompt is too long"})
      refute Cultivar.Compact.too_long?(:fake_failure)
    end
  end

  describe "in a running loop" do
    test "/compact compacts at once when idle, with the focus, and the log stays whole" do
      log = T.log()
      T.message(log, "first " <> big(400))
      T.await(log, &(length(T.texts(&1)) == 1))
      before = Cultivar.Log.read(log)

      with_settings([compact_keep_tokens: 20], fn ->
        assert :ok = Cultivar.Console.handle_line("/compact only the API", log)
        c = wait(log)
        assert %{"type" => "compacted", "body" => %{"trigger" => "request", "requests" => [_], "facts" => %{"messages" => 1}} = body, "extra" => extra} = c
        assert body["summary"] =~ "fake summary"
        assert body["summary"] =~ "FOCUS: only the API"
        assert extra["context_size_before"] > 0
        assert Map.has_key?(extra, "usage")
        # Everything that was in the log is still there, unchanged, before the new events.
        assert Enum.take(Cultivar.Log.read(log), length(before)) == before
        refute Cultivar.Compact.requested?(Cultivar.Log.read(log))
      end)
    end

    test "/compact with nothing to cut says so and changes nothing" do
      log = T.log()
      T.message(log, "short")
      T.await(log, &(length(T.texts(&1)) == 1))
      Cultivar.Console.handle_line("/compact", log)
      assert %{"type" => "compact_skipped", "body" => %{"reason" => reason, "failed" => false}} = wait(log)
      assert reason =~ "fits"
      assert Cultivar.Console.render(%{"type" => "compact_skipped", "body" => %{"reason" => reason}}) =~ "[compaction skipped]"
      events = Cultivar.Log.read(log)
      assert length(Cultivar.Context.messages(events)) == 2
    end

    test "a failed summary call leaves the log usable and the request answered" do
      log = T.log()
      T.message(log, "first " <> big(400))
      T.await(log, &(length(T.texts(&1)) == 1))

      with_settings([compact_keep_tokens: 20], fn ->
        Cultivar.Console.handle_line("/compact FAKE_FAIL", log)
        assert %{"type" => "compact_skipped", "body" => %{"failed" => true, "reason" => "the summary call failed" <> _}} = wait(log)
        refute Cultivar.Compact.requested?(Cultivar.Log.read(log))
        T.message(log, "still alive")
        T.await(log, &("echo: still alive" in T.texts(&1)))
        assert Enum.all?(Cultivar.Log.read(log), &(&1["type"] != "compacted"))
      end)
    end

    test "if the model asks for evals while summarising, they are ignored and its text is used" do
      log = T.log()
      T.message(log, "first " <> big(400))
      T.await(log, &(length(T.texts(&1)) == 1))

      with_settings([compact_keep_tokens: 20], fn ->
        Cultivar.Console.handle_line("/compact FAKE_EVAL", log)
        assert %{"type" => "compacted", "body" => %{"summary" => "Summary text."}} = wait(log)
        events = Cultivar.Log.read(log)
        refute Enum.any?(events, &(&1["type"] == "eval_result"))
        refute Enum.any?(events, &(&1["type"] == "assistant" and &1["body"]["evals"] != []))
      end)
    end

    test "a request made from inside an eval is performed between steps, and the turn carries on" do
      log = T.log()
      T.message(log, "first " <> big(400))
      T.await(log, &(length(T.texts(&1)) == 1))

      with_settings([compact_keep_tokens: 20], fn ->
        T.message(log, "eval: Cultivar.Compact.request(\"from an eval\") |> elem(0)")
        events = T.await(log, fn events -> Enum.any?(events, &(&1["type"] == "compacted")) and "done: => :ok" in T.texts(events) && events end)
        types = T.types(events)
        c = Enum.find_index(types, &(&1 == "compacted"))
        result = Enum.find_index(types, &(&1 == "eval_result"))
        assert result < c
        assert Enum.at(events, c)["body"]["summary"] =~ "FOCUS: from an eval"
      end)
    end

    test "size: compacts before a model call when the last reported size is high, in the middle of a turn" do
      log = T.log()

      with_settings([fake_usage: true, compact_at: 300, compact_keep_tokens: 30], fn ->
        T.message(log, "first")
        T.await(log, &(length(T.texts(&1)) == 1))
        refute Enum.any?(Cultivar.Log.read(log), &(&1["type"] == "compacted"))

        T.message(log, "eval: \"mid-turn\" # " <> big(2_000))
        events = T.await(log, fn events -> Enum.any?(events, &(&1["type"] == "compacted")) and "done: => \"mid-turn\"" in T.texts(events) && events end)

        types = T.types(events)
        assert %{"body" => %{"trigger" => "size"}, "extra" => %{"context_size_before" => before}} = Enum.find(events, &(&1["type"] == "compacted"))
        assert before > 300
        # Between the eval's result and the reply that follows it.
        assert Enum.find_index(types, &(&1 == "eval_result")) < Enum.find_index(types, &(&1 == "compacted"))
        # The turn's reply and result are in the view after the summary, and no second compaction followed.
        assert [%{text: "[The earlier part" <> _} | rest] = Cultivar.Context.build(log, events).messages
        assert Enum.any?(rest, &(&1.role == "result"))
        assert length(Enum.filter(events, &(&1["type"] == "compacted"))) == 1
      end)
    end

    test "size: does not compact below the setting" do
      log = T.log()

      with_settings([fake_usage: true, compact_at: 100_000, compact_keep_tokens: 30], fn ->
        T.message(log, "first " <> big(2_000))
        T.await(log, &(length(T.texts(&1)) == 1))
        T.message(log, "second")
        T.await(log, &(length(T.texts(&1)) == 2))
        assert compactions(Cultivar.Log.read(log)) == []
      end)
    end

    test "a second compaction asks the model to update the first summary" do
      log = T.log()

      with_settings([compact_keep_tokens: 20], fn ->
        T.message(log, "first " <> big(400))
        T.await(log, &(length(T.texts(&1)) == 1))
        Cultivar.Compact.request(log, nil)
        wait(log)
        T.message(log, "second " <> big(400))
        T.await(log, &(length(T.texts(&1)) == 2))
        Cultivar.Compact.request(log, nil)
        events = T.await(log, &(length(Enum.filter(&1, fn e -> e["type"] == "compacted" end)) == 2 && &1))
        [first, second] = Enum.filter(events, &(&1["type"] == "compacted"))
        refute first["body"]["summary"] =~ "(updated)"
        assert second["body"]["summary"] =~ "(updated)"
        assert second["body"]["facts"]["events"] > first["body"]["facts"]["events"]
        assert [%{text: text} | _] = Cultivar.Context.build(log, events).messages
        assert text =~ "(updated)"
      end)
    end

    test "too long: compacts and retries once" do
      log = T.log()

      with_settings([compact_keep_tokens: 20], fn ->
        T.message(log, "first " <> big(400))
        T.await(log, &(length(T.texts(&1)) == 1))
        T.message(log, "toolong " <> big(400))
        events = T.await(log, fn events -> Enum.any?(events, &(&1["type"] == "compacted")) and "echo: toolong " <> big(400) in T.texts(events) && events end)
        assert %{"body" => %{"trigger" => "too_long"}} = Enum.find(events, &(&1["type"] == "compacted"))
        refute Enum.any?(events, &(&1["type"] == "error"))
      end)
    end

    test "too long with nothing to cut ends the turn with an error" do
      log = T.log()
      T.message(log, "toolong")
      events = T.await(log, &Enum.find(&1, fn e -> e["type"] == "error" end) && &1)
      assert Enum.find(events, &(&1["type"] == "error"))["body"]["reason"] =~ "could not be compacted"
    end

    test "a request is picked up again by a loop that starts later" do
      log = T.log()
      T.message(log, "first " <> big(400))
      T.await(log, &(length(T.texts(&1)) == 1))
      {:ok, _} = Cultivar.Log.append(Cultivar.Event.new(log, "console", "compact_request", %{}))
      assert Cultivar.Loop.work?(Cultivar.Log.read(log))
    end
  end
  describe "reasoning blocks across a compaction" do
    defp thinking_reply(text, tag, ok \\ true) do
      sha = Cultivar.Model.Anthropic.system_sha("sys")
      content = [%{"type" => "thinking", "thinking" => tag, "signature" => "sig-" <> tag}, %{"type" => "text", "text" => text}]
      ev("assistant", %{"text" => text, "evals" => [], "seen" => nil}, %{"content" => content, "system_sha" => sha, "tools_sha" => Cultivar.Model.Anthropic.tools_sha(), "reasoning_ok" => ok})
    end

    test "replies made before the latest compaction lose their reasoning on the wire; later ones keep it" do
      m1 = msg("one", "m1")
      before = thinking_reply("before", "old")
      m2 = msg("two", "m2")
      c = compacted("m1")
      after_c = thinking_reply("after", "new")
      m3 = msg("three", "m3")
      events = [m1, before, m2, c, after_c, m3]

      view = %{Cultivar.Context.build("l", events) | system: "sys"}
      by_text = for %{role: "assistant"} = m <- view.messages, into: %{}, do: {m.text, m}
      assert by_text["before"][:stale_reasoning] == true
      refute Map.has_key?(by_text["after"], :stale_reasoning)
      wire = Cultivar.Model.Anthropic.to_wire(view)
      blocks = wire["messages"] |> Enum.flat_map(& &1["content"])
      refute Enum.any?(blocks, &(&1["thinking"] == "old"))
      assert Enum.any?(blocks, &(&1["thinking"] == "new"))
      assert Enum.any?(blocks, &(&1["text"] == "before"))

      # A reply made after the compaction by the drop-all-reasoning fallback, or by code that did not record
      # whether the request was clean, has reasoning bound to a request that had none: it is not sent either.
      for ok <- [false, nil] do
        late = thinking_reply("late", "late", ok)
        v = %{Cultivar.Context.build("l", events ++ [late]) | system: "sys"}
        blocks = Cultivar.Model.Anthropic.to_wire(v)["messages"] |> Enum.flat_map(& &1["content"])
        refute Enum.any?(blocks, &(&1["thinking"] == "late"))
        assert Enum.any?(blocks, &(&1["text"] == "late"))
        assert Enum.any?(blocks, &(&1["thinking"] == "new"))
      end

      # Without a compaction nothing is dropped.
      plain = Cultivar.Model.Anthropic.to_wire(%{Cultivar.Context.build("l", [m1, before, m2]) | system: "sys"})
      assert Enum.any?(Enum.flat_map(plain["messages"], & &1["content"]), &(&1["thinking"] == "old"))

      # A second compaction makes the earlier "after" stale too.
      view2 = %{Cultivar.Context.build("l", events ++ [compacted("m2", "S2")]) | system: "sys"}
      refute Enum.any?(Enum.flat_map(Cultivar.Model.Anthropic.to_wire(view2)["messages"], & &1["content"]), &(&1["thinking"] in ["old", "new"]))
    end
  end
  describe "a crash in a compaction" do
    test "/compact with a broken setting is recorded as a failed skip and the loop carries on" do
      log = T.log()
      T.message(log, "first " <> big(400))
      T.await(log, &(length(T.texts(&1)) == 1))

      # A nil setting makes `plan` crash (nil * 4), as it once did for real.
      with_settings([compact_keep_tokens: nil], fn ->
        Cultivar.Console.handle_line("/compact", log)
        assert %{"type" => "compact_skipped", "body" => %{"reason" => reason, "failed" => true, "requests" => [_]}} = wait(log)
        assert reason =~ "compaction crashed"
        refute Cultivar.Compact.requested?(Cultivar.Log.read(log))

        T.message(log, "second")
        events = T.await(log, &(length(T.texts(&1)) == 2 && &1))
        assert length(compactions(events)) == 1
        refute Enum.any?(events, &(&1["type"] == "error"))
      end)
    end

    test "size trigger: a crash does not kill the turn and is not retried on every step" do
      log = T.log()

      with_settings([fake_usage: true, compact_at: 300, compact_keep_tokens: nil], fn ->
        T.message(log, "first")
        T.await(log, &(length(T.texts(&1)) == 1))
        T.message(log, "eval: \"mid-turn\" # " <> big(2_000))
        events = T.await(log, fn events -> "done: => \"mid-turn\"" in T.texts(events) && events end)
        assert [%{"type" => "compact_skipped", "body" => %{"failed" => true, "trigger" => "size", "reason" => "compaction crashed" <> _}}] = compactions(events)
        refute Enum.any?(events, &(&1["type"] == "error"))
      end)
    end
  end
end
