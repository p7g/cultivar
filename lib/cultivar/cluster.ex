defmodule Cultivar.Cluster do
  @moduledoc """
  This node's view of its cluster: its own name, its peers, which of them are connected, and what commit each runs.

  A node is in a cluster when `CULTIVAR_NODE_NAME` is set (`:node_name`); the peers' names are in `CULTIVAR_NODE_PEERS`
  (`:node_peers`). Without a name this does nothing and the rest of the body behaves as on a single node. A name `a`
  is the node `:"cultivar@a.cultivar"`; a name containing `@` is taken as a whole node name (tests use that).

  Erlang does not connect nodes or reconnect them by itself, so this process connects to every peer at start and tries
  the ones that are not connected again every `:cluster_retry_ms`. It watches `:net_kernel.monitor_nodes/1`, so a peer
  that comes or goes is noticed at once when the connection closes (and after about `CULTIVAR_NODE_TICK` seconds when it goes silent).

  Calls to another node name a module and function and always have a time limit: a peer may be unreachable, slow, or on
  older code that lacks the function. `call/4` turns all of those into ordinary results.
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  # -- names ------------------------------------------------------------------

  @doc "This node's cluster name (from `:node_name`), or nil when not in a cluster."
  def name, do: Cultivar.Config.get(:node_name)

  @doc "True if this node is in a cluster."
  def cluster?, do: name() != nil

  @doc "The peers' names, as configured."
  def peers, do: Cultivar.Config.get(:node_peers)

  @doc "The Erlang node name for a cluster name: `\"a\"` is `:\"cultivar@a.cultivar\"`; a name with an `@` is used whole."
  def node_for(name) when is_atom(name), do: name
  def node_for(name) when is_binary(name), do: if(String.contains?(name, "@"), do: String.to_atom(name), else: :"cultivar@#{name}.cultivar")

  @doc "The cluster name for an Erlang node name (the inverse of `node_for/1`)."
  def name_of(node) do
    case node |> Atom.to_string() |> String.split("@", parts: 2) do
      ["cultivar", host] -> if String.ends_with?(host, ".cultivar"), do: String.replace_suffix(host, ".cultivar", ""), else: Atom.to_string(node)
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
    timeout = timeout || Cultivar.Config.get(:cluster_call_ms)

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
    case Cultivar.Sh.git(Cultivar.Config.get(:root), ["rev-parse", "HEAD"]) do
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
      |> Task.async_stream(fn peer -> {peer, call(node_for(peer), __MODULE__, :commit, [])} end, timeout: Cultivar.Config.get(:cluster_call_ms) + 1_000, on_timeout: :kill_task, ordered: true)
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
        "not in a cluster (no CULTIVAR_NODE_NAME)"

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

  # -- loops working together --------------------------------------------------

  @doc """
  Appends a message to a log on a node (creating the log there if it is new), which starts or steers that log's loop
  there, and returns at once with `:ok` or `{:error, reason}` (`:unreachable`, `:timeout`, `:older_code`, ...).
  `node_name` is a cluster name (see `node_for/1`), or `node()` for this node. For use from eval. To talk to a
  conversation on this node, use `Cultivar.Conversations.tell/2`, which also makes sure the owner can open it.

  The receiving node decides the event's `source` (see `Cultivar.Trust.remote_source/3`): the sender says only which of its
  logs is speaking (the log of the turn this runs in) and whether that log is tainted. A tainted sender's message is
  untrusted on arrival and taints the receiving log.
  """
  def tell(node_name, log, text) when is_binary(log) and is_binary(text) do
    with {:ok, _event} <- send_message(node_name, log, text, :accept, [], 10_000), do: :ok
  end

  @doc """
  Like `tell/3`, then waits (at most `timeout_s` seconds) until that loop has finished the turn the message started,
  and returns `{:ok, text}`, the text of the final reply. Errors: `{:error, :timeout}`, `{:error, :unreachable}`,
  `{:error, :older_code}`, `{:error, {:turn_error, reason}}` (the turn ended in an error), `{:error, :cancelled}`, and
  `{:error, {:reply_untrusted, why}}`: if the answering log is tainted (it has read untrusted content) neither its reply
  nor the reason its turn failed is handed to the asking eval, whose results are trusted. The wait happens on the other node, in a function it has.
  """
  def ask(node_name, log, text, timeout_s) when is_binary(log) and is_binary(text) and is_number(timeout_s) do
    ms = round(timeout_s * 1000)

    case send_message(node_name, log, text, :accept_and_wait, [ms], ms + 5_000) do
      {:ok, {:ok, reply}} -> {:ok, reply}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp send_message(node_name, log, text, function, extra_args, call_timeout) do
    from_log = with %{log: l} <- Process.get(:cultivar_turn), do: l
    tainted = is_binary(from_log) and Cultivar.Trust.tainted?(Cultivar.Log.read(from_log))
    message = %{"from_log" => if(is_binary(from_log), do: from_log), "tainted" => tainted, "log" => log, "text" => text, "id" => Cultivar.Event.new_id()}

    case call(node_for(node_name), __MODULE__, function, [message | extra_args], call_timeout) do
      {:ok, {:error, reason}} -> {:error, reason}
      {:ok, other} -> {:ok, other}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Called by name from another node (see `tell/3`): appends the message to the log and wakes its loop. The sender is
  the node this call came from (the group leader of an `:erpc` call is on the calling node), never something the
  message says; a `"source"` in the message is ignored. Returns `{:ok, event}` or `{:error, reason}`.
  """
  def accept(%{"log" => log, "text" => text} = message) when is_binary(log) and log != "" and is_binary(text) do
    with {:ok, from} <- sender() do
      source = Cultivar.Trust.remote_source(name_of(from), message["from_log"], message["tainted"] == true)
      from_info = %{"node" => name_of(from), "log" => message["from_log"], "tainted" => message["tainted"] == true, "local" => from == node()}

      deliver = %{"log" => log, "source" => source, "type" => "message", "body" => %{"text" => text}, "extra" => %{"from" => from_info}}
      deliver = if is_binary(message["id"]), do: Map.put(deliver, "id", message["id"]), else: deliver
      with {:ok, event} <- Cultivar.Router.deliver(deliver), do: {:ok, event}
    end
  end

  def accept(_), do: {:error, :bad_message}

  @doc "Like `accept/1`, then waits up to `timeout_ms` for the turn the message started to finish. Returns `{:ok, text}` or `{:error, reason}`; see `ask/4`."
  def accept_and_wait(%{"log" => log} = message, timeout_ms) do
    Cultivar.Log.subscribe(log)

    with {:ok, event} <- accept(message) do
      deadline = System.monotonic_time(:millisecond) + timeout_ms
      sent = event["id"]

      # Nothing a tainted log wrote (its reply, or the reason its turn failed) is handed back: it would reach the
      # asking eval as a trusted result. The refusal says why and nothing more.
      outcome = await_turn(log, sent, deadline)

      if carries_text?(outcome) and Cultivar.Trust.tainted?(Cultivar.Log.read(log)),
        do: {:error, {:reply_untrusted, "the log #{log} on #{self_name()} has read untrusted content, so nothing it wrote is returned to an eval"}},
        else: outcome
    end
  end

  defp carries_text?({:ok, _}), do: true
  defp carries_text?({:error, {:turn_error, _}}), do: true
  defp carries_text?(_), do: false

  # The turn that answers a message is the first to end having seen it (as in `Cultivar.Console.say/2`).
  defp await_turn(log, sent, deadline) do
    receive do
      {:event, %{"log" => ^log, "type" => type, "body" => body} = event} when type in ["assistant", "error", "cancelled"] ->
        if (body["evals"] || []) == [] and not Cultivar.Model.truncated?(event["extra"] || %{}) and seen?(log, body["seen"], sent) do
          case type do
            "assistant" -> {:ok, body["text"] || ""}
            "error" -> {:error, {:turn_error, body["reason"]}}
            "cancelled" -> {:error, :cancelled}
          end
        else
          await_turn(log, sent, deadline)
        end

      {:event, _} ->
        await_turn(log, sent, deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> {:error, :timeout}
    end
  end

  defp seen?(log, seen, sent) do
    ids = Enum.map(Cultivar.Log.read(log), & &1["id"])
    with s when is_integer(s) <- Enum.find_index(ids, &(&1 == seen)), i when is_integer(i) <- Enum.find_index(ids, &(&1 == sent)), do: s >= i
  end

  # The node a call came from. The process that runs an `:erpc` call has the caller's group leader.
  defp sender do
    from = node(Process.group_leader())
    if from == node() or from in Node.list(), do: {:ok, from}, else: {:error, :unknown_sender}
  end

  @doc """
  The logs on this node and on every connected peer, as `{node_name, log}` pairs (this node's own under `self_name/0`).
  A peer that cannot answer in time, or is on older code, is left out.
  """
  def logs do
    nodes = [{self_name(), node()} | for(peer <- connected(), do: {peer, node_for(peer)})]

    nodes
    |> Task.async_stream(fn {name, node} -> {name, call(node, Cultivar.Log, :logs, [])} end, timeout: Cultivar.Config.get(:cluster_call_ms) + 1_000, on_timeout: :kill_task)
    |> Enum.flat_map(fn
      {:ok, {name, {:ok, logs}}} -> for log <- logs, do: {name, log}
      _ -> []
    end)
  end

  # -- the process ------------------------------------------------------------

  @impl true
  def init(_) do
    if cluster?() do
      :net_kernel.monitor_nodes(true)
      send(self(), :connect)
      # Peers connected before this process started (their node came up first) give no nodeup: compare with them now.
      send(self(), :first_sync)
      Process.send_after(self(), :sync, Cultivar.Config.get(:cluster_sync_ms))
      {:ok, %{connecting: false, syncing: %{}, retries: %{}, timers: %{}, backoff: %{}}}
    else
      :ignore
    end
  end

  @impl true
  def handle_info(:connect, state) do
    Process.send_after(self(), :connect, Cultivar.Config.get(:cluster_retry_ms))
    {:noreply, connect_missing(state)}
  end

  def handle_info(:connected_pass, state), do: {:noreply, %{state | connecting: false}}
  # A peer connected: compare commits with it (a node that was away may be behind, or ahead).
  def handle_info({:nodeup, node}, state) do
    up = for peer <- peers(), node_for(peer) == node, do: peer
    {:noreply, sync(forget(state, up), up)}
  end

  def handle_info(:first_sync, state), do: {:noreply, sync(state, connected())}

  def handle_info(:sync, state) do
    Process.send_after(self(), :sync, Cultivar.Config.get(:cluster_sync_ms))
    {:noreply, sync(state, connected())}
  end

  # A comparison that could not be made (the peer's application is still starting, or is on older code, or the lock was
  # busy) is tried again soon, besides the periodic one.
  # How often and how soon each is tried again is in `settle/3`.
  def handle_info({:sync_done, peer, result}, state), do: {:noreply, settle(state, peer, result)}

  # `timers` holds the one pending `{:resync, peer}` timer per peer, until the message is handled here.
  def handle_info({:resync, peer}, state) do
    state = %{state | timers: Map.delete(state.timers, peer)}
    {:noreply, sync(state, Enum.filter([peer], &(&1 in connected())))}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {:noreply, %{state | syncing: Map.reject(state.syncing, fn {_peer, r} -> r == ref end)}}
  end

  def handle_info({:nodedown, _node}, state), do: {:noreply, state}
  def handle_info(_other, state), do: {:noreply, state}

  @max_backoff_ms 3_600_000

  @doc """
  The pause after the `n`th failure in a row (n >= 1) that can change by itself, before the same thing is tried again:
  `:cluster_sync_ms` doubled each time (a tick is skipped, then three, seven, ...), at most an hour (or one sync interval if that is longer).
  """
  def backoff_ms(n, sync_ms) when n >= 1, do: min(sync_ms * Integer.pow(2, min(n, 30)), max(@max_backoff_ms, sync_ms))

  @doc "The pause before the quick re-comparison after the `n`th comparison in a row that could not be made (a peer still starting, on older code, a busy lock): `:cluster_retry_ms` doubled each time, at most one sync interval."
  def resync_ms(n, retry_ms, sync_ms), do: min(retry_ms * Integer.pow(2, min(n, 30)), max(sync_ms, retry_ms))

  # What a finished comparison means for the next one. A comparison that could not be made is tried again soon, with a
  # growing pause. An offer that failed in a way that can change by itself is not repeated at every tick (`backoff`, in
  # memory: after a restart the first tick tries again); one that failed in a way that cannot is never repeated by itself,
  # which is derived from the notes (see `Cultivar.Cluster.Sync.refusal_recorded?/3`), not from this state.
  defp settle(state, peer, result) do
    case result do
      {:error, _} ->
        retry_soon(state, peer)

      :lock_timeout ->
        retry_soon(state, peer)

      {:offered, _commit, {:ok, _}} ->
        forget(state, [peer])

      {:offered, commit, {:error, _} = failed} ->
        if Cultivar.Cluster.Sync.permanent_result?(failed) do
          forget(state, [peer])
        else
          n =
            case state.backoff[peer] do
              {^commit, n, _} -> n + 1
              _ -> 1
            end

          next_at = System.monotonic_time(:millisecond) + backoff_ms(n, Cultivar.Config.get(:cluster_sync_ms))
          %{state | backoff: Map.put(state.backoff, peer, {commit, n, next_at}), retries: Map.delete(state.retries, peer)} |> cancel_timers([peer])
        end

      :backing_off ->
        state

      _ ->
        %{state | retries: Map.delete(state.retries, peer)} |> cancel_timers([peer])
    end
  end

  defp retry_soon(state, peer) do
    # One timer per peer: a pending one is replaced, not added to (they used to pile up, and a late one fired after a
    # comparison had succeeded).
    state = cancel_timers(state, [peer])
    n = Map.get(state.retries, peer, 0)
    ref = Process.send_after(self(), {:resync, peer}, resync_ms(n, Cultivar.Config.get(:cluster_retry_ms), Cultivar.Config.get(:cluster_sync_ms)))
    %{state | retries: Map.put(state.retries, peer, n + 1), timers: Map.put(state.timers, peer, ref)}
  end

  defp forget(state, peers), do: %{state | retries: Map.drop(state.retries, peers), backoff: Map.drop(state.backoff, peers)} |> cancel_timers(peers)

  # Cancels the pending quick re-comparison timers of these peers. A message already sent is flushed from the mailbox.
  defp cancel_timers(state, peers) do
    for peer <- peers, ref = state.timers[peer] do
      Process.cancel_timer(ref)

      receive do
        {:resync, ^peer} -> :ok
      after
        0 -> :ok
      end
    end

    %{state | timers: Map.drop(state.timers, peers)}
  end

  # Compares commits with each peer in a task (a promotion may follow, so not here), one at a time per peer.
  defp sync(state, peers) do
    Enum.reduce(peers, state, fn peer, state ->
      if Map.has_key?(state.syncing, peer) do
        state
      else
        me = self()
        backoff = with {commit, _n, next_at} <- state.backoff[peer], do: {commit, next_at}
        {:ok, pid} = Task.Supervisor.start_child(Cultivar.Tasks, fn -> send(me, {:sync_done, peer, Cultivar.Cluster.Sync.catch_up(peer, backoff: backoff)}) end)
        %{state | syncing: Map.put(state.syncing, peer, Process.monitor(pid))}
      end
    end)
  end

  # Connecting to a machine that sleeps can take seconds, so it is done in a task, one pass at a time.
  defp connect_missing(%{connecting: true} = state), do: state

  defp connect_missing(state) do
    missing = for peer <- peers(), (n = node_for(peer)) not in Node.list(), n != node(), do: n

    if missing == [] do
      state
    else
      me = self()

      Task.Supervisor.start_child(Cultivar.Tasks, fn ->
        for n <- missing, do: Node.connect(n)
        send(me, :connected_pass)
      end)

      %{state | connecting: true}
    end
  end
end
