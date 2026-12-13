defmodule Molt.Health do
  @moduledoc "Self-checks: a cheap one for the heartbeat and a full one run after every promotion."

  @core [Molt.Log, Molt.Budget, Molt.Promoter, Molt.LoopSup, Molt.Tasks]

  @doc "True if the core processes are alive and the log answers."
  def alive? do
    Enum.all?(@core, &is_pid(Process.whereis(&1))) and is_list(Molt.Log.read("health"))
  catch
    _, _ -> false
  end

  @doc "The full check: the core is alive, eval works, and the model backend answers."
  def check do
    with true <- alive?() || {:error, :core_not_alive},
         %{"ok" => true, "value" => "2"} <- Molt.Eval.run("1 + 1", timeout: 10_000),
         :ok <- Molt.Model.ping() do
      :ok
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, {:health_check_failed, other}}
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end
end
