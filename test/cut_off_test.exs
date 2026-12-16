defmodule Cultivar.CutOffTest do
  # Issue 11: a reply cut off at the output limit used to end the turn silently.
  use ExUnit.Case

  alias Cultivar.Model.{Anthropic, OpenAI}

  defp assistants(events), do: Enum.filter(events, &(&1["type"] == "assistant"))

  test "cut off with no content: the turn goes on with a note, and the next reply ends it" do
    log = T.log()
    T.message(log, "cutoff")
    events = T.await(log, &(Enum.any?(&1, fn e -> e["body"]["text"] == "continued" end) && &1))
    assert T.types(events) == ["message", "assistant", "assistant"]
    assert [%{"extra" => %{"truncated" => true}}, %{"body" => %{"text" => "continued"}}] = assistants(events)

    # The second call was shown the note, in the place a user message would go.
    messages = Cultivar.Context.messages(Enum.take(events, 2))
    assert [%{role: "user", text: "cutoff"}, %{role: "assistant"}, %{role: "user", text: note}] = messages
    assert note == Cultivar.Context.cut_off_note()
    assert note =~ "cut off at the output limit"
    assert note =~ "more briefly"
    assert note =~ "several evals"
  end

  test "cut off with an eval call: nothing is run, the eval gets a failed result, and the turn goes on" do
    log = T.log()
    marker = Path.join(System.tmp_dir!(), "cultivar-cutoff-#{System.unique_integer([:positive])}")
    T.message(log, "cutoff-eval: File.write!(#{inspect(marker)}, \"ran\")")
    events = T.await(log, &(Enum.any?(&1, fn e -> e["body"]["text"] == "continued" end) && &1))

    assert T.types(events) == ["message", "assistant", "eval_result", "assistant"]
    refute File.exists?(marker)
    assert [_, %{"body" => %{"evals" => [%{"id" => id}]}}, %{"source" => "eval", "body" => %{"id" => id, "ok" => false, "text" => text}}, _] = events
    assert text =~ "cut off at the output limit"
    assert text =~ "nothing in the reply was run"

    # The view: reply, its failed result, then the note.
    assert [%{role: "user"}, %{role: "assistant"}, %{role: "result", ok: false}, %{role: "user", text: "[your previous reply was cut off" <> _}] = Cultivar.Context.messages(Enum.take(events, 3))
  end

  test "two cut-offs in a row end the turn with an error, and it does not loop" do
    log = T.log()
    T.message(log, "cutoff-twice")
    T.await(log, &(Enum.any?(&1, fn e -> e["type"] == "error" end) && &1))
    Process.sleep(100)
    events = Cultivar.Log.read(log)
    assert T.types(events) == ["message", "assistant", "assistant", "error"]
    assert [%{"body" => %{"reason" => reason, "seen" => seen}}] = Enum.filter(events, &(&1["type"] == "error"))
    assert reason =~ "cut off at the output limit"
    assert reason =~ "twice in a row"
    assert seen == List.last(Enum.take(events, 3))["id"]
    refute Cultivar.Loop.pending?(events)

    # A new message starts a new turn.
    T.message(log, "hello")
    assert T.await(log, &(T.texts(&1) |> Enum.member?("echo: hello")))
  end

  test "a normal reply is unaffected" do
    log = T.log()
    T.message(log, "hello")
    events = T.await(log, &(T.texts(&1) == ["echo: hello"] && &1))
    assert T.types(events) == ["message", "assistant"]
    assert [_, %{"extra" => extra}] = events
    refute Map.has_key?(extra, "truncated")
    refute Enum.any?(Cultivar.Context.messages(events), &match?(%{text: "[your previous reply" <> _}, &1))
    # and an ordinary eval still runs
    log2 = T.log()
    T.message(log2, "eval: 1 + 1")
    assert T.await(log2, &(T.texts(&1) == ["done: => 2"]))
  end

  test "a message that arrives between two cut-offs lets the second one be answered" do
    # The error is for two cut-offs with nothing new between them; with new input a further call is fine.
    log = T.log()
    events = [
      Cultivar.Event.new(log, "console", "message", %{"text" => "cutoff"}),
      Cultivar.Event.new(log, "model", "assistant", %{"text" => "", "evals" => [], "seen" => nil}, %{"extra" => %{"truncated" => true}}),
      Cultivar.Event.new(log, "console", "message", %{"text" => "cutoff"})
    ]

    assert Cultivar.Loop.pending?(events)
    assert Cultivar.Loop.pending?(Enum.take(events, 2))
  end

  test "pending?: a cut-off reply with nothing to run is pending until an error or a later reply" do
    log = T.log()
    m = Cultivar.Event.new(log, "console", "message", %{"text" => "x"})
    cut = Cultivar.Event.new(log, "model", "assistant", %{"text" => "", "evals" => [], "seen" => m["id"]}, %{"extra" => %{"truncated" => true}})
    assert Cultivar.Loop.pending?([m, cut])
    err = Cultivar.Event.new(log, "loop", "error", %{"reason" => "r", "seen" => cut["id"]})
    refute Cultivar.Loop.pending?([m, cut, err])
  end

  describe "the backends report it the same way" do
    test "Anthropic: stop_reason max_tokens" do
      cut = Anthropic.from_wire(%{"content" => [%{"type" => "thinking", "thinking" => "hm", "signature" => "s"}], "stop_reason" => "max_tokens", "usage" => %{}})
      assert %{text: "", evals: [], extra: %{"truncated" => true}} = cut
      assert Cultivar.Model.truncated?(cut.extra)
      ok = Anthropic.from_wire(%{"content" => [%{"type" => "text", "text" => "hi"}], "stop_reason" => "end_turn", "usage" => %{}})
      refute Cultivar.Model.truncated?(ok.extra)
    end

    test "Chat Completions: finish_reason length" do
      body = fn reason -> %{"choices" => [%{"finish_reason" => reason, "message" => %{"role" => "assistant", "content" => nil, "reasoning_content" => "hm"}}], "usage" => %{}} end
      assert {:ok, cut} = OpenAI.from_wire(body.("length"))
      assert Cultivar.Model.truncated?(cut.extra)
      assert {:ok, ok} = OpenAI.from_wire(body.("stop"))
      refute Cultivar.Model.truncated?(ok.extra)
    end
  end

  describe "requests both providers accept" do
    @sha Anthropic.system_sha("sys")

    test "Anthropic: a reply of reasoning blocks only goes back as plain text, without reasoning, before the note" do
      content = [%{"type" => "thinking", "thinking" => "cut in the mid", "signature" => "sig"}]
      view = %{system: "sys", messages: [%{role: "user", text: "go"}, %{role: "assistant", text: "", evals: [], extra: %{"content" => content, "truncated" => true, "system_sha" => @sha, "tools_sha" => Anthropic.tools_sha()}}, %{role: "user", text: Cultivar.Context.cut_off_note()}]}
      assert [%{"role" => "user"}, %{"role" => "assistant", "content" => [%{"type" => "text", "text" => "(empty)"}]}, %{"role" => "user", "content" => [%{"type" => "text", "text" => "[your previous" <> _}]}] = Anthropic.to_wire(view)["messages"]
    end

    test "Anthropic: a cut-off reply with a tool call keeps the call, so its failed result has something to answer" do
      content = [%{"type" => "thinking", "thinking" => "..", "signature" => "s"}, %{"type" => "text", "text" => ""}, %{"type" => "tool_use", "id" => "t1", "name" => "eval", "input" => %{}}]
      view = %{system: "sys", messages: [%{role: "user", text: "go"}, %{role: "assistant", text: "", evals: [%{"id" => "t1", "code" => ""}], extra: %{"content" => content, "truncated" => true, "system_sha" => @sha, "tools_sha" => Anthropic.tools_sha()}}, %{role: "result", id: "t1", ok: false, text: "error: not run"}, %{role: "user", text: Cultivar.Context.cut_off_note()}]}
      assert [_, %{"role" => "assistant", "content" => [%{"type" => "tool_use", "id" => "t1"}]}, %{"role" => "user", "content" => [%{"type" => "tool_result", "tool_use_id" => "t1"}, %{"type" => "text"}]}] = Anthropic.to_wire(view)["messages"]
    end

    test "Anthropic: a reply that is not cut off keeps its reasoning" do
      content = [%{"type" => "thinking", "thinking" => "x", "signature" => "sig"}, %{"type" => "text", "text" => "done"}]
      view = %{system: "sys", messages: [%{role: "user", text: "go"}, %{role: "assistant", text: "done", evals: [], extra: %{"content" => content, "system_sha" => @sha, "tools_sha" => Anthropic.tools_sha()}}]}
      assert [_, %{"content" => [%{"type" => "thinking", "signature" => "sig"}, %{"type" => "text", "text" => "done"}]}] = Anthropic.to_wire(view)["messages"]
    end

    test "Chat Completions: a cut-off reply with reasoning only gets content, and keeps its reasoning_content" do
      raw = %{"role" => "assistant", "content" => nil, "reasoning_content" => "hm"}
      view = %{system: "s", messages: [%{role: "user", text: "go"}, %{role: "assistant", text: "", evals: [], extra: %{"message" => raw, "truncated" => true}}, %{role: "user", text: "note"}]}
      assert [_, _, %{"role" => "assistant", "content" => "(empty)", "reasoning_content" => "hm"}, %{"role" => "user"}] = OpenAI.to_wire(view)["messages"]
    end
  end

  describe "the output limit setting" do
    @view %{system: "s", messages: [%{role: "user", text: "go"}]}

    test "Anthropic sends 16000 by default and the setting when given" do
      T.with_env(:max_output_tokens, nil, fn -> assert Anthropic.to_wire(@view)["max_tokens"] == 16_000 end)
      T.with_env(:max_output_tokens, 123, fn -> assert Anthropic.to_wire(@view)["max_tokens"] == 123 end)
      assert Anthropic.to_wire(@view, max_tokens: 7)["max_tokens"] == 7
    end

    test "Chat Completions sends none unless given" do
      T.with_env(:max_output_tokens, nil, fn -> refute Map.has_key?(OpenAI.to_wire(@view), "max_tokens") end)
      T.with_env(:max_output_tokens, 321, fn -> assert OpenAI.to_wire(@view)["max_tokens"] == 321 end)
    end

    test "unset by default, and CULTIVAR_MAX_OUTPUT_TOKENS sets it" do
      saved = System.get_env("CULTIVAR_MAX_OUTPUT_TOKENS")
      System.delete_env("CULTIVAR_MAX_OUTPUT_TOKENS")

      try do
        Application.delete_env(:cultivar, :max_output_tokens)
        assert Cultivar.Config.get(:max_output_tokens) == nil
        System.put_env("CULTIVAR_MAX_OUTPUT_TOKENS", "4000")
        assert Cultivar.Config.get(:max_output_tokens) == 4000
      after
        if saved, do: System.put_env("CULTIVAR_MAX_OUTPUT_TOKENS", saved), else: System.delete_env("CULTIVAR_MAX_OUTPUT_TOKENS")
      end
    end
  end
end
