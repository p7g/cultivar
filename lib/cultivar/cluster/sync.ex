defmodule Cultivar.Cluster.Sync do
  @moduledoc """
  Keeps the cluster on one line of commits: a cluster-wide promotion lock, offering a new commit to the peers, and catching up.

  After a node's promotion succeeds locally (`offer/3`), the commit is offered to every peer: a `git bundle` made here,
  carried over distribution as a binary and fetched there, where `Cultivar.Promoter.adopt/2` checks it (descendant of what
  that node runs, kernel untouched, frozen smoke test, unit tests, in fresh VMs), fast-forwards, loads, runs the health
  check and tags `last-good`. A peer that cannot take it stays on its old code and says why; the promoting log gets one
  `peer_promotion` event per peer (it does not start a turn). Nodes never force each other back.

  When a peer connects (and every `:cluster_sync_ms`), `catch_up/1` compares commits. The node that is strictly ahead
  offers its newer commits. If each has commits the other lacks, nothing changes and both record a `cluster_diverged`
  `event` (source `promoter`) in the `notices` log (no turn), with the same id on both so that it is written once.

  What is not offered again by itself (the periodic comparison; an explicit `push/1` always offers): a commit that a peer
  has refused for a reason that will not change by itself (`permanent?/1`: tests or smoke test failed, kernel touched,
  failed after loading, diverged) is not offered to that peer again, and the state is derived from the `peer_promotion`
  notes in the logs (`refusal_recorded?/3`), so it survives restarts. A new commit is a new offer. Outcomes that can change
  by themselves are retried with a growing pause (`Cultivar.Cluster.backoff_ms/2`). A catch-up note is written only when the
  outcome for that peer and commit differs from the last one recorded.

  Everything called on another node is called by name through `Cultivar.Cluster.call/5`, so a peer on older code, which lacks
  the function, is an ordinary outcome (`:older_code`).
  """

  alias Cultivar.Cluster

  # -- the promotion lock --------------------------------------------------------

  @doc """
  Takes the cluster-wide promotion lock, waiting up to `:cluster_lock_ms`. Returns `{:ok, holder}` (`holder` is nil when
  this node is not in a cluster) or `{:error, :lock_timeout}`. The lock belongs to a small process that sets an Erlang
  `:global` lock on this node and its connected peers.

  The lock has an owner, the calling process unless `owner` is given, and lasts as long as the owner does: it is freed
  by `release/1`, when the owner ends (an eval that is cancelled or times out), or when its lease runs out. `transfer/2`
  hands it to another process, as the promoter does when it takes over a promotion and again when the peers are offered
  the commit.
  """
  def lock(timeout_ms \\ nil, owner \\ self()) do
    if Cluster.cluster?() do
      timeout_ms = timeout_ms || Cultivar.Config.get(:cluster_lock_ms)
      me = self()
      ref = make_ref()
      holder = spawn(fn -> hold(me, owner, ref, System.monotonic_time(:millisecond) + timeout_ms) end)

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

  @doc "Frees a lock taken by `lock/2`."
  def release(nil), do: :ok
  def release(holder), do: (send(holder, :release); :ok)

  @doc """
  Makes `pid` the owner of the lock `holder`, so that the lock lasts as long as `pid` does. Returns `:ok`, or
  `{:error, :lock_lost}` if the lock was already freed (its owner ended, or its lease ran out).
  """
  def transfer(nil, _pid), do: :ok

  def transfer(holder, pid) do
    watch = Process.monitor(holder)
    tag = make_ref()
    send(holder, {:transfer, self(), tag, pid})

    receive do
      {^tag, :ok} ->
        Process.demonitor(watch, [:flush])
        :ok

      {:DOWN, ^watch, _, _, _} ->
        {:error, :lock_lost}
    end
  end

  defp hold(caller, owner, ref, deadline) do
    id = {:cultivar_promotion, self()}
    watch = Process.monitor(owner)

    if acquire(id, deadline, watch) do
      send(caller, {ref, :locked})
      held(watch, System.monotonic_time(:millisecond) + Cultivar.Config.get(:cluster_adopt_ms) + 120_000)
      :global.del_lock(id, lock_nodes())
    else
      send(caller, {ref, :timeout})
    end
  end

  # Until it is released, its owner ends, or the lease runs out.
  defp held(watch, until) do
    receive do
      :release ->
        :ok

      {:DOWN, ^watch, _, _, _} ->
        :ok

      {:transfer, from, tag, pid} ->
        Process.demonitor(watch, [:flush])
        watch = Process.monitor(pid)
        send(from, {tag, :ok})
        held(watch, until)
    after
      max(until - System.monotonic_time(:millisecond), 0) -> :ok
    end
  end

  # Gives up when the deadline passes, or when the owner ends while it waits.
  defp acquire(id, deadline, watch) do
    receive do
      {:DOWN, ^watch, _, _, _} -> false
    after
      0 ->
        cond do
          :global.set_lock(id, lock_nodes(), 0) -> true
          System.monotonic_time(:millisecond) >= deadline -> false
          true -> (Process.sleep(100 + :rand.uniform(200)); acquire(id, deadline, watch))
        end
    end
  end

  defp lock_nodes, do: [node() | for(peer <- Cluster.connected(), do: Cluster.node_for(peer))]

  # -- comparing commits --------------------------------------------------------------

  defp root, do: Cultivar.Config.get(:root)

  defp git(args), do: Cultivar.Sh.git(root(), args)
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

  # Like `push/1`, but also returns the commit the peer ran (nil if not known) for the note.
  defp push_noting(peer) do
    case plan(peer) do
      {:i_am_ahead, theirs} -> {send_bundle(peer, theirs), theirs}
      {:diverged, theirs} -> (record_divergence(peer, theirs); {{:error, :diverged}, theirs})
      other -> {push_result(other), nil}
    end
  end

  defp push_result(:same), do: {:ok, :already}
  defp push_result(:they_ahead), do: {:ok, :already}
  defp push_result({:error, reason}), do: {:error, reason}

  defp send_bundle(peer, theirs) do
    file = Path.join(Cultivar.Config.get(:data_dir), "bundle-#{Cultivar.Event.new_id()}")

    try do
      with {:ok, tip} <- git(["rev-parse", "HEAD"]),
           {:ok, _} <- git(["update-ref", "refs/cultivar/offer", tip]),
           {:ok, _} <- git(["bundle", "create", "-q", file, "refs/cultivar/offer", "^" <> theirs]),
           {:ok, binary} <- File.read(file) do
        message = %{"commit" => tip, "bundle" => binary}

        case Cluster.call(Cluster.node_for(peer), __MODULE__, :receive_commit, [message], Cultivar.Config.get(:cluster_adopt_ms)) do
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
  Called by name on the receiving node: takes the commit in the bundle through `Cultivar.Promoter.adopt/2`, which checks it
  on this machine as a promotion is checked, and loads it. Returns `{:ok, :took}`, `{:ok, :already}` or `{:error, reason}`.
  """
  def receive_commit(%{"commit" => commit, "bundle" => binary}) when is_binary(commit) and is_binary(binary) do
    from = node(Process.group_leader())

    if from == node() or from in Node.list() do
      file = Path.join(Cultivar.Config.get(:data_dir), "incoming-#{Cultivar.Event.new_id()}.bundle")
      File.write!(file, binary)

      try do
        Cultivar.Promoter.adopt(commit, file)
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
  `log` (the promoting log). The task takes over the promotion lock `holder` and frees it when all have answered. The
  promotion does not wait for it.
  """
  def offer(tip, log, holder) do
    started = Task.Supervisor.start_child(Cultivar.Tasks, fn ->
      try do
        peers = Cluster.peers()
        connected = Cluster.connected()

        peers
        |> Task.async_stream(
          fn peer ->
            if peer in connected, do: {peer, push_noting(peer)}, else: {peer, {{:error, :not_connected}, nil}}
          end,
          timeout: Cultivar.Config.get(:cluster_adopt_ms) + 30_000,
          on_timeout: :kill_task,
          ordered: true
        )
        |> Enum.zip(peers)
        |> Enum.each(fn
          {{:ok, {peer, {result, theirs}}}, _} -> note(log, peer, tip, theirs, result, "promotion")
          {_, peer} -> note(log, peer, tip, nil, {:error, :timeout}, "promotion")
        end)
      after
        release(holder)
      end
    end)

    # The task owns the lock from here, so it lasts until the peers have answered, whatever happens to the caller.
    case started do
      {:ok, pid} -> transfer(holder, pid)
      _ -> release(holder)
    end

    started
  end

  @doc """
  Compares this node's commit with a peer's and, if this node is strictly ahead, offers the newer commits (under the
  cluster lock). If the histories have diverged nothing changes and both nodes record it.

  Returns `:same`, `:they_ahead`, `{:error, reason}` (the comparison could not be made), `:lock_timeout`, `:diverged`,
  `{:offered, commit, result}` (the peer was asked; `result` is as for `push/1`), or `:refused_before` / `:backing_off`
  when the offer was left out (see the module doc). `opts[:backoff]` is `{commit, not_before_ms}` (monotonic time): the
  pause `Cultivar.Cluster` keeps after a failure that can change by itself.

  A tick costs: between equal nodes one `git rev-parse` and one call to the peer (which runs `rev-parse`); between diverged
  nodes that plus two `merge-base` runs there and the (deduplicated) note; against a peer that refused this commit, that
  plus reading the logs once. Only an offer runs a bundle, the peer's smoke test and unit tests, and it is not repeated.
  """
  def catch_up(peer, opts \\ []) do
    case plan(peer) do
      {:i_am_ahead, theirs} ->
        mine = Cluster.commit()

        case gate(peer, mine, theirs, opts[:backoff]) do
          :offer -> offer_locked(peer)
          skipped -> skipped
        end

      {:diverged, theirs} ->
        record_divergence(peer, theirs)
        :diverged

      other ->
        other
    end
  end

  defp offer_locked(peer) do
    case lock() do
      {:ok, holder} ->
        try do
          # Look again under the lock: a promotion may have moved things.
          case plan(peer) do
            {:i_am_ahead, theirs} ->
              commit = Cluster.commit()
              result = send_bundle(peer, theirs)
              note_if_new(Cultivar.Notices.log(), peer, commit, theirs, result, "catch-up")
              {:offered, commit, result}

            other ->
              other
          end
        after
          release(holder)
        end

      {:error, :lock_timeout} ->
        :lock_timeout
    end
  end

  defp gate(peer, mine, theirs, backoff) do
    cond do
      match?({^mine, _}, backoff) and System.monotonic_time(:millisecond) < elem(backoff, 1) -> :backing_off
      refusal_recorded?(peer, mine, theirs) -> :refused_before
      true -> :offer
    end
  end

  # -- what was recorded about offers --------------------------------------------------

  # Reasons (the tag of `{tag, output}`) of a refusal that can change by itself: a failed bundle, a crash, a sender not yet known.
  @transient_reasons ~w(bundle_failed promoter_crashed crashed unknown_sender bad_message no_commit unexpected)

  @doc """
  True if a `peer_promotion` note body records a refusal that will not change by itself, so the same commit is not
  offered again by itself: the peer's checks failed (`tests_failed`, `smoke_test_failed`), the kernel was touched, the
  commit failed after loading, or the histories diverged. Not connected, a timeout, older code and the transient reasons
  in `@transient_reasons` can change by themselves and are retried. A refusal without a recorded reason counts as permanent.
  """
  def permanent?(%{"outcome" => "diverged"}), do: true
  def permanent?(%{"outcome" => "refused"} = body), do: body["reason"] not in @transient_reasons
  def permanent?(_), do: false

  @doc "True if a push result is a refusal that will not change by itself (see `permanent?/1`)."
  def permanent_result?(result) do
    permanent?(%{"outcome" => outcome_of(result), "reason" => reason_of(result)})
  end

  @doc """
  True if the logs record that `peer` refused `commit` for a reason that will not change by itself, and the peer still
  runs the commit it ran then (`theirs`; notes from before that was recorded match any). The latest note for the peer and
  commit decides. Reads every log on this node: the note may be in the log of the conversation that promoted.
  """
  def refusal_recorded?(peer, commit, theirs) do
    case last_note(peer, commit) do
      nil -> false
      body -> permanent?(body) and body["peer_commit"] in [nil, theirs]
    end
  end

  defp last_note(peer, commit) do
    notes =
      for log <- Cultivar.Log.logs(),
          %{"type" => "peer_promotion", "body" => %{"peer" => ^peer, "commit" => ^commit} = body, "ts" => ts} <- Cultivar.Log.read(log) do
        {ts, body}
      end

    case Enum.max_by(notes, &elem(&1, 0), fn -> nil end) do
      nil -> nil
      {_, body} -> body
    end
  end

  defp note_if_new(log, peer, commit, theirs, result, kind) do
    outcome = outcome_of(result)
    last = last_note(peer, commit)

    unless last && last["outcome"] == outcome && last["reason"] == reason_of(result) && last["peer_commit"] == theirs,
      do: note(log, peer, commit, theirs, result, kind)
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
      {:error, reason} -> {"refused", "peer #{peer} refused commit #{short} and stays on its old code: " <> inspect(reason, limit: 30, printable_limit: 1_500) <> retry_hint(peer, reason)}
    end
  end

  # The outcome word of a result, as in the first element of `describe/4` (which has the words that go with it).
  defp outcome_of({:ok, :took}), do: "took"
  defp outcome_of({:ok, :already}), do: "already"
  defp outcome_of({:error, tag}) when tag in [:not_connected, :unreachable], do: "not_connected"
  defp outcome_of({:error, tag}) when tag in [:timeout, :older_code, :diverged], do: Atom.to_string(tag)
  defp outcome_of({:error, _}), do: "refused"

  defp retry_hint(peer, reason) do
    if permanent_result?({:error, reason}), do: "\n(Not offered again by itself; Cultivar.Cluster.Sync.push(#{inspect(peer)}) offers it again.)", else: ""
  end

  # `reason` is the tag of a refusal, `peer_commit` the commit the peer ran: what `refusal_recorded?/3` derives its state from.
  defp reason_of({:error, {tag, _}}) when is_atom(tag), do: Atom.to_string(tag)
  defp reason_of({:error, tag}) when is_atom(tag) and tag not in [:not_connected, :unreachable, :timeout, :older_code, :diverged], do: Atom.to_string(tag)
  defp reason_of(_), do: nil

  defp note(log, peer, commit, theirs, result, kind) do
    {outcome, text} = describe(peer, commit, result, kind)

    body =
      %{"peer" => peer, "commit" => commit, "outcome" => outcome, "kind" => kind, "text" => text, "reason" => reason_of(result), "peer_commit" => theirs}
      |> Map.reject(fn {_, v} -> is_nil(v) end)

    Cultivar.Log.append(Cultivar.Event.new(log, "promoter", "peer_promotion", body))
  end

  @doc """
  Writes down that this node and a peer have commits the other lacks: an `event` in the `notices` log (see `Cultivar.Notices`:
  it starts no turn), source `promoter`. Its id comes from the two commits, in sorted order, so that both nodes
  write the same id and each writes it once.
  """
  def record_divergence(peer, theirs) do
    mine = Cluster.commit()
    [a, b] = Enum.sort([mine, theirs])
    text = "The nodes #{Cluster.self_name()} (commit #{mine}) and #{peer} (commit #{theirs}) have diverged: each has commits the other lacks. Neither changed anything; the owner has to reconcile them."
    commits = %{Cluster.self_name() => mine, peer => theirs}
    Cultivar.Notices.add("cluster_diverged", text, %{"commits" => commits}, id: "diverged-#{String.slice(a, 0, 12)}-#{String.slice(b, 0, 12)}")
  end
end
