defmodule Cultivar.ClusterSyncRig do
  @moduledoc """
  What the `Cultivar.ClusterSync*Test` modules share: pairs of real nodes (`:peer`), each with its own git checkout (a copy of
  this one, with a tiny test suite so that the promoter's checks, which run the real smoke test and `mix test` in it, are
  quick), its own copy of the compiled code (`_build/test`: a commit a peer takes is compiled there and loaded from there
  by `Cultivar.Reload`, and one test damages that copy) and its own data directory.

  The checks a peer makes of an offered commit (a smoke test and `mix test` in fresh VMs, a few seconds together) run for
  real in exactly one test, `Cultivar.ClusterSyncRealTest`. Everywhere else `start_pair` sets `adopt_checks: :skip` on the peers,
  or `{:fail, reason}` (see `Cultivar.Promoter.adopt/2`), so those tests are about the cluster's behaviour and not the checks.
  """
  import ExUnit.Callbacks, only: [on_exit: 1]
  Code.require_file("peer_helper.exs", __DIR__)


  def git(dir, args) do
    {out, 0} = System.cmd("git", ["-c", "user.name=t", "-c", "user.email=t@t"] ++ args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  def make_repo do
    dir = Path.join(System.tmp_dir!(), "cultivar-repo-#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "test"))
    here = File.cwd!()
    for entry <- ["lib", "priv", "kernel", "mix.exs", ".gitignore"], do: File.cp_r!(Path.join(here, entry), Path.join(dir, entry))
    for file <- ["test_helper.exs", "gateway_harness.exs", "peer_helper.exs"], do: File.cp!(Path.join(here, "test/" <> file), Path.join(dir, "test/" <> file))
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
  def start_pair(prepare \\ fn _, _ -> :ok end, config \\ []) do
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
      settings = [node_name: Atom.to_string(k), node_peers: peers, cluster_retry_ms: 300, cluster_call_ms: 10_000, cluster_sync_ms: 600_000, cluster_adopt_ms: 400_000, adopt_checks: :skip] ++ config
      for {key, v} <- settings, do: :ok = :peer.call(nodes[k].pid, Application, :put_env, [:cultivar, key, v])
    end

    for {_, n} <- nodes, do: {:ok, _} = :peer.call(n.pid, Application, :ensure_all_started, [:cultivar], 30_000)
    on_exit(fn -> for {_, n} <- nodes, do: Peers.stop(n); for {_, r} <- repos, do: File.rm_rf(r) end)
    %{repos: repos, nodes: nodes, names: names}
  end

  def rpc(n, m, f, a \\ [], timeout \\ 600_000), do: :erpc.call(n.node, m, f, a, timeout)
  def commit(n), do: rpc(n, Cultivar.Cluster, :commit)
  def console(n), do: rpc(n, Cultivar.Log, :read, ["console"])
  # Notes for the owner that belong to no conversation (a promotion made outside a turn, catch-up, divergence).
  def notices(n), do: rpc(n, Cultivar.Log, :read, ["notices"])
  def notes(n), do: for(%{"type" => "peer_promotion", "body" => b} <- notices(n), do: b)
  def wait_connected(n, name), do: Peers.wait(fn -> name in rpc(n, Cultivar.Cluster, :connected) end, 30_000)

  def commit_file(repo, path, text, message) do
    File.mkdir_p!(Path.dirname(Path.join(repo, path)))
    File.write!(Path.join(repo, path), text)
    git(repo, ["add", "-A"])
    git(repo, ["commit", "-q", "-m", message])
    git(repo, ["rev-parse", "HEAD"])
  end

  # How many times a function has been called on a node since `count_calls/2` was started on it (`:erlang.trace_pattern` call counting).
  def count_calls(n, {_m, _f, _a} = mfa), do: rpc(n, :erlang, :trace_pattern, [mfa, true, [:call_count]])
  def calls(n, mfa), do: rpc(n, :erlang, :trace_info, [mfa, :call_count]) |> elem(1)

  # Waits until the node's cluster process is idle: no comparison with a peer is running AND no quick re-comparison is
  # pending (a comparison that could not be made leaves a `{:resync, peer}` timer, which backs off and can fire seconds
  # later; the process keeps it in `timers` until it has handled the message).
  def settle(n) do
    Peers.wait(
      fn ->
        s = rpc(n, :sys, :get_state, [Cultivar.Cluster])
        s.syncing == %{} and s.timers == %{}
      end,
      30_000
    )
  end

  # Stops the node's cluster process from acting on its own (timers and messages queue up) while a test makes a commit
  # and counts the offers that follow it, so that the test's own offer is the only one. `settle/1` alone cannot promise
  # that: a connection's `nodeup` may not have reached the process yet. Messages that queued up are handled by `resume/1`;
  # by then the commit has been offered, and a comparison that finds it taken or refused offers nothing.
  def pause(n), do: (settle(n); :ok = rpc(n, :sys, :suspend, [Cultivar.Cluster]))
  def resume(n), do: :ok = rpc(n, :sys, :resume, [Cultivar.Cluster])

  def catch_up_notes(n), do: Enum.filter(notes(n), &(&1["kind"] == "catch-up"))

  def probe, do: "defmodule Cultivar.Probe do\n  def hi, do: :hello\nend\n"

end

defmodule Cultivar.ClusterSyncRealTest do
  @moduledoc """
  The one test in which a peer's checks of a promoted commit are the real ones (see `Cultivar.ClusterSyncRig`).

  The cluster sync tests are `async: true`, which here means only that these two modules run at the same time (every other
  module is synchronous, and the synchronous ones run afterwards): they share nothing but the test VM's distribution,
  and each test has its own nodes, checkouts and data directories.
  """
  use ExUnit.Case, async: true
  @moduletag :distributed
  @moduletag timeout: 600_000
  import Cultivar.ClusterSyncRig
  @probe Cultivar.ClusterSyncRig.probe()

  setup_all do
    Peers.start_here()
    :ok
  end

  test "a promotion on a is carried to b, which checks and loads it; the promoting log gets a note per peer" do
    # the one test that goes through the peer's real checks: smoke test and unit tests in fresh VMs, built from nothing
    %{nodes: %{a: a, b: b}, repos: repos, names: names} = start_pair(fn _, _ -> :ok end, adopt_checks: :real)
    wait_connected(a, names.b)
    wait_connected(b, "a" |> then(fn _ -> Atom.to_string(a.node) end))
    # b has a log, so that it gets the `code_changed` announcement
    rpc(b, Cultivar.Router, :deliver, [%{"log" => "console", "source" => "console", "type" => "message", "body" => %{"text" => "hello"}}])
    before = commit(b)
    assert commit(a) == before

    {:ok, w} = rpc(a, Cultivar.Promoter, :checkout)
    File.write!(Path.join(w.path, "lib/cultivar/probe.ex"), @probe)
    assert {:ok, tip} = rpc(a, Cultivar.Promoter, :promote, [w.path, "add a probe"])
    assert commit(a) == tip

    # a's note for b is written when b has finished loading, so wait for the notes first
    Peers.wait(fn -> length(notes(a)) == 2 end, 300_000)
    # If b refused, its note says why: show that rather than only the commit it stayed on.
    assert Enum.find(notes(a), &(&1["peer"] == names.b))["outcome"] == "took", inspect(notes(a), pretty: true, limit: :infinity, printable_limit: 4_000)
    assert commit(b) == tip
    assert rpc(b, Cultivar.Probe, :hi) == :hello
    assert git(repos.b, ["rev-parse", "last-good"]) == tip
    assert Enum.any?(console(b), &(&1["type"] == "code_changed" and &1["body"]["summary"] == "add a probe"))

    # a hears how each peer got on: one note each, in the log of the promotion (outside a turn, the `notices` log, which starts no turn)
    by_peer = Map.new(notes(a), &{&1["peer"], &1["outcome"]})
    assert by_peer == %{names.b => "took", "ghost@127.0.0.1" => "not_connected"}
    assert Enum.all?(Enum.filter(notices(a), &(&1["type"] == "peer_promotion")), &(&1["source"] == "promoter"))

    # the lock is free again
    assert {:ok, holder} = rpc(a, Cultivar.Cluster.Sync, :lock, [2_000])
    rpc(a, Cultivar.Cluster.Sync, :release, [holder])
    assert {:ok, holder2} = rpc(b, Cultivar.Cluster.Sync, :lock, [2_000])
    rpc(b, Cultivar.Cluster.Sync, :release, [holder2])
  end
end

defmodule Cultivar.ClusterSyncTest do
  @moduledoc "The cluster's behaviour around a promotion, with the peers' checks replaced (see `Cultivar.ClusterSyncRig`)."
  use ExUnit.Case, async: true
  @moduletag :distributed
  @moduletag timeout: 600_000
  import Cultivar.ClusterSyncRig
  @probe Cultivar.ClusterSyncRig.probe()

  setup_all do
    Peers.start_here()
    :ok
  end

  test "a peer that finds a commit broken refuses it, keeps its code, and the note comes back" do
    # what the peer's checks find is replaced here (the real checks are run by the first test)
    %{nodes: %{a: a, b: b}, repos: repos, names: names} = start_pair(fn _, _ -> :ok end, adopt_checks: {:fail, {:tests_failed, "1 test, 1 failure"}})
    wait_connected(a, names.b)
    before = commit(b)
    pause(a)
    tip = commit_file(repos.a, "lib/cultivar/probe.ex", @probe, "break")
    assert commit(a) == tip

    assert {:error, {:tests_failed, _}} = rpc(a, Cultivar.Cluster.Sync, :push, [names.b])
    rpc(a, Cultivar.Cluster.Sync, :offer, [tip, "notices", nil])
    Peers.wait(fn -> Enum.any?(notes(a), &(&1["peer"] == names.b)) end, 300_000)
    note = Enum.find(notes(a), &(&1["peer"] == names.b))
    assert note["outcome"] == "refused"
    assert note["text"] =~ "tests_failed"
    assert commit(b) == before
    assert git(repos.b, ["rev-parse", "HEAD"]) == before
    resume(a)
  end

  test "a refused commit is not offered again: not at a tick, not after a restart; an explicit push and a newer commit are" do
    %{nodes: %{a: a, b: b}, repos: repos, names: names} = start_pair(fn _, _ -> :ok end, adopt_checks: {:fail, {:tests_failed, "1 test, 1 failure"}})
    wait_connected(a, names.b)
    settle(a)
    receive_mfa = {Cultivar.Cluster.Sync, :receive_commit, 1}
    count_calls(b, receive_mfa)
    pause(a)
    tip = commit_file(repos.a, "lib/cultivar/probe.ex", @probe, "break")

    # a promotion's offer writes its note in the promoting log (not the notices log): that also counts
    rpc(a, Cultivar.Cluster.Sync, :offer, [tip, "some-conversation", nil])
    Peers.wait(fn -> Enum.any?(rpc(a, Cultivar.Log, :read, ["some-conversation"]), &(&1["body"]["peer"] == names.b)) end, 60_000)
    assert calls(b, receive_mfa) == 1
    resume(a)

    # the periodic comparison leaves it alone (`:sync` is what the timer sends), and so does a comparison on demand
    pid = rpc(a, Process, :whereis, [Cultivar.Cluster])

    send_tick = fn ->
      rpc(a, Kernel, :send, [rpc(a, Process, :whereis, [Cultivar.Cluster]), :sync])
      settle(a)
    end

    send_tick.()
    assert rpc(a, Cultivar.Cluster.Sync, :catch_up, [names.b]) == :refused_before
    assert calls(b, receive_mfa) == 1
    assert catch_up_notes(a) == []

    # a restart of the cluster process (it compares at once when it starts) changes nothing: the notes are the memory
    rpc(a, Process, :exit, [pid, :kill])
    Peers.wait(fn -> (p = rpc(a, Process, :whereis, [Cultivar.Cluster])) != nil and p != pid end, 30_000)
    wait_connected(a, names.b)
    Process.sleep(1_500)
    settle(a)
    send_tick.()
    assert calls(b, receive_mfa) == 1

    # an explicit push offers again, whatever happened before
    assert {:error, {:tests_failed, _}} = rpc(a, Cultivar.Cluster.Sync, :push, [names.b])
    assert calls(b, receive_mfa) == 2

    # a newer commit is a new offer; its refusal is noted once, however often it is compared
    tip2 = commit_file(repos.a, "lib/cultivar/probe2.ex", "defmodule Cultivar.Probe2 do\nend\n", "break more")
    assert {:offered, ^tip2, {:error, {:tests_failed, _}}} = rpc(a, Cultivar.Cluster.Sync, :catch_up, [names.b])
    assert calls(b, receive_mfa) == 3
    assert rpc(a, Cultivar.Cluster.Sync, :catch_up, [names.b]) == :refused_before
    send_tick.()
    assert calls(b, receive_mfa) == 3
    assert [note] = catch_up_notes(a)
    assert %{"commit" => ^tip2, "outcome" => "refused", "reason" => "tests_failed"} = note
    assert note["text"] =~ "Not offered again by itself"
    assert commit(b) != tip2
  end

  test "an outcome that can change by itself (not connected, a timeout) is offered again; a note is written when the outcome is new" do
    %{nodes: %{a: a, b: b}, repos: repos, names: names} = start_pair()
    wait_connected(a, names.b)
    pause(a)
    tip = commit_file(repos.a, "lib/cultivar/probe.ex", @probe, "probe")

    for {outcome, ts} <- [{"not_connected", "2020-01-01T00:00:00Z"}, {"timeout", "2020-01-01T00:00:01Z"}] do
      body = %{"peer" => names.b, "commit" => tip, "outcome" => outcome, "kind" => "promotion", "text" => outcome}
      event = rpc(a, Cultivar.Event, :new, ["console", "promoter", "peer_promotion", body, %{"ts" => ts}])
      {:ok, _} = rpc(a, Cultivar.Log, :append, [event])
    end

    refute rpc(a, Cultivar.Cluster.Sync, :refusal_recorded?, [names.b, tip, commit(b)])
    assert {:offered, ^tip, {:ok, :took}} = rpc(a, Cultivar.Cluster.Sync, :catch_up, [names.b])
    assert commit(b) == tip
    assert [%{"outcome" => "took", "commit" => ^tip}] = catch_up_notes(a)
    resume(a)
  end

  test "a failed comparison keeps one retry timer per peer, and a later comparison that is made cancels it" do
    # the long retry pause keeps the timer from firing during the test
    %{nodes: %{a: a}, names: names} = start_pair(fn _, _ -> :ok end, cluster_retry_ms: 60_000)
    wait_connected(a, names.b)
    state = fn -> rpc(a, :sys, :get_state, [Cultivar.Cluster]) end
    # the start-up comparison may have left a timer (b was starting): wait only for it to be over, not for the timer
    Peers.wait(fn -> state.().syncing == %{} end, 30_000)
    done = fn result -> rpc(a, Kernel, :send, [rpc(a, Process, :whereis, [Cultivar.Cluster]), {:sync_done, names.b, result}]) end
    b_name = names.b

    done.({:error, :timeout})
    assert %{timers: %{^b_name => first}} = state.()
    done.({:error, :timeout})
    assert %{timers: %{^b_name => second} = timers} = state.()
    # the second failure replaced the first timer instead of adding one
    assert map_size(timers) == 1
    assert rpc(a, :erlang, :read_timer, [first]) == false
    assert is_integer(rpc(a, :erlang, :read_timer, [second]))

    # a comparison that was made (here: nothing to offer) leaves no timer and no count
    done.(:up_to_date)
    assert %{retries: retries, timers: timers} = state.()
    assert retries == %{} and timers == %{}
    assert rpc(a, :erlang, :read_timer, [second]) == false
  end

  test "a peer on older code (without the sync functions) stays as it was, and the note says so" do
    %{nodes: %{a: a, b: b}, repos: repos, names: names} =
      start_pair(fn _a, b -> File.rm!(Path.join(b, "_build/test/lib/cultivar/ebin/Elixir.Cultivar.Cluster.Sync.beam")) end)

    wait_connected(a, names.b)
    # no settle here: b can never answer, so a keeps retrying and is never idle
    :ok = rpc(a, :sys, :suspend, [Cultivar.Cluster])
    tip = commit_file(repos.a, "lib/cultivar/probe.ex", @probe, "probe")
    assert rpc(a, Cultivar.Cluster.Sync, :push, [names.b]) == {:error, :older_code}
    rpc(a, Cultivar.Cluster.Sync, :offer, [tip, "notices", nil])
    Peers.wait(fn -> Enum.any?(notes(a), &(&1["peer"] == names.b)) end, 60_000)
    assert Enum.find(notes(a), &(&1["peer"] == names.b))["outcome"] == "older_code"
    assert commit(b) != tip
  end

  test "a node that was behind catches up when it connects" do
    %{nodes: %{a: a, b: b}, repos: repos} =
      start_pair(fn a, _b -> commit_file(a, "lib/cultivar/probe.ex", @probe, "ahead") end)

    tip = commit(a)
    # a writes its note when b has finished loading
    Peers.wait(fn -> Enum.any?(notes(a), &(&1["kind"] == "catch-up" and &1["outcome"] == "took")) end, 120_000)
    assert commit(b) == tip
    assert rpc(b, Cultivar.Probe, :hi) == :hello
    assert git(repos.b, ["rev-parse", "last-good"]) == tip
  end

  test "diverged histories are left alone and recorded once on each node, with the same id" do
    %{nodes: %{a: a, b: b}, repos: repos} =
      start_pair(fn a, b ->
        commit_file(a, "lib/cultivar/probe_a.ex", "defmodule Cultivar.ProbeA do\nend\n", "a goes its way")
        commit_file(b, "lib/cultivar/probe_b.ex", "defmodule Cultivar.ProbeB do\nend\n", "b goes its way")
      end)

    diverged = fn n -> for %{"type" => "event", "body" => %{"kind" => "cluster_diverged"}} = e <- notices(n), do: e end
    Peers.wait(fn -> diverged.(a) != [] and diverged.(b) != [] end, 60_000)
    # another comparison changes nothing and writes nothing new
    rpc(a, Cultivar.Cluster.Sync, :catch_up, [Atom.to_string(b.node)])
    rpc(b, Cultivar.Cluster.Sync, :catch_up, [Atom.to_string(a.node)])
    assert [ea] = diverged.(a)
    assert [eb] = diverged.(b)
    assert ea["id"] == eb["id"]
    assert ea["source"] == "promoter"
    assert ea["body"]["commits"] |> Map.values() |> Enum.sort() == Enum.sort([git(repos.a, ["rev-parse", "HEAD"]), git(repos.b, ["rev-parse", "HEAD"])])
    refute commit(a) == commit(b)
  end

  test "one promotion at a time across the cluster" do
    %{nodes: %{a: a, b: b}, repos: _repos, names: names} = start_pair(fn _, _ -> :ok end, cluster_lock_ms: 200)
    wait_connected(a, names.b)
    # The lock lasts as long as its owner, so it is given one that outlives the call that takes it.
    owner = rpc(a, :erlang, :spawn, [:timer, :sleep, [:infinity]])
    {:ok, holder} = rpc(a, Cultivar.Cluster.Sync, :lock, [2_000, owner])
    assert rpc(b, Cultivar.Cluster.Sync, :lock, [100]) == {:error, :lock_timeout}

    {:ok, w} = rpc(b, Cultivar.Promoter, :checkout)
    File.write!(Path.join(w.path, "lib/cultivar/probe.ex"), @probe)
    assert {:error, {:cluster_lock, _}} = rpc(b, Cultivar.Promoter, :promote, [w.path, "waits for the lock"])

    rpc(a, Cultivar.Cluster.Sync, :release, [holder])
    assert {:ok, holder2} = rpc(b, Cultivar.Cluster.Sync, :lock, [5_000])
    rpc(b, Cultivar.Cluster.Sync, :release, [holder2])
  end

  test "the lock is freed when its owner ends, and follows a transfer" do
    %{nodes: %{a: a, b: b}, repos: _repos, names: names} = start_pair(fn _, _ -> :ok end, cluster_lock_ms: 200)
    wait_connected(a, names.b)
    sleeper = fn -> rpc(a, :erlang, :spawn, [:timer, :sleep, [:infinity]]) end

    # An owner that ends (an eval cancelled while it held the lock) frees it at once, not when the lease runs out.
    owner = sleeper.()
    {:ok, _holder} = rpc(a, Cultivar.Cluster.Sync, :lock, [2_000, owner])
    assert rpc(b, Cultivar.Cluster.Sync, :lock, [100]) == {:error, :lock_timeout}
    rpc(a, Process, :exit, [owner, :kill])
    assert {:ok, h} = rpc(b, Cultivar.Cluster.Sync, :lock, [5_000])
    rpc(b, Cultivar.Cluster.Sync, :release, [h])

    # After a transfer only the new owner counts.
    first = sleeper.()
    second = sleeper.()
    {:ok, holder} = rpc(a, Cultivar.Cluster.Sync, :lock, [2_000, first])
    assert rpc(a, Cultivar.Cluster.Sync, :transfer, [holder, second]) == :ok
    rpc(a, Process, :exit, [first, :kill])
    assert rpc(b, Cultivar.Cluster.Sync, :lock, [300]) == {:error, :lock_timeout}
    rpc(a, Process, :exit, [second, :kill])
    assert {:ok, h} = rpc(b, Cultivar.Cluster.Sync, :lock, [5_000])
    rpc(b, Cultivar.Cluster.Sync, :release, [h])

    # A lock that is gone cannot be handed on.
    owner = sleeper.()
    {:ok, holder} = rpc(a, Cultivar.Cluster.Sync, :lock, [2_000, owner])
    rpc(a, Cultivar.Cluster.Sync, :release, [holder])
    assert rpc(a, Cultivar.Cluster.Sync, :transfer, [holder, sleeper.()]) == {:error, :lock_lost}
  end
end
