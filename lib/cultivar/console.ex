defmodule Cultivar.Console do
  @moduledoc """
  A plain-text console: the first interface, and the one to fall back on.

  It listens on a socket file when `:console_socket` is set (connect with
  `nc -U data/console.sock`) and on a localhost TCP port when `:console_port`
  is not 0 (connect with `nc 127.0.0.1 4040`). The socket file is the safer of
  the two: only the user who owns it can connect.

  Each connection has one conversation attached at a time (see `Cultivar.Conversations`). A new connection starts a
  **new** conversation: it gets no log, and so no id, until you send the first message (the id is then
  `YYYYMMDD-HHMMSS-xxxxxxxx`). Each line you send is a message in the attached conversation's log, which the running turn
  picks up at its next model call. Everything that happens in that log is printed back, to every connection attached
  to it. A line another connection sent is shown as `[console, another connection] ...`.

  Lines that are commands:

    * `/continue` attaches to the conversation that was active most recently; `/resume NAME` to a named one (an id, or
      the start of one that only one id has). `/logs` lists the conversations, newest first. `/new` detaches and starts
      afresh. After attaching, the last few events are shown, each line starting `| `.
    * `/later <text>` queues the text as a follow-up: held until the current turn has finished, then delivered as a
      message. `/cancel` stops the running turn and discards the follow-ups queued before it. `/compact [focus]` asks
      for the context to be compacted (see `Cultivar.Compact`). These act on the attached conversation.
    * `/notices` lists recent notices; `/nodes` shows the cluster.

  Notes for the owner that belong to no conversation are in the `notices` log (see `Cultivar.Notices`). Unseen ones are
  shown when a connection opens, and new ones as they arrive. The source of what you type is `console` in every
  conversation, so the trust it carries does not change. The old fixed log `console` is just one more conversation.
  """
  use GenServer

  @log "console"

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Sends one message to the `console` log (or `log`) and waits for the turn to end. Returns
  the lines a connected console would have shown. For scripts and tests.
  """
  def say(text, timeout \\ 600_000, log \\ @log) do
    Cultivar.Log.subscribe(log)
    {:ok, sent} = Cultivar.Router.deliver(%{"log" => log, "source" => "console", "type" => "message", "body" => %{"text" => text}})
    collect(log, sent["id"], [], System.monotonic_time(:millisecond) + timeout)
  end

  defp collect(log, sent, lines, deadline) do
    receive do
      {:event, %{"log" => ^log} = event} ->
        lines = lines ++ List.wrap(render(event))

        # The turn that answers this message is the first one to end having seen it.
        if event["type"] in ["assistant", "error", "cancelled"] and (event["body"]["evals"] || []) == [] and
             not Cultivar.Model.truncated?(event["extra"] || %{}) and
             seen?(log, event["body"]["seen"], sent) do
          lines
        else
          collect(log, sent, lines, deadline)
        end
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> lines ++ ["[timed out waiting for a reply]"]
    end
  end

  defp seen?(log, seen, sent) do
    ids = Enum.map(Cultivar.Log.read(log), & &1["id"])
    Enum.find_index(ids, &(&1 == seen)) >= Enum.find_index(ids, &(&1 == sent))
  end

  @doc "How an event is shown on the console. Returns nil for events that are not shown."
  def render(%{"type" => "assistant", "body" => body} = event) do
    extra = event["extra"] || %{}
    text = if (body["text"] || "") == "", do: [], else: ["cultivar> " <> indent(body["text"])]
    cut = if Cultivar.Model.truncated?(extra), do: ["[reply cut off at the output limit]"], else: []
    text ++ for(eval <- body["evals"] || [], do: "[eval] " <> indent(eval["code"])) ++ cut
  end

  def render(%{"type" => "eval_result", "body" => body}), do: "[result #{if body["ok"], do: "ok", else: "error"}] " <> indent(body["text"] || "")
  def render(%{"type" => "code_changed", "body" => body}), do: "[code changed] #{body["summary"]} (#{body["commit"]})"
  def render(%{"type" => "error", "body" => body}), do: "[error] " <> indent(body["reason"] || "")
  def render(%{"type" => "cancelled"}), do: "[cancelled]"
  def render(%{"type" => "compact_request", "body" => body}), do: "[compaction requested]" <> if(body["focus"], do: " focus: " <> indent(body["focus"]), else: "")

  def render(%{"type" => "compacted", "body" => body, "extra" => extra}) do
    "[compacted] #{body["facts"]["events"]} events summarised (#{body["trigger"]}); context was about #{extra["context_size_before"]} tokens\n      " <> indent(body["summary"] || "")
  end

  def render(%{"type" => "compact_skipped", "body" => body}), do: "[compaction skipped] " <> indent(body["reason"] || "")
  def render(%{"type" => "queued", "body" => %{"text" => text}}), do: "[queued] " <> indent(text)
  def render(%{"type" => "message", "source" => "console"}), do: nil
  def render(%{"type" => "message", "source" => source, "body" => %{"text" => text}}), do: "[#{source}] " <> indent(text)
  def render(%{"log" => "notices", "type" => "event", "body" => %{"text" => text}}), do: "[notice] " <> indent(text)
  def render(%{"type" => "peer_promotion", "body" => %{"text" => text}}), do: "[cluster] " <> indent(text)
  def render(%{"type" => "event", "body" => %{"kind" => "cluster_diverged", "text" => text}}), do: "[cluster] " <> indent(text)
  def render(_), do: nil

  # What one connection shows: `render/1`, except that a message another connection of the owner sent to the same
  # conversation is shown too (this connection's own are not: the owner just typed them).
  defp render_for(%{"type" => "message", "source" => "console", "body" => %{"text" => text}, "extra" => %{"conn" => from}}, conn)
       when is_binary(from) and from != conn.token,
       do: "[console, another connection] " <> indent(text)

  defp render_for(event, _conn), do: render(event)

  defp indent(text), do: String.replace(text, "\n", "\n      ")

  @impl true
  def init(_) do
    # Raw packets: lines are assembled by `feed/3`. With `packet: :line` a line longer than the socket's
    # receive buffer (1,460 bytes by default) is delivered in pieces, each of which would be taken for a line.
    options = [:binary, packet: :raw, active: false]

    tcp =
      case Cultivar.Config.get(:console_port) do
        0 -> []
        port -> [:gen_tcp.listen(port, options ++ [reuseaddr: true, ip: {127, 0, 0, 1}])]
      end

    unix =
      case Cultivar.Config.get(:console_socket) do
        nil ->
          []

        path ->
          File.mkdir_p!(Path.dirname(path))
          File.rm(path)
          listening = :gen_tcp.listen(0, options ++ [ifaddr: {:local, path}])
          File.chmod(path, 0o600)
          [listening]
      end

    attempts = tcp ++ unix
    listeners = for {:ok, listener} <- attempts, do: listener

    cond do
      attempts == [] ->
        :ignore

      length(listeners) < length(attempts) ->
        {:stop, {:console_could_not_listen, attempts}}

      true ->
        Enum.each(listeners, &send(self(), {:accept, &1}))
        {:ok, listeners}
    end
  end

  # One listener at a time, with a short wait, so several listeners share this process.
  @impl true
  def handle_info({:accept, listener}, listeners) do
    case :gen_tcp.accept(listener, 200) do
      {:ok, socket} ->
        {:ok, pid} = Task.Supervisor.start_child(Cultivar.Tasks, Cultivar.Console, :serve, [socket])
        :gen_tcp.controlling_process(socket, pid)
        send(pid, :ready)

      {:error, :timeout} ->
        :ok
    end

    send(self(), {:accept, listener})
    {:noreply, listeners}
  end

  @doc false
  def serve(socket) do
    receive do
      :ready -> :ok
    end

    Cultivar.Log.subscribe(Cultivar.Notices.log())
    :inet.setopts(socket, active: true)

    :gen_tcp.send(
      socket,
      "cultivar console. This is a new conversation: it starts when you send your first message. " <>
        "/continue picks up the latest earlier one, /resume NAME another one (/logs lists them, /new starts afresh). " <>
        "Also: /later <text> queues a follow-up, /compact [focus] compacts the context, /cancel stops the current turn, " <>
        "/notices lists recent notices, /context shows the model's window and the compaction threshold, /nodes shows the cluster.\n"
    )

    conn = %{log: nil, token: Base.encode32(:crypto.strong_rand_bytes(5), case: :lower, padding: false)}
    show_unseen(socket)
    loop(socket, {"", false}, conn)
  end

  @unseen_shown 20

  # Shows the notices nobody has been shown yet (the newest few, if there are many) and records that they were shown.
  defp show_unseen(socket) do
    case Cultivar.Notices.unseen() do
      [] ->
        :ok

      unseen ->
        older = max(length(unseen) - @unseen_shown, 0)
        if older > 0, do: :gen_tcp.send(socket, "[notices] #{older} older unseen notices not shown; /notices lists the recent ones\n")
        for notice <- Enum.drop(unseen, older), line <- List.wrap(render(notice)), do: :gen_tcp.send(socket, line <> "\n")
        Cultivar.Notices.mark_shown(unseen)
    end
  end

  @max_line 1_048_576

  @doc "The longest line the console takes, in bytes (the newline not counted). A longer line is refused, not split."
  def max_line, do: @max_line

  @doc """
  Assembles lines from what a socket delivered. `state` is `{unfinished_tail, skipping?}` (start with `{"", false}`);
  returns `{items, state}` where each item is `{:line, text}` or `:too_long`, oldest first.
  A line above `limit` bytes yields one `:too_long` as soon as it is known to be too long, and the rest of that line is skipped.
  """
  def feed(state, data, limit \\ @max_line), do: feed(state, data, limit, [])

  defp feed({buffer, skip}, data, limit, acc) do
    case :binary.split(data, "\n") do
      [_] when skip ->
        {Enum.reverse(acc), {"", true}}

      [rest] ->
        tail = buffer <> rest

        if byte_size(tail) > limit,
          do: {Enum.reverse([:too_long | acc]), {"", true}},
          else: {Enum.reverse(acc), {tail, false}}

      [_, more] when skip ->
        feed({"", false}, more, limit, acc)

      [head, more] ->
        line = buffer <> head
        item = if byte_size(line) > limit, do: :too_long, else: {:line, line}
        feed({"", false}, more, limit, [item | acc])
    end
  end

  @tail_events 8
  @tail_chars 600

  @doc """
  Acts on one line typed at a connection whose state is `conn` (`%{log: id | nil, token: t}`). Returns
  `{conn, reply}`: the new state and `:ok`, `{:error, text}` or `{:info, text}`. Attaching (and so subscribing to the
  log) is done in the calling process.

    * `/continue`, `/resume NAME`, `/new`, `/logs`, `/notices`, `/nodes`: see the moduledoc
    * `/cancel`, `/later`, `/compact` need an attached conversation (none exists until the first message)
    * anything else is a message: with none attached, a new conversation is started for it, and attached to first
  """
  def handle(line, conn) do
    line = String.trim(line)

    case line do
      "/new" ->
        {detach(conn), {:info, "new conversation: it starts when you send your first message"}}

      "/continue" ->
        case Cultivar.Conversations.latest() do
          nil -> {conn, {:error, "no earlier conversation to continue"}}
          id -> attach(conn, id)
        end

      "/resume" ->
        {conn, {:error, "usage: /resume NAME (an id, or the start of one; /logs lists them)"}}

      "/resume " <> name ->
        case Cultivar.Conversations.resolve(name) do
          {:ok, id} -> attach(conn, id)
          {:error, text} -> {conn, {:error, text}}
        end

      "/logs" ->
        {conn, {:info, Cultivar.Conversations.table()}}

      "/notices" ->
        {conn, {:info, notices_text()}}

      "/context" ->
        {conn, {:info, Cultivar.Window.report(if(conn.log, do: Cultivar.Log.read(conn.log)))}}

      "/nodes" ->
        {conn, handle_line(line)}

      "" ->
        {conn, :ok}

      _ when conn.log == nil ->
        if hd(String.split(line, " ", parts: 2)) in ["/cancel", "/later", "/compact"],
          do: {conn, {:error, "no conversation yet: send a message first, or /continue or /resume an earlier one"}},
          else: {start(conn, line), :ok}

      _ ->
        {conn, handle_line(line, conn.log, conn.token)}
    end
  end

  # A message with no conversation attached: start one (attached before the message is written, so its replies are seen).
  defp start(conn, line) do
    conn = attach_log(conn, Cultivar.Conversations.new_id())
    handle_line(line, conn.log, conn.token)
    conn
  end

  defp detach(conn) do
    if conn.log, do: Cultivar.Log.unsubscribe(conn.log)
    %{conn | log: nil}
  end

  defp attach_log(conn, id) do
    if conn.log && conn.log != id, do: Cultivar.Log.unsubscribe(conn.log)
    Cultivar.Log.subscribe(id)
    %{conn | log: id}
  end

  defp attach(conn, id) do
    {attach_log(conn, id), {:info, tail(id)}}
  end

  @doc """
  What is shown after attaching to a conversation: a header, then the last few events, every line starting `| ` (so
  that none can be mistaken for a reply).
  """
  def tail(id) do
    events = Cultivar.Log.read(id)
    summary = Cultivar.Conversations.summary(id, events)
    running = if Cultivar.Loop.work?(events), do: " A turn is still running or waiting to run.", else: ""
    header = "attached to #{id}: #{summary.messages} messages, last active #{summary.last_at}.#{running}"

    lines =
      events
      |> Enum.flat_map(&tail_lines/1)
      |> Enum.take(-@tail_events)
      |> Enum.flat_map(&String.split(&1, "\n"))
      |> Enum.map(&("| " <> &1))

    Enum.join([header | if(lines == [], do: ["| (nothing in it yet)"], else: ["| ..." | lines])], "\n")
  end

  defp tail_lines(%{"type" => "message", "source" => "console", "body" => %{"text" => text}}), do: ["you: " <> cut(text)]
  defp tail_lines(%{"type" => "message", "source" => source, "body" => %{"text" => text}}), do: ["[#{source}] " <> cut(text)]
  defp tail_lines(event), do: event |> render() |> List.wrap() |> Enum.map(&cut/1)

  defp cut(text) when byte_size(text) > @tail_chars, do: String.slice(text, 0, @tail_chars) <> " [...]"
  defp cut(text), do: text

  defp notices_text do
    case Cultivar.Notices.recent(20) do
      [] ->
        "no notices"

      notices ->
        Cultivar.Notices.mark_shown(notices)
        Enum.join(["recent notices, oldest first:" | for(n <- notices, do: "#{n["ts"]} #{render(n) || inspect(n["body"])}")], "\n")
    end
  end

  @doc """
  Acts on one line typed at the console, for the `console` log (or `log`). The commands that are about a connection
  (`/continue` and so on) are in `handle/2`; this is what a script or test uses.

    * empty        -> nothing
    * `/cancel`    -> a `cancel` event
    * `/compact` or `/compact <focus>` -> a `compact_request` event: the loop compacts its context at the next safe point
    * `/later <text>` -> a `queued` event: a follow-up, delivered when the current turn has finished
    * `/nodes`     -> `{:info, text}`: this node, its peers, which are connected and each one's commit (see `Cultivar.Cluster`)
    * a bare `/later` -> nothing is sent; returns `{:error, usage}`
    * anything else -> a `message` event. `conn` (a connection's token, or nil) is put in its `extra` so that
      other connections attached to the log can tell it is not theirs.

  Returns `:ok`, or `{:error, text}` / `{:info, text}` for the console to show.
  """
  def handle_line(line, log \\ @log, conn \\ nil) do
    case String.trim(line) do
      "" ->
        :ok

      "/cancel" ->
        Cultivar.Router.deliver(%{"log" => log, "source" => "console", "type" => "cancel"})
        :ok

      "/compact" ->
        Cultivar.Compact.request(log, nil)
        :ok

      "/compact " <> focus ->
        Cultivar.Compact.request(log, String.trim(focus))
        :ok

      "/nodes" ->
        {:info, Cultivar.Cluster.report()}

      "/later" ->
        {:error, "usage: /later <text>"}

      "/later " <> text ->
        Cultivar.Router.deliver(%{"log" => log, "source" => "console", "type" => "queued", "body" => %{"text" => String.trim(text)}})
        :ok

      text ->
        extra = if conn, do: %{"conn" => conn}, else: %{}
        Cultivar.Router.deliver(%{"log" => log, "source" => "console", "type" => "message", "body" => %{"text" => text}, "extra" => extra})
        :ok
    end
  end

  # Connections that were open when this code was loaded are in the old code's `loop/2`, and call this one: they
  # are attached to the `console` log, as they always were.
  @doc false
  def loop(socket, state) do
    Cultivar.Log.subscribe(Cultivar.Notices.log())
    loop(socket, state, %{log: "console", token: nil})
  end

  @doc false
  def loop(socket, state, conn) do
    receive do
      {:tcp, ^socket, data} ->
        {items, state} = feed(state, data)

        conn =
          Enum.reduce(items, conn, fn item, conn ->
            {conn, reply} =
              case item do
                {:line, line} -> handle(String.replace_invalid(line), conn)
                :too_long -> {conn, {:error, "error: that line is longer than #{@max_line} bytes; it was not sent"}}
              end

            with {kind, text} when kind in [:error, :info] <- reply, do: :gen_tcp.send(socket, text <> "\n")
            conn
          end)

        Cultivar.Console.loop(socket, state, conn)

      {:event, %{"log" => "notices"} = event} ->
        # Shown as it arrives, and recorded as shown (the marker is derived from the log, not kept here).
        if event["type"] != "notices_shown" do
          for line <- List.wrap(render(event)), do: :gen_tcp.send(socket, line <> "\n")
          Cultivar.Notices.mark_shown([event])
        end

        Cultivar.Console.loop(socket, state, conn)

      {:event, event} ->
        for line <- List.wrap(render_for(event, conn)), do: :gen_tcp.send(socket, line <> "\n")
        Cultivar.Console.loop(socket, state, conn)

      {:tcp_closed, ^socket} ->
        :ok

      {:tcp_error, ^socket, _} ->
        :ok
    end
  end
end
