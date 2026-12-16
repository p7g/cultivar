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

    children = gateway(state) ++ [CultivarKernel.Snapshots, CultivarKernel.Watchdog]
    {:ok, supervisor} = Supervisor.start_link(children, strategy: :one_for_one, name: CultivarKernel.Supervisor)
    # Watched rather than linked, so stopping it ends this function instead of killing the process that runs it.
    Process.unlink(supervisor)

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

  @doc "Returns the directory the kernel's files are in."
  def dir, do: __DIR__

  @doc "Returns the kernel's own directory, outside the checkout."
  def state, do: Path.expand(System.get_env("CULTIVAR_STATE") || "~/.cultivar")

  @doc """
  Returns the environment changes for a program the kernel starts toward the
  node: the API keys taken out. In the form `System.cmd/3` takes; `port_env/0`
  gives the same for `Port.open/2`.
  """
  def node_env, do: for(name <- ~w(ANTHROPIC_API_KEY CULTIVAR_GATEWAY_OPENAI_KEY), do: {name, nil})

  @doc "Returns `node_env/0` in the form `Port.open/2` takes."
  def port_env, do: for({name, nil} <- node_env(), do: {String.to_charlist(name), false})

  defp stop(message) do
    IO.puts(:stderr, "kernel: " <> message)
    System.halt(1)
  end
end
