defmodule Cultivar.Window do
  @moduledoc """
  How big a model's context window is, and so when a conversation is compacted: one threshold, `CULTIVAR_COMPACT_AT`.

  ## The setting

  `:compact_at` (environment `CULTIVAR_COMPACT_AT`, default `300000`) is a number of tokens (`300000`) or a share of the
  context window (`70%`). `parse/1` reads either. A value that is neither is replaced by the default.

  ## The window

  `lookup/1` gives the window of a model and where the figure came from, first match wins:

    1. `:context_window` (environment `CULTIVAR_CONTEXT_WINDOW`, tokens): `:setting`;
    2. the provider: `GET /v1/models/MODEL` on the gateway's socket (`:api_socket`) answers
       `{"id", "max_input_tokens": N | null, "max_tokens": M | null}` (404 for a model it does not know, 503 when it holds
       no key). Only for the `anthropic` backend with a gateway socket (the `openai` backend and the fake one have
       nothing to ask). Source `:provider`. An answer is asked for once per model per node: a figure, a 404 or a null
       (a 200 whose body is JSON without a usable figure). Failing to get an answer at all (the socket is not there, a
       timeout, a 503, any other status, a body that is not JSON) is not remembered as an answer: it is asked again,
       but no sooner than `:window_retry_ms` (environment `CULTIVAR_WINDOW_RETRY_MS`, default `300000`, five minutes)
       after the last attempt, and never on every call;
    3. what a "prompt too long" error revealed (`learn/1`): only when the error states the maximum, in the form
       `N tokens > M maximum` (Anthropic's wording; the format is not guessed at beyond that). Source `:error`.

  Answers with a figure are remembered in `context_windows.json` in the data directory
  (`{"MODEL": {"provider": N, "error": M}}`), and in memory, loaded from that file on first use, so a restarted node
  does not ask again. That the gateway answered "no figure" (404, null) is remembered in memory only, for the life of
  the node; so is the time of the last failed attempt. Nothing here ever raises or blocks a turn for long (one
  attempt is bounded by a few seconds, and only one process makes it): a failure of any kind means "unknown".

  ## The threshold

  `threshold/1`, in tokens: a number of tokens is the threshold, except that it is never above 90% of a window that
  is known. Only a share needs the window: a share is taken of the known window, and with an unknown window it falls
  back to `#{100_000}` tokens, which the node says once per model in its log (not on every call). So with the default
  `300000` and no window known the threshold is 300000. If that is more than the model takes, the "prompt too long"
  path compacts with a reduced request, and an error that states the maximum teaches the window (`learn/1`), after
  which the 90% cap applies. `Cultivar.Compact.size_due?/1` uses it.
  """

  require Logger

  @fallback 100_000
  @default 300_000
  @cap_percent 90
  @file_name "context_windows.json"
  @default_retry_ms 300_000

  @doc "The tokens used for the threshold when the window is not known."
  def fallback, do: @fallback

  @doc "The default of `:window_retry_ms`: how long after a failed attempt the gateway is asked again."
  def default_retry_ms, do: @default_retry_ms

  @doc "The default of `:compact_at`."
  def default, do: @default

  @doc """
  Reads a `CULTIVAR_COMPACT_AT` value: `{:tokens, n}` for `300000` (or an integer), `{:percent, p}` for `70%` (more than 0,
  at most 100), `:error` for anything else.
  """
  def parse(n) when is_integer(n) and n > 0, do: {:tokens, n}
  def parse({:tokens, n} = term) when is_integer(n) and n > 0, do: term
  def parse({:percent, p} = term) when is_number(p) and p > 0 and p <= 100, do: term

  def parse(text) when is_binary(text) do
    text = String.trim(text)

    case Integer.parse(text) do
      {n, ""} when n > 0 ->
        {:tokens, n}

      _ ->
        with true <- String.ends_with?(text, "%"),
             {p, ""} <- text |> String.trim_trailing("%") |> String.trim() |> Float.parse(),
             true <- p > 0 and p <= 100 do
          {:percent, if(p == trunc(p), do: trunc(p), else: p)}
        else
          _ -> :error
        end
    end
  end

  def parse(_), do: :error

  @doc "The `:compact_at` setting as `{:tokens, n}` or `{:percent, p}` (the default if it is not valid)."
  def setting do
    case parse(Cultivar.Config.get(:compact_at)) do
      :error -> {:tokens, @default}
      parsed -> parsed
    end
  end

  # -- the window ---------------------------------------------------------------

  @doc """
  `{window_tokens, source}` for a model (default: the configured one): source is `:setting`, `:provider` or `:error`,
  or `{nil, :unknown}`. May ask the gateway, once per model.
  """
  def lookup(model \\ Cultivar.Config.get(:model_id)) do
    case Cultivar.Config.get(:context_window) do
      n when is_integer(n) and n > 0 -> {n, :setting}
      _ -> from_memory(model)
    end
  rescue
    _ -> {nil, :unknown}
  catch
    _, _ -> {nil, :unknown}
  end

  defp from_memory(model) do
    entry = entry(model)

    entry =
      if is_integer(entry["provider"]) or not ask_due?(model) do
        entry
      else
        ask_once(model)
        entry(model)
      end

    cond do
      is_integer(entry["provider"]) -> {entry["provider"], :provider}
      is_integer(entry["error"]) -> {entry["error"], :error}
      true -> {nil, :unknown}
    end
  end

  # Only one process asks; the others wait for it and read what it found. What was found is an answer (kept: asked
  # once) or a failure (only the time of the attempt is kept, so that it is not repeated before `:window_retry_ms`).
  defp ask_once(model) do
    :global.trans({{__MODULE__, model}, self()}, fn ->
      if ask_due?(model) do
        case query(model) do
          {:answer, n} ->
            :persistent_term.put({__MODULE__, :asked, model}, true)
            if is_integer(n), do: remember(model, "provider", n)

          :failed ->
            :persistent_term.put({__MODULE__, :failed_at, model}, System.monotonic_time(:millisecond))
        end
      end
    end, [node()])
  end

  # Not due once it has been answered, nor within the retry interval after a failed attempt.
  defp ask_due?(model) do
    if :persistent_term.get({__MODULE__, :asked, model}, false) do
      false
    else
      case :persistent_term.get({__MODULE__, :failed_at, model}, nil) do
        nil -> true
        at -> System.monotonic_time(:millisecond) - at >= retry_ms()
      end
    end
  end

  defp retry_ms do

    case Cultivar.Config.get(:window_retry_ms) do
      n when is_integer(n) and n >= 0 -> n
      _ -> @default_retry_ms
    end
  end

  @doc """
  Asks the gateway about a model: the `max_input_tokens` it reports, or nil (no gateway, the wrong backend, 404, 503,
  null, an unreadable answer, a timeout: all mean "do not know"). Never raises. `query/1` tells an answer from a failure.
  """
  def ask_provider(model) do
    case query(model) do
      {:answer, n} -> n
      :failed -> nil
    end
  end

  @doc """
  `{:answer, n}` (n is the figure, or nil: the model has none, the API does not know it, or there is nothing to ask)
  or `:failed` (no answer was obtained: no connection, a timeout, a 503 or any other status than 200 and 404, a
  body that is not JSON). Never raises.
  """
  def query(model) do
    socket = Cultivar.Config.get(:api_socket)

    if Cultivar.Config.get(:backend) == "anthropic" and is_binary(socket) and is_binary(model) and model =~ ~r/\A[A-Za-z0-9._:-]{1,100}\z/ do
      # The same way `Cultivar.Model.Anthropic` talks to the gateway: the host name is ignored, the socket file is used.
      :inets.start(:httpc, profile: :cultivar_gateway)
      :ok = :httpc.set_options([ipfamily: :local, unix_socket: String.to_charlist(socket)], :cultivar_gateway)
      url = String.to_charlist("http://gateway/v1/models/" <> model)

      case :httpc.request(:get, {url, []}, [timeout: 5_000, connect_timeout: 3_000], [body_format: :binary], :cultivar_gateway) do
        {:ok, {{_, 200, _}, _headers, body}} ->
          case JSON.decode(body) do
            {:ok, %{"max_input_tokens" => n}} when is_integer(n) and n > 0 -> {:answer, n}
            {:ok, _} -> {:answer, nil}
            _ -> :failed
          end

        {:ok, {{_, 404, _}, _headers, _body}} ->
          {:answer, nil}

        _ ->
          :failed
      end
    else
      {:answer, nil}
    end
  rescue
    _ -> :failed
  catch
    _, _ -> :failed
  end

  @doc """
  Called with the reason of a failed model call. If it is a "prompt too long" error that states the maximum
  (`N tokens > M maximum`), remembers M as this model's window; otherwise learns nothing. Always returns `:ok`.
  """
  def learn(reason, model \\ Cultivar.Config.get(:model_id)) do
    with true <- Cultivar.Compact.too_long?(reason),
         {:http, _status, body} <- reason,
         max when is_integer(max) and max > 0 <- stated_maximum(body) do
      remember(model, "error", max)
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc "The maximum an error body states (`... N tokens > M maximum`), or nil."
  def stated_maximum(body) when is_binary(body) do
    case Regex.run(~r/\d[\d,]*\s+tokens?\s*>\s*(\d[\d,]*)\s+maximum/i, body) do
      [_, max] -> max |> String.replace(",", "") |> String.to_integer()
      _ -> nil
    end
  end

  def stated_maximum(_), do: nil

  # -- memory and file ------------------------------------------------------------

  defp path, do: Path.join(Cultivar.Config.get(:data_dir), @file_name)

  defp memory_key, do: {__MODULE__, :entries, path()}

  defp entries do
    key = memory_key()

    case :persistent_term.get(key, nil) do
      nil ->
        loaded = read_file()
        :persistent_term.put(key, loaded)
        loaded

      loaded ->
        loaded
    end
  end

  defp entry(model), do: Map.get(entries(), model, %{})

  defp read_file do
    with {:ok, text} <- File.read(path()),
         {:ok, %{"models" => %{} = models}} <- JSON.decode(text) do
      for {model, %{} = e} <- models, into: %{}, do: {model, Map.take(e, ["provider", "error"])}
    else
      _ -> %{}
    end
  end

  defp remember(model, source, n) do
    :global.trans({{__MODULE__, :file}, self()}, fn ->
      # Read again: another process (or a restart) may have written since.
      :persistent_term.erase(memory_key())
      current = entries()
      updated = Map.update(current, model, %{source => n}, &Map.put(&1, source, n))

      if updated != current do
        File.mkdir_p!(Path.dirname(path()))
        tmp = path() <> ".tmp"
        File.write!(tmp, JSON.encode!(%{"models" => updated}))
        File.rename!(tmp, path())
        :persistent_term.put(memory_key(), updated)
      end
    end, [node()])

    :ok
  end

  @doc "Forgets what this node holds in memory (what was asked, what was loaded, what was logged). The file stays. For tests."
  def reset do
    for {{__MODULE__, _, _} = key, _} <- :persistent_term.get(), do: :persistent_term.erase(key)
    :ok
  end

  # -- the threshold ----------------------------------------------------------------

  @doc """
  The size, in tokens, above which a conversation is compacted: `%{model, window, source, tokens, setting, how}`.
  `how` is `:as_set`, `:capped` (a token setting above 90% of the window), `:share` (a percentage of the window),
  `:as_set_unknown` (a token setting, window unknown: used as it is) or `:fallback` (a percentage, window unknown:
  #{@fallback} tokens). Logs once per model when it falls back.
  """
  def threshold(model \\ Cultivar.Config.get(:model_id)) do
    {window, source} = lookup(model)
    setting = setting()

    {tokens, how} =
      case {setting, window} do
        {{:tokens, n}, nil} -> {n, :as_set_unknown}
        {{:percent, _}, nil} -> {@fallback, :fallback}
        {{:tokens, n}, w} -> if n > div(w * @cap_percent, 100), do: {div(w * @cap_percent, 100), :capped}, else: {n, :as_set}
        {{:percent, p}, w} -> {trunc(w * p / 100), :share}
      end

    if how == :fallback, do: log_fallback_once(model)
    %{model: model, window: window, source: source, tokens: max(tokens, 1), setting: setting, how: how}
  end

  defp log_fallback_once(model) do
    key = {__MODULE__, :logged, model}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)

      Logger.warning(
        "context window of model #{model} unknown (CULTIVAR_CONTEXT_WINDOW not set, the provider gave none, no error stated one): " <>
          "compacting at #{@fallback} tokens"
      )
    end
  end

  @doc "The threshold in tokens."
  def tokens(model \\ Cultivar.Config.get(:model_id)), do: threshold(model).tokens

  # -- the console's /context ---------------------------------------------------------

  @doc """
  What `/context` shows: the model, its window and where that figure came from, the threshold in tokens, and the
  context size the last model call of the conversation reported (`events`; nil if no conversation is attached).
  """
  def report(events) do
    t = threshold()

    window =
      case t.source do
        :setting -> "#{t.window} tokens (CULTIVAR_CONTEXT_WINDOW)"
        :provider -> "#{t.window} tokens (from the provider, through the gateway)"
        :error -> "#{t.window} tokens (learned from a prompt-too-long error)"
        :unknown -> "unknown (not set in CULTIVAR_CONTEXT_WINDOW, the provider gave none, no error has stated one)"
      end

    setting =
      case t.setting do
        {:tokens, n} -> "#{n} tokens"
        {:percent, p} -> "#{p}%"
      end

    how =
      case t.how do
        :as_set -> "CULTIVAR_COMPACT_AT #{setting}"
        :as_set_unknown -> "CULTIVAR_COMPACT_AT #{setting}, as set; the window is unknown, so there is no cap"
        :capped -> "CULTIVAR_COMPACT_AT #{setting}, capped at 90% of the window"
        :share -> "#{setting} of the window"
        :fallback -> "CULTIVAR_COMPACT_AT #{setting} is a share and needs the window, which is unknown; the fallback"
      end

    size =
      cond do
        events == nil -> "no conversation attached"
        size = Cultivar.Compact.last_size(events) -> "#{size} tokens"
        true -> "none yet (no model call has reported one since the start or the last compaction)"
      end

    Enum.join(
      [
        "model: #{t.model}",
        "window: #{window}",
        "compacts at: #{t.tokens} tokens (#{how})",
        "last call reported: #{size}"
      ],
      "\n"
    )
  end
end
