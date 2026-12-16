# The link. Kernel file: the promoter refuses changes to it.
#
# Carries node-to-node traffic across the sandbox boundary, so that cultivar nodes on
# different machines can form one cluster while each node still has no network.
# It is a pipe, not a filter: it decides where connections may go, and does not
# look at what is said over them. Nodes that are connected can run code on each
# other, so every machine in the peer list is trusted as much as this one.
#
# It runs in two places:
#
#   outside the sandbox, in the kernel (kernel/kernel.exs), next to the gateway;
#   inside the sandbox, next to the node: kernel/node.sh runs
#     elixir kernel/link.exs inside
#
# `elixir kernel/link.exs outside` runs the outside half on its own, as the tests do.
#
# The node only ever talks to its own loopback. Each peer is a loopback address
# there (127.0.0.2, 127.0.0.3, ... in the order of the peer list), and the node
# listens for other nodes on 127.0.0.1. The two halves join that to the network
# through socket files:
#
#   node --> 127.0.0.N:9100 --[inside]--> peer-NAME.sock --[outside]--> peer's address
#   peer --> this machine's address --[outside]--> paired with a connection the
#            inside half made to in.sock --[inside]--> 127.0.0.1:9100 --> node
#
# The outside half is the only part with a network. It connects out only to the
# addresses in the peer list, and accepts connections only from those hosts.
#
# The outside half runs as the owner with no sandbox, so it never connects to a
# path the node can change: the node could put a symbolic link there, to any
# socket the owner can reach. Every socket file it uses is in its own directory
# ($CULTIVAR_STATE/run, read-only inside), and connections into the node are made by
# the inside half: it keeps a few connections open to in.sock, and the outside
# half pairs each connection from a peer with one of them.
#
# Environment, outside (read by this half only; the addresses are not passed to the node):
#   CULTIVAR_CLUSTER_NAME     this node's name in the cluster, e.g. mac
#   CULTIVAR_CLUSTER_LISTEN   address:port other machines connect to, e.g. 100.64.0.1:9100.
#                         An address of this machine, not a host name and not 0.0.0.0.
#   CULTIVAR_CLUSTER_PEERS    name=host:port,name=host:port for the other machines
#   CULTIVAR_STATE            as for kernel/run.sh
#
# The cluster's shared secret (Erlang's "cookie") is the file $CULTIVAR_STATE/cookie,
# the same on every machine: letters, digits, - and _ only. The link does not
# use it. It is not what keeps strangers out; the peer list and the network's
# own access rules are. It only stops a node joining the wrong cluster by mistake.
#
# Environment, inside (set by kernel/run.sh and kernel/sandbox.sh):
#   CULTIVAR_NODE_PEERS       the peers' names, in the same order
#   CULTIVAR_NODE_LINK_DIR    where the peer-NAME.sock files and in.sock are
#   CULTIVAR_NODE_PID         the node's process id; this half stops when it is gone
#
# Exit status 2 means the settings are wrong, and it is not worth starting again.

defmodule Link do
  @dist_port 9100
  # Connections the inside half keeps open to in.sock, ready for peers; the outside half holds at most @max_idle.
  @ready 4
  @max_idle 16
  @name ~r/^[a-z][a-z0-9-]{0,30}$/

  def main(["outside"]) do
    outside(settings(), fn -> :ok end)
  end

  def main(["inside"]), do: inside()
  def main(_), do: stop("usage: elixir kernel/link.exs outside|inside")

  # -- outside the sandbox ---------------------------------------------------

  @doc """
  Returns the outside half's settings: {name, address, port, peers}. Stops the
  VM with status 2 if they are wrong, since there is nothing to retry.
  """
  def settings do
    name = env("CULTIVAR_CLUSTER_NAME") || stop("CULTIVAR_CLUSTER_NAME is not set")
    name =~ @name || stop("CULTIVAR_CLUSTER_NAME must be a short lower-case name, got #{inspect(name)}")
    {address, port} = listen_address(env("CULTIVAR_CLUSTER_LISTEN") || stop("CULTIVAR_CLUSTER_LISTEN is not set"))
    peers = peers(env("CULTIVAR_CLUSTER_PEERS") || "")
    for {peer, _, _} <- peers, peer == name, do: stop("the peer list names this node itself (#{name})")
    {name, address, port, peers}
  end

  @doc """
  Starts the outside half under a supervisor, linked to the caller. Returns once
  it listens, so the node can be started next. A failure from then on exits the
  process, and the supervisor starts it again.
  """
  def start_outside do
    :persistent_term.put(:link_supervised, true)
    settings = settings()
    parent = self()
    ref = make_ref()
    pid = spawn_link(fn -> outside(settings, fn -> send(parent, {ref, :listening}) end) end)

    # The supervisor that calls this traps exits, so a link that stops before it listens arrives as a message.
    receive do
      {^ref, :listening} -> {:ok, pid}
      {:EXIT, ^pid, reason} -> {:error, reason}
    after
      10_000 -> {:error, :not_listening}
    end
  end

  defp outside({name, address, port, peers}, listening) do

    run = Path.join(Path.expand(env("CULTIVAR_STATE") || "~/.cultivar"), "run")
    File.mkdir_p!(run)

    # Connections the inside half makes, waiting to be paired with a peer's.
    in_sock = Path.join(run, "in.sock")
    File.rm(in_sock)
    {:ok, unix_in} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ifaddr: {:local, in_sock}, backlog: 64]) |> or_stop("cannot create #{in_sock}")
    pool = spawn_link(fn -> pool([]) end)
    spawn_link(fn -> accept_into(unix_in, pool) end)

    {:ok, listener} =
      :gen_tcp.listen(port, [:binary, packet: :raw, active: false, reuseaddr: true, nodelay: true, ip: address, backlog: 64] ++ if(tuple_size(address) == 8, do: [:inet6], else: []))
      |> or_stop("cannot listen on #{:inet.ntoa(address)}:#{port}")

    spawn_link(fn -> accept(listener, fn conn -> from_peer(conn, peers, pool) end) end)

    for {peer, host, peer_port} <- peers do
      path = Path.join(run, "peer-#{peer}.sock")
      File.rm(path)
      {:ok, unix} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ifaddr: {:local, path}, backlog: 64]) |> or_stop("cannot create #{path}")
      spawn_link(fn -> accept(unix, fn conn -> to_peer(conn, peer, host, peer_port) end) end)
    end

    log("#{name}: listening on #{:inet.ntoa(address)}:#{port}; peers: " <> Enum.map_join(peers, ", ", fn {p, h, pp} -> "#{p} at #{h}:#{pp}" end))
    listening.()
    Process.sleep(:infinity)
  end

  # A connection from another machine. It is accepted only from a host in the
  # peer list, and joined to a connection the inside half opened to in.sock.
  defp from_peer(conn, peers, pool) do
    {:ok, {source, _}} = :inet.peername(conn)

    if source in allowed(peers) do
      case take(pool, System.monotonic_time(:millisecond) + 5_000) do
        {:ok, inside} ->
          pipe(conn, inside)

        :none ->
          log("no connection from the node was ready for #{:inet.ntoa(source)}")
          :gen_tcp.close(conn)
      end
    else
      log("refused a connection from #{:inet.ntoa(source)}: not a peer")
      :gen_tcp.close(conn)
    end
  end

  # Every connection made to in.sock goes to the pool. Only processes inside the
  # sandbox can reach that file, and what they send is only ever passed to a peer
  # that connected to this machine.
  defp accept_into(listener, pool) do
    case :gen_tcp.accept(listener) do
      {:ok, conn} ->
        :gen_tcp.controlling_process(conn, pool)
        send(pool, {:idle, conn})
        accept_into(listener, pool)

      {:error, reason} ->
        stop("accept failed on in.sock: #{inspect(reason)}", 1)
    end
  end

  # The idle connections from the inside half. One that closes is dropped, and
  # so is one that speaks first: the peer always speaks first.
  defp pool(idle) do
    receive do
      {:idle, conn} when length(idle) >= @max_idle ->
        :gen_tcp.close(conn)
        pool(idle)

      {:idle, conn} ->
        :inet.setopts(conn, active: :once)
        pool(idle ++ [conn])

      {:take, from, ref} ->
        case idle do
          [conn | rest] ->
            :inet.setopts(conn, active: false)
            :gen_tcp.controlling_process(conn, from)
            send(from, {ref, {:ok, conn}})
            pool(rest)

          [] ->
            send(from, {ref, :none})
            pool([])
        end

      {:tcp, conn, _} ->
        :gen_tcp.close(conn)
        pool(List.delete(idle, conn))

      {:tcp_closed, conn} ->
        pool(List.delete(idle, conn))

      {:tcp_error, conn, _} ->
        :gen_tcp.close(conn)
        pool(List.delete(idle, conn))
    end
  end

  defp take(pool, deadline) do
    ref = make_ref()
    send(pool, {:take, self(), ref})

    receive do
      {^ref, {:ok, conn}} ->
        {:ok, conn}

      {^ref, :none} ->
        if System.monotonic_time(:millisecond) >= deadline, do: :none, else: (Process.sleep(50); take(pool, deadline))
    end
  end

  # A connection from the node, for one named peer. It goes to that peer's address and nowhere else.
  defp to_peer(conn, peer, host, port) do
    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, packet: :raw, active: false, nodelay: true], 10_000) do
      {:ok, remote} ->
        pipe(conn, remote)

      {:error, reason} ->
        log("#{peer} (#{host}:#{port}) cannot be reached: #{inspect(reason)}")
        :gen_tcp.close(conn)
    end
  end

  # The addresses the peers' hosts resolve to now. Looked up on each connection, so a changed address is picked up.
  defp allowed(peers) do
    for {_, host, _} <- peers, family <- [:inet, :inet6], {:ok, addresses} <- [:inet.getaddrs(String.to_charlist(host), family)], address <- addresses, uniq: true, do: address
  end

  # -- inside the sandbox ----------------------------------------------------

  defp inside do
    peers = (env("CULTIVAR_NODE_PEERS") || "") |> String.split(",", trim: true)
    for peer <- peers, do: peer =~ @name || stop("bad peer name #{inspect(peer)}")
    length(peers) <= 250 || stop("too many peers")
    links = env("CULTIVAR_NODE_LINK_DIR") || stop("CULTIVAR_NODE_LINK_DIR is not set")

    # The loopback addresses are taken first. If another copy of this half is
    # still running they are in use, and this copy stops before it has touched
    # the socket file the other one is serving.
    listeners =
      for {peer, index} <- Enum.with_index(peers, 2) do
        {:ok, listener} =
          :gen_tcp.listen(@dist_port, [:binary, packet: :raw, active: false, reuseaddr: true, nodelay: true, ip: {127, 0, 0, index}, backlog: 64])
          |> or_stop("cannot listen on 127.0.0.#{index}:#{@dist_port} for #{peer}")

        {listener, Path.join(links, "peer-#{peer}.sock")}
      end

    # Connections from peers: kept ready, open to the outside half's in.sock.
    in_sock = Path.join(links, "in.sock")
    spawn_link(fn -> keep_ready(in_sock) end)

    for {listener, path} <- listeners do
      spawn_link(fn ->
        accept(listener, fn conn ->
          case :gen_tcp.connect({:local, path}, 0, [:binary, packet: :raw, active: false], 5_000) do
            {:ok, out} -> pipe(conn, out)
            {:error, _} -> :gen_tcp.close(conn)
          end
        end)
      end)
    end

    log("inside: #{length(peers)} peer(s): " <> Enum.join(peers, ", "))
    with pid when pid != nil <- env("CULTIVAR_NODE_PID"), do: watch(pid)
    Process.sleep(:infinity)
  end

  # Keeps @ready connections open to in.sock. Each one waits for a peer's first
  # bytes, then tells the keeper (which starts another) and is joined to the node.
  defp keep_ready(in_sock) do
    keeper = self()
    start = fn -> elem(spawn_monitor(fn -> ready(in_sock, keeper) end), 0) end
    keep(MapSet.new(1..@ready, fn _ -> start.() end), start)
  end

  # `waiting`: the connections not yet used. One that ends unused (the outside
  # half was not there, or restarted) is replaced, after a pause if it failed.
  defp keep(waiting, start) do
    receive do
      {:used, pid} ->
        keep(waiting |> MapSet.delete(pid) |> MapSet.put(start.()), start)

      {:DOWN, _, :process, pid, reason} ->
        if MapSet.member?(waiting, pid) do
          if reason != :unused, do: Process.sleep(1_000)
          keep(waiting |> MapSet.delete(pid) |> MapSet.put(start.()), start)
        else
          keep(waiting, start)
        end
    end
  end

  defp ready(in_sock, keeper) do
    with {:ok, out} <- :gen_tcp.connect({:local, in_sock}, 0, [:binary, packet: :raw, active: false], 5_000),
         {:ok, first} <- :gen_tcp.recv(out, 0) do
      send(keeper, {:used, self()})

      case :gen_tcp.connect({127, 0, 0, 1}, @dist_port, [:binary, packet: :raw, active: false, nodelay: true], 5_000) do
        {:ok, node} ->
          :ok = :gen_tcp.send(node, first)
          pipe(out, node)

        {:error, _} ->
          :gen_tcp.close(out)
      end
    else
      _ ->
        Process.sleep(1_000)
        exit(:unused)
    end
  end

  # This half is only of use while its node runs. Inside the sandbox it ends
  # with the sandbox; without one, it has to notice for itself.
  defp watch(pid) do
    spawn_link(fn ->
      Stream.repeatedly(fn -> Process.sleep(2_000) end)
      |> Enum.find(fn _ -> match?({_, status} when status != 0, System.cmd("kill", ["-0", pid], stderr_to_stdout: true)) end)

      log("inside: the node (pid #{pid}) is gone; stopping")
      System.halt(0)
    end)
  end

  # -- both ------------------------------------------------------------------

  # One process per connection, so a slow or broken one holds up nothing else.
  defp accept(listener, handle) do
    case :gen_tcp.accept(listener) do
      {:ok, conn} ->
        pid = spawn(fn -> receive(do: (:go -> handle.(conn))) end)
        :gen_tcp.controlling_process(conn, pid)
        send(pid, :go)
        accept(listener, handle)

      {:error, reason} ->
        stop("accept failed: #{inspect(reason)}", 1)
    end
  end

  # Copies bytes both ways until either side closes, then closes both.
  defp pipe(a, b) do
    :inet.setopts(a, active: :once)
    :inet.setopts(b, active: :once)
    copy(a, b)
  end

  defp copy(a, b) do
    receive do
      {:tcp, ^a, data} -> forward(data, b, a, a, b)
      {:tcp, ^b, data} -> forward(data, a, b, a, b)
      {closed, _} when closed in [:tcp_closed] -> close(a, b)
      {:tcp_error, _, _} -> close(a, b)
    end
  end

  defp forward(data, to, from, a, b) do
    case :gen_tcp.send(to, data) do
      :ok ->
        :inet.setopts(from, active: :once)
        copy(a, b)

      {:error, _} ->
        close(a, b)
    end
  end

  defp close(a, b) do
    :gen_tcp.close(a)
    :gen_tcp.close(b)
  end

  # -- settings --------------------------------------------------------------

  defp listen_address(text) do
    with [host, port] <- split_host_port(text),
         {:ok, address} <- :inet.parse_address(String.to_charlist(host)),
         {port, ""} when port in 1..65_535 <- Integer.parse(port),
         false <- address in [{0, 0, 0, 0}, {0, 0, 0, 0, 0, 0, 0, 0}] do
      {address, port}
    else
      _ -> stop("CULTIVAR_CLUSTER_LISTEN must be address:port, with an address of this machine (not a name, not 0.0.0.0), got #{inspect(text)}")
    end
  end

  defp peers(text) do
    for entry <- String.split(text, ",", trim: true) do
      with [name, where] <- String.split(String.trim(entry), "=", parts: 2),
           true <- name =~ @name,
           [host, port] <- split_host_port(where),
           {port, ""} when port in 1..65_535 <- Integer.parse(port) do
        {name, host, port}
      else
        _ -> stop("CULTIVAR_CLUSTER_PEERS must be name=host:port,..., got #{inspect(entry)}")
      end
    end
  end

  # The port is after the last colon, so an IPv6 address may be written with or without brackets.
  defp split_host_port(text) do
    case Regex.run(~r/^\[?(.+?)\]?:(\d+)$/, String.trim(text)) do
      [_, host, port] -> [host, port]
      _ -> :error
    end
  end

  defp env(name) do
    case System.get_env(name) do
      empty when empty in [nil, ""] -> nil
      value -> value
    end
  end

  defp or_stop({:ok, _} = ok, _what), do: ok
  defp or_stop({:error, reason}, what), do: stop("#{what}: #{inspect(reason)}")

  # The kernel sends the outside half's lines to link.log with `:link_log`; otherwise they go to standard output.
  defp log(line) do
    device = :persistent_term.get(:link_log, :stdio)
    IO.puts(device, "#{DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()} link: #{line}")
  end

  # Under the kernel's supervisor, exit and be started again; the VM holds the rest of the kernel. On its own, stop the VM.
  defp stop(message, status \\ 2) do
    if :persistent_term.get(:link_supervised, false) do
      log("stopping: " <> message)
      exit({:link, message})
    else
      IO.puts(:stderr, "link: " <> message)
      System.halt(status)
    end
  end
end
