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

  test "the system prompt carries the prompt, the invariants and the loop's facts, but not the notebook or the map" do
    system = Molt.Context.system("some-log", [ev("message", %{"text" => "x"})])
    assert system =~ "You are molt"
    assert system =~ "Source changes go through `Molt.Promoter` only"
    assert length(String.split(system, "# Invariants")) == 2
    assert system =~ "- log: some-log"
    assert system =~ "- tainted: false"
    refute system =~ "- root:"

    # Only a pointer to the notebook and the map, with how to read them.
    assert system =~ "## The notebook and the system map"
    assert system =~ "NOTEBOOK.md"
    assert system =~ "Molt.Context.system_map/0"
    assert system =~ "read it"
    refute system =~ "# System map"
    refute system =~ "- Molt.Log: Append-only"
    refute system =~ File.read!(Path.join(Molt.Config.get(:root), "NOTEBOOK.md")) |> String.trim()
  end

  test "the shared system prompt does not change with the notebook or with the modules" do
    original = Application.fetch_env(:molt, :root)
    root = Path.join(System.tmp_dir!(), "molt-ctx-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(root, "priv"))
    File.mkdir_p!(Path.join(root, "kernel"))
    File.write!(Path.join(root, "priv/prompt.md"), "prompt")
    File.write!(Path.join(root, "kernel/INVARIANTS.md"), "invariants")

    try do
      Application.put_env(:molt, :root, root)
      File.write!(Path.join(root, "NOTEBOOK.md"), "one lesson")
      {before, _} = Molt.Context.system_parts("l", [])
      File.write!(Path.join(root, "NOTEBOOK.md"), "one lesson\n- and another")
      {later, _} = Molt.Context.system_parts("l", [])
      assert before == later
      assert before == "prompt\n\ninvariants"
    after
      case original do
        {:ok, value} -> Application.put_env(:molt, :root, value)
        :error -> Application.delete_env(:molt, :root)
      end

      File.rm_rf!(root)
    end
  end

  test "the code_changed note lists the changed files and says what to read again" do
    note = fn body -> Molt.Context.messages([ev("code_changed", body, "promoter")]) |> hd() |> Map.fetch!(:text) end

    assert note.(%{"summary" => "s", "commit" => "c", "files" => ["test/a_test.exs"]}) ==
             "[the system's code changed: s (c). Files changed: test/a_test.exs.]"

    text = note.(%{"summary" => "s", "commit" => "c", "files" => ["NOTEBOOK.md", "lib/molt/x.ex"]})
    assert text =~ "Files changed: NOTEBOOK.md, lib/molt/x.ex."
    assert text =~ "The notebook changed: read it again."
    assert text =~ "Molt.Context.system_map/0"

    only_lib = note.(%{"summary" => "s", "commit" => "c", "files" => ["lib/molt/x.ex"]})
    refute only_lib =~ "notebook"
    assert only_lib =~ "system_map"
  end

  test "a long list of changed files is cut, and notes without a list still read as before" do
    files = for i <- 1..45, do: "test/t#{i}.exs"
    text = Molt.Context.messages([ev("code_changed", %{"summary" => "s", "commit" => "c", "files" => files}, "promoter")]) |> hd() |> Map.fetch!(:text)
    assert text =~ "test/t40.exs, and 5 more."
    refute text =~ "test/t41.exs"

    for body <- [%{"summary" => "s", "commit" => "c"}, %{"summary" => "s", "commit" => "c", "files" => []}] do
      assert [%{text: "[the system's code changed: s (c)]"}] = Molt.Context.messages([ev("code_changed", body, "promoter")])
    end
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
