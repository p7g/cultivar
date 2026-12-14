defmodule Cultivar.LogTest do
  use ExUnit.Case

  test "events round-trip through the file unchanged" do
    log = T.log()
    event = Cultivar.Event.new(log, "console", "message", %{"text" => "héllo\nworld"}, %{"extra" => %{"k" => [1, nil, true]}})
    assert {:ok, ^event} = Cultivar.Log.append(event)
    assert Cultivar.Log.read(log) == [event]
    assert Cultivar.Log.path(log) |> File.read!() |> String.trim() |> JSON.decode!() == event
  end

  test "an event has the whole envelope" do
    event = Cultivar.Event.new("a", "console", "message")
    assert Map.keys(event) |> Enum.sort() == ~w(body extra id log source ts type v)
    assert event["v"] == 1
    assert {:ok, _, _} = DateTime.from_iso8601(event["ts"])
  end

  test "appending an id that is already present does nothing" do
    log = T.log()
    event = Cultivar.Event.new(log, "hook", "event", %{"n" => 1}, %{"id" => "delivery-1"})
    assert {:ok, _} = Cultivar.Log.append(event)
    assert {:duplicate, _} = Cultivar.Log.append(%{event | "body" => %{"n" => 2}})
    assert [%{"body" => %{"n" => 1}}] = Cultivar.Log.read(log)
  end

  test "subscribers to a log and to :all are told about appends" do
    log = T.log()
    Cultivar.Log.subscribe(log)
    Cultivar.Log.subscribe(:all)
    {:ok, event} = Cultivar.Log.append(Cultivar.Event.new(log, "console", "message"))
    assert_receive {:event, ^event}
    assert_receive {:event, ^event}
  end

  test "fields a reader does not know are kept" do
    log = T.log()
    event = Cultivar.Event.new(log, "console", "message") |> Map.put("future_field", %{"x" => 1})
    Cultivar.Log.append(event)
    assert [%{"future_field" => %{"x" => 1}}] = Cultivar.Log.read(log)
  end

  test "log ids of any shape get a safe file name and are listed" do
    odd = "slack:T1/C2:" <> Cultivar.Event.new_id() <> " ?*"
    long = String.duplicate("x", 500) <> Cultivar.Event.new_id()
    for log <- [odd, long], do: Cultivar.Log.append(Cultivar.Event.new(log, "console", "message"))
    assert Path.basename(Cultivar.Log.path(odd)) =~ ~r/^[A-Za-z0-9_-]+\.jsonl$/
    assert byte_size(Path.basename(Cultivar.Log.path(long))) < 100
    assert odd in Cultivar.Log.logs() and long in Cultivar.Log.logs()
  end

  test "a log that does not exist reads as empty" do
    assert Cultivar.Log.read(T.log()) == []
  end
end
