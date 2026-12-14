defmodule Cultivar.Model do
  @moduledoc """
  The one function that asks a model what to do next.

  A backend takes a view built by `Cultivar.Context` and returns a reply in cultivar's
  own shape. Provider wire formats never leave the backend module.

  View: `%{system: text, messages: [message]}`, optionally with `system_shared: text`
  (a leading part of `system` that is identical across loops, which a backend may
  cache separately), where a message is one of

      %{role: "user", text: text}
      %{role: "assistant", text: text, evals: [%{"id" => _, "code" => _}], extra: map}
      %{role: "result", id: eval_id, ok: boolean, text: text}

  Reply: `%{text: text, evals: [%{"id" => _, "code" => _}], extra: map}`.
  """

  @callback complete(view :: map) :: {:ok, map} | {:error, term}

  @doc """
  How long a backend waits before trying a failed call again, in milliseconds: attempt² times the `:retry_base_ms`
  setting, so 2 s, 8 s and 18 s after the first, second and third attempt. Both backends use it.
  """
  def retry_pause(attempt), do: attempt * attempt * Cultivar.Config.get(:retry_base_ms)

  @doc "Asks the configured backend for the next reply, within the hourly budget."
  def complete(view) do
    with :ok <- Cultivar.Budget.spend() do
      case backend().complete(view) do
        {:error, reason} = error ->
          # A "prompt too long" error that states the maximum tells us the window (see `Cultivar.Window`).
          Cultivar.Window.learn(reason)
          error

        ok ->
          ok
      end
    end
  end

  @doc """
  The size, in tokens, of the context of the call that produced a reply, in one
  number that means the same for every backend: Anthropic's input plus cache read
  plus cache write tokens, or Chat Completions' `prompt_tokens`. Takes a reply's
  `extra` (as stored in an `assistant` event) and returns nil if it has no usage.
  Derived from the usage, so it also works for events written before it was recorded.
  """
  def context_size(%{"usage" => %{} = usage}) do
    cond do
      is_integer(usage["prompt_tokens"]) ->
        usage["prompt_tokens"]

      is_integer(usage["input_tokens"]) ->
        usage["input_tokens"] + int(usage["cache_read_input_tokens"]) + int(usage["cache_creation_input_tokens"])

      true ->
        nil
    end
  end

  def context_size(_), do: nil

  defp int(n) when is_integer(n), do: n
  defp int(_), do: 0

  @doc """
  True if a reply (its `extra`, as stored in an `assistant` event) was cut off at the output limit.
  Both backends set `extra["truncated"]` to true in that case (Anthropic: `stop_reason` "max_tokens";
  Chat Completions: `finish_reason` "length") and leave the key out otherwise. A cut-off reply is never
  acted on: see `Cultivar.Loop` and `Cultivar.Context`.
  """
  def truncated?(%{"truncated" => true}), do: true
  def truncated?(_), do: false

  @doc "The backend module in use."

  def backend do
    case Cultivar.Config.get(:backend) do
      "fake" -> Cultivar.Model.Fake
      "anthropic" -> Cultivar.Model.Anthropic
      "openai" -> Cultivar.Model.OpenAI
    end
  end
end
