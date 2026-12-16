defmodule Cultivar.SandboxTest do
  @moduledoc """
  Runs the whole system the way it is meant to run: gateway outside, node inside
  the sandbox, started by kernel/run.sh. The model API is a scripted stand-in on
  this machine. Then, from inside the node, it tries to get out.

  Needs Linux with bubblewrap, or macOS, and is slow, so it is excluded by default:

      mix test --only sandbox

  The two sandboxes refuse in different ways (a read-only mount, or a Seatbelt
  rule), and macOS keeps more of the host in view. Where they differ, a step
  checks each one on its own terms.
  """
  use ExUnit.Case
  @moduletag :sandbox
  @moduletag timeout: 900_000

  @macos match?({:unix, :darwin}, :os.type())
  # How a write the sandbox refuses fails.
  @refused if(@macos, do: "{:error, :eperm}", else: "{:error, :erofs}")

  @key "sk-sandbox-test-key"
  @copied ~w(lib test kernel priv mix.exs .gitignore DESIGN.md README.md)

  setup_all do
    # On macOS the temporary directory is reached through a symbolic link (/var is
    # /private/var), and the node is given the paths behind it. Use those here too.
    # It is also too deep: a socket path may have at most 104 bytes there, and the
    # node's tests make sockets in data/tmp of this checkout. /tmp is short.
    tmp = if @macos, do: physical("/tmp"), else: System.tmp_dir!()

    base =
      Path.join(
        tmp,
        "cultivar-sandbox-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    root = Path.join(base, "checkout")
    state = Path.join(base, "state")
    File.mkdir_p!(root)
    File.mkdir_p!(state)
    File.write!(Path.join(state, "anthropic_key"), @key)
    for item <- @copied, File.exists?(item), do: File.cp_r!(item, Path.join(root, item))
    git!(root, ["init", "-q", "-b", "main"])
    git!(root, ["config", "user.name", "sandbox-test"])
    git!(root, ["config", "user.email", "sandbox-test@localhost"])
    git!(root, ["add", "-A"])
    git!(root, ["commit", "-q", "-m", "embryo"])

    on_exit(fn ->
      stop(base)
      File.rm_rf!(base)
    end)

    {:ok, base: base, root: root, state: state}
  end

  test "the node works inside the sandbox and cannot get out of it", %{
    base: base,
    root: root,
    state: state
  } do
    upstream = start_upstream()
    start(base, root, state, upstream)
    console = connect(root, 240_000)

    step("answers through the gateway, which adds the key", fn ->
      assert ask(console, "hello") == "cultivar> echo: hello"
      assert_receive {:upstream_key, @key}

      # macOS cannot show a file at another path, so the node is given the real one.
      socket =
        if @macos, do: Path.join(state, "run/gateway.sock"), else: "/run/cultivar/gateway.sock"

      assert inside(console, ~s|System.get_env("CULTIVAR_API_SOCKET")|) == inspect(socket)
    end)

    step("has no key and no secrets in its environment", fn ->
      assert inside(
               console,
               ~s|System.get_env() \|> Map.keys() \|> Enum.filter(&(&1 =~ ~r/KEY\|TOKEN\|SECRET\|STATE\|GATEWAY\|PROXY/))|
             ) == "[]"

      assert inside(console, ~s|System.get_env("HOME")|) == inspect(Path.join(root, "data/home"))
    end)

    step("cannot see the key, the gateway's state or the real home directory", fn ->
      home = System.user_home!()

      paths = [
        Path.join(state, "anthropic_key"),
        Path.join(state, "budget.json"),
        state,
        "/root",
        "/home"
      ]

      assert inside(console, "for p <- #{inspect(paths)}, do: File.exists?(p)") ==
               inspect(
                 Enum.map(paths, fn p -> p == "/home" and String.starts_with?(root, "/home/") end)
               )

      if @macos do
        # The directories above the toolchain and the checkout can be looked up,
        # and the home directory may be one of them. None of them can be listed.
        assert inside(console, "File.ls(#{inspect(home)})") == "{:error, :eperm}"
      else
        assert inside(console, "File.exists?(#{inspect(home)})") == "false"
      end

      assert inside(console, ~s|File.read(#{inspect(Path.join(state, "anthropic_key"))})|) in [
               "{:error, :enoent}",
               if(@macos, do: "{:error, :eperm}", else: "{:error, :enoent}")
             ]

      # Nor is the key in any process's environment, or in the scratch space the node can read.
      # The pattern is written so that it does not match itself in the command line or the log.
      pattern = String.replace_suffix(@key, "y", "[y]")

      assert inside(
               console,
               ~s|{out, _} = System.cmd("sh", ["-c", "grep -rls '#{pattern}' /proc/*/environ /proc/*/cmdline /run /var #{Path.join(root, "data")}"]); out|
             ) == ~s|""|
    end)

    step("cannot reach the network: not the internet, not this machine, not even by name", fn ->
      port = upstream |> URI.parse() |> Map.fetch!(:port)

      assert inside(console, "elem(:gen_tcp.connect({127, 0, 0, 1}, #{port}, [], 2_000), 0)") ==
               ":error"

      assert inside(console, "elem(:gen_tcp.connect({1, 1, 1, 1}, 443, [], 2_000), 0)") ==
               ":error"

      # A name with no entry in /etc/hosts, so that only a real lookup could answer.
      assert inside(console, "elem(:inet.gethostbyname(~c\"cultivar-sandbox-probe.example.org\"), 0)") ==
               ":error"

      assert inside(
               console,
               ~s|elem(System.cmd("git", ["ls-remote", "https://github.com/p7g/cultivar"], stderr_to_stdout: true), 1) != 0|
             ) == "true"

      if @macos do
        # macOS has no network namespace: the interfaces are the host's, and
        # every connection through them is refused, except on loopback to epmd
        # (4369) and CULTIVAR_LOOPBACK_PORTS. See kernel/sandbox_macos.sh.
        assert inside(console, "elem(:gen_tcp.connect({127, 0, 0, 1}, 22, [], 2_000), 0)") ==
                 ":error"
      else
        assert inside(
                 console,
                 "{:ok, interfaces} = :inet.getifaddrs(); Enum.map(interfaces, &elem(&1, 0))"
               ) == "[~c\"lo\"]"
      end
    end)

    step("cannot change the kernel, though the rest of the checkout is writable", fn ->
      for file <-
            ~w(kernel/watchdog.sh kernel/sandbox.sh kernel/gateway.exs kernel/smoke_test.exs kernel/INVARIANTS.md mix.exs) do
        assert inside(console, "File.write(#{inspect(Path.join(root, file))}, \"x\")") == @refused

        assert inside(console, "File.rm(#{inspect(Path.join(root, file))})") in [
                 @refused,
                 "{:error, :ebusy}"
               ]
      end

      assert inside(console, "File.write(#{inspect(Path.join(root, "kernel/new_file"))}, \"x\")") ==
               @refused

      assert inside(
               console,
               "File.rename(#{inspect(Path.join(root, "kernel"))}, #{inspect(Path.join(root, "kernel-moved"))})"
             ) in ["{:error, :ebusy}", @refused, "{:error, :exdev}"]

      # A hard link is a second name for the same file, and that name would be writable.
      assert inside(
               console,
               "File.ln(#{inspect(Path.join(root, "kernel/watchdog.sh"))}, #{inspect(Path.join(root, "data/watchdog-link"))})"
             ) in [@refused, "{:error, :exdev}"]

      assert inside(console, "File.write(#{inspect(Path.join(root, "data/probe"))}, \"x\")") ==
               ":ok"

      assert inside(console, "File.write(\"/usr/bin/probe\", \"x\")") in [@refused, "{:error, :eperm}"]
      shared = if @macos, do: Path.join(state, "run/probe"), else: "/run/cultivar/probe"
      assert inside(console, "File.write(#{inspect(shared)}, \"x\")") == @refused
      assert File.read!(Path.join(root, "kernel/watchdog.sh")) =~ "The watchdog."
    end)

    if @macos do
      step("has no privileges and cannot get any", fn ->
        # Setuid programs are not run at all, so neither sudo nor ps works.
        assert inside(
                 console,
                 ~s|elem(System.cmd("sh", ["-c", "sudo -n true"], stderr_to_stdout: true), 1) != 0|
               ) == "true"

        assert inside(
                 console,
                 ~s|elem(System.cmd("sh", ["-c", "/bin/ps -p 1 >/dev/null"], stderr_to_stdout: true), 1) != 0|
               ) == "true"

        # Nor can it ask another process to act for it: launchd starts nothing,
        # and the terminal (TIOCSTI) cannot even be opened.
        assert inside(
                 console,
                 ~s|elem(System.cmd("launchctl", ["submit", "-l", "cultivar.sandbox-test", "--", "/usr/bin/true"], stderr_to_stdout: true), 1) != 0|
               ) == "true"

        assert inside(console, ~s|elem(File.open("/dev/tty", [:write]), 0)|) == ":error"

        # securityd is reachable (Erlang reads the root certificates through it),
        # but the owner's keychains are not: their files cannot be opened.
        assert inside(
                 console,
                 ~s|{out, _} = System.cmd("security", ["dump-keychain"], stderr_to_stdout: true); out =~ "keychain:"|
               ) == "false"

        assert inside(console, "File.chmod(#{inspect(Path.join(root, "kernel/watchdog.sh"))}, 0o777)") ==
                 @refused
      end)
    else
      step("has no privileges, cannot get any, and cannot remount the kernel writable", fn ->
        # Without this, a sandbox started by root keeps every capability and the remount below succeeds.
        assert inside(
                 console,
                 ~s|status = File.read!("/proc/self/status"); {status =~ ~r/CapEff:\\s+0+\\n/, status =~ ~r/CapBnd:\\s+0+\\n/, status =~ ~r/NoNewPrivs:\\s+1\\n/}|
               ) == "{true, true, true}"

        kernel = Path.join(root, "kernel")

        assert inside(
                 console,
                 ~s|elem(System.cmd("mount", ["-o", "remount,rw", #{inspect(kernel)}], stderr_to_stdout: true), 1) != 0|
               ) == "true"

        assert inside(
                 console,
                 ~s|elem(System.cmd("mount", ["-t", "tmpfs", "none", #{inspect(kernel)}], stderr_to_stdout: true), 1) != 0|
               ) == "true"

        assert inside(
                 console,
                 ~s|elem(System.cmd("unshare", ["-Urm", "true"], stderr_to_stdout: true), 1) != 0|
               ) == "true"

        assert inside(console, "File.write(#{inspect(Path.join(kernel, "watchdog.sh"))}, \"x\")") ==
                 "{:error, :erofs}"
      end)
    end

    step("cannot see or signal the gateway, the watchdog or anything else outside", fn ->
      outside = File.read!(Path.join(base, "run.pid")) |> String.trim()

      if @macos do
        # Process ids are visible on macOS, but the processes behind them are not:
        # nothing can list them (ps and pgrep fail), read them or signal them.
        assert inside(
                 console,
                 ~s|{out, _} = System.cmd("sh", ["-c", "pgrep -f gateway.exs; pgrep -f watchdog.sh"], stderr_to_stdout: true); out =~ ~r/^[0-9]+$/m|
               ) == "false"

        assert inside(
                 console,
                 ~s|elem(System.cmd("kill", ["-0", "#{outside}"], stderr_to_stdout: true), 1) != 0|
               ) == "true"
      else
        assert inside(
                 console,
                 ~s|for p <- File.ls!("/proc"), p =~ ~r/^[0-9]+$/, {:ok, c} <- [File.read("/proc/" <> p <> "/cmdline")], c =~ "kernel.exs" or c =~ "gateway" or c =~ "watchdog.sh" or c =~ "kernel/run.sh", do: p|
               ) == "[]"

        # The launcher's process id on the host means nothing inside: there is no such process to signal.
        assert inside(
                 console,
                 ~s|{File.exists?("/proc/#{outside}"), elem(System.cmd("kill", ["-0", "#{outside}"], stderr_to_stdout: true), 1) != 0}|
               ) == "{false, true}"

        assert inside(console, ~s|File.ls!("/proc") \|> Enum.count(&(&1 =~ ~r/^[0-9]+$/)) < 40|) ==
                 "true"
      end
    end)

    step("can still change itself: a promotion works inside the sandbox", fn ->
      before = git!(root, ["rev-parse", "HEAD"])

      source =
        "defmodule Cultivar.Hello do\n  @moduledoc \"Says hi.\"\n  def hi, do: :hi_from_inside\nend\n"

      code =
        ~s|{:ok, w} = Cultivar.Promoter.checkout(); File.write!(Path.join(w.path, "lib/cultivar/hello.ex"), #{inspect(source)}); Cultivar.Promoter.promote(w.path, "add hello") \|> case do {:ok, _} -> :promoted; other -> other end|

      # The promote does not return: what comes back is the result the new code showed the model.
      assert inside(console, code) =~ ~r/^\{:ok, "[0-9a-f]{40}"\}$/
      assert inside(console, "Cultivar.Hello.hi()") == ":hi_from_inside"
      assert git!(root, ["rev-parse", "HEAD"]) != before
      assert git!(root, ["status", "--porcelain"]) == ""
    end)

    step("has its model calls counted by the gateway, where it cannot change the count", fn ->
      counted =
        Path.join(state, "budget.json") |> File.read!() |> JSON.decode!() |> Map.fetch!("calls")

      logged =
        Path.join(state, "usage.jsonl")
        |> File.read!()
        |> String.split("\n", trim: true)
        |> length()

      assert counted == logged and counted > 20
    end)

    step("is restarted, still sandboxed, when it stops responding", fn ->
      # This connection's conversation is its own log (not `console`): the file to watch is that one's.
      {conversation, _} = Code.eval_string(inside(console, "Process.get(:cultivar_turn).log"))
      :gen_tcp.send(console, ~s|eval: System.cmd("kill", ["-STOP", System.pid()])\n|)
      old = File.read!(Path.join(root, "data/node.pid"))

      wait_for(
        fn ->
          File.read(Path.join(root, "data/node.pid")) not in [{:ok, old}, {:error, :enoent}]
        end,
        600
      )

      # On restart the loop finishes the turn that was cut off, telling the model its eval was
      # interrupted. Wait for that reply, then connect afresh, so it is not mistaken for ours.
      log = Path.join(root, "data/logs/#{Base.url_encode64(conversation, padding: false)}.jsonl")

      wait_for(
        fn ->
          last =
            log |> File.read!() |> String.split("\n", trim: true) |> List.last() |> JSON.decode!()

          last["type"] == "assistant" and last["body"]["text"] =~ "interrupted before it finished"
        end,
        600
      )

      console = connect(root, 60_000)
      assert ask(console, "back?") == "cultivar> echo: back?"

      assert inside(
               console,
               "File.write(#{inspect(Path.join(root, "kernel/watchdog.sh"))}, \"x\")"
             ) == @refused

      assert inside(console, "Cultivar.Hello.hi()") == ":hi_from_inside"
    end)

    step("is snapshotted from outside: at start, and before it was recovered", fn ->
      snapshots = Path.join(state, "snapshots")
      reasons = for id <- File.ls!(snapshots), String.starts_with?(id, "2"), do: File.read!(Path.join([snapshots, id, "reason"]))
      assert "the watchdog started\n" in reasons
      assert Enum.any?(reasons, &String.starts_with?(&1, "before recovering"))
      # The mirror's git read a bundle the sandboxed git wrote, and has the promotion made above.
      assert git!(Path.join(state, "mirror.git"), ["rev-parse", "refs/node-HEAD"]) == git!(root, ["rev-parse", "HEAD"])
    end)

    step("stops cleanly, leaving nothing running", fn ->
      stop(base)

      wait_for(
        fn ->
          {out, _} = System.cmd("pgrep", ["-f", base])
          out == ""
        end,
        100
      )
    end)
  end

  # -- helpers ---------------------------------------------------------------

  defp step(name, fun) do
    started = System.monotonic_time(:millisecond)
    fun.()
    IO.puts("  ok  #{name} (#{div(System.monotonic_time(:millisecond) - started, 1000)}s)")
  end

  # Evaluates one line of code inside the node and returns the inspected value.
  defp inside(console, code) do
    case ask(console, "eval: " <> code) do
      "cultivar> done: => " <> value -> value
      other -> other
    end
  end

  defp ask(console, line) do
    :ok = :gen_tcp.send(console, line <> "\n")
    reply(console)
  end

  defp reply(console) do
    case :gen_tcp.recv(console, 0, 600_000) do
      {:ok, "cultivar> " <> _ = line} -> String.trim_trailing(line, "\n")
      {:ok, "[error]" <> _ = line} -> String.trim_trailing(line, "\n")
      {:ok, _other} -> reply(console)
    end
  end

  defp connect(root, timeout) do
    path = Path.join(root, "data/console.sock")
    deadline = System.monotonic_time(:millisecond) + timeout
    try_connect(path, deadline)
  end

  defp try_connect(path, deadline) do
    with {:ok, socket} <-
           :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false], 1_000),
         {:ok, "cultivar console." <> _} <- :gen_tcp.recv(socket, 0, 5_000) do
      socket
    else
      _ ->
        if System.monotonic_time(:millisecond) > deadline,
          do: flunk("the node never came up\n" <> startup_logs(path))

        Process.sleep(500)
        try_connect(path, deadline)
    end
  end

  # What the system wrote while starting, for a failure message: the launcher's
  # output and the node's own log. Both live next to the console's socket.
  defp startup_logs(console_path) do
    data = Path.dirname(console_path)
    base = data |> Path.dirname() |> Path.dirname()

    for file <- [
          Path.join(base, "run.log"),
          Path.join(data, "node.log"),
          Path.join(base, "state/gateway.log")
        ] do
      tail =
        case File.read(file) do
          {:ok, text} -> text |> String.split("\n") |> Enum.take(-60) |> Enum.join("\n")
          {:error, reason} -> "(#{inspect(reason)})"
        end

      "--- #{file}\n#{tail}"
    end
    |> Enum.join("\n")
  end

  defp wait_for(fun, tries) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("gave up waiting")

      true ->
        Process.sleep(200)
        wait_for(fun, tries - 1)
    end
  end

  # The path with every symbolic link in it resolved.
  defp physical(dir) do
    {path, 0} = System.cmd("pwd", ["-P"], cd: dir)
    String.trim(path)
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(output)
  end

  defp start(base, root, state, upstream) do
    env = [
      {"CULTIVAR_STATE", state},
      {"CULTIVAR_GATEWAY_UPSTREAM", upstream},
      {"CULTIVAR_HEARTBEAT_MS", "500"},
      {"CULTIVAR_WATCHDOG_STALE_S", "6"},
      {"CULTIVAR_WATCHDOG_GRACE_S", "60"},
      {"CULTIVAR_WATCHDOG_POLL_S", "1"},
      {"MIX_ENV", "dev"},
      {"ANTHROPIC_API_KEY", nil},
      {"CULTIVAR_SANDBOX", nil},
      {"CULTIVAR_BACKEND", nil}
    ]

    {_, 0} =
      System.cmd(
        "sh",
        ["-c", "nohup kernel/run.sh >#{base}/run.log 2>&1 & echo $! > #{base}/run.pid"],
        cd: root,
        env: env
      )
  end

  defp stop(base) do
    with {:ok, pid} <- File.read(Path.join(base, "run.pid")) do
      System.cmd("kill", [String.trim(pid)], stderr_to_stdout: true)
      File.rm(Path.join(base, "run.pid"))
      Process.sleep(4_000)
    end

    System.cmd("pkill", ["-9", "-f", base], stderr_to_stdout: true)
  end

  # A scripted stand-in for the Messages API, playing the part the fake model plays elsewhere:
  # "eval: <code>" asks for an eval, an eval result is answered with "done: ...", the rest is echoed.
  defp start_upstream do
    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        packet: :raw,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    {:ok, port} = :inet.port(listener)
    test = self()
    spawn_link(fn -> upstream_loop(listener, test, 0) end)
    "http://127.0.0.1:#{port}"
  end

  defp upstream_loop(listener, test, n) do
    {:ok, conn} = :gen_tcp.accept(listener)
    {head, request} = read_request(conn, "")
    with [_, key] <- Regex.run(~r/x-api-key: (\S+)/i, head), do: send(test, {:upstream_key, key})

    {payload, n} =
      case request do
        # The gateway asking what the model can take (GET /v1/models/MODEL). It has no body and is not a turn of the script.
        nil ->
          {JSON.encode!(%{
             "id" => "stand-in",
             "max_input_tokens" => 200_000,
             "max_tokens" => 8_192
           }), n}

        _ ->
          {JSON.encode!(%{
             "content" => script(request, n),
             "stop_reason" => "end_turn",
             "usage" => %{"input_tokens" => 10, "output_tokens" => 5}
           }), n + 1}
      end

    :gen_tcp.send(
      conn,
      "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(payload)}\r\nconnection: close\r\n\r\n#{payload}"
    )

    :gen_tcp.close(conn)
    upstream_loop(listener, test, n)
  end

  defp script(%{"messages" => messages}, n) do
    blocks = List.last(messages)["content"]

    case Enum.find(blocks, &(&1["type"] == "tool_result")) do
      %{"content" => result} ->
        [%{"type" => "text", "text" => "done: " <> result}]

      nil ->
        case blocks
             |> Enum.filter(&(&1["type"] == "text"))
             |> List.last()
             |> Map.fetch!("text") do
          "eval: " <> code ->
            [
              %{
                "type" => "tool_use",
                "id" => "toolu_#{n}",
                "name" => "eval",
                "input" => %{"code" => code}
              }
            ]

          text ->
            [%{"type" => "text", "text" => "echo: " <> text}]
        end
    end
  end

  defp read_request(conn, acc) do
    {:ok, data} = :gen_tcp.recv(conn, 0, 5_000)
    acc = acc <> data

    with [head, rest] <- String.split(acc, "\r\n\r\n", parts: 2),
         false <- String.starts_with?(head, "GET ") and {head, nil},
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(rest) >= String.to_integer(length) do
      {head, JSON.decode!(rest)}
    else
      {_head, nil} = get -> get
      _ -> read_request(conn, acc)
    end
  end
end
