defmodule Cultivar.Canary do
  @moduledoc """
  The last check before a change goes live: can the new code carry on the
  conversation that is promoting it?

  `Cultivar.Promoter` starts a fresh VM on the new code and runs `main/0` in it.
  The canary reads the promoting conversation from disk, shows the model that
  the promotion succeeded, and makes the model call the turn would make next.
  That call is a real one: if it works, the promoter writes its reply to the
  log and the turn continues from it, so nothing is spent on checking alone.
  If it fails, nothing has been loaded and the promotion is refused.

  The canary starts no part of the application and writes nothing. It prints
  its answer on one line, after a marker, as JSON:

      CULTIVAR_CANARY {"ok": true, "seen": id, "results": [...], "reply": {...}}
      CULTIVAR_CANARY {"ok": false, "reason": "..."}

  The promoter that reads this line is always the previous version of the
  code. Keep the format stable, or change it across two promotions.
  """

  @marker "CULTIVAR_CANARY "

  @doc "The line marker the promoter looks for in the canary's output."
  def marker, do: @marker

  @doc "Entry point in the fresh VM. Reads its instructions from the environment and exits 0 or 1."
  def main do
    log = System.fetch_env!("CULTIVAR_CANARY_LOG")
    eval_id = System.fetch_env!("CULTIVAR_CANARY_EVAL")
    commit = System.fetch_env!("CULTIVAR_CANARY_COMMIT")
    {:ok, _} = Application.ensure_all_started(:inets)
    {:ok, _} = Application.ensure_all_started(:ssl)

    outcome =
      try do
        run(log, Cultivar.Log.read_from_disk(log), eval_id, commit)
      catch
        kind, reason -> {:error, Exception.format(kind, reason, __STACKTRACE__)}
      end

    case outcome do
      {:ok, answer} ->
        IO.puts(@marker <> JSON.encode!(Map.put(answer, "ok", true)))
        System.halt(0)

      {:error, reason} ->
        IO.puts(@marker <> JSON.encode!(%{"ok" => false, "reason" => reason}))
        System.halt(1)
    end
  end

  @doc """
  Makes the conversation's next model call as it will look once the promotion
  has succeeded. Returns `{:ok, %{"seen" => _, "results" => _, "reply" => _}}`
  or `{:error, text}`.

  `results` are the eval results the model was shown and that the promoter must
  record: success for the promoting eval, and "not run" for any other eval of
  the same reply that had not finished. `seen` is the last event read.
  """
  def run(log, events, eval_id, commit) do
    with {:ok, results} <- results(events, eval_id, commit) do
      shown = events ++ for(result <- results, do: Cultivar.Event.new(log, "eval", "eval_result", result))

      case Cultivar.Model.backend().complete(Cultivar.Context.build(log, shown)) do
        {:ok, reply} ->
          {:ok, %{"seen" => List.last(events)["id"], "results" => results, "reply" => %{"text" => reply.text, "evals" => reply.evals, "extra" => reply.extra}}}

        {:error, reason} ->
          {:error, "the model call failed on the new code: " <> inspect(reason, limit: 50, printable_limit: 1_500)}
      end
    end
  end

  @doc "What the promoting eval's result says once the promotion has gone through."
  def promoted(commit) do
    "=> {:ok, #{inspect(commit)}}\n" <>
      "Promoted. The new code is loaded and this turn is now running on it. " <>
      "The eval ended at the promote call, so nothing written after it in that eval was run."
  end

  defp results(events, eval_id, commit) do
    done = for %{"type" => "eval_result", "body" => body} <- events, into: MapSet.new(), do: body["id"]
    asked = Enum.find(events, &(&1["type"] == "assistant" and Enum.any?(&1["body"]["evals"] || [], fn eval -> eval["id"] == eval_id end)))

    cond do
      asked == nil -> {:error, "the log has no reply that asked for eval #{eval_id}"}
      MapSet.member?(done, eval_id) -> {:error, "eval #{eval_id} already has a result"}
      true -> {:ok, for(%{"id" => id} <- asked["body"]["evals"], not MapSet.member?(done, id), do: result(id, eval_id, commit))}
    end
  end

  defp result(id, id, commit), do: %{"id" => id, "ok" => true, "promoted" => commit, "text" => promoted(commit)}

  defp result(id, _promoting, _commit) do
    %{"id" => id, "ok" => false, "text" => "error: not run. Another eval in the same reply promoted new code first, which ended that reply's evals. Run this again if it is still needed."}
  end
end
