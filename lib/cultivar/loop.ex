defmodule Cultivar.Loop do
  @moduledoc """
  One conversation. A loop owns a log id: it wakes when the log gains an event
  worth answering, asks the model, runs any evals, and appends what happened.

  The process holds nothing that is not in the log. Whether there is work to do
  is computed from the log by `pending?/1`, so a loop can be killed at any point
  and a new one will carry on correctly.

  ## Follow-ups

  A `queued` event is a message to be delivered once the current turn has
  completely finished (a steering message, by contrast, is an ordinary
  `message`, which the next model call picks up). It does not wake the loop and
  the model never sees it. When the loop would otherwise go idle, it appends one
  ordinary `message` per undelivered queued event, oldest first, and carries on
  with a new turn. `undelivered/1` derives what is still waiting from the log alone.

  ## Idle compaction

  With `:idle_compact` on, a loop that goes idle sets a timer for a little before the prompt
  cache's lifetime ends (`:cache_ttl_ms` minus `:idle_compact_margin_ms`), counted from the start
  of its last model call (`extra["call_started_ms"]` of the newest `assistant` event). When it
  fires, and the loop is still idle and the last reported size is above `:idle_compact_floor_tokens`,
  the loop compacts (trigger `"idle"`), so the summary call still reads the old prefix from the cache
  and the next turn starts from a short context. The timer is held in memory only, as a
  `{timer, started_ms}` pair in the state: a restarted loop sets it again if it is still in time, and
  never does it for a call whose cache has already expired. It is cancelled when a turn starts.
  """
  use GenServer, restart: :transient

  def start_link(log), do: GenServer.start_link(__MODULE__, log, name: {:via, Registry, {Cultivar.Loops, log}})

  @doc "The state of a loop that has just started. Everything else lives in the log."
  def fresh(log), do: %{log: log, task: nil, crashes: 0, stale: false, idle_timer: nil}

  @doc """
  True if the log holds something the loop has not dealt with: a waking event
  that the last finished turn had not seen, or a turn that was cut off midway.
  """
  def pending?(events) do
    last = events |> Enum.reverse() |> Enum.find(&(&1["type"] in ["assistant", "eval_result", "error", "cancelled"]))

    case last do
      nil -> Enum.any?(events, &Cultivar.Event.wake?/1)
      %{"type" => "eval_result"} -> true
      %{"type" => "assistant", "body" => %{"evals" => [_ | _]}} -> true
      # Cut off at the output limit, with nothing to run: the turn goes on with one more call (see `step/2`).
      %{"type" => "assistant", "body" => %{"evals" => []}, "extra" => %{"truncated" => true}} -> true
      %{"body" => body} -> events |> after_id(body["seen"]) |> Enum.any?(&Cultivar.Event.wake?/1)
    end
  end

  @doc """
  The id of the `message` that delivers a queued event. It is derived from the
  queued event's id, so delivering the same event twice (after a crash, say)
  appends a duplicate id, which the log ignores.
  """
  def delivery_id(queued_id), do: "delivered-" <> queued_id

  @doc """
  The queued events that have not been delivered and not been discarded, oldest
  first. Derived from the log alone: a queued event is delivered once a message
  with its `delivery_id/1` is in the log, and a `cancel` discards every queued
  event that is before it in the log.
  """
  def undelivered(events) do
    ids = MapSet.new(events, & &1["id"])

    events
    |> Enum.reverse()
    |> Enum.take_while(&(&1["type"] != "cancel"))
    |> Enum.reverse()
    |> Enum.filter(&(&1["type"] == "queued" and not MapSet.member?(ids, delivery_id(&1["id"]))))
  end

  @doc """
  The message that delivers a queued event. It has the queued event's source, so
  taint is unchanged, and its body, so the model sees it as an ordinary message.
  `extra` records which queued event it came from.
  """
  def delivery(%{"type" => "queued"} = queued) do
    Cultivar.Event.new(queued["log"], queued["source"], "message", queued["body"] || %{}, %{
      "id" => delivery_id(queued["id"]),
      "extra" => %{"delivered_from" => queued["id"]}
    })
  end

  @doc "True if a loop has anything to do: a turn to run, or follow-ups to deliver."
  def work?(events), do: pending?(events) or undelivered(events) != [] or Cultivar.Compact.requested?(events)

  defp after_id(events, nil), do: events

  defp after_id(events, id) do
    case Enum.split_while(events, &(&1["id"] != id)) do
      {_, [_seen | rest]} -> rest
      {all, []} -> all
    end
  end

  @impl true
  def init(log) do
    Cultivar.Log.subscribe(log)
    {:ok, fresh(log), {:continue, :check}}
  end

  @impl true
  def handle_continue(:check, state), do: {:noreply, maybe_start(state)}

  @impl true
  def handle_info({:event, %{"type" => "cancel"}}, %{task: %Task{} = task} = state) do
    # A kill cannot be trapped, and it takes a running eval down with it through the link.
    Process.demonitor(task.ref, [:flush])
    Process.exit(task.pid, :kill)
    finish(state.log, "cancelled", %{})
    {:noreply, boundary(%{state | task: nil})}
  end

  def handle_info({:event, %{"type" => "code_changed"}}, state), do: {:noreply, boundary(%{state | stale: true})}

  # Does not wake the loop by itself, but an idle loop delivers it at once. During a turn
  # this does nothing: the turn's end looks at the log again.
  def handle_info({:event, %{"type" => "queued"}}, state), do: {:noreply, maybe_start(state)}

  # A request for compaction is performed at the next safe point: at once if idle, otherwise between steps of the turn.
  def handle_info({:event, %{"type" => "compact_request"}}, state), do: {:noreply, maybe_start(state)}

  def handle_info({:event, event}, state) do
    {:noreply, if(Cultivar.Event.wake?(event), do: maybe_start(state), else: state)}
  end

  # The turn finished.
  def handle_info({ref, _result}, %{task: %Task{ref: ref}} = state) do
    Process.demonitor(ref, [:flush])
    {:noreply, boundary(%{state | task: nil, crashes: 0})}
  end

  # The turn died. Its progress is in the log, so try again from there, a few times.
  def handle_info({:DOWN, ref, :process, _pid, reason}, %{task: %Task{ref: ref}} = state) do
    state = %{state | task: nil, crashes: state.crashes + 1}

    if state.crashes >= 3 do
      finish(state.log, "error", %{"reason" => "the turn crashed #{state.crashes} times: #{inspect(reason, limit: 20)}"})
      {:noreply, boundary(%{state | crashes: 0})}
    else
      {:noreply, maybe_start(state)}
    end
  end

  # The cache is about to expire. `started_ms` says which call the timer was set for, so a timer
  # that was overtaken by a newer call (a turn started and ended since) does nothing.
  def handle_info({:idle_compact, started_ms}, %{task: nil, idle_timer: {_, started_ms}} = state) do
    state = %{state | idle_timer: nil}
    events = Cultivar.Log.read(state.log)

    if idle?(events) and idle_due?(events) do
      {:noreply, %{state | task: Task.Supervisor.async_nolink(Cultivar.Tasks, Cultivar.Loop, :idle_compact, [state.log])}}
    else
      {:noreply, state}
    end
  end

  def handle_info(_other, state), do: {:noreply, state}

  # Nothing to do: no pending turn, no request, no follow-up waiting.
  defp idle?(events), do: not pending?(events) and not Cultivar.Compact.requested?(events) and undelivered(events) == []

  defp idle_due?(events) do
    case Cultivar.Compact.last_call(events) do
      %{size: size} -> size > Cultivar.Config.get(:idle_compact_floor_tokens)
      nil -> false
    end
  end

  @doc """
  The idle compaction. Runs in a task, and looks at the log again first: if anything has happened
  since the timer fired it does nothing.
  """
  def idle_compact(log) do
    events = Cultivar.Log.read(log)
    if idle?(events) and idle_due?(events), do: Cultivar.Compact.perform(log, events, trigger: "idle")
    :ok
  end

  # Sets (or keeps, or clears) the idle timer, for an idle loop. The state's timer is not assumed to exist:
  # a state built by older code does not have the key.
  defp schedule_idle(state, events) do
    current = Map.get(state, :idle_timer)

    with true <- Cultivar.Config.get(:idle_compact),
         %{started_ms: started} <- Cultivar.Compact.last_call(events),
         elapsed = System.os_time(:millisecond) - started,
         true <- elapsed < Cultivar.Config.get(:cache_ttl_ms),
         true <- idle_due?(events) do
      case current do
        {_, ^started} ->
          state

        _ ->
          cancel_idle(state)
          delay = max(0, Cultivar.Config.get(:cache_ttl_ms) - Cultivar.Config.get(:idle_compact_margin_ms) - elapsed)
          Map.put(state, :idle_timer, {Process.send_after(self(), {:idle_compact, started}, delay), started})
      end
    else
      _ -> cancel_idle(state)
    end
  end

  defp cancel_idle(state) do
    with {timer, _} <- Map.get(state, :idle_timer), do: Process.cancel_timer(timer)
    Map.put(state, :idle_timer, nil)
  end

  # Between turns. After a code change the state is rebuilt by the current code,
  # so an old state shape never meets new code for long.
  defp boundary(%{task: nil, stale: true} = state), do: maybe_start(%{Cultivar.Loop.fresh(state.log) | crashes: state.crashes})
  defp boundary(state), do: maybe_start(state)

  # Nothing is running here. If something is pending, run a turn. If not, this is
  # the end of a turn (or an idle loop): deliver the follow-ups, which makes
  # something pending, and start the next turn.
  defp maybe_start(%{task: nil} = state) do
    events = Cultivar.Log.read(state.log)

    cond do
      pending?(events) or Cultivar.Compact.requested?(events) ->
        state = cancel_idle(state)
        %{state | task: Task.Supervisor.async_nolink(Cultivar.Tasks, Cultivar.Loop, :step, [state.log, 0])}

      (queued = undelivered(events)) != [] ->
        # In order. A duplicate means it was delivered already: harmless.
        for event <- queued, do: Cultivar.Log.append(delivery(event))
        maybe_start(state)

      true ->
        schedule_idle(state, events)
    end
  end

  defp maybe_start(state), do: state

  @doc """
  One step of a turn. Runs in a task.

  It looks at the log and does the next thing: run evals that a reply asked for
  but that nobody has started, or ask the model, or stop because nothing is
  waiting. It calls itself through the module name, so each step runs the newest
  loaded version of this code. That is how a turn carries on after it promotes.
  """
  def step(log, n) do
    events = Cultivar.Log.read(log)
    deferred = deferred(events)

    cond do
      n >= Cultivar.Config.get(:max_steps_per_turn) ->
        finish(log, "error", %{"reason" => "step limit reached"})

      # A reply cut off at the output limit may hold an incomplete eval call: nothing in it is run. Its evals
      # are answered with a failed result (this also covers a cut-off reply that arrived from a canary, or after a crash).
      (cut = unanswered_cut_off(events)) != [] ->
        for eval <- cut, do: record(log, eval, %{"ok" => false, "output" => "", "error" => "not run. Your reply was cut off at the output limit, so this call may be incomplete and nothing in the reply was run."})
        Cultivar.Loop.step(log, n)

      deferred ->
        # Written down first, so a crash from here on marks them interrupted and never runs them twice.
        append(log, "loop", "evals_started", %{"assistant" => deferred["id"]})
        run(log, deferred["body"]["evals"], events, n)

      # A safe point: nothing is running and every reply has its results. It is also the only place a
      # request made from inside an eval can be performed, since that eval's own turn is this task.
      Cultivar.Compact.requested?(events) ->
        Cultivar.Compact.perform(log, repair(log, events), trigger: "request")
        Cultivar.Loop.step(log, n)

      not pending?(events) ->
        :ok

      true ->
        events = repair(log, events)

        if cut_off_twice?(events) do
          # The note after the first cut-off asked for a shorter reply, and the next one was cut off too: stop here, so it cannot loop.
          finish(log, "error", %{"reason" => "the model's reply was cut off at the output limit (#{Cultivar.Config.get(:max_output_tokens) || "the provider's default"} tokens) twice in a row, even after being asked to continue more briefly; the turn ended. Nothing in either reply was run."})
        else
          events = if Cultivar.Compact.size_due?(events), do: compact(log, events, "size"), else: events
          think(log, events, n, false)
        end
    end
  end

  # The evals of the newest reply, if it was cut off at the output limit and some of them have no result yet.
  defp unanswered_cut_off(events) do
    case events |> Enum.reverse() |> Enum.find(&(&1["type"] == "assistant")) do
      %{"extra" => %{"truncated" => true}, "body" => %{"evals" => [_ | _] = evals}} ->
        done = for %{"type" => "eval_result", "body" => body} <- events, into: MapSet.new(), do: body["id"]
        Enum.reject(evals, &MapSet.member?(done, &1["id"]))

      _ ->
        []
    end
  end

  # True if the two newest replies were both cut off, with no message from outside after the first. The second one
  # is the answer to the note that followed the first, so a third call would only be more of the same.
  defp cut_off_twice?(events) do
    case events |> Enum.reverse() |> Enum.filter(&(&1["type"] == "assistant")) |> Enum.take(2) do
      [%{"extra" => %{"truncated" => true}} = last, %{"extra" => %{"truncated" => true}} = previous] ->
        _ = last
        # A message after either of them (even after the error) is new input, to which a call is right.
        after_previous = events |> Enum.drop_while(&(&1["id"] != previous["id"])) |> Enum.drop(1)
        not Enum.any?(after_previous, &Cultivar.Event.wake?/1)

      _ ->
        false
    end
  end

  # Compacts, then returns the log as it is now. Whatever happened is in the log.
  defp compact(log, events, trigger) do
    Cultivar.Compact.perform(log, events, trigger: trigger)
    Cultivar.Log.read(log)
  end

  defp think(log, events, n, retried?) do
    seen = List.last(events)["id"]
    started = System.os_time(:millisecond)

    case Cultivar.Model.complete(Cultivar.Context.build(log, events)) do
      {:ok, reply} ->
        # When the call began: the prompt cache's lifetime for what it read or wrote counts from here.
        extra = Map.put(reply.extra, "call_started_ms", started)
        appended = append(log, "model", "assistant", %{"text" => reply.text, "evals" => reply.evals, "seen" => seen}, %{"extra" => extra})
        cond do
          # Nothing from a cut-off reply is run; `step` answers its evals and carries on (or ends the turn if this is the second).
          Cultivar.Model.truncated?(reply.extra) -> Cultivar.Loop.step(log, n + 1)
          reply.evals == [] -> :ok
          # The reply itself counts for taint: one that carries what a provider-run tool fetched does not run its own evals.
          true -> run(log, reply.evals, events ++ [appended], n)
        end

      # The prompt did not fit: compact and try once more.
      {:error, reason} ->
        if not retried? and Cultivar.Compact.too_long?(reason) do
          case Cultivar.Compact.perform(log, events, trigger: "too_long") do
            {:ok, _} -> think(log, Cultivar.Log.read(log), n, true)
            {:skipped, why} -> finish(log, "error", %{"reason" => "the prompt is too long and it could not be compacted (#{why}): " <> inspect(reason, limit: 50, printable_limit: 500), "seen" => seen})
          end
        else
          finish(log, "error", %{"reason" => inspect(reason, limit: 50, printable_limit: 500), "seen" => seen})
        end
    end
  end

  # Runs a reply's evals in order. If one of them promotes, it does not return:
  # the promoter has already written its result and the model's next reply to
  # the log, so the rest are left alone and the next step picks up from there.
  defp run(log, evals, events, n) do
    tainted = Cultivar.Trust.tainted?(events)

    Enum.reduce_while(evals, :ok, fn eval, _ ->
      case evaluate(log, eval, tainted) do
        %{"exec" => _commit} -> {:halt, :ok}
        result -> {:cont, record(log, eval, result)}
      end
    end)

    Cultivar.Loop.step(log, n + 1)
  end

  # The last reply, if it came from a canary and its evals have not been started.
  defp deferred(events) do
    case events |> Enum.reverse() |> Enum.find(&(&1["type"] == "assistant")) do
      %{"body" => %{"deferred" => true, "evals" => [_ | _]}, "extra" => %{"truncated" => true}} ->
        nil

      %{"id" => id, "body" => %{"deferred" => true, "evals" => [_ | _]}} = reply ->
        started = Enum.any?(events, &(&1["type"] == "evals_started" and &1["body"]["assistant"] == id))
        if started, do: nil, else: reply

      _ ->
        nil
    end
  end

  defp evaluate(_log, _eval, true) do
    %{"ok" => false, "output" => "", "error" => "refused: this loop has read untrusted content, so eval is disabled for it"}
  end

  defp evaluate(log, eval, false) do
    timeout = if is_integer(eval["timeout_s"]), do: eval["timeout_s"] * 1_000, else: nil
    Cultivar.Eval.run(eval["code"], timeout: timeout, turn: %{log: log, eval_id: eval["id"]})
  end

  defp record(log, eval, result) do
    append(log, "eval", "eval_result", Map.merge(result, %{"id" => eval["id"], "text" => Cultivar.Eval.render(result)}))
    :ok
  end

  # A turn that died mid-eval leaves requests without results. They are not
  # re-run, since they may already have had effects; they are marked instead.
  defp repair(log, events) do
    done = for %{"type" => "eval_result", "body" => body} <- events, into: MapSet.new(), do: body["id"]

    open =
      for %{"type" => "assistant", "body" => %{"evals" => evals}} <- events,
          eval <- evals,
          not MapSet.member?(done, eval["id"]),
          do: eval

    case open do
      [] ->
        events

      _ ->
        interrupted = %{"ok" => false, "output" => "", "error" => "interrupted before it finished; its effects are unknown"}
        for eval <- open, do: record(log, eval, interrupted)
        Cultivar.Log.read(log)
    end
  end

  # Ends a turn without a final reply. `seen` marks what the turn had read.
  defp finish(log, type, body) do
    body = Map.put_new_lazy(body, "seen", fn -> List.last(Cultivar.Log.read(log))["id"] end)
    append(log, "loop", type, body)
    # If this follows a code change, the conversation that made the change should hear about it.
    if type == "error", do: Cultivar.Promoter.report_failure(log, body["reason"])
    :ok
  end

  defp append(log, source, type, body, attrs \\ %{}) do
    {:ok, event} = Cultivar.Log.append(Cultivar.Event.new(log, source, type, body, attrs))
    event
  end
end
