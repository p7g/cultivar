defmodule Molt.RouterTest do
  use ExUnit.Case

  test "an explicit log wins; otherwise the source and its natural key decide" do
    assert Molt.Router.route(%{"log" => "x", "source" => "slack", "key" => "k"}) == "x"
    assert Molt.Router.route(%{"source" => "slack", "key" => "T1:C2:1699.5"}) == "slack:T1:C2:1699.5"
    assert Molt.Router.route(%{"source" => "console"}) == "console"
  end

  test "a delivery is appended once however often it is retried" do
    key = Molt.Event.new_id()
    attrs = %{"source" => "hook", "key" => key, "type" => "note", "id" => "delivery-9", "body" => %{"n" => 1}}
    assert {:ok, %{"log" => log, "id" => "delivery-9"}} = Molt.Router.deliver(attrs)
    assert {:duplicate, _} = Molt.Router.deliver(attrs)
    assert length(Molt.Log.read(log)) == 1
  end
end

defmodule Molt.TrustTest do
  use ExUnit.Case

  test "the owner's and the system's own sources are trusted; everything else taints a log" do
    ours = for source <- ~w(console ui model eval promoter loop), do: %{"source" => source}
    refute Molt.Trust.tainted?(ours)
    assert Molt.Trust.tainted?(ours ++ [%{"source" => "slack:T:C:1"}])
    assert Molt.Trust.tainted?([%{"source" => "consolex"}])
  end
end

defmodule Molt.BudgetTest do
  use ExUnit.Case

  test "model calls are refused once the hour's cap is reached" do
    T.with_env(:max_calls_per_hour, Molt.Budget.used() + 1, fn ->
      assert {:ok, _} = Molt.Model.complete(%{system: "", messages: [%{role: "user", text: "hi"}]})
      assert {:error, :model_call_budget_exhausted} = Molt.Model.complete(%{system: "", messages: [%{role: "user", text: "hi"}]})
      assert {:error, :model_call_budget_exhausted} = Molt.Model.ping()
    end)
  end
end

defmodule Molt.ConsoleTest do
  use ExUnit.Case

  test "say sends a message and returns what a console would show" do
    assert Molt.Console.say("hello") == ["molt> echo: hello"]
    assert ["[eval] 1 + 1", "[result ok] => 2", "molt> done: => 2"] = Molt.Console.say("eval: 1 + 1")
  end

  test "multi-line text is indented so every entry starts with its tag" do
    assert Molt.Console.render(%{"type" => "assistant", "body" => %{"text" => "a\nb", "evals" => []}}) == ["molt> a\n      b"]
    assert Molt.Console.render(%{"type" => "message", "source" => "console", "body" => %{"text" => "x"}}) == nil
    assert Molt.Console.render(%{"type" => "code_changed", "body" => %{"summary" => "s", "commit" => "c"}}) == "[code changed] s (c)"
  end

  test "a TCP client can talk to the loop and cancel a turn" do
    {:ok, probe} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(probe)
    :gen_tcp.close(probe)

    T.with_env(:console_port, port, fn ->
      start_supervised!(Molt.Console)
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: :line, active: false])
      assert {:ok, "molt console." <> _} = :gen_tcp.recv(socket, 0, 2_000)
      :gen_tcp.send(socket, "over tcp\n")
      assert {:ok, "molt> echo: over tcp\n"} = :gen_tcp.recv(socket, 0, 5_000)
      :gen_tcp.send(socket, "sleep: 60000\n")
      Process.sleep(100)
      :gen_tcp.send(socket, "/cancel\n")
      assert {:ok, "[cancelled]\n"} = :gen_tcp.recv(socket, 0, 5_000)
      :gen_tcp.close(socket)
    end)
  end

  test "a client can talk to the loop over a socket file that only its owner can use" do
    path = Path.join(System.tmp_dir!(), "molt-console-#{System.pid()}-#{System.unique_integer([:positive])}.sock")

    T.with_env(:console_socket, path, fn ->
      start_supervised!(Molt.Console)
      assert %File.Stat{type: :other, mode: mode} = File.stat!(path)
      assert Bitwise.band(mode, 0o077) == 0
      {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false])
      assert {:ok, "molt console." <> _} = :gen_tcp.recv(socket, 0, 2_000)
      :gen_tcp.send(socket, "over a socket file\n")
      assert {:ok, "molt> echo: over a socket file\n"} = :gen_tcp.recv(socket, 0, 5_000)
      :gen_tcp.close(socket)
    end)

    File.rm(path)
  end
end
