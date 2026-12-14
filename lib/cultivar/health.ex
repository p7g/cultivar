defmodule Cultivar.Health do
  @moduledoc "Self-checks: one for the heartbeat and one run in the live node after every promotion."

  @core [Cultivar.Log, Cultivar.Budget, Cultivar.Promoter, Cultivar.LoopSup, Cultivar.Tasks]

  @doc "True if the core processes are alive and the log answers."
  def alive? do
    Enum.all?(@core, &is_pid(Process.whereis(&1))) and is_list(Cultivar.Log.read("health"))
  catch
    _, _ -> false
  end

  @doc """
  The check run in the live node right after new code is loaded: the core is
  alive and eval works. Whether the model accepts the conversation was already
  settled by the canary, before anything was loaded.
  """
  def check do
    with true <- alive?() || {:error, :core_not_alive},
         %{"ok" => true, "value" => "2"} <- Cultivar.Eval.run("1 + 1", timeout: 10_000) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, {:health_check_failed, other}}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end
end
