defmodule Cultivar.LoopTest do
  use ExUnit.Case

  defp ev(type, id, body \\ %{}, source \\ "console"), do: %{"id" => id, "type" => type, "source" => source, "body" => body}

  describe "pending?/1" do
    test "an empty log has nothing to do" do
      refute Cultivar.Loop.pending?([])
    end

    test "a message nobody has answered is pending" do
      assert Cultivar.Loop.pending?([ev("message", "1")])
    end

    test "a final reply that saw the message settles it" do
      refute Cultivar.Loop.pending?([ev("message", "1"), ev("assistant", "2", %{"evals" => [], "seen" => "1"})])
    end

    test "a message that arrived after the reply's view is pending" do
      events = [ev("message", "1"), ev("message", "2"), ev("assistant", "3", %{"evals" => [], "seen" => "1"})]
      assert Cultivar.Loop.pending?(events)
    end

    test "a turn cut off after asking for an eval, or after its result, is pending" do
      asked = [ev("message", "1"), ev("assistant", "2", %{"evals" => [%{"id" => "e"}], "seen" => "1"})]
      assert Cultivar.Loop.pending?(asked)
      assert Cultivar.Loop.pending?(asked ++ [ev("eval_result", "3", %{"id" => "e"})])
    end

    test "an error or a cancellation ends the turn until something new arrives" do
      for type <- ["error", "cancelled"] do
        events = [ev("message", "1"), ev("assistant", "2", %{"evals" => [%{"id" => "e"}], "seen" => "1"}), ev(type, "3", %{"seen" => "2"})]
        refute Cultivar.Loop.pending?(events)
        assert Cultivar.Loop.pending?(events ++ [ev("message", "4")])
      end
    end

    test "events that are not addressed to the loop do not wake it" do
      settled = [ev("message", "1"), ev("assistant", "2", %{"evals" => [], "seen" => "1"})]
      refute Cultivar.Loop.pending?(settled ++ [ev("code_changed", "3", %{}, "promoter"), ev("cancel", "4")])
    end
  end

  describe "a running loop" do
    test "answers a message" do
      log = T.log()
      T.message(log, "hello")
      assert T.await(log, &(T.texts(&1) == ["echo: hello"]))
    end

    test "runs an eval and gives the model the result" do
      log = T.log()
      T.message(log, ~s|eval: IO.puts("out"); 6 * 7|)
      events = T.await(log, &(T.texts(&1) != [] && &1))
      assert T.types(events) == ["message", "assistant", "eval_result", "assistant"]
      assert [_, %{"body" => %{"evals" => [%{"id" => id}]}}, %{"source" => "eval", "body" => %{"id" => id, "ok" => true}}, _] = events
      assert T.texts(events) == ["done: out\n=> 42"]
    end

    test "answers a message that arrives while it is busy" do
      log = T.log()
      key = T.hold_key()
      T.message(log, "hold: #{key}")
      T.await_held(key)
      T.message(log, "second")
      T.release(key)
      assert T.await(log, &(T.texts(&1) == ["held", "echo: second"]))
    end

    test "a model error ends the turn, and the next message still works" do
      log = T.log()
      T.message(log, "fail")
      assert T.await(log, &("error" in T.types(&1)))
      T.message(log, "again")
      assert T.await(log, &(T.texts(&1) == ["echo: again"]))
    end

    test "cancel stops a turn that is waiting on the model" do
      log = T.log()
      key = T.hold_key()
      T.message(log, "hold: #{key}")
      T.await_held(key)
      Cultivar.Router.deliver(%{"log" => log, "source" => "console", "type" => "cancel"})
      assert T.await(log, &("cancelled" in T.types(&1)))
      T.message(log, "still there?")
      assert T.await(log, &(T.texts(&1) == ["echo: still there?"]))
    end

    test "cancel stops a running eval, which is then recorded as interrupted" do
      log = T.log()
      name = :"cancel_probe_#{System.unique_integer([:positive])}"
      T.message(log, "eval: Process.register(self(), #{inspect(name)}); Process.sleep(60_000)")
      T.await(log, fn _ -> Process.whereis(name) end)
      Cultivar.Router.deliver(%{"log" => log, "source" => "console", "type" => "cancel"})
      T.await(log, fn _ -> Process.whereis(name) == nil end)
      T.message(log, "next")
      events = T.await(log, &(T.texts(&1) == ["echo: next"] && &1))
      assert [%{"body" => %{"ok" => false, "error" => "interrupted" <> _}}] = Enum.filter(events, &(&1["type"] == "eval_result"))
    end

    test "a turn that dies is picked up again from the log" do
      log = T.log()
      key = T.hold_key()
      T.message(log, "hold: #{key}")
      T.await_held(key)
      [{loop, _}] = T.await(log, fn _ -> Registry.lookup(Cultivar.Loops, log) |> Enum.filter(fn {pid, _} -> :sys.get_state(pid).task end) end) |> List.wrap()
      Process.exit(:sys.get_state(loop).task.pid, :kill)
      # The turn that is started again finds the key released and answers at once.
      T.release(key)
      assert T.await(log, &(T.texts(&1) == ["held"]))
    end

    test "gives up on a turn that keeps dying" do
      log = T.log()
      T.message(log, "sleep: 60000")

      for _ <- 1..3 do
        task = T.await(log, fn _ -> with [{pid, _}] <- Registry.lookup(Cultivar.Loops, log), %Task{pid: task} <- :sys.get_state(pid).task, do: task, else: (_ -> nil) end)
        Process.exit(task, :kill)
        T.await(log, fn _ -> not Process.alive?(task) end)
        Process.sleep(30)
      end

      assert T.await(log, &Enum.find(&1, fn e -> e["type"] == "error" and e["body"]["reason"] =~ "crashed 3 times" end))
    end

    test "stops a turn that takes too many steps" do
      T.with_env(:max_steps_per_turn, 1, fn ->
        log = T.log()
        T.message(log, "eval: 1")
        assert T.await(log, &Enum.find(&1, fn e -> e["type"] == "error" and e["body"]["reason"] == "step limit reached" end))
      end)
    end

    test "refuses eval to a loop that has read untrusted content" do
      log = T.log()
      T.message(log, "eval: File.write!(\"/tmp/should-not-exist-#{log}\", \"x\")", "webhook")
      events = T.await(log, &(T.texts(&1) != [] && &1))
      assert [%{"body" => %{"ok" => false, "error" => "refused" <> _}}] = Enum.filter(events, &(&1["type"] == "eval_result"))
      refute File.exists?("/tmp/should-not-exist-#{log}")
    end

    test "refuses the evals of a reply that carries a provider-run tool's results, and the log stays tainted" do
      log = T.log()
      T.message(log, "websearch-eval: File.write!(\"/tmp/should-not-exist-#{log}\", \"x\")")
      events = T.await(log, &(T.texts(&1) != [] && &1))
      assert [%{"body" => %{"ok" => false, "error" => "refused" <> _}}] = Enum.filter(events, &(&1["type"] == "eval_result"))
      refute File.exists?("/tmp/should-not-exist-#{log}")

      # A later message from the owner does not clean the log: eval stays refused.
      T.message(log, "eval: 1 + 1")
      events = T.await(log, &(Enum.count(&1, fn e -> e["type"] == "eval_result" end) == 2 && &1))
      assert [_, %{"body" => %{"ok" => false, "error" => "refused" <> _}}] = Enum.filter(events, &(&1["type"] == "eval_result"))
    end

    test "a log left unanswered is picked up when loops are resumed" do
      log = T.log()
      Cultivar.Log.append(Cultivar.Event.new(log, "console", "message", %{"text" => "left over"}))
      assert Registry.lookup(Cultivar.Loops, log) == []
      Cultivar.Router.resume_all()
      assert T.await(log, &(T.texts(&1) == ["echo: left over"]))
    end

    test "keeps working after a code change is announced" do
      log = T.log()
      T.message(log, "one")
      T.await(log, &(T.texts(&1) == ["echo: one"]))
      Cultivar.Log.append(Cultivar.Event.new(log, "promoter", "code_changed", %{"commit" => "abc", "summary" => "x"}))
      T.message(log, "two")
      assert T.await(log, &(T.texts(&1) == ["echo: one", "echo: two"]))
    end
  
    test "runs the evals of a reply the canary obtained, exactly once" do
      log = T.log()
      first = Cultivar.Event.new(log, "console", "message", %{"text" => "go"})
      reply = Cultivar.Event.new(log, "model", "assistant", %{"text" => "", "evals" => [%{"id" => "d1", "code" => "40 + 2"}], "seen" => first["id"], "deferred" => true})
      for event <- [first, reply], do: Cultivar.Log.append(event)

      Cultivar.Router.ensure_loop(log)
      events = T.await(log, &(T.texts(&1) == ["done: => 42"] && &1))
      assert T.types(events) == ["message", "assistant", "evals_started", "eval_result", "assistant"]
      assert Enum.count(events, &(&1["type"] == "eval_result")) == 1
    end

    test "does not run them again if a crash cut them off: they are marked interrupted" do
      log = T.log()
      first = Cultivar.Event.new(log, "console", "message", %{"text" => "go"})
      marker = Path.join(System.tmp_dir!(), "cultivar-deferred-#{System.unique_integer([:positive])}")
      reply = Cultivar.Event.new(log, "model", "assistant", %{"text" => "", "evals" => [%{"id" => "d1", "code" => "File.write!(#{inspect(marker)}, \"ran\")"}], "seen" => first["id"], "deferred" => true})
      started = Cultivar.Event.new(log, "loop", "evals_started", %{"assistant" => reply["id"]})
      for event <- [first, reply, started], do: Cultivar.Log.append(event)

      Cultivar.Router.ensure_loop(log)
      events = T.await(log, &(T.texts(&1) != [] && &1))
      assert [%{"body" => %{"ok" => false, "error" => "interrupted" <> _}}] = Enum.filter(events, &(&1["type"] == "eval_result"))
      refute File.exists?(marker)
    end

    test "when an eval ends by promoting, the turn continues from what was handed over and adds nothing of its own" do
      log = T.log()

      # Stands in for the promoter: writes the eval's result and the model's next reply, then ends the eval.
      hand_over =
        ~s|t = Process.get(:cultivar_turn); seen = List.last(Cultivar.Log.read(t.log))["id"]; | <>
          ~s|Cultivar.Log.append(Cultivar.Event.new(t.log, "eval", "eval_result", %{"id" => t.eval_id, "ok" => true, "text" => "promoted"})); | <>
          ~s|Cultivar.Log.append(Cultivar.Event.new(t.log, "model", "assistant", %{"text" => "reply from the canary", "evals" => [], "seen" => seen})); | <>
          ~s|exit({:cultivar_exec, "abc"})|

      T.message(log, "eval: " <> hand_over)
      events = T.await(log, &(T.texts(&1) == ["reply from the canary"] && &1))
      Process.sleep(100)
      assert T.types(Cultivar.Log.read(log)) == ["message", "assistant", "eval_result", "assistant"]
      assert [%{"body" => %{"text" => "promoted"}}] = Enum.filter(events, &(&1["type"] == "eval_result"))

      T.message(log, "still here?")
      assert T.await(log, &(T.texts(&1) == ["reply from the canary", "echo: still here?"]))
    end

    test "after such a hand-over, sibling evals of the same reply are not run" do
      log = T.log()
      marker = Path.join(System.tmp_dir!(), "cultivar-sibling-#{System.unique_integer([:positive])}")
      first = Cultivar.Event.new(log, "console", "message", %{"text" => "go"})

      promoting =
        ~s|t = Process.get(:cultivar_turn); seen = List.last(Cultivar.Log.read(t.log))["id"]; | <>
          ~s|for id <- [t.eval_id, "s2"], do: Cultivar.Log.append(Cultivar.Event.new(t.log, "eval", "eval_result", %{"id" => id, "ok" => id == t.eval_id, "text" => "handed over"})); | <>
          ~s|Cultivar.Log.append(Cultivar.Event.new(t.log, "model", "assistant", %{"text" => "after", "evals" => [], "seen" => seen})); exit({:cultivar_exec, "abc"})|

      evals = [%{"id" => "s1", "code" => promoting}, %{"id" => "s2", "code" => "File.write!(#{inspect(marker)}, \"ran\")"}]
      reply = Cultivar.Event.new(log, "model", "assistant", %{"text" => "", "evals" => evals, "seen" => first["id"], "deferred" => true})
      for event <- [first, reply], do: Cultivar.Log.append(event)

      Cultivar.Router.ensure_loop(log)
      T.await(log, &(T.texts(&1) == ["after"]))
      Process.sleep(100)
      refute File.exists?(marker)
    end
  end

  describe "failures after a promotion" do
    defp promoted_from(log, at \\ System.os_time(:second)) do
      path = Path.join(Cultivar.Config.get(:data_dir), "last_promotion.json")
      File.write!(path, JSON.encode!(%{"commit" => "0123456789abcdef", "summary" => "a risky change", "log" => log, "at" => at, "reported" => []}))
      on_exit(fn -> File.rm(path) end)
    end

    test "are reported to the conversation that made the change, once per failing conversation" do
      owner = T.log()
      promoted_from(owner)
      other = T.log()

      T.message(other, "fail")
      T.await(other, &("error" in T.types(&1)))
      report = T.await(owner, &Enum.find(&1, fn e -> e["source"] == "promoter" and e["type"] == "message" end))
      assert report["body"]["text"] =~ "A turn in another conversation (#{other}) failed"
      assert report["body"]["text"] =~ "0123456789ab (a risky change)"
      assert report["body"]["text"] =~ ":fake_failure"
      # The report is a message, so the owner's loop wakes and answers it.
      assert T.await(owner, &(T.texts(&1) != []))

      T.message(other, "fail")
      T.await(other, &(Enum.count(T.types(&1), fn t -> t == "error" end) == 2))
      Process.sleep(100)
      assert Enum.count(Cultivar.Log.read(owner), &(&1["source"] == "promoter")) == 1
    end

    test "are not reported for the promoting conversation itself, or long after the change" do
      own = T.log()
      promoted_from(own)
      T.message(own, "fail")
      T.await(own, &("error" in T.types(&1)))
      Process.sleep(100)
      refute Enum.any?(Cultivar.Log.read(own), &(&1["source"] == "promoter"))

      owner = T.log()
      promoted_from(owner, System.os_time(:second) - 3_600)
      other = T.log()
      T.message(other, "fail")
      T.await(other, &("error" in T.types(&1)))
      Process.sleep(100)
      assert Cultivar.Log.read(owner) == []
    end
  end
end
