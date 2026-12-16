# The kernel's supervisor. Kernel file: the promoter refuses changes to it.
#
# kernel/kernel.exs compiles this and the other kernel modules, then calls
# CultivarKernel.main/1. See "The kernel as one program" in
# docs/judged-authority.md.

defmodule CultivarKernel do
  @moduledoc """
  Runs the kernel: the parts of the system that stay outside the sandbox, under
  one supervisor. Each part restarts on its own when it crashes.
  """

  @doc """
  Starts the kernel and returns when it has stopped. Stops the VM if the
  settings are wrong.
  """
  def main(_args) do
    root = root()
    state = state()
    data = System.get_env("CULTIVAR_DATA") || Path.join(root, "data")

    if String.starts_with?(state <> "/", root <> "/") do
      stop("CULTIVAR_STATE (#{state}) must be outside the checkout, where the node cannot reach it.")
    end

    File.mkdir_p!(Path.join(state, "run"))
    File.chmod!(state, 0o700)
    File.mkdir_p!(data)

    # The node and the scripts the kernel runs read these from the environment.
    System.put_env(%{
      "CULTIVAR_ROOT" => root,
      "CULTIVAR_STATE" => state,
      "CULTIVAR_DATA" => data,
      "CULTIVAR_CONSOLE_SOCKET" => System.get_env("CULTIVAR_CONSOLE_SOCKET") || Path.join(data, "console.sock"),
      "CULTIVAR_CONSOLE_PORT" => System.get_env("CULTIVAR_CONSOLE_PORT") || "0"
    })

    {:ok, supervisor} = Supervisor.start_link(gateway(state) ++ [CultivarKernel.Program], strategy: :one_for_one, name: CultivarKernel.Supervisor)

    # Stop the parts in order on TERM: the node first, so it is never left running without its kernel.
    System.trap_signal(:sigterm, fn ->
      spawn(fn -> shutdown(supervisor) end)
      :ok
    end)

    ref = Process.monitor(supervisor)

    receive do
      {:DOWN, ^ref, _, _, _} -> :ok
    end
  end

  # The gateway, unless the node runs with the fake backend and needs no model.
  defp gateway(state) do
    if System.get_env("CULTIVAR_BACKEND") == "fake" do
      []
    else
      socket = Path.join(state, "run/gateway.sock")
      System.put_env("CULTIVAR_GATEWAY_LISTEN", "unix:" <> socket)
      Gateway.configure()
      {:ok, log} = File.open(Path.join(state, "gateway.log"), [:append, :utf8])
      :persistent_term.put(:gateway_log, log)
      System.put_env("CULTIVAR_API_SOCKET", socket)
      [Gateway]
    end
  end

  @doc "Stops every part, the node first, then the VM."
  def shutdown(supervisor) do
    Supervisor.stop(supervisor, :shutdown, 60_000)
    System.stop(0)
  end

  @doc "Returns the checkout the node runs from."
  def root do
    case System.get_env("CULTIVAR_ROOT") do
      root when root not in [nil, ""] -> Path.expand(root)
      _ -> Path.expand("..", __DIR__)
    end
  end

  @doc "Returns the kernel's own directory, outside the checkout."
  def state, do: Path.expand(System.get_env("CULTIVAR_STATE") || "~/.cultivar")

  @doc "Returns the environment for a program the kernel starts toward the node: the API keys taken out."
  def node_env do
    for name <- ~w(ANTHROPIC_API_KEY CULTIVAR_GATEWAY_OPENAI_KEY), do: {String.to_charlist(name), false}
  end

  defp stop(message) do
    IO.puts(:stderr, "kernel: " <> message)
    System.halt(1)
  end
end

defmodule CultivarKernel.Program do
  @moduledoc """
  Runs kernel/watchdog.sh, which runs the node. When it exits, the kernel stops,
  as kernel/run.sh did when the watchdog it started exited.
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # Stopping waits for the watchdog to stop the node, which may take a few seconds.
  def child_spec(arg), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}, shutdown: 30_000}

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    path = Path.join(CultivarKernel.root(), "kernel/watchdog.sh")
    port = Port.open({:spawn_executable, path}, [:binary, :exit_status, :stderr_to_stdout, env: CultivarKernel.node_env()])
    {:ok, %{port: port, pid: Port.info(port, :os_pid) |> elem(1)}}
  end

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    IO.write(data)
    {:noreply, state}
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    IO.puts(:stderr, "kernel: the watchdog exited with status #{status}; stopping")
    spawn(fn -> CultivarKernel.shutdown(Process.whereis(CultivarKernel.Supervisor)) end)
    {:noreply, %{state | port: nil}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{port: nil}), do: :ok

  def terminate(_reason, %{port: port, pid: pid}) do
    System.cmd("kill", ["-TERM", Integer.to_string(pid)], stderr_to_stdout: true)

    receive do
      {^port, {:exit_status, _}} -> :ok
    after
      25_000 -> System.cmd("kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)
    end
  end
end
