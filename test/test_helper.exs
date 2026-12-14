# The suite runs against a throwaway data directory and the fake model.
# The OS pid keeps suites running at the same time, such as the ones the promoter starts, apart.
data = Path.join(System.tmp_dir!(), "molt-test-#{System.pid()}-#{System.unique_integer([:positive])}")
Application.put_env(:molt, :data_dir, data)
Application.put_env(:molt, :backend, "fake")
Application.put_env(:molt, :console_port, 0)
Application.put_env(:molt, :console_socket, nil)
# The test VM, including the one the promoter starts, inherits the host's MOLT_* variables.
# Setting :api_socket to nil keeps every test off the real gateway. MOLT_MODEL_ID is
# inherited too, so no test may assume a particular configured model id.
Application.put_env(:molt, :api_socket, nil)
# The same goes for the cluster. A clustered node's environment has MOLT_NODE_NAME and MOLT_NODE_PEERS (and may have
# MOLT_NODE_TICK, MOLT_CLUSTER_*), and a test VM started from it would otherwise be "in a cluster": a Molt.Cluster process
# running, a promotion lock held by a process. The suite is not in a cluster unless a test puts itself in one (T.with_env).
# The variables are removed from the VM's own environment, not only from the application's, so that what tests start
# (peer nodes, kernel/run.sh) does not inherit them either. The promoter also strips them when it starts a VM
# (`Molt.Promoter.cluster_env_unset/1`), which is what protects kernel/smoke_test.exs and the canary, which this file does not run.
for {name, _} <- System.get_env(), String.starts_with?(name, ["MOLT_NODE_", "MOLT_CLUSTER_"]), do: System.delete_env(name)
Application.put_env(:molt, :node_name, nil)
Application.put_env(:molt, :node_peers, [])
Application.put_env(:molt, :root, File.cwd!())
# A failed model call is tried again after attempt² times this many ms (2000 by default), so no test waits for seconds.
Application.put_env(:molt, :retry_base_ms, 5)
{:ok, _} = Application.ensure_all_started(:molt)

Code.require_file("gateway_harness.exs", __DIR__)
Code.require_file("peer_helper.exs", __DIR__)

defmodule T do
  @moduledoc "Helpers shared by the tests."

  def log, do: "test:" <> Molt.Event.new_id()

  @doc """
  Marks the notices that exist as shown. A console connection shows unseen notices (see `Molt.Notices`) after its
  greeting, and a test that reads the connection line by line must not meet notices that other tests left in the log.
  """
  def quiet_notices, do: Molt.Notices.mark_all_shown()

  def message(log, text, source \\ "console") do
    {:ok, event} = Molt.Router.deliver(%{"log" => log, "source" => source, "type" => "message", "body" => %{"text" => text}})
    event
  end

  @doc "Polls the log until `fun` returns something truthy for its events, and returns that."
  def await(log, fun, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    poll(log, fun, deadline)
  end

  defp poll(log, fun, deadline) do
    events = Molt.Log.read(log)

    cond do
      result = fun.(events) -> result
      System.monotonic_time(:millisecond) > deadline -> ExUnit.Assertions.flunk("timed out; log was:\n" <> inspect(summary(events), pretty: true))
      true -> (Process.sleep(20); poll(log, fun, deadline))
    end
  end

  # Holding a turn open without a fixed sleep: send `hold: <key>` to the fake model, wait until it is holding, and
  # release it when the test is done looking. See `Molt.Model.Fake`.
  def hold_key, do: "hold-" <> Integer.to_string(System.unique_integer([:positive]))
  def release(key), do: Molt.Model.Fake.release(key)

  def await_held(key, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout

    until = fn until ->
      cond do
        Molt.Model.Fake.holding?(key) -> :ok
        System.monotonic_time(:millisecond) > deadline -> ExUnit.Assertions.flunk("nothing started holding " <> key)
        true -> (Process.sleep(5); until.(until))
      end
    end

    until.(until)
  end

  def summary(events), do: Enum.map(events, &{&1["source"], &1["type"], &1["body"]["text"] || &1["body"]["reason"]})
  def texts(events), do: for(%{"type" => "assistant", "body" => %{"text" => text, "evals" => []}} <- events, do: text)
  def types(events), do: Enum.map(events, & &1["type"])

  # Restores what was set before (the suite sets some keys to nil on purpose, so that the
  # environment of the machine running it, such as MOLT_API_SOCKET, never reaches a test).
  def with_env(key, value, fun) do
    previous = Application.fetch_env(:molt, key)
    Application.put_env(:molt, key, value)
    try do
      fun.()
    after
      case previous do
        {:ok, old} -> Application.put_env(:molt, key, old)
        :error -> Application.delete_env(:molt, key)
      end
    end
  end
end

ExUnit.after_suite(fn _ ->
  Application.stop(:molt)
  # the distributed tests' node and, if this run started it, epmd (see `Peers.shutdown/0`)
  Peers.shutdown()
  File.rm_rf!(data)
end)
ExUnit.start(exclude: [:acceptance, :sandbox, :cluster], capture_log: true)
