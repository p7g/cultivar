defmodule Molt.Health do
  @moduledoc "Self-checks: a cheap one for the heartbeat and a full one run after every promotion."

  @core [Molt.Log, Molt.Budget, Molt.Promoter, Molt.LoopSup, Molt.Tasks]

  @doc "True if the core processes are alive and the log answers."
  def alive? do
    Enum.all?(@core, &is_pid(Process.whereis(&1))) and is_list(Molt.Log.read("health"))
  catch
    _, _ -> false
  end

  @doc """
  The full check: the core is alive, eval works, the model backend answers, and
  it accepts the most recent real conversation.

  The last part matters because a change to the model client, or to anything
  that feeds the prompt, can leave the API reachable and still make every
  existing conversation fail. If that happened unnoticed, the agent could no
  longer think, and so could not fix it.
  """
  def check do
    with true <- alive?() || {:error, :core_not_alive},
         %{"ok" => true, "value" => "2"} <- Molt.Eval.run("1 + 1", timeout: 10_000),
         :ok <- Molt.Model.ping(),
         :ok <- replay() do
      :ok
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, {:health_check_failed, other}}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp replay do
    conversations =
      for log <- Molt.Log.logs(), events = Molt.Log.read(log), Enum.any?(events, &(&1["type"] == "assistant")), do: {log, events}

    case Enum.max_by(conversations, fn {_log, events} -> List.last(events)["ts"] end, fn -> nil end) do
      nil ->
        :ok

      {log, events} ->
        case Molt.Model.probe(Molt.Context.build(log, events)) do
          :ok -> :ok
          {:error, reason} -> {:error, {:conversation_no_longer_accepted, log, reason}}
        end
    end
  end
end
