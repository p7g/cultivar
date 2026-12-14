defmodule Cultivar.Config do
  @moduledoc "Runtime settings: application env first, then environment variables, then defaults."

  @doc "Returns the value of a setting."
  def get(key) do
    case Application.fetch_env(:cultivar, key) do
      {:ok, value} -> value
      :error -> default(key)
    end
  end

  # The directory holding the source checkout the node runs from.
  defp default(:root), do: Path.expand(System.get_env("CULTIVAR_ROOT") || File.cwd!())
  # Logs, worktrees and the heartbeat file.
  defp default(:data_dir), do: Path.expand(System.get_env("CULTIVAR_DATA") || "data", get(:root))
  # "anthropic", "openai" (Chat Completions) or "fake".
  defp default(:backend), do: System.get_env("CULTIVAR_BACKEND") || "anthropic"
  defp default(:model_id), do: System.get_env("CULTIVAR_MODEL_ID") || "claude-sonnet-5-5"
  defp default(:api_base), do: System.get_env("CULTIVAR_API_BASE") || if(get(:backend) == "openai", do: "https://api.openai.com/v1", else: "https://api.anthropic.com")
  defp default(:api_key), do: System.get_env("ANTHROPIC_API_KEY")
  # The key for the "openai" backend when it connects directly (with a gateway no key is sent).
  defp default(:openai_api_key), do: System.get_env("CULTIVAR_API_KEY")
  # The gateway's socket file. When set, model calls go there and no key is ever sent.
  defp default(:api_socket), do: System.get_env("CULTIVAR_API_SOCKET")
  # The console listens on a localhost port (0 turns that off) and, if set, on a socket file.
  defp default(:console_port), do: int("CULTIVAR_CONSOLE_PORT", 4040)
  defp default(:console_socket), do: System.get_env("CULTIVAR_CONSOLE_SOCKET")
  defp default(:heartbeat_ms), do: int("CULTIVAR_HEARTBEAT_MS", 5_000)
  defp default(:max_calls_per_hour), do: int("CULTIVAR_MAX_CALLS_PER_HOUR", 200)
  defp default(:max_steps_per_turn), do: int("CULTIVAR_MAX_STEPS_PER_TURN", 50)
  # The output limit (max_tokens) of a model reply; nil means "not set". The Anthropic backend needs one and
  # sends 16000 when this is nil; the Chat Completions backend sends none. Environment: CULTIVAR_MAX_OUTPUT_TOKENS.
  defp default(:max_output_tokens) do
    case System.get_env("CULTIVAR_MAX_OUTPUT_TOKENS") do
      nil -> nil
      text -> String.to_integer(text)
    end
  end

  # The unit of the pause before a model call is tried again (see `Cultivar.Model.retry_pause/1`): the pause is attempt² times this.
  # Tests set it to a few milliseconds so that none of them waits for seconds.
  defp default(:retry_base_ms), do: int("CULTIVAR_RETRY_BASE_MS", 2_000)

  defp default(:eval_timeout_ms), do: int("CULTIVAR_EVAL_TIMEOUT_MS", 300_000)
  defp default(:eval_max_heap_mb), do: int("CULTIVAR_EVAL_MAX_HEAP_MB", 512)
  defp default(:subprocess_timeout_ms), do: int("CULTIVAR_SUBPROCESS_TIMEOUT_MS", 600_000)

  # Context compaction (see `Cultivar.Compact`). Tokens are estimated from characters where nothing better is known (see `Cultivar.Compact.tokens_per_char/1`, which calibrates against the size the last call reported).
  # How much of the newest conversation stays verbatim when the older part is replaced by a summary.
  defp default(:compact_keep_tokens), do: int("CULTIVAR_COMPACT_KEEP_TOKENS", 20_000)
  # The size of the request that writes a summary when the whole view cannot be sent (the prompt was too long, or
  # a summary call was refused as too long): the covered part of the conversation, each message cut to its first and last
  # lines, oldest cut hardest, until it fits in this many tokens (not counting the system prompt and the instruction).
  defp default(:compact_summary_budget_tokens), do: int("CULTIVAR_COMPACT_SUMMARY_BUDGET_TOKENS", 60_000)
  # Compact before a model call when the last reported context size is above this: tokens ("300000") or a share of
  # the context window ("70%"). Default 300000. See `Cultivar.Window`, which also says how the window is found.
  defp default(:compact_at) do
    case System.get_env("CULTIVAR_COMPACT_AT") do
      nil -> {:tokens, Cultivar.Window.default()}
      text -> with :error <- Cultivar.Window.parse(text), do: {:tokens, Cultivar.Window.default()}
    end
  end

  # How long after a failed question to the gateway about the model's window it may be asked again, in ms
  # (CULTIVAR_WINDOW_RETRY_MS, default 300000). See `Cultivar.Window`.
  defp default(:window_retry_ms), do: int("CULTIVAR_WINDOW_RETRY_MS", Cultivar.Window.default_retry_ms())

  # The context window in tokens, if the owner states it (it then overrides what the provider says); nil if not set.
  defp default(:context_window) do
    case System.get_env("CULTIVAR_CONTEXT_WINDOW") do
      nil -> nil
      text -> with {n, ""} when n > 0 <- Integer.parse(String.trim(text)), do: n, else: (_ -> nil)
    end
  end

  # How long the Anthropic prompt cache keeps what it has stored: "5m" (the API's default) or "1h".
  # With "1h" every breakpoint asks for `ttl: "1h"`, which is dearer to write but outlasts a quiet hour.
  defp default(:cache_ttl), do: System.get_env("CULTIVAR_CACHE_TTL") || "5m"
  # The same lifetime in milliseconds. Derived from :cache_ttl; set directly only to test with short ones.
  defp default(:cache_ttl_ms), do: if(get(:cache_ttl) == "1h", do: 3_600_000, else: 300_000)

  # Idle compaction (see `Cultivar.Compact`): compact just before the cache would expire, so the summary
  # call still reads the whole prefix at the cached price. On by default only with the "1h" lifetime
  # (with 5 minutes it would run after every turn), and never by default for the openai backend,
  # whose cache has no lifetime we know of. "on" or "off" in the environment.
  defp default(:idle_compact) do
    case System.get_env("CULTIVAR_IDLE_COMPACT") do
      "on" -> true
      "off" -> false
      _ -> get(:cache_ttl) == "1h" and get(:backend) != "openai"
    end
  end

  # How long before the cache lifetime ends (counted from the start of the last model call) the timer fires.
  defp default(:idle_compact_margin_ms), do: int("CULTIVAR_IDLE_COMPACT_MARGIN_MS", 120_000)
  # Idle compaction only happens if the last reported context size is above this.
  defp default(:idle_compact_floor_tokens), do: int("CULTIVAR_IDLE_COMPACT_FLOOR_TOKENS", 30_000)

  # Cluster (see `Cultivar.Cluster`). Without a name the node is not in a cluster and nothing below is used.
  # This node's own name, from CULTIVAR_NODE_NAME (the kernel's launcher sets it).
  defp default(:node_name), do: System.get_env("CULTIVAR_NODE_NAME")
  # The peers' names, from CULTIVAR_NODE_PEERS (comma-separated). A name is the node cultivar@NAME.cultivar; a name with an @ is taken as a whole node name.
  defp default(:node_peers), do: (System.get_env("CULTIVAR_NODE_PEERS") || "") |> String.split(",", trim: true) |> Enum.map(&String.trim/1)
  # How often a peer that is not connected is tried again, in ms (CULTIVAR_CLUSTER_RETRY_MS).
  defp default(:cluster_retry_ms), do: int("CULTIVAR_CLUSTER_RETRY_MS", 5_000)
  # The time limit of a plain call to a peer (asking its commit, say), in ms (CULTIVAR_CLUSTER_CALL_MS).
  defp default(:cluster_call_ms), do: int("CULTIVAR_CLUSTER_CALL_MS", 5_000)

  # How long a promotion waits for the cluster-wide promotion lock before failing, in ms (CULTIVAR_CLUSTER_LOCK_MS).
  defp default(:cluster_lock_ms), do: int("CULTIVAR_CLUSTER_LOCK_MS", 300_000)
  # How long the promoting node waits for one peer to check and load a commit (smoke test, unit tests, load), in ms (CULTIVAR_CLUSTER_ADOPT_MS).
  defp default(:cluster_adopt_ms), do: int("CULTIVAR_CLUSTER_ADOPT_MS", 600_000)
  # How often a node compares its commit with every connected peer's, besides when a peer connects, in ms (CULTIVAR_CLUSTER_SYNC_MS).
  defp default(:cluster_sync_ms), do: int("CULTIVAR_CLUSTER_SYNC_MS", 60_000)
  # What a peer does to check a commit it is offered: `:real` runs the smoke test and the unit tests in fresh VMs.
  # Only tests set anything else (see `Cultivar.Promoter.adopt/2`); there is no environment variable on purpose.
  defp default(:adopt_checks), do: :real

  defp int(var, fallback) do

    case System.get_env(var) do
      nil -> fallback
      text -> String.to_integer(text)
    end
  end
end
