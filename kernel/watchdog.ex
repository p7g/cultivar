# The watchdog and the snapshot timer. Kernel file: the promoter refuses changes to it.
#
# Compiled by kernel/kernel.exs. Settings, read when the kernel starts:
#   CULTIVAR_WATCHDOG_STALE_S   heartbeat age that counts as dead   (default 30)
#   CULTIVAR_WATCHDOG_GRACE_S   time allowed to boot and compile    (default 180)
#   CULTIVAR_WATCHDOG_POLL_S    how often to look                   (default 2)
#   CULTIVAR_SNAPSHOT_EVERY_S   time between snapshots              (default 900)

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

defmodule CultivarKernel.Snapshots do
  @moduledoc """
  Takes the snapshots that let any change inside the sandbox be undone, with
  kernel/snapshot.sh: every CULTIVAR_SNAPSHOT_EVERY_S seconds, and whenever the
  watchdog asks. A snapshot that fails is logged, and the kernel carries on: a
  missing snapshot must not stop the node.
  """
  use GenServer
  import CultivarKernel.Log

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Takes a snapshot now, and starts the wait for the next timed one from now. Returns its id, or nil."
  def take(reason), do: GenServer.call(__MODULE__, {:take, reason}, :infinity)

  @impl true
  def init(_) do
    every = String.to_integer(System.get_env("CULTIVAR_SNAPSHOT_EVERY_S") || "900") * 1000
    {:ok, %{every: every, timer: nil}}
  end

  @impl true
  def handle_call({:take, reason}, _from, state) do
    {id, state} = snapshot(reason, state)
    {:reply, id, state}
  end

  @impl true
  def handle_info(:timed, state) do
    {_, state} = snapshot("every #{div(state.every, 1000)}s", state)
    {:noreply, state}
  end

  defp snapshot(reason, state) do
    if state.timer, do: Process.cancel_timer(state.timer)
    script = Path.join(CultivarKernel.dir(), "snapshot.sh")
    log = Path.join(System.fetch_env!("CULTIVAR_DATA"), "watchdog.log")

    # The script's errors go to the log, as the shell watchdog sent them.
    {out, status} = System.cmd("sh", ["-c", ~s(exec "$0" take "$1" 2>>"$2"), script, reason, log])

    id =
      case {status, out |> String.split("\n", trim: true) |> List.last()} do
        {0, id} when is_binary(id) ->
          say("watchdog", "snapshot #{id} (#{reason})")
          id

        _ ->
          say("watchdog", "could not take a snapshot (#{reason})")
          nil
      end

    {id, %{state | timer: Process.send_after(self(), :timed, state.every)}}
  end
end

defmodule CultivarKernel.Watchdog do
  @moduledoc """
  Runs the node inside the sandbox and watches the heartbeat file it writes
  while it is healthy. If the node exits or the heartbeat goes stale, it stops
  the node, takes a snapshot, puts the source back to the commit tagged
  `last-good` if it has moved off it (keeping the rejected commit under a tag),
  and starts the node again.

  Every git command on the checkout runs inside the sandbox: the checkout is the
  node's to write, and a git config or hook planted there must not run outside.
  The watchdog guards against bugs, not against a hostile node: it trusts the
  `last-good` tag, which the node can move.
  """
  use GenServer
  import CultivarKernel.Log

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # Stopping the node takes up to five seconds before it is killed.
  def child_spec(arg), do: %{id: __MODULE__, start: {__MODULE__, :start_link, [arg]}, shutdown: 15_000}

  @impl true
  def init(_) do
    Process.flag(:trap_exit, true)
    data = System.fetch_env!("CULTIVAR_DATA")

    state = %{
      root: CultivarKernel.root(),
      data: data,
      heartbeat: Path.join(data, "heartbeat"),
      stale: setting("CULTIVAR_WATCHDOG_STALE_S", 30),
      grace: setting("CULTIVAR_WATCHDOG_GRACE_S", 180),
      poll: setting("CULTIVAR_WATCHDOG_POLL_S", 2) * 1000,
      port: nil,
      pid: nil,
      started: 0,
      fails: 0,
      tagged: false,
      waiting: false
    }

    {:ok, state, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state) do
    stop_leftover(state)
    CultivarKernel.Snapshots.take("the watchdog started")
    Process.send_after(self(), :tick, state.poll)
    {:noreply, start(state)}
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.poll)
    {:noreply, check(state)}
  end

  def handle_info(:restart, state), do: {:noreply, start(%{state | waiting: false})}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    say("watchdog", "stopping")
    stop(state)
    :ok
  end

  defp check(%{waiting: true} = state), do: state

  defp check(state) do
    now = System.os_time(:second)

    cond do
      not alive?(state.pid) -> fail("the node exited", state)
      heartbeat = mtime(state.heartbeat) -> if now - heartbeat > state.stale, do: fail("the heartbeat is more than #{state.stale}s old", state), else: healthy(state)
      now - state.started > state.grace -> fail("no heartbeat #{state.grace}s after starting", state)
      true -> state
    end
  end

  defp start(state) do
    File.rm(state.heartbeat)
    sandbox = Path.join(CultivarKernel.dir(), "sandbox.sh")
    node = Path.join(state.root, "kernel/node.sh")
    log = Path.join(state.data, "node.log")

    # Through sh only to send the output to node.log: it replaces itself with the sandbox, so the process id is the node's.
    # With its output in a file, the port's pipe closes at once, so the port cannot tell when the node exits. The
    # process id can, as `kill -0` does in `check/1`.
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :exit_status,
        args: ["-c", ~s(exec "$0" "$1" >>"$2" 2>&1), sandbox, node, log],
        cd: state.root,
        env: CultivarKernel.port_env()
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)
    File.write!(Path.join(state.data, "node.pid"), Integer.to_string(pid))
    say("watchdog", "started node (pid #{pid}) at #{git(state, ["rev-parse", "--short", "HEAD"])}")
    %{state | port: port, pid: pid, started: System.os_time(:second)}
  end

  defp stop(%{pid: nil} = state), do: state

  defp stop(state) do
    kill("-TERM", state.pid)
    wait_gone(state.pid, 5)
    kill("-KILL", state.pid)
    wait_gone(state.pid, 5)
    %{state | port: nil, pid: nil}
  end

  defp fail(reason, state) do
    say("watchdog", reason)
    state = stop(state)
    # Before the source is put back, so the state the node failed in can be looked at, or restored.
    CultivarKernel.Snapshots.take("before recovering: #{reason}")
    revert(state)
    fails = state.fails + 1
    state = %{state | fails: fails}

    if fails > 1 do
      pause = min(fails * 5, 60)
      say("watchdog", "failure #{fails} in a row; waiting #{pause}s before restarting")
      Process.send_after(self(), :restart, pause * 1000)
      %{state | waiting: true}
    else
      start(state)
    end
  end

  defp healthy(state) do
    state = %{state | fails: 0}

    cond do
      state.tagged ->
        state

      # The first healthy run of a fresh checkout defines last-good.
      git?(state, ["rev-parse", "-q", "--verify", "refs/tags/last-good"]) ->
        %{state | tagged: true}

      true ->
        git(state, ["tag", "last-good", "HEAD"])
        say("watchdog", "tagged #{git(state, ["rev-parse", "--short", "HEAD"])} as last-good")
        %{state | tagged: true}
    end
  end

  # Put the source back to the last commit known to run, if it has moved off it.
  defp revert(state) do
    if git?(state, ["rev-parse", "-q", "--verify", "refs/tags/last-good"]) do
      {{y, mo, d}, {h, mi, s}} = :calendar.local_time()
      stamp = :io_lib.format("~4..0B~2..0B~2..0B-~2..0B~2..0B~2..0B", [y, mo, d, h, mi, s]) |> to_string()

      if git(state, ["status", "--porcelain"]) != "" and git?(state, ["stash", "push", "-u", "-q", "-m", "watchdog #{stamp}"]) do
        say("watchdog", "stashed uncommitted changes as 'watchdog #{stamp}'")
      end

      if git(state, ["rev-parse", "HEAD"]) != git(state, ["rev-parse", "last-good^{commit}"]) do
        git(state, ["tag", "rejected-#{stamp}", "HEAD"])
        git(state, ["reset", "-q", "--hard", "last-good"])
        say("watchdog", "reset the source to last-good (#{git(state, ["rev-parse", "--short", "HEAD"])}); the previous commit is tagged rejected-#{stamp}")
      end
    end
  end

  # A node left running by a kernel that died: two nodes must never run on one checkout. A process id is reused once
  # its process is gone, so one is stopped only if its command line names this checkout.
  defp stop_leftover(state) do
    with {:ok, text} <- File.read(Path.join(state.data, "node.pid")),
         {pid, ""} <- Integer.parse(String.trim(text)),
         {command, 0} <- System.cmd("ps", ["-o", "command=", "-p", Integer.to_string(pid)], stderr_to_stdout: true),
         true <- String.contains?(command, state.root) do
      say("watchdog", "stopping a node an earlier kernel left running (pid #{pid})")
      stop(%{state | pid: pid, port: nil})
    end
  end

  defp git(state, args) do
    {out, _} = System.cmd(Path.join(CultivarKernel.dir(), "sandbox.sh"), ["git" | args], cd: state.root, env: CultivarKernel.node_env())
    String.trim(out)
  end

  defp git?(state, args) do
    {_, status} = System.cmd(Path.join(CultivarKernel.dir(), "sandbox.sh"), ["git" | args], cd: state.root, env: CultivarKernel.node_env())
    status == 0
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: mtime}} -> mtime
      _ -> nil
    end
  end

  # Wait up to `seconds` for the process to exit.
  defp wait_gone(pid, seconds) do
    if seconds > 0 and alive?(pid) do
      Process.sleep(1_000)
      wait_gone(pid, seconds - 1)
    end
  end

  defp alive?(pid), do: match?({_, 0}, System.cmd("kill", ["-0", Integer.to_string(pid)], stderr_to_stdout: true))
  defp kill(signal, pid), do: System.cmd("kill", [signal, Integer.to_string(pid)], stderr_to_stdout: true)

  defp setting(name, default), do: String.to_integer(System.get_env(name) || Integer.to_string(default))
end
