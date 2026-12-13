defmodule Molt.LoopTest do
  use ExUnit.Case

  defp ev(type, id, body \\ %{}, source \\ "console"), do: %{"id" => id, "type" => type, "source" => source, "body" => body}

  describe "pending?/1" do
    test "an empty log has nothing to do" do
      refute Molt.Loop.pending?([])
    end

    test "a message nobody has answered is pending" do
      assert Molt.Loop.pending?([ev("message", "1")])
    end

    test "a final reply that saw the message settles it" do
      refute Molt.Loop.pending?([ev("message", "1"), ev("assistant", "2", %{"evals" => [], "seen" => "1"})])
    end

    test "a message that arrived after the reply's view is pending" do
      events = [ev("message", "1"), ev("message", "2"), ev("assistant", "3", %{"evals" => [], "seen" => "1"})]
      assert Molt.Loop.pending?(events)
    end

    test "a turn cut off after asking for an eval, or after its result, is pending" do
      asked = [ev("message", "1"), ev("assistant", "2", %{"evals" => [%{"id" => "e"}], "seen" => "1"})]
      assert Molt.Loop.pending?(asked)
      assert Molt.Loop.pending?(asked ++ [ev("eval_result", "3", %{"id" => "e"})])
    end

    test "an error or a cancellation ends the turn until something new arrives" do
      for type <- ["error", "cancelled"] do
        events = [ev("message", "1"), ev("assistant", "2", %{"evals" => [%{"id" => "e"}], "seen" => "1"}), ev(type, "3", %{"seen" => "2"})]
        refute Molt.Loop.pending?(events)
        assert Molt.Loop.pending?(events ++ [ev("message", "4")])
      end
    end

    test "events that are not addressed to the loop do not wake it" do
      settled = [ev("message", "1"), ev("assistant", "2", %{"evals" => [], "seen" => "1"})]
      refute Molt.Loop.pending?(settled ++ [ev("code_changed", "3", %{}, "promoter"), ev("cancel", "4")])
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
      T.message(log, "sleep: 300")
      Process.sleep(50)
      T.message(log, "second")
      assert T.await(log, &(T.texts(&1) == ["slept", "echo: second"]))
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
      T.message(log, "sleep: 60000")
      Process.sleep(100)
      Molt.Router.deliver(%{"log" => log, "source" => "console", "type" => "cancel"})
      assert T.await(log, &("cancelled" in T.types(&1)))
      T.message(log, "still there?")
      assert T.await(log, &(T.texts(&1) == ["echo: still there?"]))
    end

    test "cancel stops a running eval, which is then recorded as interrupted" do
      log = T.log()
      name = :"cancel_probe_#{System.unique_integer([:positive])}"
      T.message(log, "eval: Process.register(self(), #{inspect(name)}); Process.sleep(60_000)")
      T.await(log, fn _ -> Process.whereis(name) end)
      Molt.Router.deliver(%{"log" => log, "source" => "console", "type" => "cancel"})
      T.await(log, fn _ -> Process.whereis(name) == nil end)
      T.message(log, "next")
      events = T.await(log, &(T.texts(&1) == ["echo: next"] && &1))
      assert [%{"body" => %{"ok" => false, "error" => "interrupted" <> _}}] = Enum.filter(events, &(&1["type"] == "eval_result"))
    end

    test "a turn that dies is picked up again from the log" do
      log = T.log()
      T.message(log, "sleep: 400")
      [{loop, _}] = T.await(log, fn _ -> Registry.lookup(Molt.Loops, log) |> Enum.filter(fn {pid, _} -> :sys.get_state(pid).task end) end) |> List.wrap()
      Process.exit(:sys.get_state(loop).task.pid, :kill)
      assert T.await(log, &(T.texts(&1) == ["slept"]))
    end

    test "gives up on a turn that keeps dying" do
      log = T.log()
      T.message(log, "sleep: 60000")

      for _ <- 1..3 do
        task = T.await(log, fn _ -> with [{pid, _}] <- Registry.lookup(Molt.Loops, log), %Task{pid: task} <- :sys.get_state(pid).task, do: task, else: (_ -> nil) end)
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

    test "a log left unanswered is picked up when loops are resumed" do
      log = T.log()
      Molt.Log.append(Molt.Event.new(log, "console", "message", %{"text" => "left over"}))
      assert Registry.lookup(Molt.Loops, log) == []
      Molt.Router.resume_all()
      assert T.await(log, &(T.texts(&1) == ["echo: left over"]))
    end

    test "keeps working after a code change is announced" do
      log = T.log()
      T.message(log, "one")
      T.await(log, &(T.texts(&1) == ["echo: one"]))
      Molt.Log.append(Molt.Event.new(log, "promoter", "code_changed", %{"commit" => "abc", "summary" => "x"}))
      T.message(log, "two")
      assert T.await(log, &(T.texts(&1) == ["echo: one", "echo: two"]))
    end
  end
end
