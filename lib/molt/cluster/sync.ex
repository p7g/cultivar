defmodule Molt.Cluster.Sync do
  @moduledoc """
  Keeps the cluster on one line of commits: a cluster-wide promotion lock, offering a new commit to the peers, and catching up.

  After a node's promotion succeeds locally (`offer/3`), the commit is offered to every peer: a `git bundle` made here,
  carried over distribution as a binary and fetched there, where `Molt.Promoter.adopt/2` checks it (descendant of what
  that node runs, kernel untouched, frozen smoke test, unit tests, in fresh VMs), fast-forwards, loads, runs the health
  check and tags `last-good`. A peer that cannot take it stays on its old code and says why; the promoting log gets one
  `peer_promotion` event per peer (it does not start a turn). Nodes never force each other back.

  When a peer connects (and every `:cluster_sync_ms`), `catch_up/1` compares commits. The node that is strictly ahead
  offers its newer commits. If each has commits the other lacks, nothing changes and both record a `cluster_diverged`
  `event` (source `promoter`) in the console log, with the same id on both so that it is written once.

  Everything called on another node is called by name through `Molt.Cluster.call/5`, so a peer on older code, which lacks
  the function, is an ordinary outcome (`:older_code`).
  """

  alias Molt.Cluster

  # -- the promotion lock --------------------------------------------------------

  @doc """
  Takes the cluster-wide promotion lock, waiting up to `:cluster_lock_ms`. Returns `{:ok, holder}` (`holder` is nil when
  this node is not in a cluster) or `{:error, :lock_timeout}`. The lock belongs to a small process that sets an Erlang
  `:global` lock on this node and its connected peers; `release/1` frees it, and so does its lease running out.
  """
  def lock(timeout_ms \\ nil) do
    if Cluster.cluster?() do
      timeout_ms = timeout_ms || Molt.Config.get(:cluster_lock_ms)
      me = self()
      ref = make_ref()
      holder = spawn(fn -> hold(me, ref, System.monotonic_time(:millisecond) + timeout_ms) end)

      receive do
        {^ref, :locked} -> {:ok, holder}
        {^ref, :timeout} -> {:error, :lock_timeout}
      after
        timeout_ms + 10_000 ->
          Process.exit(holder, :kill)
          {:error, :lock_timeout}
      end
    else
      {:ok, nil}
    end
  end

  @doc "Frees a lock taken by `lock/1`."
  def release(nil), do: :ok
  def release(holder), do: (send(holder, :release); :ok)

  defp hold(caller, ref, deadline) do
    id = {:molt_promotion, self()}

    if acquire(id, deadline) do
      send(caller, {ref, :locked})
      lease = Molt.Config.get(:cluster_adopt_ms) + 120_000

      receive do
        :release -> :ok
      after
        lease -> :ok
      end

      :global.del_lock(id, lock_nodes())
    else
      send(caller, {ref, :timeout})
    end
  end

  defp acquire(id, deadline) do
    cond do
      :global.set_lock(id, lock_nodes(), 0) -> true
      System.monotonic_time(:millisecond) >= deadline -> false
      true -> (Process.sleep(100 + :rand.uniform(200)); acquire(id, deadline))
    end
  end

  defp lock_nodes, do: [node() | for(peer <- Cluster.connected(), do: Cluster.node_for(peer))]

  # -- comparing commits --------------------------------------------------------------

  defp root, do: Molt.Config.get(:root)

  defp git(args), do: Molt.Sh.git(root(), args)
  defp has?(commit), do: match?({:ok, _}, git(["cat-file", "-e", commit <> "^{commit}"]))
  defp ancestor?(old, new), do: match?({:ok, _}, git(["merge-base", "--is-ancestor", old, new]))

  @doc """
  Called by name on a peer: how its commit relates to `theirs`. Returns `{:ok, my_commit, relation}` where relation is
  `:same`, `:you_are_behind` (the caller's commit is an ancestor of this node's: this node is ahead), `:you_are_ahead` (this node's commit is an ancestor of the caller's), `:diverged`, or `:unknown` (this node lacks `theirs`,
  so it cannot be ahead of it).
  """
  def relation(theirs) when is_binary(theirs) do
    mine = Cluster.commit()

    relation =
      cond do
        not is_binary(mine) -> :unknown
        mine == theirs -> :same
        not has?(theirs) -> :unknown
        ancestor?(theirs, mine) -> :you_are_behind
        ancestor?(mine, theirs) -> :you_are_ahead
        true -> :diverged
      end

    {:ok, mine, relation}
  end

  @doc """
  How this node's commit relates to a peer's, from here: `:same`, `:they_ahead`, `{:i_am_ahead, their_commit}`,
  `{:diverged, their_commit}`, or `{:error, reason}` when the peer cannot say.
  """
  def plan(peer) do
    mine = Cluster.commit()

    with true <- is_binary(mine) or {:error, :no_commit},
         {:ok, {:ok, theirs, relation}} <- Cluster.call(Cluster.node_for(peer), __MODULE__, :relation, [mine]) do
      case relation do
        :same -> :same
        :you_are_ahead -> {:i_am_ahead, theirs}
        :you_are_behind -> :they_ahead
        :diverged -> {:diverged, theirs}
        :unknown -> if has?(theirs) and ancestor?(theirs, mine), do: {:i_am_ahead, theirs}, else: {:diverged, theirs}
      end
    else
      {:ok, other} -> {:error, {:unexpected, other}}
      {:error, reason} -> {:error, reason}
    end
  end

  # -- carrying a commit ---------------------------------------------------------------

  @doc """
  Offers this node's HEAD to one peer if this node is ahead of it. Returns `{:ok, :took}`, `{:ok, :already}`
  (same, or the peer is ahead), `{:error, :diverged}`, or `{:error, reason}`: `:unreachable`, `:timeout`, `:older_code`, or the
  peer's refusal, `{tag, output}`.
  """
  def push(peer) do
    case plan(peer) do
      :same -> {:ok, :already}
      :they_ahead -> {:ok, :already}
      {:diverged, theirs} -> (record_divergence(peer, theirs); {:error, :diverged})
      {:i_am_ahead, theirs} -> send_bundle(peer, theirs)
      {:error, reason} -> {:error, reason}
    end
  end

  defp send_bundle(peer, theirs) do
    file = Path.join(Molt.Config.get(:data_dir), "bundle-#{Molt.Event.new_id()}")

    try do
      with {:ok, tip} <- git(["rev-parse", "HEAD"]),
           {:ok, _} <- git(["update-ref", "refs/molt/offer", tip]),
           {:ok, _} <- git(["bundle", "create", "-q", file, "refs/molt/offer", "^" <> theirs]),
           {:ok, binary} <- File.read(file) do
        message = %{"commit" => tip, "bundle" => binary}

        case Cluster.call(Cluster.node_for(peer), __MODULE__, :receive_commit, [message], Molt.Config.get(:cluster_adopt_ms)) do
          {:ok, result} -> result
          {:error, reason} -> {:error, reason}
        end
      else
        {:error, reason} -> {:error, {:bundle_failed, inspect(reason)}}
      end
    after
      File.rm(file)
    end
  end

  @doc """
  Called by name on the receiving node: takes the commit in the bundle through `Molt.Promoter.adopt/2`, which checks it
  on this machine as a promotion is checked, and loads it. Returns `{:ok, :took}`, `{:ok, :already}` or `{:error, reason}`.
  """
  def receive_commit(%{"commit" => commit, "bundle" => binary}) when is_binary(commit) and is_binary(binary) do
    from = node(Process.group_leader())

    if from == node() or from in Node.list() do
      file = Path.join(Molt.Config.get(:data_dir), "incoming-#{Molt.Event.new_id()}.bundle")
      File.write!(file, binary)

      try do
        Molt.Promoter.adopt(commit, file)
      after
        File.rm(file)
      end
    else
      {:error, :unknown_sender}
    end
  end

  def receive_commit(_), do: {:error, :bad_message}

  @doc """
  Offers the commit a promotion just made to every peer, in parallel, and writes one `peer_promotion` event per peer to
  `log` (the promoting log). Frees the promotion lock `holder` when all have answered. Runs in a task: the promotion does not wait for it.
  """
  def offer(tip, log, holder) do
    Task.Supervisor.start_child(Molt.Tasks, fn ->
      try do
        peers = Cluster.peers()
        connected = Cluster.connected()

        peers
        |> Task.async_stream(
          fn peer ->
            if peer in connected, do: {peer, push(peer)}, else: {peer, {:error, :not_connected}}
          end,
          timeout: Molt.Config.get(:cluster_adopt_ms) + 30_000,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.zip(peers)
        |> Enum.each(fn
          {{:ok, {peer, result}}, _} -> note(log, peer, tip, result, "promotion")
          {_, peer} -> note(log, peer, tip, {:error, :timeout}, "promotion")
        end)
      after
        release(holder)
      end
    end)
  end

  @doc """
  Compares this node's commit with a peer's and, if this node is strictly ahead, offers the newer commits (under the
  cluster lock). If the histories have diverged nothing changes and both nodes record it.
  """
  def catch_up(peer) do
    case plan(peer) do
      {:i_am_ahead, _} ->
        case lock() do
          {:ok, holder} ->
            try do
              # Look again under the lock: a promotion may have moved things.
              with {:i_am_ahead, _} <- plan(peer), do: note("console", peer, Cluster.commit(), push(peer), "catch-up")
            after
              release(holder)
            end

          {:error, :lock_timeout} ->
            :lock_timeout
        end

      {:diverged, theirs} ->
        record_divergence(peer, theirs)

      other ->
        other
    end
  end

  # -- what is written down ------------------------------------------------------------

  @doc "The words for a peer's outcome. `kind` is \"promotion\" or \"catch-up\"."
  def describe(peer, commit, result, kind) do
    short = if is_binary(commit), do: String.slice(commit, 0, 12), else: "?"

    case result do
      {:ok, :took} -> {"took", "peer #{peer} took #{kind} commit #{short}: checked it, loaded it, and runs it now"}
      {:ok, :already} -> {"already", "peer #{peer} already has commit #{short} (or is ahead of it)"}
      {:error, :not_connected} -> {"not_connected", "peer #{peer} is not connected; it takes commit #{short} when it connects"}
      {:error, :unreachable} -> {"not_connected", "peer #{peer} could not be reached; it takes commit #{short} when it connects"}
      {:error, :timeout} -> {"timeout", "peer #{peer} did not answer in time about commit #{short}; it stays as it was"}
      {:error, :older_code} -> {"older_code", "peer #{peer} runs older code that cannot take commit #{short}; it stays as it was"}
      {:error, :diverged} -> {"diverged", "peer #{peer} refused commit #{short}: diverged (its commits are not an ancestor of this one); nothing changed there"}
      {:error, reason} -> {"refused", "peer #{peer} refused commit #{short} and stays on its old code: " <> inspect(reason, limit: 30, printable_limit: 1_500)}
    end
  end

  defp note(log, peer, commit, result, kind) do
    {outcome, text} = describe(peer, commit, result, kind)
    body = %{"peer" => peer, "commit" => commit, "outcome" => outcome, "kind" => kind, "text" => text}
    Molt.Log.append(Molt.Event.new(log, "promoter", "peer_promotion", body))
  end

  @doc """
  Writes down that this node and a peer have commits the other lacks: an `event` in the console log, source `promoter`
  (trusted, as the promoter's other notes are). Its id comes from the two commits, in sorted order, so that both nodes
  write the same id and each writes it once.
  """
  def record_divergence(peer, theirs) do
    mine = Cluster.commit()
    [a, b] = Enum.sort([mine, theirs])
    text = "The nodes #{Cluster.self_name()} (commit #{mine}) and #{peer} (commit #{theirs}) have diverged: each has commits the other lacks. Neither changed anything; the owner has to reconcile them."
    body = %{"kind" => "cluster_diverged", "text" => text, "commits" => %{Cluster.self_name() => mine, peer => theirs}}
    Molt.Router.deliver(%{"log" => "console", "source" => "promoter", "type" => "event", "body" => body, "id" => "diverged-#{String.slice(a, 0, 12)}-#{String.slice(b, 0, 12)}"})
  end
end
