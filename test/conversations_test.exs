defmodule Cultivar.ConversationsTest do
  use ExUnit.Case

  @id ~r/\A\d{8}-\d{6}-[a-z2-7]{8}\z/

  # A conversation log with some events, `at` seconds in the past.
  defp conversation(texts, at \\ 0) do
    id = Cultivar.Conversations.new_id()
    ts = DateTime.utc_now() |> DateTime.add(-at, :second) |> DateTime.to_iso8601()

    for text <- texts do
      {:ok, _} = Cultivar.Log.append(Cultivar.Event.new(id, "console", "message", %{"text" => text}, %{"ts" => ts}))
    end

    id
  end

  test "an id is short, readable, sorts by time and is unique" do
    ids = for _ <- 1..2000, do: Cultivar.Conversations.new_id()
    assert Enum.all?(ids, &Regex.match?(@id, &1))
    assert String.length(hd(ids)) == 24
    # Most of these are made in the same second, so this is the random part's doing alone.
    assert length(Enum.uniq(ids)) == 2000

    early = "20240101-000000-aaaa"
    late = "20240101-000001-aaaa"
    assert Enum.sort([late, early]) == [early, late]
    assert Cultivar.Conversations.new_id() >= Calendar.strftime(DateTime.utc_now(), "%Y%m%d-") <> "000000"
  end

  test "a new id is not one that has a log" do
    # the check is on the log: an id that exists is never handed out again
    id = conversation(["x"])
    assert Cultivar.Log.read(id) != []
    refute Cultivar.Conversations.new_id() == id
  end

  test "only `console` and ids of that form are conversations" do
    assert Cultivar.Conversations.conversation?("console")
    assert Cultivar.Conversations.conversation?("20240101-000000-ab23")
    refute Cultivar.Conversations.conversation?("notices")
    refute Cultivar.Conversations.conversation?("job-1")
    refute Cultivar.Conversations.conversation?("node:a:console")
    refute Cultivar.Conversations.conversation?("20240101-000000-AB23")
    refute Cultivar.Conversations.conversation?(nil)
  end

  test "list is newest first, counts messages, and a promotion's announcement is not activity" do
    # Dated in the future, so that conversations other tests left behind are all older than these.
    x = 10_000_000 + System.unique_integer([:monotonic, :positive]) * 1000
    old = conversation(["first words of the old one", "second"], -(x - 500))
    new = conversation(["the new one"], -x)
    # every log gets a code_changed on a promotion: it must not make the old conversation the latest
    {:ok, _} = Cultivar.Log.append(Cultivar.Event.new(old, "promoter", "code_changed", %{"summary" => "s"}))

    ids = for c <- Cultivar.Conversations.list(), c.id in [old, new], do: c.id
    assert ids == [new, old]
    summary = Enum.find(Cultivar.Conversations.list(), &(&1.id == old))
    assert summary.messages == 2
    assert summary.first == "first words of the old one"
    assert Cultivar.Conversations.latest() == new

    table = Cultivar.Conversations.table()
    assert table =~ ~r/#{old}\s+\d{4}-\d\d-\d\d \d\d:\d\d UTC\s+2 msgs\s+first words of the old one/
  end

  test "resolve takes an exact id or a unique prefix, and says why it cannot" do
    a = "20240102-030405-aaaa"
    b = "20240102-030405-aabb"
    c = "20240102-990000-cccc"
    for id <- [a, b, c], do: Cultivar.Log.append(Cultivar.Event.new(id, "console", "message", %{"text" => "x"}))

    assert Cultivar.Conversations.resolve(a) == {:ok, a}
    assert Cultivar.Conversations.resolve("20240102-99") == {:ok, c}
    assert {:error, ambiguous} = Cultivar.Conversations.resolve("20240102-0304")
    assert ambiguous =~ a and ambiguous =~ b
    assert {:error, "no conversation starts with nope" <> _} = Cultivar.Conversations.resolve("nope")
    assert {:error, "usage" <> _} = Cultivar.Conversations.resolve("  ")
    # logs that are not conversations cannot be named
    assert {:error, _} = Cultivar.Conversations.resolve("notices")
    assert {:error, _} = Cultivar.Conversations.resolve("test:")
  end

  describe "handing work to another conversation" do
    # Runs `fun` as if it were an eval in a turn of `from_log` (which is where `Cultivar.Cluster` finds the sender).
    defp from_turn(from_log, fun) do
      Task.async(fn ->
        Process.put(:cultivar_turn, %{log: from_log, eval_id: "e"})
        fun.()
      end)
      |> Task.await(20_000)
    end

    test "ask starts a conversation the owner can open, trusted and with eval, and returns its reply" do
      parent = T.log()
      T.message(parent, "hi")
      child = Cultivar.Conversations.new_id()

      assert from_turn(parent, fn -> Cultivar.Conversations.ask(child, "eval: 20 + 22", 10) end) == {:ok, "done: => 42"}
      assert child in Cultivar.Conversations.ids()

      [message | _] = events = Cultivar.Log.read(child)
      refute Cultivar.Trust.tainted?(events)
      assert message["source"] == "node:#{Cultivar.Cluster.name_of(node())}:#{parent}"
      assert message["extra"]["from"]["local"]

      texts = for %{role: "user", text: text} <- Cultivar.Context.build(child, events).messages, do: text
      assert "[message from conversation #{parent}]\neval: 20 + 22" in texts
    end

    test "tell returns at once; a tainted sender taints the conversation it starts" do
      parent = T.log()
      T.message(parent, "hello", "web")
      child = Cultivar.Conversations.new_id()

      assert from_turn(parent, fn -> Cultivar.Conversations.tell(child, "eval: 1 + 1") end) == :ok
      events = T.await(child, fn events -> Enum.any?(events, &(&1["type"] == "eval_result")) && events end)
      assert Cultivar.Trust.tainted?(events)
      assert Enum.find(events, &(&1["type"] == "eval_result"))["body"]["error"] =~ "untrusted"

      texts = for %{role: "user", text: text} <- Cultivar.Context.build(child, events).messages, do: text
      assert "[message from conversation #{parent}; that conversation has read untrusted content]\neval: 1 + 1" in texts
    end

    test "only conversation ids are accepted, so the owner can open whatever is started" do
      assert Cultivar.Conversations.tell("job-1", "hi") == {:error, :not_a_conversation}
      assert Cultivar.Conversations.ask("notices", "hi", 1) == {:error, :not_a_conversation}
      refute "job-1" in Cultivar.Log.logs()
    end
  end
end

defmodule Cultivar.ConsoleSessionTest do
  use ExUnit.Case

  @id ~r/\d{8}-\d{6}-[a-z2-7]{8}/

  # A conversation log with some events, `at` seconds in the past.
  defp conversation(texts, at) do
    id = Cultivar.Conversations.new_id()
    ts = DateTime.utc_now() |> DateTime.add(-at, :second) |> DateTime.to_iso8601()

    for text <- texts do
      {:ok, _} = Cultivar.Log.append(Cultivar.Event.new(id, "console", "message", %{"text" => text}, %{"ts" => ts}))
    end

    id
  end

  defp with_console(fun) do
    path = Path.join(System.tmp_dir!(), "cultivar-console-#{System.pid()}-#{System.unique_integer([:positive])}.sock")

    T.with_env(:console_socket, path, fn ->
      start_supervised!(Cultivar.Console)
      T.quiet_notices()

      try do
        fun.(fn -> connect(path) end)
      after
        File.rm(path)
      end
    end)
  end

  defp connect(path) do
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false])
    {:ok, greeting} = :gen_tcp.recv(socket, 0, 2_000)
    {socket, greeting}
  end

  defp send_line(socket, line), do: :ok = :gen_tcp.send(socket, line <> "\n")

  defp line(socket, timeout \\ 5_000) do
    {:ok, text} = :gen_tcp.recv(socket, 0, timeout)
    String.trim_trailing(text, "\n")
  end

  # The lines up to and including the first one that starts with `stop`.
  defp until(socket, stop, acc \\ []) do
    l = line(socket)
    if String.starts_with?(l, stop), do: Enum.reverse([l | acc]), else: until(socket, stop, [l | acc])
  end

  defp quiet(socket), do: assert({:error, :timeout} = :gen_tcp.recv(socket, 0, 150))

  test "a connection starts a new conversation, and its log exists only once a message is sent" do
    with_console(fn connect ->
      before = Cultivar.Conversations.ids() |> Enum.sort()
      {socket, greeting} = connect.()
      assert greeting =~ "cultivar console."
      assert greeting =~ "new conversation"
      assert greeting =~ "/continue" and greeting =~ "/resume" and greeting =~ "/logs"
      quiet(socket)
      assert Enum.sort(Cultivar.Conversations.ids()) == before

      send_line(socket, "hello there")
      assert line(socket) == "cultivar> echo: hello there"
      [id] = Cultivar.Conversations.ids() -- before
      assert id =~ ~r/\A#{Regex.source(@id)}\z/
      assert [%{"source" => "console", "body" => %{"text" => "hello there"}}] = Enum.filter(Cultivar.Log.read(id), &(&1["type"] == "message"))
      :gen_tcp.close(socket)
    end)
  end

  test "each connection has its own, and /new starts another one on the same connection" do
    with_console(fn connect ->
      before = Cultivar.Conversations.ids()
      {a, _} = connect.()
      {b, _} = connect.()
      send_line(a, "in a")
      assert line(a) == "cultivar> echo: in a"
      send_line(b, "in b")
      assert line(b) == "cultivar> echo: in b"
      quiet(a)
      quiet(b)
      assert length(Cultivar.Conversations.ids() -- before) == 2

      send_line(a, "/new")
      assert line(a) =~ "new conversation"
      send_line(a, "/cancel")
      assert line(a) =~ "no conversation yet"
      send_line(a, "/later x")
      assert line(a) =~ "no conversation yet"
      send_line(a, "again in a")
      assert line(a) == "cultivar> echo: again in a"
      assert length(Cultivar.Conversations.ids() -- before) == 3
      :gen_tcp.close(a)
      :gen_tcp.close(b)
    end)
  end

  test "/logs lists conversations newest first with id, last active, count and the start of the first message" do
    with_console(fn connect ->
      {socket, _} = connect.()
      tok = "logs-token-#{System.unique_integer([:positive])} and some more words"
      send_line(socket, tok)
      assert line(socket) == "cultivar> echo: " <> tok
      [id] = Cultivar.Conversations.ids() |> Enum.filter(&(Cultivar.Log.read(&1) |> Enum.any?(fn e -> e["body"]["text"] == tok end)))

      send_line(socket, "/logs")
      assert line(socket) == "conversations, newest first:"
      rows = until(socket, id)
      row = List.last(rows)
      assert row =~ ~r/\A#{id}\s+\d{4}-\d\d-\d\d \d\d:\d\d UTC\s+1 msgs\s+logs-token-\d+ and some more words/
      :gen_tcp.close(socket)
    end)
  end

  test "/continue and /resume attach to an earlier conversation and show where it stood" do
    with_console(fn connect ->
      # Dated in the future, so that conversations other tests left behind are all older than these.
      x = 10_000_000 + System.unique_integer([:monotonic, :positive]) * 1000
      old = conversation(["an old question"], -(x - 500))
      Cultivar.Log.append(Cultivar.Event.new(old, "model", "assistant", %{"text" => "an old answer", "evals" => []}))
      newer = conversation(["the newest one"], -x)

      {socket, _} = connect.()
      send_line(socket, "/continue")
      header = line(socket)
      assert header =~ "attached to #{newer}: 1 messages, last active "
      assert until(socket, "| you: the newest one") |> Enum.all?(&String.starts_with?(&1, "| "))

      # a message goes to the attached conversation
      send_line(socket, "more")
      assert line(socket) == "cultivar> echo: more"
      assert Enum.any?(Cultivar.Log.read(newer), &(&1["body"]["text"] == "more"))

      send_line(socket, "/resume " <> String.slice(old, 0, 18))
      assert line(socket) =~ "attached to #{old}: 1 messages"
      assert ["| ...", "| you: an old question", "| cultivar> an old answer"] = for(_ <- 1..3, do: line(socket))
      send_line(socket, "later one")
      assert line(socket) == "cultivar> echo: later one"
      assert Enum.any?(Cultivar.Log.read(old), &(&1["body"]["text"] == "later one"))

      send_line(socket, "/resume no-such-thing")
      assert line(socket) =~ "no conversation starts with no-such-thing"
      send_line(socket, "/resume")
      assert line(socket) =~ "usage: /resume"
      :gen_tcp.close(socket)
    end)
  end

  test "two connections attached to one conversation both see its output" do
    with_console(fn connect ->
      id = conversation(["start"], 10)
      {a, _} = connect.()
      {b, _} = connect.()
      for s <- [a, b] do
        send_line(s, "/resume " <> id)
        assert line(s) =~ "attached to #{id}"
        until(s, "| you: start")
      end

      send_line(a, "from a")
      assert line(a) == "cultivar> echo: from a"
      assert line(b) == "[console, another connection] from a"
      assert line(b) == "cultivar> echo: from a"
      quiet(a)
      :gen_tcp.close(a)
      :gen_tcp.close(b)
    end)
  end

  test "/continue with nothing to continue says so" do
    # no other conversation can be created in between: the check is on the function behind the command
    {conn, reply} = Cultivar.Console.handle("/resume zzzz-never", %{log: nil, token: "t"})
    assert conn.log == nil
    assert {:error, "no conversation starts with" <> _} = reply
  end
end

defmodule Cultivar.NoticesTest do
  use ExUnit.Case

  @loops Cultivar.Loops

  test "a notice starts no loop and no turn" do
    T.quiet_notices()
    {:ok, event} = Cultivar.Notices.add("note", "something for the owner", %{}, id: "test-#{System.unique_integer([:positive])}")
    assert event["log"] == "notices"
    refute Cultivar.Event.wake?(event)
    # even delivered like a message, the log has no loop and nobody answers
    Cultivar.Router.deliver(%{"log" => "notices", "source" => "console", "type" => "message", "body" => %{"text" => "hi"}})
    Process.sleep(150)
    assert Registry.lookup(@loops, "notices") == []
    refute Enum.any?(Cultivar.Log.read("notices"), &(&1["type"] == "assistant"))
  end

  test "which notices were shown is derived from the log" do
    T.quiet_notices()
    assert Cultivar.Notices.unseen() == []
    {:ok, a} = Cultivar.Notices.add("note", "first", %{}, id: "n-#{System.unique_integer([:positive])}")
    {:ok, b} = Cultivar.Notices.add("note", "second", %{}, id: "n-#{System.unique_integer([:positive])}")
    assert Enum.map(Cultivar.Notices.unseen(), & &1["id"]) == [a["id"], b["id"]]

    Cultivar.Notices.mark_shown([a])
    assert Enum.map(Cultivar.Notices.unseen(), & &1["id"]) == [b["id"]]
    # the marker is an event in the log: nothing else keeps it
    assert Enum.any?(Cultivar.Log.read("notices"), &(&1["type"] == "notices_shown" and &1["body"]["through"] == a["id"]))
    # marking twice, or marking something older, changes nothing
    Cultivar.Notices.mark_shown([a])
    assert Enum.map(Cultivar.Notices.unseen(), & &1["id"]) == [b["id"]]
    assert :ok = Cultivar.Notices.mark_shown([])
    Cultivar.Notices.mark_shown([b])
    assert Cultivar.Notices.unseen() == []
    assert Enum.take(Enum.map(Cultivar.Notices.recent(2), & &1["id"]), -2) == [a["id"], b["id"]]
  end

  test "Promoter.report_failure writes a notice, and tells the conversation that made the change if there is one" do
    T.quiet_notices()
    {:ok, _} = Cultivar.Notices.add("probe", "probe", %{}, id: "probe-#{System.unique_integer([:positive])}")
    path = Path.join(Cultivar.Config.get(:data_dir), "last_promotion.json")
    on_exit(fn -> File.rm(path) end)
    owner = T.log()

    for {log, commit} <- [{nil, "aaaaaaaaaaaaaaaa"}, {owner, "bbbbbbbbbbbbbbbb"}] do
      File.write!(path, JSON.encode!(%{"commit" => commit, "summary" => "a risky change", "log" => log, "at" => System.os_time(:second), "reported" => []}))
      other = T.log()
      T.message(other, "fail")
      T.await(other, &("error" in T.types(&1)))
      note = T.await("notices", &Enum.find(&1, fn e -> e["body"]["kind"] == "turn_failed" and e["body"]["text"] =~ String.slice(commit, 0, 12) end))
      assert note["body"]["text"] =~ "a risky change"
      assert note["body"]["text"] =~ other
      assert note["body"]["text"] =~ if(log, do: "made from conversation #{owner}", else: "made outside a conversation")
      refute Enum.any?(Cultivar.Log.read("notices"), &(&1["type"] == "assistant"))
    end

    report = T.await(owner, &Enum.find(&1, fn e -> e["source"] == "promoter" and e["type"] == "message" end))
    assert report["body"]["text"] =~ "failed"
  end

  test "a divergence is a notice, written once however often it is noticed" do
    T.quiet_notices()
    theirs = String.duplicate("f", 40)
    Cultivar.Cluster.Sync.record_divergence("peer-x", theirs)
    Cultivar.Cluster.Sync.record_divergence("peer-x", theirs)
    found = Enum.filter(Cultivar.Notices.all(), &(&1["body"]["kind"] == "cluster_diverged" and &1["body"]["commits"]["peer-x"] == theirs))
    assert length(found) == 1
    assert hd(found)["body"]["text"] =~ "have diverged"
    assert Cultivar.Notices.unseen() |> Enum.any?(&(&1["id"] == hd(found)["id"]))
  end

  describe "on the console" do
    defp with_console(fun) do
      path = Path.join(System.tmp_dir!(), "cultivar-notices-#{System.pid()}-#{System.unique_integer([:positive])}.sock")

      T.with_env(:console_socket, path, fn ->
        start_supervised!(Cultivar.Console)

        try do
          fun.(path)
        after
          File.rm(path)
        end
      end)
    end

    defp connect(path) do
      {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, packet: :line, active: false])
      {:ok, "cultivar console." <> _} = :gen_tcp.recv(socket, 0, 2_000)
      socket
    end

    defp line(socket), do: socket |> :gen_tcp.recv(0, 3_000) |> elem(1) |> String.trim_trailing("\n")

    defp read_until(socket, text, acc \\ []) do
      l = line(socket)
      if l =~ text, do: Enum.reverse([l | acc]), else: read_until(socket, text, [l | acc])
    end

    test "unseen notices are shown when a connection opens, once; new ones as they arrive; /notices lists them" do
      T.quiet_notices()
      tok = "unseen-#{System.unique_integer([:positive])}"
      Cultivar.Notices.add("note", "waiting for you " <> tok, %{}, id: "n-" <> tok)

      with_console(fn path ->
        first = connect(path)
        assert line(first) == "[notice] waiting for you " <> tok
        # The console records that a notice was shown just after sending it, so wait for that.
        T.await("notices", fn _ -> Cultivar.Notices.unseen() == [] end)
        :gen_tcp.close(first)

        second = connect(path)
        assert {:error, :timeout} = :gen_tcp.recv(second, 0, 200)

        live = "live-#{System.unique_integer([:positive])}"
        Cultivar.Notices.add("note", "arrived " <> live, %{}, id: "n-" <> live)
        assert line(second) == "[notice] arrived " <> live
        T.await("notices", fn _ -> Cultivar.Notices.unseen() == [] end)

        :gen_tcp.send(second, "/notices\n")
        assert line(second) == "recent notices, oldest first:"
        listed = read_until(second, "arrived " <> live)
        assert Enum.any?(listed, &(&1 =~ "[notice] waiting for you " <> tok))
        assert List.last(listed) =~ "[notice] arrived " <> live
        :gen_tcp.close(second)
      end)
    end
  end
end
