defmodule Molt.Model.Fake do
  @moduledoc """
  A scripted stand-in for a model, used by the tests and the frozen smoke test.

  It looks only at the last message in the view, skipping the system's own
  bracketed notes (such as "[the system's code changed ...]"):

    * an eval result            -> replies `done: <the result text>`
    * `eval: <code>`            -> asks for that code to be evaluated
    * `sleep: <ms>`             -> waits, then replies `slept`
    * `fail`                    -> returns an error
    * anything else             -> replies `echo: <the text>`
  """
  @behaviour Molt.Model

  @impl true
  def complete(%{messages: messages}) do
    # A message from another source arrives with a header line; the script ignores it.
    last =
      case messages |> Enum.reverse() |> Enum.find(&(not match?(%{role: "user", text: "[the " <> _}, &1))) do
        %{role: "user", text: text} = message -> %{message | text: String.replace(text, ~r/\A\[message from [^\]]*\]\n/, "")}
        other -> other
      end

    case last do
      %{role: "result", text: text} -> reply("done: " <> text)
      %{role: "user", text: "eval: " <> code} -> reply("", [%{"id" => "fake-" <> Molt.Event.new_id(), "code" => code}])
      %{role: "user", text: "sleep: " <> ms} -> (Process.sleep(String.to_integer(String.trim(ms))); reply("slept"))
      %{role: "user", text: "fail"} -> {:error, :fake_failure}
      %{role: "user", text: text} -> reply("echo: " <> text)
      _ -> reply("echo:")
    end
  end

  @impl true
  def ping, do: :ok

  @impl true
  def probe(_view), do: :ok

  defp reply(text, evals \\ []), do: {:ok, %{text: text, evals: evals, extra: %{}}}
end
