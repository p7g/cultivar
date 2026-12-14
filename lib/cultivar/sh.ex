defmodule Cultivar.Sh do
  @moduledoc "Runs an external command with a time limit and returns its combined output."

  @doc """
  Returns `{output, exit_status}`, or `{:timeout, ""}` if the command takes
  longer than `:timeout` ms. A command that times out is abandoned, not killed.

  Options: `:cd`, `:env` (a list of `{name, value}`; a nil value unsets), `:timeout`.
  """
  def run(command, args, opts \\ []) do
    timeout = opts[:timeout] || Cultivar.Config.get(:subprocess_timeout_ms)
    cmd_opts = [stderr_to_stdout: true] ++ Keyword.take(opts, [:cd, :env])
    task = Task.Supervisor.async_nolink(Cultivar.Tasks, System, :cmd, [command, args, cmd_opts])

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:timeout, ""}
    end
  end

  @doc "Runs git in `dir`. Returns `{:ok, trimmed_output}` or `{:error, output}`."
  def git(dir, args) do
    case run("git", args, cd: dir, timeout: 60_000) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, _} -> {:error, output}
    end
  end
end
