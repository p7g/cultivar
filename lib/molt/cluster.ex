defmodule Molt.Cluster do
  @moduledoc """
  This node's view of its cluster: its own name, its peers, which of them are connected, and what commit each runs.

  A node is in a cluster when `MOLT_NODE_NAME` is set (`:node_name`); the peers' names are in `MOLT_NODE_PEERS`
  (`:node_peers`). Without a name this does nothing and the rest of the body behaves as on a single node. A name `a`
  is the node `:"molt@a.molt"`; a name containing `@` is taken as a whole node name (tests use that).

  Erlang does not connect nodes or reconnect them by itself, so this process connects to every peer at start and tries
  the ones that are not connected again every `:cluster_retry_ms`. It watches `:net_kernel.monitor_nodes/1`, so a peer
  that comes or goes is noticed at once when the connection closes (and after about `MOLT_NODE_TICK` seconds when it goes silent).

  Calls to another node name a module and function and always have a time limit: a peer may be unreachable, slow, or on
  older code that lacks the function. `call/4` turns all of those into ordinary results.
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # -- names ------------------------------------------------------------------

  @doc "This node's cluster name (from `:node_name`), or nil when not in a cluster."
  def name, do: Molt.Config.get(:node_name)

  @doc "True if this node is in a cluster."
  def cluster?, do: name() != nil

  @doc "The peers' names, as configured."
  def peers, do: Molt.Config.get(:node_peers)

  @doc "The Erlang node name for a cluster name: `\"a\"` is `:\"molt@a.molt\"`; a name with an `@` is used whole."
  def node_for(name) when is_atom(name), do: name
  def node_for(name) when is_binary(name), do: if(String.contains?(name, "@"), do: String.to_atom(name), else: :"molt@#{name}.molt")

  @doc "The cluster name for an Erlang node name (the inverse of `node_for/1`)."
  def name_of(node) do
    case node |> Atom.to_string() |> String.split("@", parts: 2) do
      ["molt", host] -> if String.ends_with?(host, ".molt"), do: String.replace_suffix(host, ".molt", ""), else: Atom.to_string(node)
      _ -> Atom.to_string(node)
    end
  end

  @doc "This node's name as shown to others: its cluster name, or its Erlang node name outside a cluster."
  def self_name, do: name() || Atom.to_string(node())

  # -- calls ------------------------------------------------------------------

  @doc """
  Calls `module.function(args)` on a node, with a time limit. Returns `{:ok, value}` or `{:error, reason}`, where reason is
  `:unreachable`, `:timeout`, `:older_code` (the node lacks that function) or `{:crashed, reason}`. Never raises.
  """
  def call(node, module, function, args, timeout \\ nil) do
    timeout = timeout || Molt.Config.get(:cluster_call_ms)

    try do
      {:ok, :erpc.call(node, module, function, args, timeout)}
    catch
      :error, {:erpc, :noconnection} -> {:error, :unreachable}
      :error, {:erpc, :timeout} -> {:error, :timeout}
      :error, {:erpc, other} -> {:error, {:crashed, other}}
      :error, {:exception, :undef, _} -> {:error, :older_code}
      :error, {:exception, reason, _} -> {:error, {:crashed, reason}}
      kind, reason -> {:error, {:crashed, {kind, reason}}}
    end
  end

  @doc "The commit this node runs (`git rev-parse HEAD` in its checkout). Called by name on peers."
  def commit do
    case Molt.Sh.git(Molt.Config.get(:root), ["rev-parse", "HEAD"]) do
      {:ok, head} -> head
      {:error, output} -> {:error, output}
    end
  end

  # -- what is known ----------------------------------------------------------

  @doc "The peers that are connected right now, as names."
  def connected, do: for(peer <- peers(), node_for(peer) in Node.list(), do: peer)

  @doc """
  What this node knows, as a map: `name`, `node`, `peers` (names), `connected` (names), and `commits`
  (name => the commit that peer runs, or `{:error, reason}` when it cannot say), including this node's own.
  Asking each peer takes at most `:cluster_call_ms`, all at the same time.
  """
  def status do
    connected = connected()

    asked =
      connected
      |> Task.async_stream(fn peer -> {peer, call(node_for(peer), __MODULE__, :commit, [])} end, timeout: Molt.Config.get(:cluster_call_ms) + 1_000, on_timeout: :kill_task, ordered: true)
      |> Enum.zip(connected)
      |> Map.new(fn
        {{:ok, {peer, {:ok, commit}}}, _} -> {peer, commit}
        {{:ok, {peer, {:error, reason}}}, _} -> {peer, {:error, reason}}
        {_, peer} -> {peer, {:error, :timeout}}
      end)

    %{name: name(), node: node(), peers: peers(), connected: connected, commits: if(cluster?(), do: Map.put(asked, name(), commit()), else: %{})}
  end

  @doc "The text of the console's `/nodes` line."
  def report(status \\ nil) do
    case status || status() do
      %{name: nil} ->
        "not in a cluster (no MOLT_NODE_NAME)"

      s ->
        peers =
          for peer <- s.peers do
            if peer in s.connected, do: "  #{peer}: connected, #{show(s.commits[peer])}", else: "  #{peer}: not connected"
          end

        Enum.join(["this node: #{s.name} (#{s.node}), #{show(s.commits[s.name])}", "peers:" <> if(peers == [], do: " none", else: "")] ++ peers, "\n")
    end
  end

  defp show(commit) when is_binary(commit), do: "commit " <> String.slice(commit, 0, 12)
  defp show({:error, :older_code}), do: "commit unknown (older code)"
  defp show({:error, reason}), do: "commit unknown (#{inspect(reason)})"
  defp show(_), do: "commit unknown"

  # -- the process ------------------------------------------------------------

  @impl true
  def init(_) do
    if cluster?() do
      :net_kernel.monitor_nodes(true)
      send(self(), :connect)
      {:ok, %{connecting: false}}
    else
      :ignore
    end
  end

  @impl true
  def handle_info(:connect, state) do
    Process.send_after(self(), :connect, Molt.Config.get(:cluster_retry_ms))
    {:noreply, connect_missing(state)}
  end

  def handle_info(:connected_pass, state), do: {:noreply, %{state | connecting: false}}
  def handle_info({:nodeup, _node}, state), do: {:noreply, state}
  def handle_info({:nodedown, _node}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  # Connecting to a machine that sleeps can take seconds, so it is done in a task, one pass at a time.
  defp connect_missing(%{connecting: true} = state), do: state

  defp connect_missing(state) do
    missing = for peer <- peers(), (n = node_for(peer)) not in Node.list(), n != node(), do: n

    if missing == [] do
      state
    else
      me = self()

      Task.Supervisor.start_child(Molt.Tasks, fn ->
        for n <- missing, do: Node.connect(n)
        send(me, :connected_pass)
      end)

      %{state | connecting: true}
    end
  end
end
