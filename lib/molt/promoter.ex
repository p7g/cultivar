defmodule Molt.Promoter do
  @moduledoc """
  The only path by which the system's source changes.

      {:ok, w} = Molt.Promoter.checkout()      # a private copy of the source
      # ... edit files under w.path ...
      Molt.Promoter.test(w.path)               # run the tests in a fresh VM
      Molt.Promoter.promote(w.path, "summary") # test, load into this node, commit

  Preparing a change takes no lock, so loops never wait on each other while a
  model thinks. Promotion itself runs in this one process, one at a time. A
  change is refused if it is not based on the current HEAD, if it touches the
  kernel, or if it fails the frozen smoke test or the test suite. If loading it
  into the node fails, the source is reset and the old code reloaded.
  """
  use GenServer

  # Paths only the owner changes, by hand. See kernel/INVARIANTS.md.
  @kernel ["kernel/", "mix.exs", "mix.lock", "deps/"]

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Creates a worktree on a new branch from HEAD. Returns `{:ok, %{path: _, branch: _, base: _}}`."
  def checkout do
    root = Molt.Config.get(:root)
    branch = "change-" <> Molt.Event.new_id()
    path = Path.join([Molt.Config.get(:data_dir), "worktrees", branch])

    with {:ok, base} <- Molt.Sh.git(root, ["rev-parse", "HEAD"]),
         {:ok, _} <- Molt.Sh.git(root, ["worktree", "add", "-q", "-b", branch, path, base]) do
      {:ok, %{path: path, branch: branch, base: base}}
    end
  end

  @doc "Runs the test suite of the worktree at `path` in a fresh VM. Returns `{:ok, output}` or `{:error, output}`."
  def test(path) do
    case mix(Path.expand(path), ["test"]) do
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
    GenServer.call(__MODULE__, {:promote, Path.expand(path), summary}, :infinity)
  end

  @doc "Removes a worktree and its branch."
  def discard(path) do
    root = Molt.Config.get(:root)
    path = Path.expand(path)
    Molt.Sh.git(root, ["worktree", "remove", "--force", path])
    Molt.Sh.git(root, ["branch", "-D", Path.basename(path)])
    :ok
  end

  @impl true
  def init(_), do: {:ok, nil}

  @impl true
  def handle_call({:promote, path, summary}, _from, state) do
    result =
      try do
        run(path, summary)
      catch
        kind, reason -> {:error, {:promoter_crashed, Exception.format(kind, reason, __STACKTRACE__)}}
      end

    {:reply, result, state}
  end

  defp run(path, summary) do
    root = Molt.Config.get(:root)

    with :ok <- commit(path, summary),
         {:ok, head} <- Molt.Sh.git(root, ["rev-parse", "HEAD"]),
         {:ok, tip} <- Molt.Sh.git(path, ["rev-parse", "HEAD"]),
         :ok <- changed(head, tip),
         :ok <- based_on(root, head, tip),
         :ok <- kernel_untouched(root, head, tip),
         :ok <- passes(path, :smoke_test_failed, ["run", "--no-start", Path.join(root, "kernel/smoke_test.exs")]),
         :ok <- passes(path, :tests_failed, ["test"]),
         :ok <- fast_forward(root, tip),
         :ok <- load(root, head) do
      Molt.Sh.git(root, ["tag", "-f", "last-good", tip])
      announce(tip, summary)
      discard(path)
      {:ok, tip}
    end
  end

  defp commit(path, summary) do
    with {:ok, _} <- Molt.Sh.git(path, ["add", "-A"]),
         {:ok, status} <- Molt.Sh.git(path, ["status", "--porcelain"]) do
      if status == "" do
        :ok
      else
        identity = ["-c", "user.name=molt", "-c", "user.email=molt@localhost"]

        case Molt.Sh.git(path, identity ++ ["commit", "-q", "-m", summary]) do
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
    case Molt.Sh.git(root, ["merge-base", head, tip]) do
      {:ok, ^head} ->
        :ok

      {:ok, base} ->
        {:ok, landed} = Molt.Sh.git(root, ["log", "--oneline", "#{base}..#{head}"])
        {:error, {:base_moved, "HEAD is now #{head}. Rebase your branch onto it and promote again. Landed since your base:\n#{landed}"}}

      {:error, output} ->
        {:error, {:unrelated_history, output}}
    end
  end

  defp kernel_untouched(root, head, tip) do
    {:ok, names} = Molt.Sh.git(root, ["diff", "--name-only", head, tip])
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
    case Molt.Sh.git(root, ["merge", "-q", "--ff-only", tip]) do
      {:ok, _} -> :ok
      {:error, output} -> {:error, {:main_checkout_not_clean, output}}
    end
  end

  # The change has passed in a fresh VM. Now load it here, and check the node still works.
  defp load(root, previous) do
    with {:ok, _status} <- Molt.Reload.all(root),
         :ok <- Molt.Health.check() do
      :ok
    else
      {:error, reason} ->
        Molt.Sh.git(root, ["reset", "-q", "--hard", previous])
        Molt.Reload.all(root)
        {:error, {:failed_after_loading_and_was_rolled_back, reason}}
    end
  end

  defp announce(commit, summary) do
    body = %{"commit" => String.slice(commit, 0, 12), "summary" => summary}
    for log <- Molt.Log.logs(), do: Molt.Log.append(Molt.Event.new(log, "promoter", "code_changed", body))
  end

  # A fresh VM that cannot touch the live node's data, console, gateway or API key.
  defp mix(path, args) do
    env = [
      {"MIX_ENV", "test"},
      {"MOLT_ROOT", path},
      {"MOLT_DATA", Path.join(path, "_build/scratch-data")},
      {"MOLT_BACKEND", "fake"},
      {"MOLT_CONSOLE_PORT", "0"},
      {"MOLT_CONSOLE_SOCKET", nil},
      {"MOLT_API_SOCKET", nil},
      {"ANTHROPIC_API_KEY", nil}
    ]

    Molt.Sh.run("mix", args, cd: path, env: env)
  end

  defp last(text, chars), do: if(String.length(text) > chars, do: String.slice(text, -chars, chars), else: text)
end
