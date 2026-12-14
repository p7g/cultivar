defmodule Peers do
  @moduledoc """
  Real extra nodes for the cluster tests: OTP's `:peer` starts a separate cultivar node (own data directory, own logs, fake
  model) on this machine's loopback, running the compiled code of the test VM. Needs `epmd`; tests that use it are tagged
  `:distributed`. `start_here/0` makes the test VM itself a distributed node.

  The suite leaves nothing running: if `start_here/0` had to start `epmd`, `shutdown/0` (run by `test_helper.exs` when the
  suite ends) stops the test VM's distribution and then that `epmd`. An `epmd` that was already running is left alone.
  """

  def available?, do: System.find_executable("epmd") != nil

  defp epmd_running?, do: match?({_, 0}, System.cmd("epmd", ["-names"], stderr_to_stdout: true))

  # Starts epmd, unless one is running, and remembers that this run did.
  defp ensure_epmd do
    if not epmd_running?() do
      System.cmd("epmd", ["-daemon"], stderr_to_stdout: true)
      :persistent_term.put({__MODULE__, :started_epmd}, true)
    end
  end

  @doc "Makes the test VM a distributed node (starting epmd if need be). Returns its node name. Safe to call from tests running at the same time."
  def start_here do
    if Node.alive?() do
      node()
    else
      ensure_epmd()
      name = :"cultivar_t#{System.unique_integer([:positive])}@127.0.0.1"

      case Node.start(name, :longnames) do
        {:ok, _} -> :ok
        {:error, {:already_started, _}} -> :ok
        # another suite on this machine stopped the epmd it had started, between our check and our start
        {:error, _} -> (System.cmd("epmd", ["-daemon"], stderr_to_stdout: true); {:ok, _} = Node.start(name, :longnames))
      end

      Node.set_cookie(:cultivar_test_cookie)
      node()
    end
  end

  @doc """
  Ends what `start_here/0` started: the test VM stops being a distributed node, and the epmd this run started (if it did) is
  stopped. `epmd -kill` refuses while a node is still registered, so it is tried until the registration has gone.
  """
  def shutdown do
    if Node.alive?(), do: Node.stop()

    if :persistent_term.get({__MODULE__, :started_epmd}, false) do
      kill_epmd(System.monotonic_time(:millisecond) + 5_000)
      :persistent_term.erase({__MODULE__, :started_epmd})
    end

    :ok
  end

  defp kill_epmd(deadline) do
    System.cmd("epmd", ["-kill"], stderr_to_stdout: true)

    cond do
      not epmd_running?() -> :ok
      System.monotonic_time(:millisecond) > deadline -> :ok
      true -> (Process.sleep(50); kill_epmd(deadline))
    end
  end

  @doc """
  Starts a peer node. Options: `:config` (extra `:cultivar` application env, a keyword list), `:root` (its checkout),
  `:start` (false to leave the application stopped), `:code_dir` (see below). Returns `%{node: _, pid: _, data: _}`.
  """
  def start(opts \\ []) do
    start_here()
    data = Path.join(System.tmp_dir!(), "cultivar-peer-#{System.os_time(:millisecond)}-#{System.unique_integer([:positive])}")
    File.mkdir_p!(data)
    name = "p#{System.os_time(:millisecond)}x#{System.unique_integer([:positive])}"
    # `:code_dir` is a checkout with its own compiled cultivar (`_build/test`): the peer runs that, not this VM's cultivar.
    paths =
      case opts[:code_dir] do
        nil -> :code.get_path()
        dir -> Enum.reject(:code.get_path(), &String.contains?(to_string(&1), "/lib/cultivar/ebin")) ++ [Path.join(dir, "_build/test/lib/cultivar/ebin")]
      end

    paths = Enum.flat_map(paths, &["-pa", to_string(&1)])

    {:ok, pid, node} =
      :peer.start_link(%{
        name: String.to_charlist(name),
        host: ~c"127.0.0.1",
        longnames: true,
        connection: :standard_io,
        args: [~c"-setcookie", ~c"cultivar_test_cookie", ~c"-connect_all", ~c"false" | Enum.map(paths, &String.to_charlist/1)],
        wait_boot: 20_000
      })

    config =
      [data_dir: data, backend: "fake", console_port: 0, console_socket: nil, api_socket: nil, retry_base_ms: 5, root: opts[:root] || File.cwd!()] ++
        Keyword.get(opts, :config, [])

    for {k, v} <- config, do: :ok = :peer.call(pid, Application, :put_env, [:cultivar, k, v])
    if Keyword.get(opts, :start, true), do: {:ok, _} = :peer.call(pid, Application, :ensure_all_started, [:cultivar], 20_000)
    %{node: node, pid: pid, data: data}
  end

  def stop(%{pid: pid, data: data}) do
    try do
      :peer.stop(pid)
    catch
      _, _ -> :ok
    end

    File.rm_rf(data)
  end

  @doc "Polls until `fun` returns something truthy."
  def wait(fun, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    poll(fun, deadline)
  end

  defp poll(fun, deadline) do
    cond do
      result = fun.() -> result
      System.monotonic_time(:millisecond) > deadline -> ExUnit.Assertions.flunk("timed out waiting")
      true -> (Process.sleep(20); poll(fun, deadline))
    end
  end
end
