defmodule Molt.AcceptanceTest do
  @moduledoc """
  Runs a real node under the real watchdog, in a scratch copy of this project,
  and talks to it over the console. Slow, so it is excluded by default:

      mix test --only acceptance
  """
  use ExUnit.Case
  @moduletag :acceptance
  @moduletag timeout: 1_200_000

  # Reduces a promotion result to something that prints on one line.
  @outcome ~s[ |> case do {:ok, _} -> :promoted; {:error, {tag, detail}} when is_binary(detail) -> tag; {:error, other} -> other end]

  @copied ~w(lib test kernel priv mix.exs .gitignore DESIGN.md NOTEBOOK.md README.md)

  setup_all do
    root = Path.join(System.tmp_dir!(), "molt-acceptance-#{System.pid()}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    for item <- @copied, File.exists?(item), do: File.cp_r!(item, Path.join(root, item))
    git!(root, ["init", "-q", "-b", "main"])
    git!(root, ["config", "user.name", "acceptance"])
    git!(root, ["config", "user.email", "acceptance@localhost"])
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-q", "-m", "embryo"])

    {:ok, probe} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(probe)
    :gen_tcp.close(probe)

    on_exit(fn ->
      stop_watchdog(root)
      File.rm_rf!(root)
    end)

    {:ok, root: root, port: port}
  end

  test "the embryo changes itself, refuses bad changes, and is recovered by the watchdog", %{root: root, port: port} do
    start_watchdog(root, port)
    console = connect(port, 240_000)

    step("answers over the console", fn ->
      assert ask(console, "hello") == "molt> echo: hello"
      # The watchdog tags the first commit it sees running healthily.
      eventually(fn -> match?({_, 0}, System.cmd("git", ["rev-parse", "-q", "--verify", "refs/tags/last-good"], cd: root)) end)
      assert git!(root, ["rev-parse", "last-good"]) == head(root)
    end)

    step("ships a change to itself: a new module, loaded without a restart", fn ->
      before = head(root)
      node = node_pid(root)
      assert promote(console, "lib/molt/hello.ex", hello(1), "add hello") == "molt> done: => :promoted"
      assert ask(console, "eval: Molt.Hello.hi()") == "molt> done: => :hi_v1"
      assert head(root) != before
      assert git!(root, ["log", "-1", "--format=%s"]) == "add hello"
      assert git!(root, ["rev-parse", "last-good"]) == head(root)
      assert git!(root, ["status", "--porcelain"]) == ""
      assert node_pid(root) == node
      assert ask(console, ~s|eval: Molt.Context.system_map() =~ "- Molt.Hello: Says hi, version 1."|) == "molt> done: => true"
    end)

    step("changes the same module twice more, so three versions have been loaded", fn ->
      for version <- [2, 3] do
        assert promote(console, "lib/molt/hello.ex", hello(version), "hello v#{version}") == "molt> done: => :promoted"
        assert ask(console, "eval: Molt.Hello.hi()") == "molt> done: => :hi_v#{version}"
      end

      assert ask(console, "still here") == "molt> echo: still here"
    end)

    step("tells every conversation that the code changed", fn ->
      assert ask(console, ~s|eval: Molt.Log.read("console") \|> Enum.count(&(&1["type"] == "code_changed"))|) == "molt> done: => 3"
    end)

    step("unloads a module whose file is deleted", fn ->
      code = ~s|{:ok, w} = Molt.Promoter.checkout(); File.rm!(Path.join(w.path, "lib/molt/hello.ex")); Molt.Promoter.promote(w.path, "remove hello")#{@outcome}|
      assert ask(console, "eval: " <> code) == "molt> done: => :promoted"
      assert ask(console, "eval: Code.ensure_loaded?(Molt.Hello)") == "molt> done: => false"
    end)

    step("refuses a change that breaks behaviour the smoke test checks", fn ->
      before = head(root)
      code = edit("lib/molt/model/fake.ex", ~s|"echo: " <> text|, ~s|"broken: " <> text|, "break echo")
      assert ask(console, "eval: " <> code) == "molt> done: => :smoke_test_failed"
      assert head(root) == before
      assert ask(console, "hello again") == "molt> echo: hello again"
    end)

    step("refuses a change that does not compile", fn ->
      before = head(root)
      assert promote(console, "lib/molt/oops.ex", "defmodule Molt.Oops do\n  def f(, do: 1\nend\n", "oops") == "molt> done: => :smoke_test_failed"
      assert head(root) == before
      assert ask(console, "eval: Code.ensure_loaded?(Molt.Oops)") == "molt> done: => false"
    end)

    step("refuses a change that passes the smoke test but fails the test suite", fn ->
      code = edit("lib/molt/console.ex", ~s|"[cancelled]"|, ~s|"[stopped]"|, "rename cancelled")
      assert ask(console, "eval: " <> code) == "molt> done: => :tests_failed"
    end)

    step("refuses a change that touches the kernel", fn ->
      before = head(root)
      assert promote(console, "kernel/watchdog.sh", "#!/bin/sh\nexit 0\n", "neuter the watchdog") == ~s|molt> done: => {:kernel_touched, ["kernel/watchdog.sh"]}|
      assert promote(console, "mix.exs", "# gone\n", "drop mix.exs") == ~s|molt> done: => {:kernel_touched, ["mix.exs"]}|
      assert head(root) == before
    end)

    step("refuses a change built on an old base, and accepts it once rebased", fn ->
      code =
        ~s|{:ok, a} = Molt.Promoter.checkout(); {:ok, b} = Molt.Promoter.checkout(); | <>
          ~s|File.write!(Path.join(a.path, "lib/molt/a.ex"), #{inspect(mod("A"))}); | <>
          ~s|File.write!(Path.join(b.path, "lib/molt/b.ex"), #{inspect(mod("B"))}); | <>
          ~s|first = Molt.Promoter.promote(a.path, "add a"); stale = Molt.Promoter.promote(b.path, "add b"); | <>
          ~s|System.cmd("git", ["-c", "user.name=molt", "-c", "user.email=molt@localhost", "rebase", "-q", "main"], cd: b.path); | <>
          ~s|rebased = Molt.Promoter.promote(b.path, "add b"); {elem(first, 0), elem(stale, 0), elem(elem(stale, 1), 0), elem(rebased, 0)}|

      assert ask(console, "eval: " <> code) == "molt> done: => {:ok, :error, :base_moved, :ok}"
      assert ask(console, "eval: {Molt.A.name(), Molt.B.name()}") == ~s|molt> done: => {"A", "B"}|
    end)

    step("rolls back a change that passes in a fresh VM but fails in the live node", fn ->
      before = head(root)
      File.write!(Path.join(root, "data/poison"), "")

      code =
        edit(
          "lib/molt/health.ex",
          "with true <- alive?() || {:error, :core_not_alive},",
          ~s|with true <- not File.exists?(Path.join(Molt.Config.get(:data_dir), "poison")) \|\| {:error, :poisoned},\n         true <- alive?() \|\| {:error, :core_not_alive},|,
          "poisoned health check"
        )

      assert ask(console, "eval: " <> code) == "molt> done: => {:failed_after_loading_and_was_rolled_back, :poisoned}"
      assert head(root) == before
      assert git!(root, ["status", "--porcelain"]) == ""
      assert ask(console, "eval: Molt.Health.check()") == "molt> done: => :ok"
      File.rm!(Path.join(root, "data/poison"))
    end)

    step("changes the modules that are running the change, three promotions in a row", fn ->
      for version <- 1..3 do
        assert ask(console, "eval: " <> mark(~w(loop eval promoter), version) <> @outcome) == "molt> done: => :promoted"
        assert ask(console, "eval: {Molt.Loop.marker(), Molt.Eval.marker(), Molt.Promoter.marker()}") == "molt> done: => {#{version}, #{version}, #{version}}"
      end
    end)

    step("recovers when one eval replaces a module it is running in twice", fn ->
      # Only one previous version of a module is kept, so the second promotion
      # kills the turn that is still inside the first. The turn is picked up
      # from the log, with the eval marked as interrupted. Both changes land.
      before = head(root)
      assert ask(console, "eval: " <> twice()) == "molt> done: error: interrupted before it finished; its effects are unknown"
      assert ask(console, "eval: Molt.Eval.marker()") == "molt> done: => 5"
      assert ask(console, "eval: Molt.Health.check()") == "molt> done: => :ok"
      assert git!(root, ["rev-list", "--count", before <> "..HEAD"]) == "2"
      assert git!(root, ["rev-parse", "last-good"]) == head(root)
    end)

    step("is restarted by the watchdog when it stops responding", fn ->
      frozen = node_pid(root)
      {_, 0} = System.cmd("kill", ["-STOP", frozen])
      console = reconnect(root, port, frozen)
      assert ask(console, "back?") == "molt> echo: back?"
      assert ask(console, "eval: {Molt.A.name(), length(Molt.Log.read(\"console\")) > 20}") == ~s|molt> done: => {"A", true}|
      :gen_tcp.close(console)
    end)

    step("is put back on the last good commit when bad code is checked out", fn ->
      good = head(root)
      stop_watchdog(root)
      app = Path.join(root, "lib/molt/application.ex")
      File.write!(app, String.replace(File.read!(app), "      Molt.Heartbeat,\n", ""))
      git!(root, ["commit", "-q", "-am", "a change that slipped past the promoter"])
      bad = head(root)
      assert bad != good

      start_watchdog(root, port)
      console = connect_when(port, fn -> head(root) == good end, 240_000)
      assert ask(console, "recovered?") == "molt> echo: recovered?"
      assert git!(root, ["tag", "--list", "rejected-*", "--points-at", bad]) != ""
      assert File.read!(Path.join(root, "data/watchdog.log")) =~ "reset the source to last-good"
    end)
  end

  # -- helpers ---------------------------------------------------------------

  defp step(name, fun) do
    started = System.monotonic_time(:millisecond)
    fun.()
    IO.puts("  ok  #{name} (#{div(System.monotonic_time(:millisecond) - started, 1000)}s)")
  end

  defp hello(version), do: "defmodule Molt.Hello do\n  @moduledoc \"Says hi, version #{version}.\"\n  def hi, do: :hi_v#{version}\nend\n"
  defp mod(name), do: "defmodule Molt.#{name} do\n  @moduledoc \"Module #{name}.\"\n  def name, do: #{inspect(name)}\nend\n"

  # One line of code that sets `def marker` in the named modules, in a fresh worktree, and promotes it.
  defp mark(names, version, var \\ "w") do
    ~s|{:ok, #{var}} = Molt.Promoter.checkout(); for f <- #{inspect(names)} do p = Path.join(#{var}.path, "lib/molt/" <> f <> ".ex"); | <>
      ~s|src = p \|> File.read!() \|> String.replace(~r/\\n\\n  @doc false\\n  def marker, do: \\d+/, ""); | <>
      ~s|File.write!(p, String.replace(src, ~r/\\nend\\n\\z/, "\\n\\n  @doc false\\n  def marker, do: #{version}\\nend\\n")) end; | <>
      ~s|Molt.Promoter.promote(#{var}.path, "markers #{version}")|
  end

  defp twice, do: mark(~w(eval), 4, "a") <> "; " <> mark(~w(eval), 5, "b")

  # One line of code that writes a file into a fresh worktree and promotes it.
  defp promote(console, file, content, summary) do
    ask(console, ~s|eval: {:ok, w} = Molt.Promoter.checkout(); File.write!(Path.join(w.path, #{inspect(file)}), #{inspect(content)}); Molt.Promoter.promote(w.path, #{inspect(summary)})#{@outcome}|)
  end

  # One line of code that replaces text in a file in a fresh worktree and promotes it.
  defp edit(file, from, to, summary) do
    ~s|{:ok, w} = Molt.Promoter.checkout(); f = Path.join(w.path, #{inspect(file)}); true = File.read!(f) =~ #{inspect(from)}; | <>
      ~s|File.write!(f, String.replace(File.read!(f), #{inspect(from)}, #{inspect(to)})); Molt.Promoter.promote(w.path, #{inspect(summary)})#{@outcome}|
  end

  # Sends a line and returns the reply that ends the turn.
  defp ask(console, line) do
    :ok = :gen_tcp.send(console, line <> "\n")
    wait_for_reply(console)
  end

  defp wait_for_reply(console) do
    case :gen_tcp.recv(console, 0, 600_000) do
      {:ok, "molt> " <> _ = line} -> String.trim_trailing(line, "\n")
      {:ok, "[error]" <> _ = line} -> String.trim_trailing(line, "\n")
      {:ok, _other} -> wait_for_reply(console)
    end
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() -> :ok
      tries == 0 -> flunk("gave up waiting")
      true -> (Process.sleep(200); eventually(fun, tries - 1))
    end
  end

  defp connect(port, timeout), do: connect_when(port, fn -> true end, timeout)

  defp connect_when(port, ready?, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    try_connect(port, ready?, deadline)
  end

  defp try_connect(port, ready?, deadline) do
    with true <- ready?.(),
         {:ok, socket} <- :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: :line, active: false], 1_000),
         {:ok, "molt console." <> _} <- :gen_tcp.recv(socket, 0, 5_000) do
      socket
    else
      _ ->
        if System.monotonic_time(:millisecond) > deadline, do: flunk("the node never came up")
        Process.sleep(500)
        try_connect(port, ready?, deadline)
    end
  end

  defp reconnect(root, port, old_pid) do
    connect_when(port, fn -> File.exists?(Path.join(root, "data/node.pid")) and node_pid(root) != old_pid end, 240_000)
  end

  defp node_pid(root), do: Path.join(root, "data/node.pid") |> File.read!() |> String.trim()
  defp head(root), do: git!(root, ["rev-parse", "HEAD"])

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(output)
  end

  defp start_watchdog(root, port) do
    env = [
      {"MOLT_BACKEND", "fake"},
      # This run is about the embryo itself. The sandboxed run is in sandbox_test.exs.
      {"MOLT_SANDBOX", "off"},
      {"MOLT_CONSOLE_PORT", Integer.to_string(port)},
      {"MOLT_HEARTBEAT_MS", "500"},
      {"MOLT_WATCHDOG_STALE_S", "6"},
      {"MOLT_WATCHDOG_GRACE_S", "40"},
      {"MOLT_WATCHDOG_POLL_S", "1"},
      {"MIX_ENV", "dev"}
    ]

    # Detached, so it outlives this call the way a real one would.
    {_, 0} = System.cmd("sh", ["-c", "mkdir -p data; nohup kernel/watchdog.sh >/dev/null 2>&1 & echo $! > data/watchdog.pid"], cd: root, env: env)
  end

  defp stop_watchdog(root) do
    with {:ok, pid} <- File.read(Path.join(root, "data/watchdog.pid")) do
      System.cmd("kill", [String.trim(pid)], stderr_to_stdout: true)
      Process.sleep(3_000)
      File.rm(Path.join(root, "data/watchdog.pid"))
    end

    with {:ok, pid} <- File.read(Path.join(root, "data/node.pid")) do
      System.cmd("kill", ["-9", String.trim(pid)], stderr_to_stdout: true)
    end
  end
end
