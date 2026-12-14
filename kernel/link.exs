# The link. Kernel file: the promoter refuses changes to it.
#
# Carries node-to-node traffic across the sandbox boundary, so that molt nodes on
# different machines can form one cluster while each node still has no network.
# It is a pipe, not a filter: it decides where connections may go, and does not
# look at what is said over them. Nodes that are connected can run code on each
# other, so every machine in the peer list is trusted as much as this one.
#
# It runs as two processes, started by kernel/run.sh and kernel/node.sh:
#
#   elixir kernel/link.exs outside     outside the sandbox, next to the gateway
#   elixir kernel/link.exs inside      inside the sandbox, next to the node
#
# The node only ever talks to its own loopback. Each peer is a loopback address
# there (127.0.0.2, 127.0.0.3, ... in the order of the peer list), and the node
# listens for other nodes on 127.0.0.1. The two halves join that to the network
# through socket files:
#
#   node --> 127.0.0.N:9100 --[inside]--> peer-NAME.sock --[outside]--> peer's address
#   peer --> this machine's address --[outside]--> in.sock --[inside]--> 127.0.0.1:9100 --> node
#
# The outside half is the only part with a network. It connects out only to the
# addresses in the peer list, and accepts connections only from those hosts.
#
# Environment, outside (read by this half only; the addresses are not passed to the node):
#   MOLT_CLUSTER_NAME     this node's name in the cluster, e.g. mac
#   MOLT_CLUSTER_LISTEN   address:port other machines connect to, e.g. 100.64.0.1:9100.
#                         An address of this machine, not a host name and not 0.0.0.0.
#   MOLT_CLUSTER_PEERS    name=host:port,name=host:port for the other machines
#   MOLT_STATE, MOLT_DATA as for kernel/run.sh
#
# The cluster's shared secret (Erlang's "cookie") is the file $MOLT_STATE/cookie,
# the same on every machine: letters, digits, - and _ only. The link does not
# use it. It is not what keeps strangers out; the peer list and the network's
# own access rules are. It only stops a node joining the wrong cluster by mistake.
#
# Environment, inside (set by kernel/run.sh and kernel/sandbox.sh):
#   MOLT_NODE_PEERS       the peers' names, in the same order
#   MOLT_NODE_LINK_DIR    where the peer-NAME.sock files are
#   MOLT_DATA             in.sock is created in $MOLT_DATA/link
#   MOLT_NODE_PID         the node's process id; this half stops when it is gone
#
# Exit status 2 means the settings are wrong, and it is not worth starting again.

defmodule Link do
  @dist_port 9100
  @name ~r/^[a-z][a-z0-9-]{0,30}$/

  def main(["outside"]), do: outside()
  def main(["inside"]), do: inside()
  def main(_), do: stop("usage: elixir kernel/link.exs outside|inside")

  # -- outside the sandbox ---------------------------------------------------

  defp outside do
    name = env("MOLT_CLUSTER_NAME") || stop("MOLT_CLUSTER_NAME is not set")
    name =~ @name || stop("MOLT_CLUSTER_NAME must be a short lower-case name, got #{inspect(name)}")
    {address, port} = listen_address(env("MOLT_CLUSTER_LISTEN") || stop("MOLT_CLUSTER_LISTEN is not set"))
    peers = peers(env("MOLT_CLUSTER_PEERS") || "")
    for {peer, _, _} <- peers, peer == name, do: stop("the peer list names this node itself (#{name})")

    run = Path.join(Path.expand(env("MOLT_STATE") || "~/.molt"), "run")
    File.mkdir_p!(run)
    in_sock = Path.join([env("MOLT_DATA") || stop("MOLT_DATA is not set"), "link", "in.sock"])

    {:ok, listener} =
      :gen_tcp.listen(port, [:binary, packet: :raw, active: false, reuseaddr: true, nodelay: true, ip: address, backlog: 64] ++ if(tuple_size(address) == 8, do: [:inet6], else: []))
      |> or_stop("cannot listen on #{:inet.ntoa(address)}:#{port}")

    spawn_link(fn -> accept(listener, fn conn -> from_peer(conn, peers, in_sock) end) end)

    for {peer, host, peer_port} <- peers do
      path = Path.join(run, "peer-#{peer}.sock")
      File.rm(path)
      {:ok, unix} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ifaddr: {:local, path}, backlog: 64]) |> or_stop("cannot create #{path}")
      spawn_link(fn -> accept(unix, fn conn -> to_peer(conn, peer, host, peer_port) end) end)
    end

    log("#{name}: listening on #{:inet.ntoa(address)}:#{port}; peers: " <> Enum.map_join(peers, ", ", fn {p, h, pp} -> "#{p} at #{h}:#{pp}" end))
    Process.sleep(:infinity)
  end

  # A connection from another machine. It is accepted only from a host in the
  # peer list, and handed to the node only through a real socket file.
  defp from_peer(conn, peers, in_sock) do
    {:ok, {source, _}} = :inet.peername(conn)

    cond do
      source not in allowed(peers) ->
        log("refused a connection from #{:inet.ntoa(source)}: not a peer")
        :gen_tcp.close(conn)

      not match?({:ok, %File.Stat{type: :other}}, File.lstat(in_sock)) ->
        # Not there yet, or not a socket (the node owns that directory, so it could put anything there).
        :gen_tcp.close(conn)

      true ->
        case :gen_tcp.connect({:local, in_sock}, 0, [:binary, packet: :raw, active: false], 5_000) do
          {:ok, node} -> pipe(conn, node)
          {:error, _} -> :gen_tcp.close(conn)
        end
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
    peers = (env("MOLT_NODE_PEERS") || "") |> String.split(",", trim: true)
    for peer <- peers, do: peer =~ @name || stop("bad peer name #{inspect(peer)}")
    length(peers) <= 250 || stop("too many peers")
    dir = Path.join(env("MOLT_DATA") || stop("MOLT_DATA is not set"), "link")
    links = env("MOLT_NODE_LINK_DIR") || stop("MOLT_NODE_LINK_DIR is not set")
    File.mkdir_p!(dir)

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

    in_sock = Path.join(dir, "in.sock")
    File.rm(in_sock)
    {:ok, unix} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ifaddr: {:local, in_sock}, backlog: 64]) |> or_stop("cannot create #{in_sock}")

    spawn_link(fn ->
      accept(unix, fn conn ->
        case :gen_tcp.connect({127, 0, 0, 1}, @dist_port, [:binary, packet: :raw, active: false, nodelay: true], 5_000) do
          {:ok, node} -> pipe(conn, node)
          {:error, _} -> :gen_tcp.close(conn)
        end
      end)
    end)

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
    with pid when pid != nil <- env("MOLT_NODE_PID"), do: watch(pid)
    Process.sleep(:infinity)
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
      _ -> stop("MOLT_CLUSTER_LISTEN must be address:port, with an address of this machine (not a name, not 0.0.0.0), got #{inspect(text)}")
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
        _ -> stop("MOLT_CLUSTER_PEERS must be name=host:port,..., got #{inspect(entry)}")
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

  defp log(line), do: IO.puts("#{DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()} link: #{line}")

  defp stop(message, status \\ 2) do
    IO.puts(:stderr, "link: " <> message)
    System.halt(status)
  end
end

Link.main(System.argv())
