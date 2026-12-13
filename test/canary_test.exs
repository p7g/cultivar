defmodule Molt.CanaryTest do
  use ExUnit.Case

  defp ev(type, body, source \\ "console"), do: Molt.Event.new("canary-test", source, type, body)

  defp conversation(evals) do
    [ev("message", %{"text" => "please promote"}), ev("assistant", %{"text" => "", "evals" => evals, "seen" => nil}, "model")]
  end

  test "makes the next model call as it will look after the promotion, and reports what it showed" do
    events = conversation([%{"id" => "e1", "code" => "Molt.Promoter.promote(...)"}])
    assert {:ok, answer} = Molt.Canary.run("canary-test", events, "e1", "abc123")

    assert answer["seen"] == List.last(events)["id"]
    assert [%{"id" => "e1", "ok" => true, "promoted" => "abc123", "text" => text}] = answer["results"]
    assert text == Molt.Canary.promoted("abc123")
    # The fake model answers an eval result with "done: <the result>", so this shows what it was given.
    assert %{"text" => "done: => {:ok, \"abc123\"}\nPromoted." <> _, "evals" => [], "extra" => %{}} = answer["reply"]
  end

  test "other evals of the same reply that had not finished are shown as not run" do
    events = conversation([%{"id" => "e0", "code" => "1"}, %{"id" => "e1", "code" => "promote"}, %{"id" => "e2", "code" => "2"}]) ++ [ev("eval_result", %{"id" => "e0", "ok" => true, "text" => "=> 1"}, "eval")]
    assert {:ok, %{"results" => [%{"id" => "e1", "ok" => true}, %{"id" => "e2", "ok" => false, "text" => "error: not run." <> _}]}} = Molt.Canary.run("canary-test", events, "e1", "abc")
  end

  test "writes nothing" do
    events = conversation([%{"id" => "e1", "code" => "promote"}])
    Molt.Canary.run("canary-test", events, "e1", "abc")
    assert Molt.Log.read("canary-test") == []
  end

  test "refuses if the eval is not waiting for a result" do
    events = conversation([%{"id" => "e1", "code" => "promote"}])
    assert {:error, "the log has no reply that asked for eval nope"} = Molt.Canary.run("canary-test", events, "nope", "abc")
    finished = events ++ [ev("eval_result", %{"id" => "e1", "ok" => true, "text" => "x"}, "eval")]
    assert {:error, "eval e1 already has a result"} = Molt.Canary.run("canary-test", finished, "e1", "abc")
  end

  test "fails if the model call fails" do
    T.with_env(:backend, "anthropic", fn ->
      T.with_env(:api_base, "http://127.0.0.1:1", fn ->
        assert {:error, "the model call failed on the new code: " <> _} = Molt.Canary.run("canary-test", conversation([%{"id" => "e1", "code" => "promote"}]), "e1", "abc")
      end)
    end)

    Application.put_env(:molt, :backend, "fake")
  end

  test "a log can be read from disk without the log process" do
    log = T.log()
    T.message(log, "hello")
    T.await(log, &(T.texts(&1) == ["echo: hello"]))
    assert Molt.Log.read_from_disk(log) == Molt.Log.read(log)
  end
end
