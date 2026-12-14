defmodule Cultivar.ReducedCompactTest do
  # Issue 12: the summary request must fit even when the view does not; and "kept verbatim" is counted in
  # what is sent, calibrated against the size the last call reported.
  use ExUnit.Case

  alias Cultivar.Compact

  defp ev(type, body, extra, id \\ nil), do: %{"id" => id || Cultivar.Event.new_id(), "log" => "l", "type" => type, "source" => "console", "body" => body, "extra" => extra}
  defp msg(text, id \\ nil), do: ev("message", %{"text" => text}, %{}, id)
  defp reply(text, extra \\ %{}), do: ev("assistant", %{"text" => text, "evals" => [], "seen" => nil}, extra)
  defp big(n), do: String.duplicate("x", n)

  defp with_settings(settings, fun), do: Enum.reduce(settings, fun, fn {k, v}, inner -> fn -> T.with_env(k, v, inner) end end).()
  defp wait(log, type), do: T.await(log, &(Enum.any?(&1, fn e -> e["type"] in type end) && &1))

  describe "cut_text/2 and reduce/2" do
    test "text within the limit is untouched; long text keeps its first and last lines and says what was left out" do
      assert Compact.cut_text("short", 10) == "short"
      text = Enum.map_join(1..100, "\n", &"line #{&1}")
      cut = Compact.cut_text(text, 60)
      assert cut =~ "line 1\n"
      assert cut =~ "line 100"
      refute cut =~ "line 50"
      assert cut =~ ~r/\[\.\.\. \d+ line\(s\), \d+ of #{String.length(text)} characters left out \.\.\.\]/
      assert String.length(cut) < 60 + 90
    end

    test "one very long line keeps its start and its end" do
      cut = Compact.cut_text("START" <> big(10_000) <> "END", 100)
      assert cut =~ "START"
      assert String.ends_with?(cut, "END")
      assert String.length(cut) < 250
    end

    test "everything is kept if it fits; otherwise the oldest are cut hardest, and the result fits" do
      messages = for i <- 1..10, do: %{role: "user", text: "m#{i} " <> big(1_000)}
      assert Compact.reduce(messages, 20_000) == messages

      reduced = Compact.reduce(messages, 3_000)
      sizes = Enum.map(reduced, &String.length(&1.text))
      assert Enum.sum(sizes) <= 3_000 + 10 * 90
      assert sizes == Enum.sort(sizes)
      assert hd(sizes) < List.last(sizes)
      assert hd(reduced).text =~ "m1 "
      assert List.last(reduced).text =~ "left out"
    end

    test "replies lose their reasoning, and eval code and results are cut as well" do
      long = Enum.map_join(1..200, "\n", &"code #{&1}")
      messages = [%{role: "assistant", text: "", evals: [%{"id" => "e1", "code" => long}], extra: %{"content" => [%{"type" => "thinking", "thinking" => "t", "signature" => "s"}]}}, %{role: "result", id: "e1", ok: true, text: long}]
      assert [%{evals: [%{"code" => code}], extra: extra}, %{text: out}] = Compact.reduce(messages, 400)
      assert code =~ "left out"
      assert out =~ "left out"
      assert extra == %{}
    end

    test "an earlier summary is kept whole while it is small" do
      summary = %{role: "user", text: "[The earlier part of this conversation was compacted] SUMMARY"}
      assert [^summary | _] = Compact.reduce([summary, %{role: "user", text: big(5_000)}], 500)
    end
  end

  describe "what counts as kept" do
    test "reasoning blocks count" do
      blocks = [%{"type" => "thinking", "thinking" => big(300), "signature" => big(700)}, %{"type" => "text", "text" => "hi"}]
      plain = %{role: "assistant", text: "hi", evals: [], extra: %{}}
      assert Compact.message_chars(%{plain | extra: %{"content" => blocks}}) == 2 + 1_000
      assert Compact.message_chars(%{plain | extra: %{"content" => blocks, "truncated" => true}}) == 2
      assert Compact.message_chars(%{plain | extra: %{"message" => %{"reasoning_content" => big(50)}}}) == 52
    end

    test "four characters per token without a reported size, and the reported size otherwise" do
      events = [msg(big(4_000)), reply(big(4_000)), msg(big(4_000)), reply(big(4_000)), msg(big(100))]
      assert Compact.tokens_per_char(events) == 0.25
      # keep 2000 tokens = 8000 characters: the newest message and the reply before it, then the next does not fit
      assert {:ok, %{kept: 2}} = Compact.plan(events, keep_tokens: 2_000)

      # The first reply reports a size that makes a token worth half a character (two characters per token).
      sys = String.length(Cultivar.Context.build("l", Enum.take(events, 1)).system)
      size = round(0.5 * (sys + 4_000))
      calibrated = List.replace_at(events, 1, reply(big(4_000), %{"usage" => %{"input_tokens" => size}}))
      assert_in_delta Compact.tokens_per_char(calibrated), 0.5, 0.001
      assert {:ok, %{kept: 1}} = Compact.plan(calibrated, keep_tokens: 2_000)

      # A small reported size says nothing about the rate.
      small = List.replace_at(events, 1, reply(big(4_000), %{"usage" => %{"input_tokens" => 100}}))
      assert Compact.tokens_per_char(small) == 0.25
    end
  end

  describe "a view too long to send" do
    @settings [compact_keep_tokens: 100, compact_summary_budget_tokens: 400]

    defp fill(log) do
      for i <- 1..4, do: (T.message(log, "part #{i} " <> big(1_500)); T.await(log, &(length(T.texts(&1)) == i)))
    end

    test "is compacted by the reduced request, and the turn carries on" do
      log = T.log()

      with_settings(@settings, fn ->
        fill(log)
        # Over the limit now: the next call, and the full summary request, are refused.
        with_settings([fake_max_prompt: 5_000], fn ->
          T.message(log, "toolong now")
          events = T.await(log, &("echo: toolong now" in T.texts(&1) && &1))
          assert [%{"body" => %{"trigger" => "too_long", "reduced" => true, "summary" => summary}}] = Enum.filter(events, &(&1["type"] == "compacted"))
          assert summary =~ "fake summary"
          refute Enum.any?(events, &(&1["type"] in ["error", "compact_skipped"]))
        end)
      end)
    end

    test "a request for a summary on a stuck conversation falls back to the reduced request" do
      log = T.log()

      with_settings(@settings, fn ->
        fill(log)

        with_settings([fake_max_prompt: 5_000], fn ->
          Compact.request(log, nil)
          events = wait(log, ["compacted", "compact_skipped"])
          assert %{"body" => %{"trigger" => "request", "reduced" => true}} = Enum.find(events, &(&1["type"] == "compacted"))
        end)
      end)
    end

    test "the reduced request refused too ends in compact_skipped and one error, and does not retry" do
      log = T.log()

      with_settings(@settings, fn ->
        fill(log)

        with_settings([fake_max_prompt: 800], fn ->
          T.message(log, "toolong now " <> big(100))
          wait(log, ["error"])
          # Nothing more happens afterwards: no retry.
          Process.sleep(100)
          events = Cultivar.Log.read(log)
          assert [%{"body" => %{"reason" => reason, "failed" => true}}] = Enum.filter(events, &(&1["type"] == "compact_skipped"))
          assert reason =~ "even after it was reduced"
          assert [%{"body" => %{"reason" => error}}] = Enum.filter(events, &(&1["type"] == "error"))
          assert error =~ "could not be compacted"
          refute Enum.any?(events, &(&1["type"] == "compacted"))
        end)
      end)
    end

    test "a summary call refused for another reason is not retried as reduced" do
      log = T.log()

      with_settings(@settings, fn ->
        fill(log)
        Compact.request(log, "FAKE_FAIL")
        events = wait(log, ["compacted", "compact_skipped"])
        assert [%{"body" => %{"reason" => "the summary call failed: " <> _}}] = Enum.filter(events, &(&1["type"] == "compact_skipped"))
      end)
    end
  end
end
