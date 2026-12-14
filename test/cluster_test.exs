defmodule Molt.ClusterTest do
  @moduledoc """
  Runs three whole systems on this machine as one cluster, the way three
  machines would: each node in its own sandbox with no network, started by
  kernel/run.sh, joined only through kernel/link.exs. The leg between
  "machines" is TCP on this machine's loopback.

  Needs Linux with bubblewrap, and is slow, so it is excluded by default:

      mix test --only cluster
  """
  use ExUnit.Case
  @moduletag :cluster
  @moduletag timeout: 900_000

  @secret "cluster-test-secret-0123456789"
  @copied ~w(lib test kernel priv mix.exs .gitignore DESIGN.md README.md)
  @names ~w(a b c)

  setup_all do
    base = Path.join(System.tmp_dir!(), "molt-cluster-#{System.pid()}-#{System.unique_integer([:positive])}")
    ports = free_ports(length(@names))

    nodes =
      for {name, port} <- Enum.zip(@names, ports), into: %{} do
        dir = Path.join(base, name)
        root = Path.join(dir, "checkout")
        state = Path.join(dir, "state")
        File.mkdir_p!(root)
        File.mkdir_p!(state)
        File.write!(Path.join(state, "cookie"), @secret <> "\n")
        File.chmod!(Path.join(state, "cookie"), 0o600)
        for item <- @copied, File.exists?(item), do: File.cp_r!(item, Path.join(root, item))
        git!(root, ["init", "-q", "-b", "main"])
        git!(root, ["config", "user.name", "cluster-test"])
        git!(root, ["config", "user.email", "cluster-test@localhost"])
        git!(root, ["add", "-A"])
        git!(root, ["commit", "-q", "-m", "embryo"])
        {name, %{dir: dir, root: root, state: state, port: port}}
      end

    on_exit(fn ->
      for {_, node} <- nodes, do: stop(node)
      System.cmd("pkill", ["-9", "-f", base], stderr_to_stdout: true)
      File.rm_rf!(base)
    end)

    {:ok, base: base, nodes: nodes}
  end

  test "three sandboxed nodes form a cluster through the link, and reach nothing else", %{nodes: nodes} do
    for name <- @names, do: start(name, nodes)
    consoles = for name <- @names, into: %{}, do: {name, connect(nodes[name].root, 400_000)}
    a = consoles["a"]

    step("each node has its name, and knows its peers by name only", fn ->
      for name <- @names do
        assert inside(consoles[name], "node()") == ~s|:"molt@#{name}.molt"|
        assert inside(consoles[name], ~s|System.get_env("MOLT_NODE_PEERS")|) == inspect(Enum.join(@names -- [name], ","))
        # No addresses: where a peer really is, is known only outside the sandbox.
        assert inside(consoles[name], ~s|Enum.filter(System.get_env(), fn {k, _} -> String.starts_with?(k, "MOLT_CLUSTER") end)|) == "[]"
      end
    end)

    step("a node connects to its peers and can call them", fn ->
      assert inside(a, ~s|{Node.connect(:"molt@b.molt"), Node.connect(:"molt@c.molt")}|) == "{true, true}"
      assert inside(a, ~s|:erpc.call(:"molt@b.molt", Molt.Config, :get, [:root])|) == inspect(nodes["b"].root)
      assert inside(a, ~s|:erpc.call(:"molt@c.molt", Molt.Config, :get, [:root])|) == inspect(nodes["c"].root)
    end)

    step("the others find each other without being asked (a full mesh)", fn ->
      wait_for(fn -> inside(consoles["b"], "Enum.sort(Node.list())") == ~s|[:"molt@a.molt", :"molt@c.molt"]| end, 50)
      assert inside(consoles["c"], ~s|:erpc.call(:"molt@b.molt", :erlang, :node, [])|) == ~s|:"molt@b.molt"|
    end)

    step("a process on one node is called by name from another", fn ->
      assert inside(consoles["b"], ~s|{:ok, _} = Agent.start(fn -> :kept_on_b end, name: :cluster_probe); :started|) == ":started"
      assert inside(consoles["c"], ~s|Agent.get({:cluster_probe, :"molt@b.molt"}, Function, :identity, [])|) == ":kept_on_b"
    end)

    step("a node still has no network, and no way to a machine that is not a peer", fn ->
      assert inside(a, ~s|:gen_tcp.connect({127, 0, 0, 1}, #{nodes["b"].port}, [], 1500)|) == "{:error, :econnrefused}"
      assert inside(a, ~s|:gen_tcp.connect({1, 1, 1, 1}, 443, [], 1500)|) =~ "{:error, "
      assert inside(a, ~s|Node.connect(:"molt@d.molt")|) == "false"
      assert inside(a, ~s|Enum.sort(File.ls!("/run/molt"))|) == ~s|["in.sock", "peer-b.sock", "peer-c.sock"]|
    end)

    step("the link takes connections only from the peers' hosts", fn ->
      # The peers are all at 127.0.0.1 here, so a connection that comes from 127.0.0.2 is a stranger.
      {:ok, stranger} = :gen_tcp.connect({127, 0, 0, 1}, nodes["a"].port, [:binary, active: false, ip: {127, 0, 0, 2}], 2_000)
      :gen_tcp.send(stranger, "hello")
      assert :gen_tcp.recv(stranger, 0, 3_000) in [{:error, :closed}, {:error, :econnreset}]
      assert File.read!(Path.join(nodes["a"].state, "link.log")) =~ "refused a connection from 127.0.0.2"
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

    step("a promotion still works on a node in a cluster, and changes that node only", fn ->
      source = "defmodule Molt.Hello do\n  @moduledoc \"Says hi.\"\n  def hi, do: :hi_from_a\nend\n"
      code = ~s|{:ok, w} = Molt.Promoter.checkout(); File.write!(Path.join(w.path, "lib/molt/hello.ex"), #{inspect(source)}); Molt.Promoter.promote(w.path, "add hello") \|> case do {:ok, _} -> :promoted; other -> other end|
      assert inside(a, code) =~ ~r/^\{:ok, "[0-9a-f]{40}"\}$/
      assert inside(a, "Molt.Hello.hi()") == ":hi_from_a"
      assert inside(a, "Enum.sort(Node.list())") == ~s|[:"molt@b.molt", :"molt@c.molt"]|
      # Code is per node. Carrying a promotion to the other nodes is the body's job, and is not built yet.
      assert inside(a, ~s|:erpc.call(:"molt@b.molt", Code, :ensure_loaded?, [Molt.Hello])|) == "false"
    end)

    step("a peer that goes away is noticed, and can come back", fn ->
      stop(nodes["c"])
      wait_for(fn -> inside(a, "Enum.sort(Node.list())") == ~s|[:"molt@b.molt"]| end, 150)
      assert inside(a, ~s|Node.connect(:"molt@c.molt")|) == "false"
      assert inside(a, ~s|:erpc.call(:"molt@b.molt", :erlang, :node, [])|) == ~s|:"molt@b.molt"|

      start("c", nodes)
      c = connect(nodes["c"].root, 400_000)
      wait_for(fn -> inside(a, ~s|Node.connect(:"molt@c.molt")|) == "true" end, 100)
      wait_for(fn -> inside(c, "Enum.sort(Node.list())") == ~s|[:"molt@a.molt", :"molt@b.molt"]| end, 50)
    end)
  end

  test "the link refuses settings that would open it wider than a peer list" do
    run = fn env ->
      state = Path.join(System.tmp_dir!(), "molt-link-#{System.pid()}-#{System.unique_integer([:positive])}")
      File.mkdir_p!(state)
      base = [{"MOLT_STATE", state}, {"MOLT_DATA", state}, {"MOLT_CLUSTER_NAME", "a"}, {"MOLT_CLUSTER_LISTEN", "127.0.0.1:1"}, {"MOLT_CLUSTER_PEERS", ""}]
      merged = Enum.reduce(env, Map.new(base), fn {k, v}, acc -> Map.put(acc, k, v) end)
      result = System.cmd("elixir", ["kernel/link.exs", "outside"], env: Map.to_list(merged), stderr_to_stdout: true)
      File.rm_rf!(state)
      result
    end

    assert {out, 2} = run.([{"MOLT_CLUSTER_LISTEN", "0.0.0.0:9100"}])
    assert out =~ "not 0.0.0.0"
    assert {_, 2} = run.([{"MOLT_CLUSTER_LISTEN", "some-host-name:9100"}])
    assert {_, 2} = run.([{"MOLT_CLUSTER_LISTEN", "127.0.0.1"}])
    assert {out, 2} = run.([{"MOLT_CLUSTER_PEERS", "b=127.0.0.1"}])
    assert out =~ "name=host:port"
    assert {_, 2} = run.([{"MOLT_CLUSTER_PEERS", "Bad Name=127.0.0.1:9100"}])
    assert {out, 2} = run.([{"MOLT_CLUSTER_PEERS", "a=127.0.0.1:9100"}])
    assert out =~ "names this node itself"
    assert {_, 2} = run.([{"MOLT_CLUSTER_NAME", "has space"}])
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
  defp inside(console, code) do
    case ask(console, "eval: " <> code) do
      "molt> done: => " <> value -> value
      other -> other
    end
  end

  defp ask(console, line) do
    :ok = :gen_tcp.send(console, line <> "\n")
    reply(console)
  end

  defp reply(console) do
    case :gen_tcp.recv(console, 0, 600_000) do
      {:ok, "molt> " <> _ = line} -> String.trim_trailing(line, "\n")
      {:ok, "[error]" <> _ = line} -> String.trim_trailing(line, "\n")
      {:ok, _other} -> reply(console)
    end
  end

  defp connect(root, timeout) do
    path = Path.join(root, "data/console.sock")
    try_connect(path, System.monotonic_time(:millisecond) + timeout)
  end

  defp try_connect(path, deadline) do
    with {:ok, socket} <- :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false, buffer: 1_000_000], 1_000),
         {:ok, "molt console." <> _} <- :gen_tcp.recv(socket, 0, 5_000) do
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
      fun.() -> :ok
      tries == 0 -> flunk("gave up waiting")
      true -> (Process.sleep(200); wait_for(fun, tries - 1))
    end
  end

  defp git!(dir, args) do
    {output, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(output)
  end

  defp start(name, nodes) do
    node = nodes[name]
    peers = for {peer, other} <- nodes, peer != name, do: "#{peer}=127.0.0.1:#{other.port}"
    File.rm(Path.join(node.root, "data/console.sock"))

    env = [
      {"MOLT_STATE", node.state},
      {"MOLT_BACKEND", "fake"},
      {"MOLT_CLUSTER_NAME", name},
      {"MOLT_CLUSTER_LISTEN", "127.0.0.1:#{node.port}"},
      {"MOLT_CLUSTER_PEERS", peers |> Enum.sort() |> Enum.join(",")},
      {"MOLT_NODE_TICK", "8"},
      {"MOLT_HEARTBEAT_MS", "500"},
      {"MOLT_WATCHDOG_STALE_S", "20"},
      {"MOLT_WATCHDOG_GRACE_S", "240"},
      {"MOLT_WATCHDOG_POLL_S", "1"},
      {"MIX_ENV", "dev"},
      {"ANTHROPIC_API_KEY", nil},
      {"MOLT_SANDBOX", nil},
      {"MOLT_DATA", nil}
    ]

    {_, 0} = System.cmd("sh", ["-c", "nohup kernel/run.sh >>#{node.dir}/run.log 2>&1 & echo $! > #{node.dir}/run.pid"], cd: node.root, env: env)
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
      String.trim(listing) == "" -> :ok
      tries == 0 -> System.cmd("pkill", ["-9", "-f", dir], stderr_to_stdout: true)
      true -> (Process.sleep(100); wait_gone(dir, tries - 1))
    end
  end
end
