defmodule Molt.LogTest do
  use ExUnit.Case

  test "events round-trip through the file unchanged" do
    log = T.log()
    event = Molt.Event.new(log, "console", "message", %{"text" => "héllo\nworld"}, %{"extra" => %{"k" => [1, nil, true]}})
    assert {:ok, ^event} = Molt.Log.append(event)
    assert Molt.Log.read(log) == [event]
    assert Molt.Log.path(log) |> File.read!() |> String.trim() |> JSON.decode!() == event
  end

  test "an event has the whole envelope" do
    event = Molt.Event.new("a", "console", "message")
    assert Map.keys(event) |> Enum.sort() == ~w(body extra id log source ts type v)
    assert event["v"] == 1
    assert {:ok, _, _} = DateTime.from_iso8601(event["ts"])
  end

  test "appending an id that is already present does nothing" do
    log = T.log()
    event = Molt.Event.new(log, "hook", "event", %{"n" => 1}, %{"id" => "delivery-1"})
    assert {:ok, _} = Molt.Log.append(event)
    assert {:duplicate, _} = Molt.Log.append(%{event | "body" => %{"n" => 2}})
    assert [%{"body" => %{"n" => 1}}] = Molt.Log.read(log)
  end

  test "subscribers to a log and to :all are told about appends" do
    log = T.log()
    Molt.Log.subscribe(log)
    Molt.Log.subscribe(:all)
    {:ok, event} = Molt.Log.append(Molt.Event.new(log, "console", "message"))
    assert_receive {:event, ^event}
    assert_receive {:event, ^event}
  end

  test "fields a reader does not know are kept" do
    log = T.log()
    event = Molt.Event.new(log, "console", "message") |> Map.put("future_field", %{"x" => 1})
    Molt.Log.append(event)
    assert [%{"future_field" => %{"x" => 1}}] = Molt.Log.read(log)
  end

  test "log ids of any shape get a safe file name and are listed" do
    odd = "slack:T1/C2:" <> Molt.Event.new_id() <> " ?*"
    long = String.duplicate("x", 500) <> Molt.Event.new_id()
    for log <- [odd, long], do: Molt.Log.append(Molt.Event.new(log, "console", "message"))
    assert Path.basename(Molt.Log.path(odd)) =~ ~r/^[A-Za-z0-9_-]+\.jsonl$/
    assert byte_size(Path.basename(Molt.Log.path(long))) < 100
    assert odd in Molt.Log.logs() and long in Molt.Log.logs()
  end

  test "a log that does not exist reads as empty" do
    assert Molt.Log.read(T.log()) == []
  end
end
