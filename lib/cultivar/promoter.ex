defmodule Cultivar.Promoter do
  @moduledoc """
  The only path by which the system's source changes.

      {:ok, w} = Cultivar.Promoter.checkout()      # a private copy of the source
      # ... edit files under w.path ...
      Cultivar.Promoter.test(w.path)               # run the tests in a fresh VM
      Cultivar.Promoter.promote(w.path, "summary") # check it, then switch to it

  Preparing a change takes no lock, so loops never wait on each other while a
  model thinks. Promotion itself runs in this one process, one at a time.

  A change is refused, with nothing loaded, if it is not based on the current
  HEAD, if it touches the kernel, if it fails the frozen smoke test or the test
  suite, or if the canary fails: a fresh VM on the new code that makes the
  promoting conversation's next model call (see `Cultivar.Canary`).

  From inside a turn, `promote/2` behaves like `exec`. On failure it returns
  `{:error, reason}` and the eval carries on. On success it does not return:
  the eval ends there, and the turn continues on the new code, from the reply
  the canary obtained. Outside a turn it returns `{:ok, commit}`.
  """
  use GenServer

  # Paths only the owner changes, by hand. See kernel/INVARIANTS.md.
  # .github/ is here because a workflow runs on GitHub with the repository's own token once the owner pushes.
  @kernel ["kernel/", "mix.exs", "mix.lock", "deps/", ".github/"]

  # What a promotion runs of the unit suite. Tests tagged `:kernel` (the kernel gateway's own, which a promotion
  # cannot change) are left out; the owner's plain `mix test` runs them.
  @unit_tests ["test", "--exclude", "kernel"]

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Creates a worktree on a new branch from HEAD. Returns `{:ok, %{path: _, branch: _, base: _}}`."
  def checkout do
    root = Cultivar.Config.get(:root)
    branch = "change-" <> Cultivar.Event.new_id()
    path = Path.join([Cultivar.Config.get(:data_dir), "worktrees", branch])

    with {:ok, base} <- Cultivar.Sh.git(root, ["rev-parse", "HEAD"]),
         {:ok, _} <- Cultivar.Sh.git(root, ["worktree", "add", "-q", "-b", branch, path, base]) do
      {:ok, %{path: path, branch: branch, base: base}}
    end
  end

  @doc "Runs the test suite of the worktree at `path` in a fresh VM. Returns `{:ok, output}` or `{:error, output}`."
  def test(path) do
    case mix(Path.expand(path), @unit_tests) do
      {output, 0} -> {:ok, output}
      {:timeout, _} -> {:error, "the tests timed out"}
      {output, _} -> {:error, output}
    end
  end

  @doc """
  Promotes the worktree at `path`: commits it, checks it, loads it into this
  node and moves the main checkout to it. Returns `{:ok, commit}` or
  `{:error, reason}`. On failure the worktree is kept so it can be fixed.
  """
  def promote(path, summary) when is_binary(path) and is_binary(summary) do
    # Set by `Cultivar.Eval` when this is running inside a turn's eval.
    turn = Process.get(:cultivar_turn)

    # In a cluster, one promotion at a time across the nodes: the lock is taken here, before the promoter process is
    # asked, so that a node waiting for the lock can still take a commit offered by a peer (`adopt/2`).
    case Cultivar.Cluster.Sync.lock() do
      {:error, :lock_timeout} ->
        {:error, {:cluster_lock, "another node's promotion held the cluster lock for #{div(Cultivar.Config.get(:cluster_lock_ms), 1000)}s. Nothing changed; try again later."}}

      {:ok, holder} ->
        # The promoter process takes the lock over (see handle_call/3) and passes it on to the offer, so that a
        # caller that ends half-way (an eval cancelled or out of time) neither leaves the lock held nor loses the offer.
        case GenServer.call(__MODULE__, {:promote, Path.expand(path), summary, turn, holder}, :infinity) do
          {:exec, commit} -> exit({:cultivar_exec, commit})
          result -> result
        end
    end
  end

  # The promotion is done. The peers are offered the commit in the background, under the same lock.
  defp offer(commit, turn, holder) do
    Cultivar.Cluster.Sync.offer(commit, (turn && turn.log) || Cultivar.Notices.log(), holder)
  catch
    _, _ -> Cultivar.Cluster.Sync.release(holder)
  end

  @doc """
  Takes a commit another node has promoted, carried in a git bundle file (see `Cultivar.Cluster.Sync`). It is checked here as a
  promotion is: a descendant of what this node runs, the kernel untouched, the frozen smoke test and the unit tests in a
  fresh VM. Then it is fast-forwarded to, loaded and health-checked (rolled back if that fails), and tagged `last-good`.
  Returns `{:ok, :took}`, `{:ok, :already}` (this node has it or is ahead) or `{:error, reason}`; on an error the old code
  keeps running. Runs one at a time with this node's own promotions. There is no canary: it needs a conversation.
  """
  def adopt(commit, bundle_file) when is_binary(commit) and is_binary(bundle_file) do
    GenServer.call(__MODULE__, {:adopt, commit, bundle_file}, :infinity)
  end

  @window_s 30 * 60

  @doc """
  Called when a turn ends in an error. If that happens soon after a promotion
  made from another conversation, that conversation is told, once per failing
  conversation and commit, so whoever made the change can fix or revert it.
  A `turn_failed` notice (see `Cultivar.Notices`) is written for the owner as well, whether or not a conversation made the
  change: a promotion adopted from a peer, or made outside a conversation, has no one to tell otherwise.
  """
  def report_failure(log, reason) do
    with {:ok, text} <- File.read(last_promotion()),
         {:ok, %{"log" => owner, "commit" => commit, "at" => at, "reported" => reported} = promotion} <- JSON.decode(text),
         true <- owner != log,
         minutes = div(System.os_time(:second) - at, 60),
         true <- minutes * 60 < @window_s and log not in reported do
      File.write!(last_promotion(), JSON.encode!(%{promotion | "reported" => [log | reported]}))

      # The conversation that promoted is told, so that it can fix or revert its change (a model turn, as intended).
      if is_binary(owner) do
        Cultivar.Router.deliver(%{
          "log" => owner,
          "source" => "promoter",
          "type" => "message",
          "body" => %{
            "text" =>
              "A turn in another conversation (#{log}) failed #{minutes} min after your promotion #{String.slice(commit, 0, 12)} " <>
                "(#{promotion["summary"]}). The error was: #{reason}\nIf your change caused it, fix it or revert it."
          }
        })
      end

      # And the owner gets a note that belongs to no conversation (no model turn). When the promotion was not made
      # from a turn, this is the only report.
      by = if is_binary(owner), do: "made from conversation #{owner}", else: "made outside a conversation"

      Cultivar.Notices.add(
        "turn_failed",
        "A turn in conversation #{log} failed #{minutes} min after the promotion #{String.slice(commit, 0, 12)} (#{promotion["summary"]}, #{by}). The error was: #{reason}",
        %{"log" => log, "commit" => commit},
        id: "turn-failed-#{commit}-#{log}"
      )
    end

    :ok
  catch
    _, _ -> :ok
  end

  defp last_promotion, do: Path.join(Cultivar.Config.get(:data_dir), "last_promotion.json")

  @doc "Removes a worktree and its branch."
  def discard(path) do
    root = Cultivar.Config.get(:root)
    path = Path.expand(path)
    Cultivar.Sh.git(root, ["worktree", "remove", "--force", path])
    Cultivar.Sh.git(root, ["branch", "-D", Path.basename(path)])
    :ok
  end

  @impl true
  def init(_), do: {:ok, nil}

  @impl true
  def handle_call({:promote, path, summary, turn}, from, state), do: handle_call({:promote, path, summary, turn, nil}, from, state)

  def handle_call({:promote, path, summary, turn, holder}, _from, state) do
    result =
      case Cultivar.Cluster.Sync.transfer(holder, self()) do
        :ok ->
          try do
            run(path, summary, turn)
          catch
            kind, reason -> {:error, {:promoter_crashed, Exception.format(kind, reason, __STACKTRACE__)}}
          end

        {:error, :lock_lost} ->
          {:error, {:cluster_lock, "the cluster lock was freed before the promotion began (the caller ended). Nothing changed; try again."}}
      end

    case result do
      {tag, commit} when tag in [:exec, :ok] -> offer(commit, turn, holder)
      _ -> Cultivar.Cluster.Sync.release(holder)
    end

    {:reply, result, state}
  end

  def handle_call({:adopt, commit, file}, _from, state) do
    result =
      try do
        adopt_run(commit, file)
      catch
        kind, reason -> {:error, {:promoter_crashed, Exception.format(kind, reason, __STACKTRACE__)}}
      end

    {:reply, result, state}
  end

  defp adopt_run(commit, file) do
    root = Cultivar.Config.get(:root)
    path = Path.join([Cultivar.Config.get(:data_dir), "worktrees", "adopt-" <> Cultivar.Event.new_id()])

    try do
      with {:ok, head} <- Cultivar.Sh.git(root, ["rev-parse", "HEAD"]),
           {:ok, _} <- Cultivar.Sh.git(root, ["bundle", "verify", file]),
           {:ok, _} <- Cultivar.Sh.git(root, ["fetch", "-q", file, "+refs/cultivar/offer:refs/cultivar/incoming"]),
           {:ok, tip} <- Cultivar.Sh.git(root, ["rev-parse", "refs/cultivar/incoming"]),
           :ok <- if(tip == commit, do: :ok, else: {:error, "the bundle holds #{tip}, not #{commit}"}) do
        cond do
          tip == head or match?({:ok, _}, Cultivar.Sh.git(root, ["merge-base", "--is-ancestor", tip, head])) ->
            {:ok, :already}

          match?({:error, _}, Cultivar.Sh.git(root, ["merge-base", "--is-ancestor", head, tip])) ->
            {:error, :diverged}

          true ->
            adopt_check_and_load(root, path, head, tip)
        end
      else
        {:error, reason} -> {:error, {:bundle_failed, reason}}
      end
    after
      Cultivar.Sh.git(root, ["worktree", "remove", "--force", path])
      File.rm_rf(path)
    end
  end

  defp adopt_check_and_load(root, path, head, tip) do
    with :ok <- kernel_untouched(root, head, tip),
         {:ok, _} <- worktree_at(root, path, tip),
         :ok <- adopt_checks(root, path),
         :ok <- fast_forward(root, tip),
         :ok <- load(root, head) do
      Cultivar.Sh.git(root, ["tag", "-f", "last-good", tip])
      {:ok, summary} = Cultivar.Sh.git(root, ["log", "-1", "--format=%s", tip])
      File.write(last_promotion(), JSON.encode!(%{"commit" => tip, "summary" => summary, "log" => nil, "at" => System.os_time(:second), "reported" => [], "timings_ms" => %{}, "from_peer" => true}))
      announce(tip, summary, changed_files(root, head, tip))
      {:ok, :took}
    end
  end

  # A detached worktree of the commit. It is built from nothing, exactly as the promoting node builds a change:
  # no compiled code is copied in, so a stale build cannot hide a broken commit.
  defp worktree_at(root, path, tip), do: Cultivar.Sh.git(root, ["worktree", "add", "-q", "--detach", path, tip])

  # The checks a peer makes of a commit it is offered: the smoke test and the unit tests, in fresh VMs.
  # Only tests change this, through the `:adopt_checks` setting: `:skip` passes without running them, `{:fail, reason}`
  # refuses with `reason` (say `{:tests_failed, "..."}`). Anything else (the default is `:real`) runs them.
  defp adopt_checks(root, path) do
    case Cultivar.Config.get(:adopt_checks) do
      :skip ->
        :ok

      {:fail, reason} ->
        {:error, reason}

      _real ->
        with :ok <- passes(path, :smoke_test_failed, ["run", "--no-start", Path.join(root, "kernel/smoke_test.exs")]),
             do: passes(path, :tests_failed, @unit_tests)
    end
  end

  defp run(path, summary, turn) do
    root = Cultivar.Config.get(:root)

    Process.put(:promote_timings, [])
    started = System.monotonic_time(:millisecond)

    with :ok <- phase(:commit, fn -> commit(path, summary) end),
         {:ok, head} <- Cultivar.Sh.git(root, ["rev-parse", "HEAD"]),
         {:ok, tip} <- Cultivar.Sh.git(path, ["rev-parse", "HEAD"]),
         :ok <- changed(head, tip),
         :ok <- based_on(root, head, tip),
         :ok <- kernel_untouched(root, head, tip),
         :ok <- phase(:smoke, fn -> passes(path, :smoke_test_failed, ["run", "--no-start", Path.join(root, "kernel/smoke_test.exs")]) end),
         :ok <- phase(:tests, fn -> passes(path, :tests_failed, @unit_tests) end),
         {:ok, canary} <- phase(:canary, fn -> canary(path, turn, tip) end),
         # Everything above ran in fresh VMs. Only now does the live node change.
         :ok <- phase(:load, fn -> with(:ok <- fast_forward(root, tip), do: load(root, head)) end) do
      Cultivar.Sh.git(root, ["tag", "-f", "last-good", tip])
      File.write(last_promotion(), JSON.encode!(%{"commit" => tip, "summary" => summary, "log" => turn && turn.log, "at" => System.os_time(:second), "reported" => [], "timings_ms" => timings(started)}))
      # The note goes to every log first, so that nothing can slip in between
      # the canary's reply and the end of this promotion.
      announce(tip, summary, changed_files(root, head, tip))
      if canary, do: hand_over(turn, canary)
      discard(path)
      if turn, do: {:exec, tip}, else: {:ok, tip}
    end
  end

  # Times one phase of a promotion, in milliseconds, into the process dictionary (the promoter is one process, and runs one at a time).
  defp phase(name, fun) do
    {us, result} = :timer.tc(fun)
    Process.put(:promote_timings, [{Atom.to_string(name), div(us, 1000)} | Process.get(:promote_timings, [])])
    result
  end

  # The phases of the promotion that has just succeeded, with the total. Kept in last_promotion.json as "timings_ms".
  defp timings(started), do: Map.new([{"total", System.monotonic_time(:millisecond) - started} | Process.get(:promote_timings, [])])

  # Outside a turn there is no conversation to carry on, so there is nothing for a canary to do.
  defp canary(_path, nil, _tip), do: {:ok, nil}

  defp canary(path, turn, tip) do
    # The canary reads the live log, and talks to the model the way this node does.
    env = [
      {"MIX_ENV", "test"},
      {"CULTIVAR_ROOT", path},
      {"CULTIVAR_DATA", Cultivar.Config.get(:data_dir)},
      {"CULTIVAR_BACKEND", Cultivar.Config.get(:backend)},
      {"CULTIVAR_MODEL_ID", Cultivar.Config.get(:model_id)},
      {"CULTIVAR_API_BASE", Cultivar.Config.get(:api_base)},
      {"CULTIVAR_API_SOCKET", Cultivar.Config.get(:api_socket)},
      {"CULTIVAR_CONSOLE_PORT", "0"},
      {"CULTIVAR_CONSOLE_SOCKET", nil},
      {"CULTIVAR_CANARY_LOG", turn.log},
      {"CULTIVAR_CANARY_EVAL", turn.eval_id},
      {"CULTIVAR_CANARY_COMMIT", tip}
    ] ++ cluster_env_unset()

    {output, status} = Cultivar.Sh.run("mix", ["run", "--no-start", "-e", "Cultivar.Canary.main()"], cd: path, env: env)
    marker = Cultivar.Canary.marker()

    answer =
      with true <- is_binary(output),
           line when is_binary(line) <- output |> String.split("\n") |> Enum.find(&String.starts_with?(&1, marker)),
           {:ok, answer} <- JSON.decode(String.replace_prefix(line, marker, "")) do
        answer
      else
        _ -> nil
      end

    case {status, answer} do
      {0, %{"ok" => true, "reply" => %{}, "results" => [_ | _]} = answer} -> {:ok, answer}
      {_, %{"reason" => reason}} -> {:error, {:canary_failed, reason}}
      {:timeout, _} -> {:error, {:canary_failed, "timed out"}}
      _ -> {:error, {:canary_failed, last(to_string(output), 4_000)}}
    end
  end

  # Writes what the canary established into the conversation: the results the
  # model was shown, then its reply. Any evals in that reply have not been
  # started, which `deferred` tells the loop.
  defp hand_over(turn, %{"results" => results, "reply" => reply, "seen" => seen}) do
    for result <- results, do: Cultivar.Log.append(Cultivar.Event.new(turn.log, "eval", "eval_result", result))
    body = %{"text" => reply["text"], "evals" => reply["evals"], "seen" => seen, "deferred" => reply["evals"] != []}
    Cultivar.Log.append(Cultivar.Event.new(turn.log, "model", "assistant", body, %{"extra" => reply["extra"] || %{}}))
  end

  defp commit(path, summary) do
    with {:ok, _} <- Cultivar.Sh.git(path, ["add", "-A"]),
         {:ok, status} <- Cultivar.Sh.git(path, ["status", "--porcelain"]) do
      if status == "" do
        :ok
      else
        identity = ["-c", "user.name=cultivar", "-c", "user.email=cultivar@localhost"]

        case Cultivar.Sh.git(path, identity ++ ["commit", "-q", "-m", summary]) do
          {:ok, _} -> :ok
          {:error, output} -> {:error, {:commit_failed, output}}
        end
      end
    else
      {:error, output} -> {:error, {:not_a_worktree, output}}
    end
  end

  defp changed(same, same), do: {:error, :nothing_to_promote}
  defp changed(_, _), do: :ok

  defp based_on(root, head, tip) do
    case Cultivar.Sh.git(root, ["merge-base", head, tip]) do
      {:ok, ^head} ->
        :ok

      {:ok, base} ->
        {:ok, landed} = Cultivar.Sh.git(root, ["log", "--oneline", "#{base}..#{head}"])
        {:error, {:base_moved, "HEAD is now #{head}. Rebase your branch onto it and promote again. Landed since your base:\n#{landed}"}}

      {:error, output} ->
        {:error, {:unrelated_history, output}}
    end
  end

  # --no-renames: with rename detection a file moved out of kernel/ is listed only under its new name.
  defp kernel_untouched(root, head, tip) do
    {:ok, names} = Cultivar.Sh.git(root, ["diff", "--name-only", "--no-renames", head, tip])
    touched = for file <- String.split(names, "\n", trim: true), Enum.any?(@kernel, &String.starts_with?(file, &1)), do: file

    if touched == [], do: :ok, else: {:error, {:kernel_touched, touched}}
  end

  defp passes(path, tag, args) do
    case mix(path, args) do
      {_output, 0} -> :ok
      {:timeout, _} -> {:error, {tag, "timed out"}}
      {output, _} -> {:error, {tag, last(output, 4_000)}}
    end
  end

  defp fast_forward(root, tip) do
    case Cultivar.Sh.git(root, ["merge", "-q", "--ff-only", tip]) do
      {:ok, _} -> :ok
      {:error, output} -> {:error, {:main_checkout_not_clean, output}}
    end
  end

  # The change has passed in a fresh VM. Now load it here, and check the node still works.
  defp load(root, previous) do
    with {:ok, _status} <- Cultivar.Reload.all(root),
         :ok <- Cultivar.Health.check() do
      :ok
    else
      {:error, reason} ->
        Cultivar.Sh.git(root, ["reset", "-q", "--hard", previous])
        Cultivar.Reload.all(root)
        {:error, {:failed_after_loading_and_was_rolled_back, reason}}
    end
  end

  defp changed_files(root, head, tip) do
    case Cultivar.Sh.git(root, ["diff", "--name-only", "--no-renames", head, tip]) do
      {:ok, names} -> String.split(names, "\n", trim: true)
      _ -> []
    end
  end

  defp announce(commit, summary, files) do
    body = %{"commit" => String.slice(commit, 0, 12), "summary" => summary, "files" => files}
    for log <- Cultivar.Log.logs(), do: Cultivar.Log.append(Cultivar.Event.new(log, "promoter", "code_changed", body))
  end

  # A fresh VM that cannot touch the live node's data, console, gateway or API key.
  defp mix(path, args) do
    env = [
      {"MIX_ENV", "test"},
      {"CULTIVAR_ROOT", path},
      {"CULTIVAR_DATA", Path.join(path, "_build/scratch-data")},
      {"CULTIVAR_BACKEND", "fake"},
      {"CULTIVAR_CONSOLE_PORT", "0"},
      {"CULTIVAR_CONSOLE_SOCKET", nil},
      {"CULTIVAR_API_SOCKET", nil},
      {"ANTHROPIC_API_KEY", nil}
    ] ++ cluster_env_unset()

    Cultivar.Sh.run("mix", args, cd: path, env: env)
  end

  @doc """
  The environment entries (`{name, nil}`, which `System.cmd/3` reads as "unset") that keep a fresh VM out of the cluster
  this node is in: every `CULTIVAR_NODE_*` and `CULTIVAR_CLUSTER_*` variable of `environment`. A VM started from a clustered
  node's environment would otherwise start `Cultivar.Cluster` under the inherited name (the smoke test, which is a kernel
  file and cannot pin anything itself, starts the whole application) and hold the promotion lock, and the test suite
  would find itself in a cluster. Every VM the promoter starts gets these, whatever the test helper does.
  """
  def cluster_env_unset(environment \\ System.get_env()) do
    for {name, _} <- environment, String.starts_with?(name, ["CULTIVAR_NODE_", "CULTIVAR_CLUSTER_"]), do: {name, nil}
  end

  defp last(text, chars), do: if(String.length(text) > chars, do: String.slice(text, -chars, chars), else: text)
end
