defmodule Molt.ClusterSyncTest do
  @moduledoc """
  A promotion reaching every node, with real nodes: each peer has its own git checkout (a copy of this one, with a tiny
  test suite so that the promoter's checks, which run the real smoke test and `mix test` in it, are quick), its own
  compiled code (`_build/test`) and its own data directory.
  """
  use ExUnit.Case
  @moduletag :distributed
  @moduletag timeout: 600_000
  Code.require_file("peer_helper.exs", __DIR__)

  setup_all do
    Peers.start_here()
    :ok
  end

  # -- helpers ----------------------------------------------------------------

  defp git(dir, args) do
    {out, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t"] ++ args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  defp make_repo do
    dir = Path.join(System.tmp_dir!(), "molt-repo-#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "test"))
    here = File.cwd!()
    for entry <- ["lib", "priv", "kernel", "mix.exs", ".gitignore"], do: File.cp_r!(Path.join(here, entry), Path.join(dir, entry))
    for file <- ["test_helper.exs", "gateway_harness.exs"], do: File.cp!(Path.join(here, "test/" <> file), Path.join(dir, "test/" <> file))
    File.write!(Path.join(dir, "test/tiny_test.exs"), "defmodule TinyTest do\n  use ExUnit.Case\n  test \"works\", do: assert(1 + 1 == 2)\nend\n")
    git(dir, ["init", "-q", "-b", "main"])
    git(dir, ["add", "-A"])
    git(dir, ["commit", "-q", "-m", "start"])
    File.mkdir_p!(Path.join(dir, "_build"))
    File.cp_r!(Path.join(here, "_build/test"), Path.join(dir, "_build/test"))
    dir
  end

  # Starts two nodes `a` and `b` (each with its own checkout) that know each other, and also a third peer that does not exist.
  # `prepare.(a_repo, b_repo)` runs before the nodes start. Returns a map.
  defp start_pair(prepare \\ fn _, _ -> :ok end, config \\ []) do
    # one history, copied: two repos made separately would have different first commits whenever the clock ticked between them
    a_repo = make_repo()
    b_repo = a_repo <> "-b"
    File.cp_r!(a_repo, b_repo)
    repos = %{a: a_repo, b: b_repo}
    prepare.(repos.a, repos.b)
    nodes = for {k, repo} <- repos, into: %{}, do: {k, Peers.start(root: repo, code_dir: repo, start: false)}
    names = for {k, n} <- nodes, into: %{}, do: {k, Atom.to_string(n.node)}

    for {k, other} <- [a: :b, b: :a] do
      peers = [names[other]] ++ if(k == :a, do: ["ghost@127.0.0.1"], else: [])
      settings = [node_name: Atom.to_string(k), node_peers: peers, cluster_retry_ms: 300, cluster_call_ms: 10_000, cluster_sync_ms: 600_000, cluster_adopt_ms: 400_000] ++ config
      for {key, v} <- settings, do: :ok = :peer.call(nodes[k].pid, Application, :put_env, [:molt, key, v])
    end

    for {_, n} <- nodes, do: {:ok, _} = :peer.call(n.pid, Application, :ensure_all_started, [:molt], 30_000)
    on_exit(fn -> for {_, n} <- nodes, do: Peers.stop(n); for {_, r} <- repos, do: File.rm_rf(r) end)
    %{repos: repos, nodes: nodes, names: names}
  end

  defp rpc(n, m, f, a \\ [], timeout \\ 600_000), do: :erpc.call(n.node, m, f, a, timeout)
  defp commit(n), do: rpc(n, Molt.Cluster, :commit)
  defp console(n), do: rpc(n, Molt.Log, :read, ["console"])
  defp notes(n), do: for(%{"type" => "peer_promotion", "body" => b} <- console(n), do: b)
  defp wait_connected(n, name), do: Peers.wait(fn -> name in rpc(n, Molt.Cluster, :connected) end, 30_000)

  defp commit_file(repo, path, text, message) do
    File.mkdir_p!(Path.dirname(Path.join(repo, path)))
    File.write!(Path.join(repo, path), text)
    git(repo, ["add", "-A"])
    git(repo, ["commit", "-q", "-m", message])
    git(repo, ["rev-parse", "HEAD"])
  end

  @probe "defmodule Molt.Probe do\n  def hi, do: :hello\nend\n"

  # -- tests --------------------------------------------------------------------

  test "a promotion on a is carried to b, which checks and loads it; the promoting log gets a note per peer" do
    %{nodes: %{a: a, b: b}, repos: repos, names: names} = start_pair()
    wait_connected(a, names.b)
    wait_connected(b, "a" |> then(fn _ -> Atom.to_string(a.node) end))
    # b has a log, so that it gets the `code_changed` announcement
    rpc(b, Molt.Router, :deliver, [%{"log" => "console", "source" => "console", "type" => "message", "body" => %{"text" => "hello"}}])
    before = commit(b)
    assert commit(a) == before

    {:ok, w} = rpc(a, Molt.Promoter, :checkout)
    File.write!(Path.join(w.path, "lib/molt/probe.ex"), @probe)
    assert {:ok, tip} = rpc(a, Molt.Promoter, :promote, [w.path, "add a probe"])
    assert commit(a) == tip

    # a's note for b is written when b has finished loading, so wait for the notes first
    Peers.wait(fn -> length(notes(a)) == 2 end, 300_000)
    assert commit(b) == tip
    assert rpc(b, Molt.Probe, :hi) == :hello
    assert git(repos.b, ["rev-parse", "last-good"]) == tip
    assert Enum.any?(console(b), &(&1["type"] == "code_changed" and &1["body"]["summary"] == "add a probe"))

    # a hears how each peer got on: one note each, in the log of the promotion (outside a turn, "console")
    by_peer = Map.new(notes(a), &{&1["peer"], &1["outcome"]})
    assert by_peer == %{names.b => "took", "ghost@127.0.0.1" => "not_connected"}
    assert Enum.all?(Enum.filter(console(a), &(&1["type"] == "peer_promotion")), &(&1["source"] == "promoter"))

    # the lock is free again
    assert {:ok, holder} = rpc(a, Molt.Cluster.Sync, :lock, [2_000])
    rpc(a, Molt.Cluster.Sync, :release, [holder])
    assert {:ok, holder2} = rpc(b, Molt.Cluster.Sync, :lock, [2_000])
    rpc(b, Molt.Cluster.Sync, :release, [holder2])
  end

  test "a peer that finds a commit broken refuses it, keeps its code, and the note comes back" do
    %{nodes: %{a: a, b: b}, repos: repos, names: names} = start_pair()
    wait_connected(a, names.b)
    before = commit(b)
    tip = commit_file(repos.a, "test/broken_test.exs", "defmodule BrokenTest do\n  use ExUnit.Case\n  test \"fails\", do: assert(false)\nend\n", "break")
    assert commit(a) == tip

    assert {:error, {:tests_failed, _}} = rpc(a, Molt.Cluster.Sync, :push, [names.b])
    rpc(a, Molt.Cluster.Sync, :offer, [tip, "console", nil])
    Peers.wait(fn -> Enum.any?(notes(a), &(&1["peer"] == names.b)) end, 300_000)
    note = Enum.find(notes(a), &(&1["peer"] == names.b))
    assert note["outcome"] == "refused"
    assert note["text"] =~ "tests_failed"
    assert commit(b) == before
    assert git(repos.b, ["rev-parse", "HEAD"]) == before
  end

  test "a peer on older code (without the sync functions) stays as it was, and the note says so" do
    %{nodes: %{a: a, b: b}, repos: repos, names: names} =
      start_pair(fn _a, b -> File.rm!(Path.join(b, "_build/test/lib/molt/ebin/Elixir.Molt.Cluster.Sync.beam")) end)

    wait_connected(a, names.b)
    tip = commit_file(repos.a, "lib/molt/probe.ex", @probe, "probe")
    assert rpc(a, Molt.Cluster.Sync, :push, [names.b]) == {:error, :older_code}
    rpc(a, Molt.Cluster.Sync, :offer, [tip, "console", nil])
    Peers.wait(fn -> Enum.any?(notes(a), &(&1["peer"] == names.b)) end, 60_000)
    assert Enum.find(notes(a), &(&1["peer"] == names.b))["outcome"] == "older_code"
    assert commit(b) != tip
  end

  test "a node that was behind catches up when it connects" do
    %{nodes: %{a: a, b: b}, repos: repos} =
      start_pair(fn a, _b -> commit_file(a, "lib/molt/probe.ex", @probe, "ahead") end)

    tip = commit(a)
    # a writes its note when b has finished loading
    Peers.wait(fn -> Enum.any?(notes(a), &(&1["kind"] == "catch-up" and &1["outcome"] == "took")) end, 120_000)
    assert commit(b) == tip
    assert rpc(b, Molt.Probe, :hi) == :hello
    assert git(repos.b, ["rev-parse", "last-good"]) == tip
  end

  test "diverged histories are left alone and recorded once on each node, with the same id" do
    %{nodes: %{a: a, b: b}, repos: repos} =
      start_pair(fn a, b ->
        commit_file(a, "lib/molt/probe_a.ex", "defmodule Molt.ProbeA do\nend\n", "a goes its way")
        commit_file(b, "lib/molt/probe_b.ex", "defmodule Molt.ProbeB do\nend\n", "b goes its way")
      end)

    diverged = fn n -> for %{"type" => "event", "body" => %{"kind" => "cluster_diverged"}} = e <- console(n), do: e end
    Peers.wait(fn -> diverged.(a) != [] and diverged.(b) != [] end, 60_000)
    # another comparison changes nothing and writes nothing new
    rpc(a, Molt.Cluster.Sync, :catch_up, [Atom.to_string(b.node)])
    rpc(b, Molt.Cluster.Sync, :catch_up, [Atom.to_string(a.node)])
    assert [ea] = diverged.(a)
    assert [eb] = diverged.(b)
    assert ea["id"] == eb["id"]
    assert ea["source"] == "promoter"
    assert ea["body"]["commits"] |> Map.values() |> Enum.sort() == Enum.sort([git(repos.a, ["rev-parse", "HEAD"]), git(repos.b, ["rev-parse", "HEAD"])])
    refute commit(a) == commit(b)
  end

  test "one promotion at a time across the cluster" do
    %{nodes: %{a: a, b: b}, repos: _repos, names: names} = start_pair(fn _, _ -> :ok end, cluster_lock_ms: 1_000)
    wait_connected(a, names.b)
    {:ok, holder} = rpc(a, Molt.Cluster.Sync, :lock, [2_000])
    assert rpc(b, Molt.Cluster.Sync, :lock, [300]) == {:error, :lock_timeout}

    {:ok, w} = rpc(b, Molt.Promoter, :checkout)
    File.write!(Path.join(w.path, "lib/molt/probe.ex"), @probe)
    assert {:error, {:cluster_lock, _}} = rpc(b, Molt.Promoter, :promote, [w.path, "waits for the lock"])

    rpc(a, Molt.Cluster.Sync, :release, [holder])
    assert {:ok, holder2} = rpc(b, Molt.Cluster.Sync, :lock, [5_000])
    rpc(b, Molt.Cluster.Sync, :release, [holder2])
  end
end
