# The suite runs against a throwaway data directory and the fake model.
# The OS pid keeps suites running at the same time, such as the ones the promoter starts, apart.
data = Path.join(System.tmp_dir!(), "cultivar-test-#{System.pid()}-#{System.unique_integer([:positive])}")
Application.put_env(:cultivar, :data_dir, data)
Application.put_env(:cultivar, :backend, "fake")
Application.put_env(:cultivar, :console_port, 0)
Application.put_env(:cultivar, :console_socket, nil)
# The test VM, including the one the promoter starts, inherits the host's CULTIVAR_* variables.
# Setting :api_socket to nil keeps every test off the real gateway. CULTIVAR_MODEL_ID is
# inherited too, so no test may assume a particular configured model id.
Application.put_env(:cultivar, :api_socket, nil)
# The same goes for the cluster. A clustered node's environment has CULTIVAR_NODE_NAME and CULTIVAR_NODE_PEERS (and may have
# CULTIVAR_NODE_TICK, CULTIVAR_CLUSTER_*), and a test VM started from it would otherwise be "in a cluster": a Cultivar.Cluster process
# running, a promotion lock held by a process. The suite is not in a cluster unless a test puts itself in one (T.with_env).
# The variables are removed from the VM's own environment, not only from the application's, so that what tests start
# (peer nodes, kernel/run.sh) does not inherit them either. The promoter also strips them when it starts a VM
# (`Cultivar.Promoter.cluster_env_unset/1`), which is what protects kernel/smoke_test.exs and the canary, which this file does not run.
for {name, _} <- System.get_env(), String.starts_with?(name, ["CULTIVAR_NODE_", "CULTIVAR_CLUSTER_"]), do: System.delete_env(name)
Application.put_env(:cultivar, :node_name, nil)
Application.put_env(:cultivar, :node_peers, [])
Application.put_env(:cultivar, :root, File.cwd!())
# A failed model call is tried again after attempt² times this many ms (2000 by default), so no test waits for seconds.
Application.put_env(:cultivar, :retry_base_ms, 5)
{:ok, _} = Application.ensure_all_started(:cultivar)

defmodule T do
  @moduledoc "Helpers shared by the tests."

  def log, do: "test:" <> Cultivar.Event.new_id()

  @doc """
  Listens on a free TCP port of 127.0.0.1 and returns `{:ok, listener}`. Where `CULTIVAR_LOOPBACK_PORTS` is set
  ("FIRST-LAST", by kernel/sandbox_macos.sh), the port is one of those: the macOS sandbox shares the host's loopback,
  and lets the node connect to those ports only. Elsewhere it is any free port.
  """
  def loopback_listen(opts) do
    opts = [ip: {127, 0, 0, 1}] ++ opts

    case System.get_env("CULTIVAR_LOOPBACK_PORTS") do
      nil ->
        :gen_tcp.listen(0, opts)

      range ->
        [first, last] = range |> String.split("-") |> Enum.map(&String.to_integer/1)

        # Shuffled, so that suites running at the same time rarely try the same port.
        Enum.find_value(Enum.shuffle(first..last), {:error, :eaddrinuse}, fn port ->
          case :gen_tcp.listen(port, opts) do
            {:error, :eaddrinuse} -> nil
            result -> result
          end
        end)
    end
  end

  @doc """
  Marks the notices that exist as shown. A console connection shows unseen notices (see `Cultivar.Notices`) after its
  greeting, and a test that reads the connection line by line must not meet notices that other tests left in the log.
  """
  def quiet_notices, do: Cultivar.Notices.mark_all_shown()

  def message(log, text, source \\ "console") do
    {:ok, event} = Cultivar.Router.deliver(%{"log" => log, "source" => source, "type" => "message", "body" => %{"text" => text}})
    event
  end

  @doc "Polls the log until `fun` returns something truthy for its events, and returns that."
  def await(log, fun, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    poll(log, fun, deadline)
  end

  defp poll(log, fun, deadline) do
    events = Cultivar.Log.read(log)

    cond do
      result = fun.(events) -> result
      System.monotonic_time(:millisecond) > deadline -> ExUnit.Assertions.flunk("timed out; log was:\n" <> inspect(summary(events), pretty: true))
      true -> (Process.sleep(20); poll(log, fun, deadline))
    end
  end

  # Holding a turn open without a fixed sleep: send `hold: <key>` to the fake model, wait until it is holding, and
  # release it when the test is done looking. See `Cultivar.Model.Fake`.
  def hold_key, do: "hold-" <> Integer.to_string(System.unique_integer([:positive]))
  def release(key), do: Cultivar.Model.Fake.release(key)

  def await_held(key, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout

    until = fn until ->
      cond do
        Cultivar.Model.Fake.holding?(key) -> :ok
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
  # environment of the machine running it, such as CULTIVAR_API_SOCKET, never reaches a test).
  def with_env(key, value, fun) do
    previous = Application.fetch_env(:cultivar, key)
    Application.put_env(:cultivar, key, value)
    try do
      fun.()
    after
      case previous do
        {:ok, old} -> Application.put_env(:cultivar, key, old)
        :error -> Application.delete_env(:cultivar, key)
      end
    end
  end
end

# After T, which the harness uses.
Code.require_file("gateway_harness.exs", __DIR__)
Code.require_file("peer_helper.exs", __DIR__)

ExUnit.after_suite(fn _ ->
  Application.stop(:cultivar)
  # the distributed tests' node and, if this run started it, epmd (see `Peers.shutdown/0`)
  Peers.shutdown()
  File.rm_rf!(data)
end)
ExUnit.start(exclude: [:acceptance, :sandbox, :cluster, :judge], capture_log: true)
