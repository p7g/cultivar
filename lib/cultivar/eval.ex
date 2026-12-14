defmodule Cultivar.Eval do
  @moduledoc """
  Runs a string of Elixir code inside this node. The agent's only tool.

  The code runs in its own process with a time limit and a heap limit, so a
  crash, a runaway loop or a memory blowup ends that process and not the node.
  Each run starts with no variables: nothing carries over between evals.
  Output and value longer than 20,000 characters are cut in the middle.
  """

  @max_chars 20_000

  @doc """
  Evaluates `code`. Returns a map with `"ok"`, the captured `"output"`, and
  either `"value"` (inspected) or `"error"`.

  Options: `:timeout` in ms, `:max_heap_mb`, and `:turn`, a map naming the
  conversation and eval this run belongs to, which `Cultivar.Promoter.promote/2`
  reads to know who is asking.

  One result is different from the rest: `%{"exec" => commit}`. It means the
  code promoted a change. As with `exec`, the eval ended at that point and did
  not return; the turn carries on in the new code.
  """
  def run(code, opts \\ []) when is_binary(code) do
    timeout = opts[:timeout] || Cultivar.Config.get(:eval_timeout_ms)
    heap_words = div((opts[:max_heap_mb] || Cultivar.Config.get(:eval_max_heap_mb)) * 1_048_576, :erlang.system_info(:wordsize))
    {:ok, io} = StringIO.open("")
    caller = self()
    ref = make_ref()

    # Linked, so that killing the caller (a cancelled turn) also ends the eval.
    # The caller traps exits for the duration so the eval dying cannot kill it.
    trapping = Process.flag(:trap_exit, true)

    pid =
      spawn_link(fn ->
        Process.flag(:max_heap_size, %{size: heap_words, kill: true, error_logger: false})
        Process.group_leader(self(), io)
        if opts[:turn], do: Process.put(:cultivar_turn, opts[:turn])
        send(caller, {ref, evaluate(code)})
      end)

    outcome =
      receive do
        {^ref, outcome} ->
          receive do
            {:EXIT, ^pid, _} -> :ok
          end

          outcome

        {:EXIT, ^pid, {:cultivar_exec, commit}} ->
          {:exec, commit}

        {:EXIT, ^pid, reason} ->
          {:error, "the eval process was killed (#{inspect(reason)}); it may have exceeded the heap limit"}
      after
        timeout ->
          Process.exit(pid, :kill)

          receive do
            {:EXIT, ^pid, _} -> :ok
          end

          {:error, "timed out after #{timeout} ms and was killed"}
      end

    Process.flag(:trap_exit, trapping)
    {:ok, {_input, output}} = StringIO.close(io)

    case outcome do
      {:exec, commit} -> %{"exec" => commit}
      {:ok, value} -> %{"ok" => true, "output" => clip(output), "value" => clip(value)}
      {:error, message} -> %{"ok" => false, "output" => clip(output), "error" => clip(message)}
    end
  end

  @doc "Renders a result map as the text shown to the model."
  def render(%{"ok" => true} = result), do: join(result["output"], "=> " <> result["value"])
  def render(%{"ok" => false} = result), do: join(result["output"], "error: " <> result["error"])

  defp evaluate(code) do
    # Compiler errors and warnings normally go to stderr, where the caller would
    # never see them. Collect them and print them into the captured output.
    {outcome, diagnostics} =
      Code.with_diagnostics(fn ->
        try do
          {value, _binding} = Code.eval_string(code, [], file: "eval")
          {:ok, inspect(value, pretty: true, limit: 200, printable_limit: 4_096)}
        catch
          # A promotion ends the eval by exiting. That is not an error to report.
          :exit, {:cultivar_exec, _} = exec -> exit(exec)
          kind, reason -> {:error, Exception.format(kind, reason, __STACKTRACE__)}
        end
      end)

    for %{severity: severity, message: message, position: position} <- diagnostics do
      IO.puts("#{severity}: #{message} (eval:#{position |> List.wrap() |> hd() |> then(&if(is_tuple(&1), do: elem(&1, 0), else: &1))})")
    end

    outcome
  end

  defp join("", text), do: text
  defp join(output, text), do: output <> if(String.ends_with?(output, "\n"), do: "", else: "\n") <> text

  # Keeps the head and the tail, and makes sure the text can be stored as JSON.
  defp clip(text) do
    text = if String.valid?(text), do: text, else: inspect(text, limit: :infinity, printable_limit: :infinity)

    if String.length(text) > @max_chars do
      half = div(@max_chars, 2)
      String.slice(text, 0, half) <> "\n... [#{String.length(text) - @max_chars} characters cut] ...\n" <> String.slice(text, -half, half)
    else
      text
    end
  end
end
