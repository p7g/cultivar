defmodule Molt.Model do
  @moduledoc """
  The one function that asks a model what to do next.

  A backend takes a view built by `Molt.Context` and returns a reply in molt's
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
  @callback ping() :: :ok | {:error, term}
  @callback probe(view :: map) :: :ok | {:error, term}

  @doc "Asks the configured backend for the next reply, within the hourly budget."
  def complete(view) do
    with :ok <- Molt.Budget.spend(), do: backend().complete(view)
  end

  @doc "Checks that the backend can be reached. Makes a real, small call on a real backend."
  def ping do
    with :ok <- Molt.Budget.spend(), do: backend().ping()
  end

  @doc """
  Checks that the backend accepts a real conversation, by sending this view and
  discarding the short reply. A ping proves the API is reachable; this proves
  the client can still carry on a conversation that already has history.
  """
  def probe(view) do
    with :ok <- Molt.Budget.spend(), do: backend().probe(view)
  end

  @doc "The backend module in use."
  def backend do
    case Molt.Config.get(:backend) do
      "fake" -> Molt.Model.Fake
      "anthropic" -> Molt.Model.Anthropic
    end
  end
end
