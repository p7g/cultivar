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

  With `["check"]`, prints the settings it would run with, one `name=value` to a
  line, and the files in which the checkout's kernel/ differs from this copy,
  then returns without starting anything.
  """
  def main(["check"]) do
    {root, state, data} = settings()
    IO.puts("root=#{root}\nstate=#{state}\ndata=#{data}\ninstalled=#{installed?()}\ndrift=#{Enum.join(drift(root), ",")}")
  end

  def main(_args) do
    {root, state, data} = settings()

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

    case drift(root) do
      [] -> :ok
      files -> CultivarKernel.Log.say("kernel", "the checkout's kernel/ differs from this copy in #{Enum.join(files, ", ")}; kernel/install copies it")
    end

    children = gateway(state) ++ link(state) ++ [CultivarKernel.Snapshots, CultivarKernel.Watchdog]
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

  # With a cluster, the outside half of the link, which joins this node to the other machines named in
  # CULTIVAR_CLUSTER_PEERS. The node is told its own name and the peers' names, and is shown the file with the shared
  # secret. It is told nothing about addresses.
  defp link(state) do
    case System.get_env("CULTIVAR_CLUSTER_NAME") do
      name when name in [nil, ""] ->
        []

      name ->
        cookie = Path.join(state, "cookie")
        secret = with {:ok, text} <- File.read(cookie), do: String.trim(text), else: (_ -> "")
        secret != "" || stop("a cluster needs a shared secret, the same on every machine. Put one in #{cookie} (readable only by you).")
        secret =~ ~r/^[A-Za-z0-9_-]+$/ || stop("the shared secret in #{cookie} may hold only letters, digits, - and _")

        # Checked here, before anything starts: wrong settings stop the kernel rather than restart the link forever.
        {_, _, _, peers} = Link.settings()
        for path <- Path.wildcard(Path.join(state, "run/peer-*.sock")), do: File.rm(path)
        {:ok, log} = File.open(Path.join(state, "link.log"), [:append, :utf8])
        :persistent_term.put(:link_log, log)

        System.put_env(%{
          "CULTIVAR_NODE_NAME" => name,
          "CULTIVAR_NODE_PEERS" => Enum.map_join(peers, ",", &elem(&1, 0)),
          "CULTIVAR_NODE_COOKIE_FILE" => cookie,
          "CULTIVAR_NODE_LINK_DIR" => Path.join(state, "run")
        })

        [%{id: Link, start: {Link, :start_outside, []}}]
    end
  end

  # Returns {root, state, data}, with the environment completed from kernel.env. Stops the VM if they are wrong.
  defp settings do
    state = state()
    read_settings(Path.join(state, "kernel.env"))
    root = root()
    data = System.get_env("CULTIVAR_DATA") || Path.join(root, "data")
    File.dir?(root) || stop("the checkout #{root} does not exist")

    if String.starts_with?(state <> "/", root <> "/") do
      stop("CULTIVAR_STATE (#{state}) must be outside the checkout, where the node cannot reach it.")
    end

    {root, state, data}
  end

  # Sets each NAME=value of the file that the environment does not already set. Lines that are empty or start with #
  # are skipped. A value is taken as it is written: no quotes, no variables.
  defp read_settings(path) do
    case File.read(path) do
      {:ok, text} ->
        for line <- String.split(text, "\n"), line = String.trim(line), line != "", not String.starts_with?(line, "#") do
          case String.split(line, "=", parts: 2) do
            [name, value] ->
              name =~ ~r/^[A-Za-z_][A-Za-z0-9_]*$/ || stop("#{path}: #{inspect(name)} is not a variable name")
              System.get_env(name) || System.put_env(name, value)

            _ ->
              stop("#{path}: write each setting as NAME=value, not #{inspect(line)}")
          end
        end

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        stop("cannot read #{path}: #{inspect(reason)}")
    end
  end

  @doc "Returns true if this is a copy kernel/install made, rather than the kernel/ of a checkout."
  def installed?, do: File.exists?(Path.join(__DIR__, "SOURCE"))

  # The files in which the checkout's kernel/ and this copy differ: none for the kernel/ of the checkout itself.
  defp drift(root) do
    checkout = Path.join(root, "kernel")

    if installed?() and checkout != __DIR__ do
      files = fn dir -> for {:ok, names} <- [File.ls(dir)], name <- names, File.regular?(Path.join(dir, name)), do: name end

      (files.(__DIR__) ++ files.(checkout))
      |> Enum.uniq()
      |> List.delete("SOURCE")
      |> Enum.sort()
      |> Enum.reject(fn name -> File.read(Path.join(__DIR__, name)) == File.read(Path.join(checkout, name)) end)
    else
      []
    end
  end

  @doc "Stops every part, the node first, then the VM."
  def shutdown(supervisor) do
    Supervisor.stop(supervisor, :shutdown, 60_000)
    System.stop(0)
  end

  @doc """
  Returns the checkout the node runs from: for an installed copy, CULTIVAR_ROOT;
  otherwise the checkout this kernel/ is in.
  """
  def root do
    # A kernel/ in a checkout ignores CULTIVAR_ROOT, so a value inherited from elsewhere cannot point it at another one.
    case {installed?(), System.get_env("CULTIVAR_ROOT")} do
      {false, _} -> Path.expand("..", __DIR__)
      {true, root} when root not in [nil, ""] -> Path.expand(root)
      {true, _} -> stop("the installed kernel needs CULTIVAR_ROOT, the checkout to run. kernel/install writes it to kernel.env.")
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

defmodule CultivarKernel.Log do
  @moduledoc false

  @doc "Writes a line to standard output and to the data directory's watchdog.log."
  def say(part, message) do
    {{y, mo, d}, {h, mi, s}} = :calendar.local_time()
    stamp = :io_lib.format("~4..0B-~2..0B-~2..0B ~2..0B:~2..0B:~2..0B", [y, mo, d, h, mi, s])
    line = "[#{part} #{stamp}] #{message}\n"
    IO.write(line)
    File.write(Path.join(System.fetch_env!("CULTIVAR_DATA"), "watchdog.log"), line, [:append])
  end
end
