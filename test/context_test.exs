defmodule Molt.ContextTest do
  use ExUnit.Case

  defp ev(type, body, source \\ "console", extra \\ %{}), do: %{"id" => Molt.Event.new_id(), "type" => type, "source" => source, "body" => body, "extra" => extra}

  test "an eval result is placed right after the reply that asked for it" do
    events = [
      ev("message", %{"text" => "go"}),
      ev("assistant", %{"text" => "", "evals" => [%{"id" => "e1", "code" => "1"}]}, "model"),
      ev("message", %{"text" => "arrived mid-turn"}),
      ev("eval_result", %{"id" => "e1", "ok" => true, "text" => "=> 1"}, "eval")
    ]

    assert [
             %{role: "user", text: "go"},
             %{role: "assistant", evals: [%{"id" => "e1"}]},
             %{role: "result", id: "e1", ok: true, text: "=> 1"},
             %{role: "user", text: "arrived mid-turn"}
           ] = Molt.Context.messages(events)
  end

  test "a message that arrived while the model was thinking is shown after its reply" do
    [first, second] = [ev("message", %{"text" => "first"}), ev("message", %{"text" => "second"})]
    reply = ev("assistant", %{"text" => "answer to first", "evals" => [], "seen" => first["id"]}, "model")

    assert ["first", "answer to first", "second"] = Enum.map(Molt.Context.messages([first, second, reply]), & &1.text)
  end

  test "a whole interleaved turn comes out in the order the model lived it" do
    m1 = ev("message", %{"text" => "m1"})
    a1 = ev("assistant", %{"text" => "", "evals" => [%{"id" => "e1", "code" => "1"}], "seen" => m1["id"]}, "model")
    m2 = ev("message", %{"text" => "m2"})
    r1 = ev("eval_result", %{"id" => "e1", "ok" => true, "text" => "=> 1"}, "eval")
    m3 = ev("message", %{"text" => "m3"})
    a2 = ev("assistant", %{"text" => "final", "evals" => [], "seen" => r1["id"]}, "model")

    assert [{"user", "m1"}, {"assistant", ""}, {"result", "=> 1"}, {"user", "m2"}, {"assistant", "final"}, {"user", "m3"}] =
             Enum.map(Molt.Context.messages([m1, a1, m2, r1, m3, a2]), &{&1.role, &1.text})
  end

  test "a message without text is still shown" do
    assert [%{role: "user", text: "{}"}] = Molt.Context.messages([ev("message", %{})])
  end

  test "an eval with no recorded result is shown as interrupted" do
    events = [ev("assistant", %{"text" => "", "evals" => [%{"id" => "e1", "code" => "1"}]}, "model")]
    assert [_, %{role: "result", id: "e1", ok: false, text: "This eval was interrupted" <> _}] = Molt.Context.messages(events)
  end

  test "the provider's raw blocks travel with the reply" do
    events = [ev("assistant", %{"text" => "hi", "evals" => []}, "model", %{"content" => [%{"type" => "text", "text" => "hi"}]})]
    assert [%{extra: %{"content" => [%{"type" => "text"}]}}] = Molt.Context.messages(events)
  end

  test "other sources and system events are labelled; unknown types are skipped" do
    events = [
      ev("message", %{"text" => "hi"}, "slack:T:C:1"),
      ev("event", %{"kind" => "push"}, "github"),
      ev("code_changed", %{"summary" => "added x", "commit" => "abc123"}, "promoter"),
      ev("error", %{"reason" => "nope"}, "loop"),
      ev("cancelled", %{}, "loop"),
      ev("cancel", %{}),
      ev("something_from_the_future", %{})
    ]

    assert [
             "[message from slack:T:C:1]\nhi",
             "[event from github]\n{\"kind\":\"push\"}",
             "[the system's code changed: added x (abc123)]",
             "[the previous turn ended with an error: nope]",
             "[the previous turn was cancelled]"
           ] = Enum.map(Molt.Context.messages(events), & &1.text)
  end

  test "the system prompt carries the prompt, the invariants, the notebook, a live map and the loop's facts" do
    system = Molt.Context.system("some-log", [ev("message", %{"text" => "x"})])
    assert system =~ "You are molt"
    assert system =~ "Source changes go through `Molt.Promoter` only"
    assert system =~ "# Notebook"
    assert system =~ "- Molt.Log: Append-only event logs, one JSON-lines file per log id.\n"
    assert system =~ "- Molt.Console: A plain-text console: the first interface, and the one to fall back on.\n"
    assert length(String.split(system, "# Invariants")) == 2
    assert system =~ "- log: some-log"
    assert system =~ "- tainted: false"
  end

  test "a tainted loop is told so" do
    assert Molt.Context.system("l", [ev("message", %{"text" => "x"}, "webhook")]) =~ "- tainted: true (eval is disabled for this loop)"
  end

  test "every module in the map has a description" do
    for line <- String.split(Molt.Context.system_map(), "\n") do
      assert line =~ ~r/^- Molt[\w.]*: \S/, "no description in: #{line}"
    end
  end
end
