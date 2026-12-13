defmodule Molt.Config do
  @moduledoc "Runtime settings: application env first, then environment variables, then defaults."

  @doc "Returns the value of a setting."
  def get(key) do
    case Application.fetch_env(:molt, key) do
      {:ok, value} -> value
      :error -> default(key)
    end
  end

  # The directory holding the source checkout the node runs from.
  defp default(:root), do: Path.expand(System.get_env("MOLT_ROOT") || File.cwd!())
  # Logs, worktrees and the heartbeat file.
  defp default(:data_dir), do: Path.expand(System.get_env("MOLT_DATA") || "data", get(:root))
  # "anthropic", "openai" (Chat Completions) or "fake".
  defp default(:backend), do: System.get_env("MOLT_BACKEND") || "anthropic"
  defp default(:model_id), do: System.get_env("MOLT_MODEL_ID") || "claude-sonnet-5-5"
  defp default(:api_base), do: System.get_env("MOLT_API_BASE") || if(get(:backend) == "openai", do: "https://api.openai.com/v1", else: "https://api.anthropic.com")
  defp default(:api_key), do: System.get_env("ANTHROPIC_API_KEY")
  # The key for the "openai" backend when it connects directly (with a gateway no key is sent).
  defp default(:openai_api_key), do: System.get_env("MOLT_API_KEY")
  # The gateway's socket file. When set, model calls go there and no key is ever sent.
  defp default(:api_socket), do: System.get_env("MOLT_API_SOCKET")
  # The console listens on a localhost port (0 turns that off) and, if set, on a socket file.
  defp default(:console_port), do: int("MOLT_CONSOLE_PORT", 4040)
  defp default(:console_socket), do: System.get_env("MOLT_CONSOLE_SOCKET")
  defp default(:heartbeat_ms), do: int("MOLT_HEARTBEAT_MS", 5_000)
  defp default(:max_calls_per_hour), do: int("MOLT_MAX_CALLS_PER_HOUR", 200)
  defp default(:max_steps_per_turn), do: int("MOLT_MAX_STEPS_PER_TURN", 50)
  defp default(:eval_timeout_ms), do: int("MOLT_EVAL_TIMEOUT_MS", 300_000)
  defp default(:eval_max_heap_mb), do: int("MOLT_EVAL_MAX_HEAP_MB", 512)
  defp default(:subprocess_timeout_ms), do: int("MOLT_SUBPROCESS_TIMEOUT_MS", 600_000)

  # Context compaction (see `Molt.Compact`). Tokens are estimated from characters (4 per token) where nothing better is known.
  # How much of the newest conversation stays verbatim when the older part is replaced by a summary.
  defp default(:compact_keep_tokens), do: int("MOLT_COMPACT_KEEP_TOKENS", 20_000)
  # Compact before a model call when the last reported context size is above this. Windows differ per model.
  defp default(:compact_at_tokens), do: int("MOLT_COMPACT_AT_TOKENS", 100_000)

  defp int(var, fallback) do

    case System.get_env(var) do
      nil -> fallback
      text -> String.to_integer(text)
    end
  end
end
