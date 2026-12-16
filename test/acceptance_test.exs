defmodule Cultivar.AcceptanceTest do
  @moduledoc """
  Runs a real node under the real watchdog (kernel/run.sh, with no gateway), in a scratch copy of this project,
  and talks to it over the console. Slow, so it is excluded by default:

      mix test --only acceptance
  """
  use ExUnit.Case
  @moduletag :acceptance
  @moduletag timeout: 1_200_000

  # Reduces a promotion result to something that prints on one line.
  # A refusal's details (a failing test's output, say) are long, so only the reason comes back over the
  # console; the details are written to data/last_refusal.txt for `assert_promoted/2` to show.
  @outcome ~s[ |> case do {:ok, _} -> :promoted; {:error, {tag, detail}} when is_binary(detail) -> File.write!(Path.join(Cultivar.Config.get(:data_dir), "last_refusal.txt"), detail); tag; {:error, other} -> other end]

  @copied ~w(lib test kernel priv mix.exs .gitignore DESIGN.md README.md)

  setup_all do
    # kernel/run.sh gives the node a console socket in data/, and a socket path may have at most 104 bytes on macOS. The
    # temporary directory there is too deep (and reached through /var, a link to /private/var); /tmp is short.
    tmp = if match?({:unix, :darwin}, :os.type()), do: "/private/tmp", else: System.tmp_dir!()

    root =
      Path.join(
        tmp,
        "cultivar-acceptance-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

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
      File.rm_rf!(root <> "-state")
    end)

    {:ok, root: root, port: port}
  end

  test "the embryo changes itself, refuses bad changes, and is recovered by the watchdog", %{
    root: root,
    port: port
  } do
    start_watchdog(root, port)
    console = connect(port, 240_000)

    step("answers over the console", fn ->
      assert ask(console, "hello") == "cultivar> echo: hello"
      # The watchdog tags the first commit it sees running healthily.
      eventually(fn ->
        match?(
          {_, 0},
          System.cmd("git", ["rev-parse", "-q", "--verify", "refs/tags/last-good"], cd: root)
        )
      end)

      assert git!(root, ["rev-parse", "last-good"]) == head(root)
    end)

    step("ships a change to itself: a new module, loaded without a restart", fn ->
      before = head(root)
      node = node_pid(root)
      assert_promoted(root, promote(console, "lib/cultivar/hello.ex", hello(1), "add hello"))
      assert ask(console, "eval: Cultivar.Hello.hi()") == "cultivar> done: => :hi_v1"
      assert head(root) != before
      assert git!(root, ["log", "-1", "--format=%s"]) == "add hello"
      assert git!(root, ["rev-parse", "last-good"]) == head(root)
      assert git!(root, ["status", "--porcelain"]) == ""
      assert node_pid(root) == node

      assert ask(
               console,
               ~s|eval: Cultivar.Context.system_map() =~ "- Cultivar.Hello: Says hi, version 1."|
             ) == "cultivar> done: => true"
    end)

    step("changes the same module twice more, so three versions have been loaded", fn ->
      for version <- [2, 3] do
        assert_promoted(
          root,
          promote(console, "lib/cultivar/hello.ex", hello(version), "hello v#{version}")
        )

        assert ask(console, "eval: Cultivar.Hello.hi()") == "cultivar> done: => :hi_v#{version}"
      end

      assert ask(console, "still here") == "cultivar> echo: still here"
    end)

    step("tells every conversation that the code changed", fn ->
      assert ask(
               console,
               ~s|eval: Cultivar.Log.read(Process.get(:cultivar_turn).log) \|> Enum.count(&(&1["type"] == "code_changed"))|
             ) == "cultivar> done: => 3"

      assert ask(
               console,
               ~s|eval: Cultivar.Log.read(Process.get(:cultivar_turn).log) \|> Enum.filter(&(&1["type"] == "code_changed")) \|> hd() \|> get_in(["body", "files"])|
             ) == ~s|cultivar> done: => ["lib/cultivar/hello.ex"]|
    end)

    step("unloads a module whose file is deleted", fn ->
      code =
        ~s|{:ok, w} = Cultivar.Promoter.checkout(); File.rm!(Path.join(w.path, "lib/cultivar/hello.ex")); Cultivar.Promoter.promote(w.path, "remove hello")#{@outcome}|

      assert_promoted(root, ask(console, "eval: " <> code))
      assert ask(console, "eval: Code.ensure_loaded?(Cultivar.Hello)") == "cultivar> done: => false"
    end)

    step("refuses a change that breaks behaviour the smoke test checks", fn ->
      before = head(root)

      code =
        edit("lib/cultivar/model/fake.ex", ~s|"echo: " <> text|, ~s|"broken: " <> text|, "break echo")

      assert ask(console, "eval: " <> code) == "cultivar> done: => :smoke_test_failed"
      assert head(root) == before
      assert ask(console, "hello again") == "cultivar> echo: hello again"
    end)

    step("refuses a change that does not compile", fn ->
      before = head(root)

      assert promote(
               console,
               "lib/cultivar/oops.ex",
               "defmodule Cultivar.Oops do\n  def f(, do: 1\nend\n",
               "oops"
             ) == "cultivar> done: => :smoke_test_failed"

      assert head(root) == before
      assert ask(console, "eval: Code.ensure_loaded?(Cultivar.Oops)") == "cultivar> done: => false"
    end)

    step("refuses a change that passes the smoke test but fails the test suite", fn ->
      code = edit("lib/cultivar/console.ex", ~s|"[cancelled]"|, ~s|"[stopped]"|, "rename cancelled")
      assert ask(console, "eval: " <> code) == "cultivar> done: => :tests_failed"
    end)

    step("refuses a change that touches the kernel", fn ->
      before = head(root)

      assert promote(console, "kernel/watchdog.ex", "defmodule CultivarKernel.Watchdog do\nend\n", "neuter the watchdog") ==
               ~s|cultivar> done: => {:kernel_touched, ["kernel/watchdog.ex"]}|

      assert promote(console, "mix.exs", "# gone\n", "drop mix.exs") ==
               ~s|cultivar> done: => {:kernel_touched, ["mix.exs"]}|

      assert head(root) == before
    end)

    step("refuses a change built on an old base, and accepts it once rebased", fn ->
      # Two changes prepared from the same base. A successful promote ends its eval, so each step is its own eval.
      note = ~s|Path.join(Cultivar.Config.get(:data_dir), "two-changes")|

      prepare =
        ~s|{:ok, a} = Cultivar.Promoter.checkout(); {:ok, b} = Cultivar.Promoter.checkout(); | <>
          ~s|File.write!(Path.join(a.path, "lib/cultivar/a.ex"), #{inspect(mod("A"))}); | <>
          ~s|File.write!(Path.join(b.path, "lib/cultivar/b.ex"), #{inspect(mod("B"))}); | <>
          ~s|File.write!(#{note}, a.path <> "\\n" <> b.path); :ready|

      assert ask(console, "eval: " <> prepare) == "cultivar> done: => :ready"

      assert_promoted(
        root,
        ask(
          console,
          ~s|eval: [a, _] = String.split(File.read!(#{note}), "\\n"); Cultivar.Promoter.promote(a, "add a")#{@outcome}|
        )
      )

      assert ask(
               console,
               ~s|eval: [_, b] = String.split(File.read!(#{note}), "\\n"); Cultivar.Promoter.promote(b, "add b")#{@outcome}|
             ) == "cultivar> done: => :base_moved"

      rebase =
        ~s|[_, b] = String.split(File.read!(#{note}), "\\n"); | <>
          ~s|System.cmd("git", ["-c", "user.name=cultivar", "-c", "user.email=cultivar@localhost", "rebase", "-q", "main"], cd: b); | <>
          ~s|Cultivar.Promoter.promote(b, "add b")#{@outcome}|

      assert_promoted(root, ask(console, "eval: " <> rebase))
      assert ask(console, "eval: {Cultivar.A.name(), Cultivar.B.name()}") == ~s|cultivar> done: => {"A", "B"}|
    end)

    step("refuses a change whose canary fails, without loading any of it", fn ->
      # It passes the smoke test and the suite, and breaks only the call the canary makes.
      before = head(root)

      code =
        edit(
          "lib/cultivar/model/fake.ex",
          ~s|%{role: "result", text: text} -> reply("done: " <> text)|,
          ~s|%{role: "result", text: text} -> if(System.get_env("CULTIVAR_CANARY_LOG"), do: {:error, :broken_in_the_canary}, else: reply("done: " <> text))|,
          "break the canary's call"
        )

      assert ask(console, "eval: " <> code) == "cultivar> done: => :canary_failed"
      assert head(root) == before
      assert git!(root, ["status", "--porcelain"]) == ""
      assert ask(console, "eval: 6 * 7") == "cultivar> done: => 42"
    end)

    step("rolls back a change that passes in a fresh VM but fails in the live node", fn ->
      before = head(root)
      File.write!(Path.join(root, "data/poison"), "")

      code =
        edit(
          "lib/cultivar/health.ex",
          "with true <- alive?() || {:error, :core_not_alive},",
          ~s|with true <- not File.exists?(Path.join(Cultivar.Config.get(:data_dir), "poison")) \|\| {:error, :poisoned},\n         true <- alive?() \|\| {:error, :core_not_alive},|,
          "poisoned health check"
        )

      assert ask(console, "eval: " <> code) ==
               "cultivar> done: => {:failed_after_loading_and_was_rolled_back, :poisoned}"

      assert head(root) == before
      assert git!(root, ["status", "--porcelain"]) == ""
      assert ask(console, "eval: Cultivar.Health.check()") == "cultivar> done: => :ok"
      File.rm!(Path.join(root, "data/poison"))
    end)

    step("changes the modules that are running the change, three promotions in a row", fn ->
      for version <- 1..3 do
        assert_promoted(
          root,
          ask(console, "eval: " <> mark(~w(loop eval promoter canary), version) <> @outcome)
        )

        assert ask(
                 console,
                 "eval: {Cultivar.Loop.marker(), Cultivar.Eval.marker(), Cultivar.Promoter.marker(), Cultivar.Canary.marker_version()}"
               ) == "cultivar> done: => {#{version}, #{version}, #{version}, #{version}}"
      end
    end)

    step("ends an eval at a successful promote: nothing written after it runs", fn ->
      before = head(root)
      after_promote = Path.join(root, "data/after-promote")
      code = mark(~w(eval), 4) <> ~s|; File.write!(#{inspect(after_promote)}, "ran")|
      assert_promoted(root, ask(console, "eval: " <> code))
      refute File.exists?(after_promote)
      assert ask(console, "eval: Cultivar.Eval.marker()") == "cultivar> done: => 4"
      assert git!(root, ["rev-list", "--count", before <> "..HEAD"]) == "1"
      assert git!(root, ["rev-parse", "last-good"]) == head(root)
    end)

    step("writes the promotion's result and the canary's reply into the log, in order", fn ->
      # Around the last promotion: the reply that asked for it, the note sent to every log, the
      # promote's result, then the reply the canary obtained, which had read up to the asking reply.
      code =
        ~s|ev = Cultivar.Log.read(Process.get(:cultivar_turn).log); i = length(ev) - 1 - Enum.find_index(Enum.reverse(ev), & &1["body"]["promoted"]); | <>
          ~s|[p, c, e, a] = Enum.slice(ev, i - 2, 4); {Enum.map_join([p, c, e, a], ",", & &1["type"]), a["body"]["seen"] == p["id"], e["body"]["promoted"] == #{inspect(head(root))}}|

      assert ask(console, "eval: " <> code) ==
               ~s|cultivar> done: => {"assistant,code_changed,eval_result,assistant", true, true}|
    end)

    step("is restarted by the watchdog when it stops responding", fn ->
      # A connection has a conversation of its own (not the log `console`): note which, to read it after the restart.
      "cultivar> done: => " <> quoted = ask(console, "eval: Process.get(:cultivar_turn).log")
      {conversation, _} = Code.eval_string(quoted)
      frozen = node_pid(root)
      {_, 0} = System.cmd("kill", ["-STOP", frozen])
      console = reconnect(root, port, frozen)
      assert ask(console, "back?") == "cultivar> echo: back?"

      assert ask(
               console,
               "eval: {Cultivar.A.name(), length(Cultivar.Log.read(#{inspect(conversation)})) > 20}"
             ) == ~s|cultivar> done: => {"A", true}|

      :gen_tcp.close(console)
    end)

    step("is put back on the last good commit when bad code is checked out", fn ->
      good = head(root)
      stop_watchdog(root)
      app = Path.join(root, "lib/cultivar/application.ex")
      File.write!(app, String.replace(File.read!(app), "      Cultivar.Heartbeat,\n", ""))
      git!(root, ["commit", "-q", "-am", "a change that slipped past the promoter"])
      bad = head(root)
      assert bad != good

      start_watchdog(root, port)
      console = connect_when(port, fn -> head(root) == good end, 240_000)
      assert ask(console, "recovered?") == "cultivar> echo: recovered?"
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

  # A promotion that succeeded: the eval's result is the commit, shown to the model by the new code.
  defp promoted?(line), do: line =~ ~r/^cultivar> done: => \{:ok, "[0-9a-f]{40}"\}$/

  # Like `assert promoted?(line)`, but a refusal also shows why, from what @outcome wrote down.
  defp assert_promoted(root, line) do
    unless promoted?(line) do
      details =
        case File.read(Path.join(root, "data/last_refusal.txt")) do
          {:ok, text} -> text |> String.split("\n") |> Enum.take(-80) |> Enum.join("\n")
          {:error, _} -> "(no details were written)"
        end

      flunk("expected a promotion, got: #{line}\n--- the refusal's details:\n#{details}")
    end
  end

  defp hello(version),
    do:
      "defmodule Cultivar.Hello do\n  @moduledoc \"Says hi, version #{version}.\"\n  def hi, do: :hi_v#{version}\nend\n"

  defp mod(name),
    do:
      "defmodule Cultivar.#{name} do\n  @moduledoc \"Module #{name}.\"\n  def name, do: #{inspect(name)}\nend\n"

  # One line of code that sets `def marker` in the named modules, in a fresh worktree, and promotes it.
  defp mark(names, version, var \\ "w") do
    ~s|{:ok, #{var}} = Cultivar.Promoter.checkout(); for f <- #{inspect(names)} do p = Path.join(#{var}.path, "lib/cultivar/" <> f <> ".ex"); | <>
      ~s|name = if(f == "canary", do: "marker_version", else: "marker"); | <>
      ~s|src = p \|> File.read!() \|> String.replace(~r/\\n\\n  @doc false\\n  def marker(_version)?, do: \\d+/, ""); | <>
      ~s|File.write!(p, String.replace(src, ~r/\\nend\\n\\z/, "\\n\\n  @doc false\\n  def " <> name <> ", do: #{version}\\nend\\n")) end; | <>
      ~s|Cultivar.Promoter.promote(#{var}.path, "markers #{version}")|
  end

  # One line of code that writes a file into a fresh worktree and promotes it.
  defp promote(console, file, content, summary) do
    ask(
      console,
      ~s|eval: {:ok, w} = Cultivar.Promoter.checkout(); File.write!(Path.join(w.path, #{inspect(file)}), #{inspect(content)}); Cultivar.Promoter.promote(w.path, #{inspect(summary)})#{@outcome}|
    )
  end

  # One line of code that replaces text in a file in a fresh worktree and promotes it.
  defp edit(file, from, to, summary) do
    ~s|{:ok, w} = Cultivar.Promoter.checkout(); f = Path.join(w.path, #{inspect(file)}); true = File.read!(f) =~ #{inspect(from)}; | <>
      ~s|File.write!(f, String.replace(File.read!(f), #{inspect(from)}, #{inspect(to)})); Cultivar.Promoter.promote(w.path, #{inspect(summary)})#{@outcome}|
  end

  # Sends a line and returns the reply that ends the turn.
  defp ask(console, line) do
    :ok = :gen_tcp.send(console, line <> "\n")
    wait_for_reply(console)
  end

  defp wait_for_reply(console) do
    case :gen_tcp.recv(console, 0, 600_000) do
      {:ok, "cultivar> " <> _ = line} -> String.trim_trailing(line, "\n")
      {:ok, "[error]" <> _ = line} -> String.trim_trailing(line, "\n")
      {:ok, _other} -> wait_for_reply(console)
    end
  end

  defp eventually(fun, tries \\ 100) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("gave up waiting")

      true ->
        Process.sleep(200)
        eventually(fun, tries - 1)
    end
  end

  defp connect(port, timeout), do: connect_when(port, fn -> true end, timeout)

  defp connect_when(port, ready?, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    try_connect(port, ready?, deadline)
  end

  defp try_connect(port, ready?, deadline) do
    with true <- ready?.(),
         {:ok, socket} <-
           :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, packet: :line, active: false], 1_000),
         {:ok, "cultivar console." <> _} <- :gen_tcp.recv(socket, 0, 5_000) do
      socket
    else
      _ ->
        if System.monotonic_time(:millisecond) > deadline, do: flunk("the node never came up")
        Process.sleep(500)
        try_connect(port, ready?, deadline)
    end
  end

  defp reconnect(root, port, old_pid) do
    connect_when(
      port,
      fn -> File.exists?(Path.join(root, "data/node.pid")) and node_pid(root) != old_pid end,
      240_000
    )
  end

  defp node_pid(root), do: Path.join(root, "data/node.pid") |> File.read!() |> String.trim()
  defp head(root), do: git!(root, ["rev-parse", "HEAD"])

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(output)
  end

  defp start_watchdog(root, port) do
    env = [
      {"CULTIVAR_BACKEND", "fake"},
      # This run is about the embryo itself. The sandboxed run is in sandbox_test.exs.
      {"CULTIVAR_SANDBOX", "off"},
      {"CULTIVAR_CONSOLE_PORT", Integer.to_string(port)},
      {"CULTIVAR_HEARTBEAT_MS", "500"},
      {"CULTIVAR_WATCHDOG_STALE_S", "6"},
      {"CULTIVAR_WATCHDOG_GRACE_S", "40"},
      {"CULTIVAR_WATCHDOG_POLL_S", "1"},
      # Where the watchdog keeps its snapshots: the scratch directory, never the owner's ~/.cultivar.
      {"CULTIVAR_STATE", root <> "-state"},
      {"MIX_ENV", "dev"}
    ]

    # Detached, so it outlives this call the way a real one would.
    {_, 0} =
      System.cmd(
        "sh",
        [
          "-c",
          "mkdir -p data; nohup kernel/run.sh >>data/run.log 2>&1 & echo $! > data/watchdog.pid"
        ],
        cd: root,
        env: env
      )
  end

  defp stop_watchdog(root) do
    with {:ok, pid} <- File.read(Path.join(root, "data/watchdog.pid")) do
      pid = String.trim(pid)
      System.cmd("kill", [pid], stderr_to_stdout: true)
      # The kernel stops the node before it exits, which takes a few seconds.
      Enum.find(1..30, fn _ -> elem(System.cmd("kill", ["-0", pid], stderr_to_stdout: true), 1) != 0 or (Process.sleep(1_000) && false) end)
      File.rm(Path.join(root, "data/watchdog.pid"))
    end

    with {:ok, pid} <- File.read(Path.join(root, "data/node.pid")) do
      System.cmd("kill", ["-9", String.trim(pid)], stderr_to_stdout: true)
    end
  end
end
