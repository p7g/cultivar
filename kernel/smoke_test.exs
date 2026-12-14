# The frozen smoke test. Kernel file: the promoter refuses changes to it.
#
# Every change must pass this in a fresh VM before the running node loads it.
# It checks the few behaviours the rest of the system, the watchdog and the
# owner rely on. Because the agent cannot edit it, a change cannot be made to
# pass by weakening the tests.
#
# Run by `Cultivar.Promoter` as:  mix run --no-start kernel/smoke_test.exs

data = Path.join(System.tmp_dir!(), "cultivar-smoke-#{System.pid()}-#{System.unique_integer([:positive])}")
Application.put_env(:cultivar, :data_dir, data)
Application.put_env(:cultivar, :backend, "fake")
Application.put_env(:cultivar, :console_port, 0)
Application.put_env(:cultivar, :console_socket, nil)
Application.put_env(:cultivar, :api_socket, nil)
Application.put_env(:cultivar, :heartbeat_ms, 100)

defmodule Smoke do
  def check(name, fun) do
    case (try do
            fun.()
          catch
            kind, reason -> {:raised, kind, reason}
          end) do
      true ->
        IO.puts("ok    #{name}")

      other ->
        IO.puts("FAIL  #{name}: #{inspect(other, limit: 30)}")
        System.halt(1)
    end
  end

  # Sends a console message and returns the events that follow, up to the final reply.
  def exchange(text) do
    {:ok, sent} = Cultivar.Router.deliver(%{"source" => "console", "type" => "message", "body" => %{"text" => text}})
    collect(sent["id"], [])
  end

  defp collect(sent, acc) do
    receive do
      {:event, %{"type" => "assistant", "body" => %{"evals" => []}} = event} -> Enum.reverse([event | acc])
      {:event, %{"id" => ^sent}} -> collect(sent, acc)
      {:event, event} -> collect(sent, [event | acc])
    after
      20_000 -> {:timeout, Enum.reverse(acc)}
    end
  end
end

Smoke.check("the application starts", fn -> match?({:ok, _}, Application.ensure_all_started(:cultivar)) end)
:ok = Cultivar.Log.subscribe("console")

Smoke.check("a message gets a reply", fn ->
  match?([%{"type" => "assistant", "source" => "model", "body" => %{"text" => "echo: hello"}}], Smoke.exchange("hello"))
end)

Smoke.check("an eval runs and its result reaches the model", fn ->
  case Smoke.exchange("eval: 6 * 7") do
    [%{"type" => "assistant", "body" => %{"evals" => [%{"id" => id, "code" => "6 * 7"}]}},
     %{"type" => "eval_result", "source" => "eval", "body" => %{"id" => id, "ok" => true, "value" => "42"}},
     %{"type" => "assistant", "body" => %{"text" => "done: => 42"}}] ->
      true

    other ->
      other
  end
end)

Smoke.check("a failing eval is reported, not fatal", fn ->
  match?([_, %{"type" => "eval_result", "body" => %{"ok" => false}}, %{"type" => "assistant"}], Smoke.exchange(~s(eval: raise "boom")))
end)

Smoke.check("events are stored with the full envelope", fn ->
  events = Cultivar.Log.read("console")
  keys = ~w(v id ts log source type body extra)
  length(events) >= 8 and Enum.all?(events, fn event -> Enum.all?(keys, &Map.has_key?(event, &1)) end)
end)

Smoke.check("the log survives on disk as JSON lines", fn ->
  lines = Cultivar.Log.path("console") |> File.read!() |> String.split("\n", trim: true)
  Enum.map(lines, &JSON.decode!/1) == Cultivar.Log.read("console")
end)

Smoke.check("appending a known id is ignored", fn ->
  [first | _] = Cultivar.Log.read("console")
  match?({:duplicate, _}, Cultivar.Log.append(first)) and hd(Cultivar.Log.read("console")) == first
end)

Smoke.check("a tainted loop is refused eval", fn ->
  :ok = Cultivar.Log.subscribe("outside:smoke")
  {:ok, _} = Cultivar.Router.deliver(%{"source" => "outside", "key" => "smoke", "type" => "message", "body" => %{"text" => "eval: 1 + 1"}})

  receive do
    {:event, %{"type" => "eval_result", "body" => %{"ok" => false, "error" => "refused" <> _}}} -> true
    {:event, %{"type" => "eval_result"} = event} -> event
  after
    20_000 -> :timeout
  end
end)

Smoke.check("the promoter is running", fn ->
  is_pid(Process.whereis(Cultivar.Promoter)) and function_exported?(Cultivar.Promoter, :promote, 2)
end)

Smoke.check("the health check passes", fn -> Cultivar.Health.check() == :ok end)

Smoke.check("the heartbeat file is written", fn ->
  Process.sleep(300)
  File.exists?(Cultivar.Heartbeat.path())
end)

File.rm_rf!(data)
IO.puts("smoke test passed")
System.halt(0)
