defmodule Cultivar.ClusterTest do
  @moduledoc """
  Runs three whole systems on this machine as one cluster, the way three
  machines would: each node in its own sandbox with no network, started by
  kernel/run.sh, joined only through kernel/link.exs. The leg between
  "machines" is TCP on this machine's loopback. It checks the kernel's half
  (the link) and the body's half (`Cultivar.Cluster`): loops working across
  nodes, and a promotion reaching every node.

  Needs Linux with bubblewrap, and is slow, so it is excluded by default:

      mix test --only cluster
  """
  use ExUnit.Case
  @moduletag :cluster
  @moduletag timeout: 2_400_000

  @secret "cluster-test-secret-0123456789"
  @copied ~w(lib test kernel priv mix.exs .gitignore DESIGN.md README.md)
  @names ~w(a b c)

  setup_all do
    base =
      Path.join(
        System.tmp_dir!(),
        "cultivar-cluster-#{System.pid()}-#{System.unique_integer([:positive])}"
      )

    ports = free_ports(length(@names))

    nodes =
      for {name, port} <- Enum.zip(@names, ports), into: %{} do
        dir = Path.join(base, name)
        state = Path.join(dir, "state")
        File.mkdir_p!(state)
        File.write!(Path.join(state, "cookie"), @secret <> "\n")
        File.chmod!(Path.join(state, "cookie"), 0o600)
        {name, %{dir: dir, root: Path.join(dir, "checkout"), state: state, port: port}}
      end

    # One repository, copied to every node: the nodes of a cluster are clones of
    # the same history. (Separate histories would count as diverged from the start.)
    first = nodes[hd(@names)].root
    File.mkdir_p!(first)
    for item <- @copied, File.exists?(item), do: File.cp_r!(item, Path.join(first, item))
    git!(first, ["init", "-q", "-b", "main"])
    git!(first, ["config", "user.name", "cluster-test"])
    git!(first, ["config", "user.email", "cluster-test@localhost"])
    git!(first, ["add", "-A"])
    git!(first, ["commit", "-q", "-m", "embryo"])
    for name <- tl(@names), do: File.cp_r!(first, nodes[name].root)

    on_exit(fn ->
      for {_, node} <- nodes, do: stop(node)
      System.cmd("pkill", ["-9", "-f", base], stderr_to_stdout: true)

      # CULTIVAR_TEST_KEEP=1 leaves the nodes' checkouts, logs and state behind, to look at after a failure.
      if System.get_env("CULTIVAR_TEST_KEEP"), do: IO.puts("kept: #{base}"), else: File.rm_rf!(base)
    end)

    {:ok, base: base, nodes: nodes}
  end

  test "three sandboxed nodes work as one cultivar, and reach nothing else", %{nodes: nodes} do
    for name <- @names, do: start(name, nodes)
    consoles = for name <- @names, into: %{}, do: {name, connect(nodes[name].root, 400_000)}
    a = consoles["a"]
    b = consoles["b"]

    step("each node has its name, and knows its peers by name only", fn ->
      for name <- @names do
        assert inside(consoles[name], "node()") == ~s|:"cultivar@#{name}.cultivar"|

        assert inside(consoles[name], ~s|System.get_env("CULTIVAR_NODE_PEERS")|) ==
                 inspect(Enum.join(@names -- [name], ","))

        # No addresses: where a peer really is, is known only outside the sandbox.
        assert inside(
                 consoles[name],
                 ~s|Enum.filter(System.get_env(), fn {k, _} -> String.starts_with?(k, "CULTIVAR_CLUSTER") end)|
               ) == "[]"
      end
    end)

    step("the nodes connect to their peers by themselves", fn ->
      for name <- @names do
        wait_for(
          fn ->
            inside(consoles[name], "Cultivar.Cluster.connected()") == inspect(@names -- [name])
          end,
          150
        )
      end

      assert inside(a, ~s|:erpc.call(:"cultivar@b.cultivar", Cultivar.Config, :get, [:root])|) ==
               inspect(nodes["b"].root)

      assert inside(a, ~s|:erpc.call(:"cultivar@c.cultivar", Cultivar.Config, :get, [:root])|) ==
               inspect(nodes["c"].root)
    end)

    step("/nodes shows the cluster", fn ->
      lines = command(a, "/nodes", 4)
      assert Enum.at(lines, 0) =~ ~r/^this node: a \(cultivar@a\.cultivar\), commit [0-9a-f]{12}$/
      assert Enum.at(lines, 2) =~ ~r/^  b: connected, commit [0-9a-f]{12}$/
      assert Enum.at(lines, 3) =~ ~r/^  c: connected, commit [0-9a-f]{12}$/
    end)

    step("a node still has no network, and no way to a machine that is not a peer", fn ->
      assert inside(a, ~s|:gen_tcp.connect({127, 0, 0, 1}, #{nodes["b"].port}, [], 1500)|) ==
               "{:error, :econnrefused}"

      assert inside(a, ~s|:gen_tcp.connect({1, 1, 1, 1}, 443, [], 1500)|) =~ "{:error, "
      assert inside(a, ~s|Node.connect(:"cultivar@d.cultivar")|) == "false"
      assert inside(a, ~s|Enum.sort(File.ls!("/run/cultivar"))|) == ~s|["in.sock", "peer-b.sock", "peer-c.sock"]|
    end)

    step("the link takes connections only from the peers' hosts", fn ->
      # The peers are all at 127.0.0.1 here, so a connection that comes from 127.0.0.2 is a stranger.
      {:ok, stranger} =
        :gen_tcp.connect(
          {127, 0, 0, 1},
          nodes["a"].port,
          [:binary, active: false, ip: {127, 0, 0, 2}],
          2_000
        )

      :gen_tcp.send(stranger, "hello")
      assert :gen_tcp.recv(stranger, 0, 3_000) in [{:error, :closed}, {:error, :econnreset}]

      assert File.read!(Path.join(nodes["a"].state, "link.log")) =~
               "refused a connection from 127.0.0.2"
    end)

    step("the link never connects to a path the node controls", fn ->
      # The node points its own data/link at a directory holding a real socket called in.sock, which stands for any
      # socket of the owner's (a session bus, Docker's). The link runs as the owner and must never connect to it. (An
      # earlier link connected to data/link/in.sock after checking only that the last part of the path was a socket.)
      bait_dir = Path.join(nodes["a"].dir, "bait")
      File.mkdir_p!(bait_dir)
      {:ok, bait} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, Path.join(bait_dir, "in.sock")}])
      link_dir = Path.join(nodes["a"].root, "data/link")
      assert inside(a, ~s|File.rename!(#{inspect(link_dir)}, #{inspect(link_dir <> ".moved")}); File.ln_s!(#{inspect(bait_dir)}, #{inspect(link_dir)})|) == ":ok"

      try do
        # A connection from a peer's host. (New connections between nodes go through the same path in the steps
        # that form the mesh and bring a peer back.)
        {:ok, raw} = :gen_tcp.connect({127, 0, 0, 1}, nodes["a"].port, [:binary, active: false], 2_000)
        :gen_tcp.send(raw, "not a node")
        :gen_tcp.close(raw)
        assert :gen_tcp.accept(bait, 2_000) == {:error, :timeout}
      after
        inside(a, ~s|File.rm!(#{inspect(link_dir)}); File.rename!(#{inspect(link_dir <> ".moved")}, #{inspect(link_dir)})|)
        :gen_tcp.close(bait)
      end
    end)

    step("the shared secret is in the node, and on no command line", fn ->
      assert inside(a, "Node.get_cookie() == :#{inspect(@secret)}") == "true"
      {listing, 0} = System.cmd("ps", ["-eo", "args"])
      refute listing =~ @secret
    end)

    step("a loop on one node gives a job to a loop on another, and gets the answer", fn ->
      assert inside(a, ~s|Cultivar.Cluster.ask("b", "job-1", "eval: 6 * 7", 60)|) ==
               ~s|{:ok, "done: => 42"}|

      # The receiving node wrote down where the message came from; the sender had no say in it.
      # (The sending log is a's conversation: each console connection starts one of its own.)
      {a_log, _} = Code.eval_string(inside(a, "Process.get(:cultivar_turn).log"))
      assert inside(b, ~s|hd(Cultivar.Log.read("job-1"))["source"]|) == inspect("node:a:" <> a_log)
      assert inside(b, ~s|Cultivar.Trust.tainted?(Cultivar.Log.read("job-1"))|) == "false"
      assert inside(a, ~s|{"b", "job-1"} in Cultivar.Cluster.logs()|) == "true"
      assert inside(a, ~s|Cultivar.Cluster.tell("c", "note-1", "hello from a")|) == ":ok"

      wait_for(
        fn ->
          inside(
            consoles["c"],
            ~s|Cultivar.Log.read("note-1") \|> Enum.map(& &1["type"]) \|> Enum.take(2)|
          ) == ~s|["message", "assistant"]|
        end,
        50
      )

      assert inside(a, ~s|Cultivar.Cluster.ask("zed", "job-1", "hello", 5)|) ==
               "{:error, :unreachable}"
    end)

    step("a promotion on one node reaches the others, each after its own checks", fn ->
      assert promote(a, "Cultivar.Hello", ":hi_from_a") =~ ~r/^\{:ok, "[0-9a-f]{40}"\}$/
      assert inside(a, "Cultivar.Hello.hi()") == ":hi_from_a"

      # The conversation that promoted is told how it went on each peer.
      wait_for(fn -> inside(a, peer_notes()) =~ ~r/"b", .*"c", / end, 800)

      if inside(a, peer_notes()) != ~s|[{"b", "took"}, {"c", "took"}]|,
        do: flunk("the peers did not take it: " <> inside(a, peer_texts()))

      for name <- ["b", "c"] do
        wait_for(
          fn ->
            inside(consoles[name], "Code.ensure_loaded?(Cultivar.Hello) and Cultivar.Hello.hi()") ==
              ":hi_from_a"
          end,
          150
        )
      end

      commit = inside(a, "Cultivar.Cluster.commit()")
      assert commit =~ ~r/^"[0-9a-f]{40}"$/

      for name <- ["b", "c"],
          do: assert(inside(consoles[name], "Cultivar.Cluster.commit()") == commit)
    end)

    step("a node that was away catches up when it returns", fn ->
      stop(nodes["c"])
      wait_for(fn -> inside(a, "Cultivar.Cluster.connected()") == ~s|["b"]| end, 150)
      assert promote(a, "Cultivar.Hello2", ":second") =~ ~r/^\{:ok, "[0-9a-f]{40}"\}$/

      wait_for(
        fn -> inside(b, "Code.ensure_loaded?(Cultivar.Hello2) and Cultivar.Hello2.hi()") == ":second" end,
        600
      )

      wait_for(fn -> inside(a, peer_notes()) =~ ~s|{"c", "not_connected"}| end, 150)

      start("c", nodes)
      c = connect(nodes["c"].root, 400_000)

      wait_for(
        fn -> inside(c, "Code.ensure_loaded?(Cultivar.Hello2) and Cultivar.Hello2.hi()") == ":second" end,
        800
      )

      assert inside(c, "Cultivar.Cluster.commit()") == inside(a, "Cultivar.Cluster.commit()")
      assert inside(c, "Enum.sort(Cultivar.Cluster.connected())") == ~s|["a", "b"]|
    end)

    step("nodes whose histories have diverged leave each other alone, and say so", fn ->
      # c runs alone for a while and changes itself; meanwhile so do the others.
      stop(nodes["c"])
      start("c", nodes, peers: [])
      c = connect(nodes["c"].root, 400_000)
      assert promote(c, "Cultivar.OnlyC", ":made_on_c") =~ ~r/^\{:ok, "[0-9a-f]{40}"\}$/
      assert promote(a, "Cultivar.OnlyAB", ":made_on_a") =~ ~r/^\{:ok, "[0-9a-f]{40}"\}$/
      wait_for(fn -> inside(b, "Code.ensure_loaded?(Cultivar.OnlyAB)") == "true" end, 600)

      stop(nodes["c"])
      start("c", nodes)
      c = connect(nodes["c"].root, 400_000)
      wait_for(fn -> inside(c, "Enum.sort(Cultivar.Cluster.connected())") == ~s|["a", "b"]| end, 300)

      diverged =
        ~s|Enum.any?(Cultivar.Log.read("notices"), &(&1["type"] == "event" and &1["body"]["kind"] == "cluster_diverged"))|

      wait_for(fn -> inside(c, diverged) == "true" end, 600)
      wait_for(fn -> inside(a, diverged) == "true" end, 600)

      assert inside(c, "{Code.ensure_loaded?(Cultivar.OnlyC), Code.ensure_loaded?(Cultivar.OnlyAB)}") ==
               "{true, false}"

      assert inside(a, "{Code.ensure_loaded?(Cultivar.OnlyC), Code.ensure_loaded?(Cultivar.OnlyAB)}") ==
               "{false, true}"

      refute inside(c, "Cultivar.Cluster.commit()") == inside(a, "Cultivar.Cluster.commit()")
      # They are still connected, and still work together.
      assert inside(a, ~s|Cultivar.Cluster.ask("c", "job-2", "eval: 1 + 1", 60)|) ==
               ~s|{:ok, "done: => 2"}|
    end)

    step("a peer's own checks refuse a commit that fails them, and it stays as it was", fn ->
      # c has diverged and plays no part here. It is stopped first: otherwise a's new commit is
      # compared with c's, and a note that the two have diverged is written in the middle of the eval below. (It
      # goes to the `notices` log, which starts no turn, so it could no longer make the scripted model answer it
      # instead of reporting the eval's result; c is stopped all the same, to keep this step about a and b.)
      stop(nodes["c"])
      wait_for(fn -> inside(a, "Cultivar.Cluster.connected()") == ~s|["b"]| end, 150)

      # A commit that never went through a's promoter: it adds a test that fails.
      before = inside(b, "Cultivar.Cluster.commit()")

      broken =
        "defmodule Cultivar.BrokenOnPurposeTest do\n  use ExUnit.Case\n  test \"fails\", do: assert(1 == 2)\nend\n"

      offer =
        ~s|root = Cultivar.Config.get(:root); File.write!(Path.join(root, "test/broken_on_purpose_test.exs"), #{inspect(broken)}); {:ok, _} = Cultivar.Sh.git(root, ["add", "-A"]); {:ok, _} = Cultivar.Sh.git(root, ["commit", "-q", "-m", "fails its tests"]); Cultivar.Cluster.Sync.push("b")|

      refusal = inside(a, offer)
      assert refusal =~ "{:error, {:tests_failed,"
      assert refusal =~ "BrokenOnPurposeTest"
      assert inside(b, "Cultivar.Cluster.commit()") == before
      refute inside(a, "Cultivar.Cluster.commit()") == before

      assert inside(
               b,
               ~s|File.exists?(Path.join(Cultivar.Config.get(:root), "test/broken_on_purpose_test.exs"))|
             ) == "false"

      assert inside(b, "Cultivar.OnlyAB.hi()") == ":made_on_a"
    end)
  end

  test "the link refuses settings that would open it wider than a peer list" do
    run = fn env ->
      state =
        Path.join(
          System.tmp_dir!(),
          "cultivar-link-#{System.pid()}-#{System.unique_integer([:positive])}"
        )

      File.mkdir_p!(state)

      base = [
        {"CULTIVAR_STATE", state},
        {"CULTIVAR_DATA", state},
        {"CULTIVAR_CLUSTER_NAME", "a"},
        {"CULTIVAR_CLUSTER_LISTEN", "127.0.0.1:1"},
        {"CULTIVAR_CLUSTER_PEERS", ""}
      ]

      merged = Enum.reduce(env, Map.new(base), fn {k, v}, acc -> Map.put(acc, k, v) end)

      result =
        System.cmd("elixir", ["kernel/link.exs", "outside"],
          env: Map.to_list(merged),
          stderr_to_stdout: true
        )

      File.rm_rf!(state)
      result
    end

    assert {out, 2} = run.([{"CULTIVAR_CLUSTER_LISTEN", "0.0.0.0:9100"}])
    assert out =~ "not 0.0.0.0"
    assert {_, 2} = run.([{"CULTIVAR_CLUSTER_LISTEN", "some-host-name:9100"}])
    assert {_, 2} = run.([{"CULTIVAR_CLUSTER_LISTEN", "127.0.0.1"}])
    assert {out, 2} = run.([{"CULTIVAR_CLUSTER_PEERS", "b=127.0.0.1"}])
    assert out =~ "name=host:port"
    assert {_, 2} = run.([{"CULTIVAR_CLUSTER_PEERS", "Bad Name=127.0.0.1:9100"}])
    assert {out, 2} = run.([{"CULTIVAR_CLUSTER_PEERS", "a=127.0.0.1:9100"}])
    assert out =~ "names this node itself"
    assert {_, 2} = run.([{"CULTIVAR_CLUSTER_NAME", "has space"}])
  end

  # -- helpers ---------------------------------------------------------------

  defp step(name, fun) do
    started = System.monotonic_time(:millisecond)
    fun.()
    IO.puts("  ok  #{name} (#{div(System.monotonic_time(:millisecond) - started, 1000)}s)")
  end

  defp free_ports(count) do
    listeners = for _ <- 1..count, do: elem(:gen_tcp.listen(0, ip: {127, 0, 0, 1}), 1)
    ports = for listener <- listeners, do: elem(:inet.port(listener), 1)
    Enum.each(listeners, &:gen_tcp.close/1)
    ports
  end

  # Evaluates one line of code inside the node and returns the inspected value.
  # The node inspects the value itself and hands back one string that starts
  # with a tag. A string is never broken across lines, however long, and the
  # tag means a reply the node makes on its own account (to a note about its
  # peers, say) is never taken for this answer.
  defp inside(console, code) do
    tag = ":r#{System.unique_integer([:positive])}:"

    wrapped =
      ~s|"#{tag}" <> String.slice(inspect((#{code}), limit: :infinity, printable_limit: :infinity, width: :infinity), 0, 6000)|

    :ok = :gen_tcp.send(console, "eval: " <> wrapped <> "\n")
    tagged(console, ~s|cultivar> done: => "#{tag}|, tag, code)
  end

  defp tagged(console, prefix, tag, code) do
    case :gen_tcp.recv(console, 0, 400_000) do
      {:error, reason} ->
        flunk("no answer (#{inspect(reason)}) from the node to: #{code}")

      {:ok, line} ->
        line = String.trim_trailing(line, "\n")

        cond do
          String.starts_with?(line, prefix) ->
            # After the arrow is one string literal: the tag, then the inspected value.
            {value, _} =
              line |> String.replace_prefix("cultivar> done: => ", "") |> Code.eval_string()

            String.replace_prefix(value, tag, "")

          # The eval failed, so there is no tagged value: hand back what it said.
          String.starts_with?(line, "cultivar> done: ") and
              not String.starts_with?(line, ~s|cultivar> done: => ":r|) ->
            line

          String.starts_with?(line, "[error]") ->
            line

          true ->
            tagged(console, prefix, tag, code)
        end
    end
  end

  # A promotion's eval does not return in the code that made it: its result is
  # written by the new code. So it is read untagged.
  defp untagged(console, code) do
    :ok = :gen_tcp.send(console, "eval: " <> code <> "\n")
    done(console, code)
  end

  defp done(console, code) do
    case :gen_tcp.recv(console, 0, 400_000) do
      {:error, reason} -> flunk("no answer (#{inspect(reason)}) from the node to: #{code}")
      {:ok, "cultivar> done: => " <> value} -> String.trim_trailing(value, "\n")
      {:ok, "cultivar> done: " <> _ = line} -> String.trim_trailing(line, "\n")
      {:ok, "[error]" <> _ = line} -> String.trim_trailing(line, "\n")
      {:ok, _other} -> done(console, code)
    end
  end

  # Has the node add a module to itself and promote it. Returns what the eval returned.
  defp promote(console, module, value) do
    file = module |> String.replace_prefix("Cultivar.", "") |> Macro.underscore()

    source =
      "defmodule #{module} do\n  @moduledoc \"Added by the cluster test.\"\n  def hi, do: #{value}\nend\n"

    code =
      ~s|{:ok, w} = Cultivar.Promoter.checkout(); File.write!(Path.join(w.path, "lib/cultivar/#{file}.ex"), #{inspect(source)}); Cultivar.Promoter.promote(w.path, "add #{module}") \|> case do {:ok, _} -> :promoted; other -> other end|

    untagged(console, code)
  end

  # The notes a promoting conversation gets about its peers: the latest outcome for each peer. (Evaluated
  # in the conversation that promoted: its log is the one the notes are written to.)
  defp peer_notes do
    ~s|Cultivar.Log.read(Process.get(:cultivar_turn).log) \|> Enum.filter(&(&1["type"] == "peer_promotion")) \|> Map.new(&{&1["body"]["peer"], &1["body"]["outcome"]}) \|> Enum.sort()|
  end

  # What those notes said, for a failure message.
  defp peer_texts do
    ~s|Cultivar.Log.read(Process.get(:cultivar_turn).log) \|> Enum.filter(&(&1["type"] == "peer_promotion")) \|> Enum.map(& &1["body"]["text"])|
  end

  # A console command that answers with plain lines rather than a reply from the model.
  defp command(console, line, count) do
    :ok = :gen_tcp.send(console, line <> "\n")

    # A connection shows unseen notices (`[notice] ...`, `[cluster] ...`) after its greeting: they are not the answer.
    Stream.repeatedly(fn -> console |> :gen_tcp.recv(0, 10_000) |> elem(1) |> String.trim_trailing("\n") end)
    |> Stream.reject(&String.starts_with?(&1, ["[notice", "[cluster]"]))
    |> Enum.take(count)
  end

  defp connect(root, timeout) do
    path = Path.join(root, "data/console.sock")
    try_connect(path, System.monotonic_time(:millisecond) + timeout)
  end

  defp try_connect(path, deadline) do
    with {:ok, socket} <-
           :gen_tcp.connect(
             {:local, path},
             0,
             [:binary, packet: :line, active: false, buffer: 1_000_000],
             1_000
           ),
         {:ok, "cultivar console." <> _} <- :gen_tcp.recv(socket, 0, 5_000) do
      socket
    else
      _ ->
        if System.monotonic_time(:millisecond) > deadline, do: flunk("the node never came up")
        Process.sleep(500)
        try_connect(path, deadline)
    end
  end

  defp wait_for(fun, tries) do
    cond do
      fun.() ->
        :ok

      tries == 0 ->
        flunk("gave up waiting")

      true ->
        Process.sleep(500)
        wait_for(fun, tries - 1)
    end
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(output)
  end

  defp start(name, nodes, opts \\ []) do
    node = nodes[name]

    peers =
      for {peer, other} <- nodes,
          peer != name,
          peer in Keyword.get(opts, :peers, @names),
          do: "#{peer}=127.0.0.1:#{other.port}"

    File.rm(Path.join(node.root, "data/console.sock"))

    env = [
      {"CULTIVAR_STATE", node.state},
      {"CULTIVAR_BACKEND", "fake"},
      {"CULTIVAR_CLUSTER_NAME", name},
      {"CULTIVAR_CLUSTER_LISTEN", "127.0.0.1:#{node.port}"},
      {"CULTIVAR_CLUSTER_PEERS", peers |> Enum.sort() |> Enum.join(",")},
      {"CULTIVAR_NODE_TICK", "8"},
      # Every question this test asks a node is a turn of its (scripted) model, and the node counts those.
      {"CULTIVAR_MAX_CALLS_PER_HOUR", "100000"},
      {"CULTIVAR_HEARTBEAT_MS", "500"},
      {"CULTIVAR_WATCHDOG_STALE_S", "20"},
      {"CULTIVAR_WATCHDOG_GRACE_S", "240"},
      {"CULTIVAR_WATCHDOG_POLL_S", "1"},
      {"MIX_ENV", "dev"},
      {"ANTHROPIC_API_KEY", nil},
      {"CULTIVAR_SANDBOX", nil},
      {"CULTIVAR_DATA", nil}
    ]

    {_, 0} =
      System.cmd(
        "sh",
        ["-c", "nohup kernel/run.sh >>#{node.dir}/run.log 2>&1 & echo $! > #{node.dir}/run.pid"],
        cd: node.root,
        env: env
      )
  end

  defp stop(node) do
    with {:ok, pid} <- File.read(Path.join(node.dir, "run.pid")) do
      System.cmd("kill", [String.trim(pid)], stderr_to_stdout: true)
      File.rm(Path.join(node.dir, "run.pid"))
      wait_gone(node.dir, 60)
    end
  end

  # Until nothing started from that directory is left, or about six seconds have passed.
  defp wait_gone(dir, tries) do
    {listing, _} = System.cmd("pgrep", ["-f", dir], stderr_to_stdout: true)

    cond do
      String.trim(listing) == "" ->
        :ok

      tries == 0 ->
        System.cmd("pkill", ["-9", "-f", dir], stderr_to_stdout: true)

      true ->
        Process.sleep(100)
        wait_gone(dir, tries - 1)
    end
  end
end
