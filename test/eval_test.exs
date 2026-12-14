defmodule Cultivar.EvalTest do
  use ExUnit.Case

  test "returns the value and captured output" do
    assert %{"ok" => true, "value" => "3", "output" => "hi\n"} = Cultivar.Eval.run(~s|IO.puts("hi"); 1 + 2|)
  end

  test "can call into the running system" do
    assert %{"ok" => true, "value" => "true"} = Cultivar.Eval.run("is_pid(Process.whereis(Cultivar.Log))")
  end

  test "variables do not carry over between runs" do
    assert %{"ok" => true} = Cultivar.Eval.run("x = 1")
    assert %{"ok" => false, "output" => output} = Cultivar.Eval.run("x")
    assert output =~ "undefined variable"
  end

  test "raises, throws, exits and syntax errors are reported" do
    assert %{"ok" => false, "error" => "** (RuntimeError) boom" <> _} = Cultivar.Eval.run(~s|raise "boom"|)
    assert %{"ok" => false, "error" => "** (throw) :x" <> _} = Cultivar.Eval.run("throw(:x)")
    assert %{"ok" => false, "error" => "** (exit) :bye" <> _} = Cultivar.Eval.run("exit(:bye)")
    assert %{"ok" => false, "error" => error} = Cultivar.Eval.run("1 +")
    assert error =~ "TokenMissingError" or error =~ "SyntaxError"
  end

  test "output printed before a failure is kept" do
    assert %{"ok" => false, "output" => "before\n"} = Cultivar.Eval.run(~s|IO.puts("before"); raise "x"|)
  end

  test "a run that takes too long is killed" do
    started = System.monotonic_time(:millisecond)
    assert %{"ok" => false, "error" => "timed out" <> _} = Cultivar.Eval.run("Process.sleep(60_000)", timeout: 100)
    assert System.monotonic_time(:millisecond) - started < 2_000
  end

  test "a run that uses too much memory is killed, and the caller survives" do
    assert %{"ok" => false, "error" => error} = Cultivar.Eval.run("Enum.to_list(1..50_000_000) |> length()", max_heap_mb: 16)
    assert error =~ "killed"
    assert Process.alive?(self())
  end

  test "a process that kills itself does not take the caller with it" do
    assert %{"ok" => false} = Cultivar.Eval.run("Process.exit(self(), :kill)")
  end

  test "the caller's exit trapping is put back as it was" do
    Cultivar.Eval.run("1")
    assert Process.info(self(), :trap_exit) == {:trap_exit, false}
  end

  test "killing the caller ends the run" do
    name = :"eval_under_test_#{System.unique_integer([:positive])}"
    caller = spawn(fn -> Cultivar.Eval.run("Process.register(self(), #{inspect(name)}); Process.sleep(60_000)") end)
    T.await("none", fn _ -> Process.whereis(name) end)
    Process.exit(caller, :kill)
    T.await("none", fn _ -> Process.whereis(name) == nil end)
  end

  test "long and non-text results are made safe to store" do
    assert %{"ok" => true, "output" => output, "value" => value} = Cultivar.Eval.run("IO.write(String.duplicate(\"a\", 100_000)); String.duplicate(\"b\", 100_000)")
    assert String.length(output) < 25_000 and output =~ "characters cut"
    assert String.length(value) < 25_000
    result = Cultivar.Eval.run("IO.binwrite(<<255, 254>>); <<255>>")
    assert is_binary(JSON.encode!(result))
  end

  test "compiler warnings are shown to the caller" do
    assert %{"ok" => true, "output" => output} = Cultivar.Eval.run("defmodule EvalWarningProbe do\n  def f(unused), do: 1\nend\n:ok")
    assert output =~ "warning: variable \"unused\" is unused"
  end

  test "code can see which turn it is running in" do
    assert %{"ok" => true, "value" => value} = Cultivar.Eval.run("Process.get(:cultivar_turn)", turn: %{log: "a-log", eval_id: "e1"})
    assert value =~ ~s(log: "a-log") and value =~ ~s(eval_id: "e1")
    assert %{"value" => "nil"} = Cultivar.Eval.run("Process.get(:cultivar_turn)")
  end

  test "an eval that promotes ends there, and says so in place of a result" do
    assert Cultivar.Eval.run(~s|IO.puts("before"); exit({:cultivar_exec, "abc123"}); IO.puts("after")|) == %{"exec" => "abc123"}
  end

  test "any other exit is still an error" do
    assert %{"ok" => false, "error" => "** (exit) {:something_else, 1}" <> _} = Cultivar.Eval.run("exit({:something_else, 1})")
  end

  test "render shows output, then the value or the error" do
    assert Cultivar.Eval.render(%{"ok" => true, "output" => "", "value" => "42"}) == "=> 42"
    assert Cultivar.Eval.render(%{"ok" => true, "output" => "a", "value" => "1"}) == "a\n=> 1"
    assert Cultivar.Eval.render(%{"ok" => false, "output" => "a\n", "error" => "bad"}) == "a\nerror: bad"
  end
end
