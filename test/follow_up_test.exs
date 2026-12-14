defmodule Cultivar.FollowUpTest do
  use ExUnit.Case

  defp queue(log, text, source \\ "console") do
    {:ok, event} = Cultivar.Router.deliver(%{"log" => log, "source" => source, "type" => "queued", "body" => %{"text" => text}})
    event
  end

  # True while the log's loop has a turn running.
  defp busy?(log) do
    match?([{pid, _}] when is_pid(pid), Registry.lookup(Cultivar.Loops, log)) and
      (fn -> [{pid, _}] = Registry.lookup(Cultivar.Loops, log); :sys.get_state(pid).task != nil end).()
  end

  defp await_busy(log), do: T.await(log, fn _ -> busy?(log) end)

  defp delivered(events), do: for(%{"type" => "message", "extra" => %{"delivered_from" => from}} = e <- events, do: {from, e})

  describe "the log design" do
    defp ev(type, id, body \\ %{}, source \\ "console"), do: %{"id" => id, "type" => type, "source" => source, "body" => body, "log" => "l", "extra" => %{}}

    test "a queued event does not make a loop pending, but is work to deliver" do
      events = [ev("queued", "q", %{"text" => "later"})]
      refute Cultivar.Loop.pending?(events)
      assert Cultivar.Loop.work?(events)
      assert Cultivar.Loop.undelivered(events) == events
      refute Cultivar.Event.wake?(hd(events))
    end

    test "'seen' is unchanged: a queued event after a reply's view does not make a turn pending" do
      events = [ev("message", "1"), ev("assistant", "2", %{"evals" => [], "seen" => "1"}), ev("queued", "3")]
      refute Cultivar.Loop.pending?(events)
      # And a reply may have seen a queued event, like any event.
      refute Cultivar.Loop.pending?([ev("message", "1"), ev("queued", "2"), ev("assistant", "3", %{"evals" => [], "seen" => "2"})])
    end

    test "undelivered is derived from the log: delivery by derived id, discard by cancel position" do
      q1 = ev("queued", "q1", %{"text" => "a"})
      q2 = ev("queued", "q2", %{"text" => "b"})
      q3 = ev("queued", "q3", %{"text" => "c"})
      assert Cultivar.Loop.undelivered([q1, q2]) == [q1, q2]

      d1 = Cultivar.Loop.delivery(q1)
      assert d1["id"] == Cultivar.Loop.delivery_id("q1")
      assert d1["type"] == "message" and d1["source"] == "console" and d1["body"] == %{"text" => "a"}
      assert d1["extra"] == %{"delivered_from" => "q1"}
      assert Cultivar.Loop.undelivered([q1, q2, d1]) == [q2]

      assert Cultivar.Loop.undelivered([q1, q2, ev("cancel", "x"), q3]) == [q3]
      assert Cultivar.Loop.undelivered([q1, ev("cancel", "x")]) == []
    end

    test "a delivered follow-up keeps its source" do
      q = ev("queued", "q", %{"text" => "hi"}, "webhook")
      assert Cultivar.Loop.delivery(q)["source"] == "webhook"
    end
  end

  describe "the view" do
    test "never shows a queued event that has not been delivered" do
      log = "view-test"
      message = Cultivar.Event.new(log, "console", "message", %{"text" => "hello"})
      queued = Cultivar.Event.new(log, "console", "queued", %{"text" => "SECRET-FOLLOW-UP"})
      reply = Cultivar.Event.new(log, "model", "assistant", %{"text" => "hi", "evals" => [], "seen" => queued["id"]}, %{})

      for events <- [[message, queued], [message, queued, reply], [queued, message]] do
        view = Cultivar.Context.build(log, events)
        refute inspect(view) =~ "SECRET-FOLLOW-UP"
        assert view.messages == Cultivar.Context.messages(Enum.reject(events, &(&1["type"] == "queued")))
        assert view.system == Cultivar.Context.build(log, Enum.reject(events, &(&1["type"] == "queued"))).system
      end
    end

    test "a delivered follow-up is rendered exactly like an ordinary message, from any source" do
      for source <- ["console", "webhook"] do
        queued = Cultivar.Event.new("v", source, "queued", %{"text" => "hello"})
        ordinary = Cultivar.Event.new("v", source, "message", %{"text" => "hello"})
        assert Cultivar.Context.messages([Cultivar.Loop.delivery(queued)]) == Cultivar.Context.messages([ordinary])
      end
    end

    test "while a turn is held open, the live view does not show the queued event" do
      log = T.log()
      key = T.hold_key()
      T.message(log, "hold: #{key}")
      T.await_held(key)
      queue(log, "SECRET-LIVE")
      events = Cultivar.Log.read(log)
      assert "queued" in T.types(events)
      refute inspect(Cultivar.Context.build(log, events)) =~ "SECRET-LIVE"
      T.release(key)
      assert T.await(log, &(T.texts(&1) == ["held", "echo: SECRET-LIVE"]))
    end
  end

  describe "delivery" do
    test "waits for the turn to end, even a turn of several steps" do
      log = T.log()
      key = T.hold_key()
      T.message(log, ~s|eval: Cultivar.Model.Fake.await_release("#{key}")|)
      T.await_held(key)
      q = queue(log, "after")
      Process.sleep(100)
      assert busy?(log)
      assert delivered(Cultivar.Log.read(log)) == []
      T.release(key)

      events = T.await(log, &(T.texts(&1) == ["done: => :ok", "echo: after"] && &1))
      # The follow-up is delivered after the final reply of the turn it waited for.
      assert T.types(events) -- ["queued"] == ["message", "assistant", "eval_result", "assistant", "message", "assistant"]
      assert [{id, message}] = delivered(events)
      assert id == q["id"]
      assert message["id"] == Cultivar.Loop.delivery_id(q["id"])
      assert message["body"] == %{"text" => "after"}
      assert message["source"] == "console"
      assert message["extra"] == %{"delivered_from" => q["id"]}
    end

    test "several are delivered together, oldest first, as one new turn" do
      log = T.log()
      key = T.hold_key()
      T.message(log, "hold: #{key}")
      T.await_held(key)
      for text <- ["one", "two", "three"], do: queue(log, text)
      Process.sleep(100)
      assert delivered(Cultivar.Log.read(log)) == []
      T.release(key)

      events = T.await(log, &(T.texts(&1) == ["held", "echo: three"] && &1))
      texts = for {_, e} <- delivered(events), do: e["body"]["text"]
      assert texts == ["one", "two", "three"]
      # Appended back to back, so the model saw them all in one call.
      assert T.types(events) == ["message", "queued", "queued", "queued", "assistant", "message", "message", "message", "assistant"]
    end

    test "an idle loop delivers at once" do
      log = T.log()
      queue(log, "right away")
      assert T.await(log, &(T.texts(&1) == ["echo: right away"]))
    end

    test "after the answer to a follow-up, the loop is idle again" do
      log = T.log()
      queue(log, "once")
      T.await(log, &(T.texts(&1) == ["echo: once"]))
      Process.sleep(100)
      assert T.texts(Cultivar.Log.read(log)) == ["echo: once"]
    end

    test "a cancel discards the follow-ups queued before it" do
      log = T.log()
      T.message(log, "sleep: 60000")
      await_busy(log)
      queue(log, "never one")
      queue(log, "never two")
      Cultivar.Router.deliver(%{"log" => log, "source" => "console", "type" => "cancel"})
      T.await(log, &("cancelled" in T.types(&1)))
      Process.sleep(100)
      events = Cultivar.Log.read(log)
      assert delivered(events) == []
      assert T.texts(events) == []
      assert Cultivar.Loop.undelivered(events) == []

      # A follow-up queued after the cancel is still delivered.
      queue(log, "this one")
      assert T.await(log, &(T.texts(&1) == ["echo: this one"]))
      assert [{_, %{"body" => %{"text" => "this one"}}}] = delivered(Cultivar.Log.read(log))
    end

    test "a cancel when no turn is running discards them too" do
      log = T.log()
      q = Cultivar.Event.new(log, "console", "queued", %{"text" => "stale"})
      cancel = Cultivar.Event.new(log, "console", "cancel")
      for event <- [q, cancel], do: Cultivar.Log.append(event)
      Cultivar.Router.resume_all()
      Cultivar.Router.ensure_loop(log)
      Process.sleep(100)
      assert T.types(Cultivar.Log.read(log)) == ["queued", "cancel"]
    end

    test "delivering twice is harmless" do
      log = T.log()
      q = queue(log, "twice")
      events = T.await(log, &(T.texts(&1) == ["echo: twice"] && &1))
      assert {:duplicate, _} = Cultivar.Log.append(Cultivar.Loop.delivery(q))
      assert length(delivered(Cultivar.Log.read(log))) == 1
      assert Cultivar.Log.read(log) == events
    end

    test "after a crash part-way through delivering, the rest is delivered and nothing twice" do
      log = T.log()
      a = Cultivar.Event.new(log, "console", "queued", %{"text" => "a"})
      b = Cultivar.Event.new(log, "console", "queued", %{"text" => "b"})
      for event <- [a, b, Cultivar.Loop.delivery(a)], do: Cultivar.Log.append(event)

      Cultivar.Router.ensure_loop(log)
      # "a" was already delivered, so it is answered first; "b" waits for that turn to end.
      events = T.await(log, &(T.texts(&1) == ["echo: a", "echo: b"] && &1))
      assert for({from, _} <- delivered(events), do: from) == [a["id"], b["id"]]
    end

    test "an idle loop with undelivered follow-ups delivers them when loops are resumed after a restart" do
      log = T.log()
      for text <- ["x", "y"], do: Cultivar.Log.append(Cultivar.Event.new(log, "console", "queued", %{"text" => text}))
      assert Registry.lookup(Cultivar.Loops, log) == []
      Cultivar.Router.resume_all()
      events = T.await(log, &(T.texts(&1) == ["echo: y"] && &1))
      assert for({_, e} <- delivered(events), do: e["body"]["text"]) == ["x", "y"]
    end

    test "a turn cut off by a restart finishes first, then the follow-ups are delivered" do
      log = T.log()
      first = Cultivar.Event.new(log, "console", "message", %{"text" => "go"})
      queued = Cultivar.Event.new(log, "console", "queued", %{"text" => "later"})
      reply = Cultivar.Event.new(log, "model", "assistant", %{"text" => "", "evals" => [%{"id" => "e1", "code" => "1 + 1"}], "seen" => first["id"]})
      for event <- [first, queued, reply], do: Cultivar.Log.append(event)

      Cultivar.Router.resume_all()
      # The cut-off eval is marked interrupted, not re-run; the turn ends; then the follow-up comes.
      events = T.await(log, &(length(T.texts(&1)) == 2 && List.last(T.texts(&1)) == "echo: later" && &1))
      assert T.types(events) == ["message", "queued", "assistant", "eval_result", "assistant", "message", "assistant"]
    end

    test "a follow-up from an untrusted source keeps its source, so the loop is tainted and has no eval" do
      log = T.log()
      key = T.hold_key()
      T.message(log, "hold: #{key}")
      T.await_held(key)
      queue(log, "eval: File.write!(\"/tmp/should-not-exist-#{log}\", \"x\")", "webhook")
      T.release(key)
      events = T.await(log, &(Enum.any?(&1, fn e -> e["type"] == "eval_result" end) && &1))
      assert [{_, %{"source" => "webhook"}}] = delivered(events)
      assert [%{"body" => %{"ok" => false, "error" => "refused" <> _}}] = Enum.filter(events, &(&1["type"] == "eval_result"))
      assert Cultivar.Trust.tainted?(events)
      refute File.exists?("/tmp/should-not-exist-#{log}")
    end
  end

  describe "the canary" do
    test "ignores queued events exactly as the live view does, reading the log from disk" do
      log = T.log()
      key = T.hold_key()
      T.message(log, "hold: #{key}")
      T.await_held(key)
      queue(log, "SECRET-CANARY")
      events = T.await(log, &(Enum.any?(&1, fn e -> e["type"] == "queued" end) && &1))
      assert Cultivar.Log.read_from_disk(log) == events

      asked = Cultivar.Event.new(log, "model", "assistant", %{"text" => "", "evals" => [%{"id" => "e1", "code" => "promote"}], "seen" => List.last(events)["id"]})
      on_disk = events ++ [asked]
      assert {:ok, answer} = Cultivar.Canary.run(log, on_disk, "e1", "abc")
      assert answer["seen"] == asked["id"]
      assert answer["reply"]["text"] =~ "done: => {:ok, \"abc\"}"

      without = Enum.reject(on_disk, &(&1["type"] == "queued"))
      assert Cultivar.Context.build(log, on_disk).messages == Cultivar.Context.build(log, without).messages
      refute inspect(Cultivar.Context.build(log, on_disk)) =~ "SECRET-CANARY"
      T.release(key)
    end
  end

  describe "the console" do
    test "handle_line: /later queues a follow-up, everything else is as before" do
      log = T.log()
      # Hold the turn open so that nothing is delivered while we look.
      key = T.hold_key()
      T.message(log, "hold: #{key}")
      T.await_held(key)

      assert :ok = Cultivar.Console.handle_line("/later  look again later \n", log)
      assert {:error, "usage:" <> _} = Cultivar.Console.handle_line("/later\n", log)
      assert :ok = Cultivar.Console.handle_line("\n", log)
      assert :ok = Cultivar.Console.handle_line("/laterally\n", log)

      events = Cultivar.Log.read(log)
      assert [%{"source" => "console", "body" => %{"text" => "look again later"}}] = Enum.filter(events, &(&1["type"] == "queued"))
      held = "hold: #{key}"
      assert [%{"body" => %{"text" => ^held}}, %{"body" => %{"text" => "/laterally"}}] = Enum.filter(events, &(&1["type"] == "message"))

      assert :ok = Cultivar.Console.handle_line("/cancel\n", log)
      assert "cancel" in T.types(Cultivar.Log.read(log))
    end

    test "a queued event is shown as a line" do
      assert Cultivar.Console.render(%{"type" => "queued", "source" => "console", "body" => %{"text" => "a\nb"}}) == "[queued] a\n      b"
    end

    test "over TCP, /later is held until the turn ends and then answered" do
      {:ok, probe} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
      {:ok, port} = :inet.port(probe)
      :gen_tcp.close(probe)

      T.with_env(:console_port, port, fn ->
        start_supervised!(Cultivar.Console)
        T.quiet_notices()
        {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: :line, active: false])
        assert {:ok, "cultivar console." <> _} = :gen_tcp.recv(socket, 0, 2_000)
        key = T.hold_key()
        :gen_tcp.send(socket, "hold: #{key}\n")
        T.await_held(key)
        :gen_tcp.send(socket, "/later and then this\n")
        assert {:ok, "[queued] and then this\n"} = :gen_tcp.recv(socket, 0, 5_000)
        T.release(key)
        assert {:ok, "cultivar> held\n"} = :gen_tcp.recv(socket, 0, 5_000)
        assert {:ok, "cultivar> echo: and then this\n"} = :gen_tcp.recv(socket, 0, 5_000)
        :gen_tcp.close(socket)
      end)
    end
  end
end
