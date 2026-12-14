defmodule Molt.Console do
  @moduledoc """
  A plain-text console: the first interface, and the one to fall back on.

  It listens on a socket file when `:console_socket` is set (connect with
  `nc -U data/console.sock`) and on a localhost TCP port when `:console_port`
  is not 0 (connect with `nc 127.0.0.1 4040`). The socket file is the safer of
  the two: only the user who owns it can connect.

  Each line you send becomes a message in the `console` log, which the running
  turn picks up at its next model call. `/compact [focus]` asks for the context to be compacted (see `Molt.Compact`). `/later <text>` queues the text as a
  follow-up instead: it is held until the current turn has finished, then
  delivered as a message. `/cancel` stops the running turn and discards the
  follow-ups queued before it. Everything that happens in that log is printed back.
  """
  use GenServer

  @log "console"

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  Sends one message to the console log and waits for the turn to end. Returns
  the lines a connected console would have shown. For scripts and tests.
  """
  def say(text, timeout \\ 600_000) do
    Molt.Log.subscribe(@log)
    {:ok, sent} = Molt.Router.deliver(%{"source" => "console", "type" => "message", "body" => %{"text" => text}})
    collect(sent["id"], [], System.monotonic_time(:millisecond) + timeout)
  end

  defp collect(sent, lines, deadline) do
    receive do
      {:event, %{"log" => @log} = event} ->
        lines = lines ++ List.wrap(render(event))

        # The turn that answers this message is the first one to end having seen it.
        if event["type"] in ["assistant", "error", "cancelled"] and (event["body"]["evals"] || []) == [] and
             not Molt.Model.truncated?(event["extra"] || %{}) and
             seen?(event["body"]["seen"], sent) do
          lines
        else
          collect(sent, lines, deadline)
        end
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> lines ++ ["[timed out waiting for a reply]"]
    end
  end

  defp seen?(seen, sent) do
    ids = Enum.map(Molt.Log.read(@log), & &1["id"])
    Enum.find_index(ids, &(&1 == seen)) >= Enum.find_index(ids, &(&1 == sent))
  end

  @doc "How an event is shown on the console. Returns nil for events that are not shown."
  def render(%{"type" => "assistant", "body" => body} = event) do
    extra = event["extra"] || %{}
    text = if (body["text"] || "") == "", do: [], else: ["molt> " <> indent(body["text"])]
    cut = if Molt.Model.truncated?(extra), do: ["[reply cut off at the output limit]"], else: []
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
  def render(%{"type" => "peer_promotion", "body" => %{"text" => text}}), do: "[cluster] " <> indent(text)
  def render(%{"type" => "event", "body" => %{"kind" => "cluster_diverged", "text" => text}}), do: "[cluster] " <> indent(text)
  def render(_), do: nil

  defp indent(text), do: String.replace(text, "\n", "\n      ")

  @impl true
  def init(_) do
    # Raw packets: lines are assembled by `feed/3`. With `packet: :line` a line longer than the socket's
    # receive buffer (1,460 bytes by default) is delivered in pieces, each of which would be taken for a line.
    options = [:binary, packet: :raw, active: false]

    tcp =
      case Molt.Config.get(:console_port) do
        0 -> []
        port -> [:gen_tcp.listen(port, options ++ [reuseaddr: true, ip: {127, 0, 0, 1}])]
      end

    unix =
      case Molt.Config.get(:console_socket) do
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
        {:ok, pid} = Task.Supervisor.start_child(Molt.Tasks, Molt.Console, :serve, [socket])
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

    Molt.Log.subscribe(@log)
    :inet.setopts(socket, active: true)
    :gen_tcp.send(socket, "molt console. Type a message, /later <text> to queue a follow-up, /compact [focus] to compact the context, /nodes to see the cluster, or /cancel to stop the current turn.\n")
    loop(socket)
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

  @doc """
  Acts on one line typed at the console, for the console log (or `log`).

    * empty        -> nothing
    * `/cancel`    -> a `cancel` event
    * `/compact` or `/compact <focus>` -> a `compact_request` event: the loop compacts its context at the next safe point
    * `/later <text>` -> a `queued` event: a follow-up, delivered when the current turn has finished
    * `/nodes`     -> `{:info, text}`: this node, its peers, which are connected and each one's commit (see `Molt.Cluster`)
    * a bare `/later` -> nothing is sent; returns `{:error, usage}`
    * anything else -> a `message` event

  Returns `:ok`, or `{:error, text}` / `{:info, text}` for the console to show.
  """
  def handle_line(line, log \\ @log) do
    case String.trim(line) do
      "" ->
        :ok

      "/cancel" ->
        Molt.Router.deliver(%{"log" => log, "source" => "console", "type" => "cancel"})
        :ok

      "/compact" ->
        Molt.Compact.request(log, nil)
        :ok

      "/compact " <> focus ->
        Molt.Compact.request(log, String.trim(focus))
        :ok

      "/nodes" ->
        {:info, Molt.Cluster.report()}

      "/later" ->
        {:error, "usage: /later <text>"}

      "/later " <> text ->
        Molt.Router.deliver(%{"log" => log, "source" => "console", "type" => "queued", "body" => %{"text" => String.trim(text)}})
        :ok

      text ->
        Molt.Router.deliver(%{"log" => log, "source" => "console", "type" => "message", "body" => %{"text" => text}})
        :ok
    end
  end

  @doc false
  def loop(socket, state \\ {"", false}) do
    receive do
      {:tcp, ^socket, data} ->
        {items, state} = feed(state, data)

        for item <- items do
          reply =
            case item do
              {:line, line} -> handle_line(String.replace_invalid(line))
              :too_long -> {:error, "error: that line is longer than #{@max_line} bytes; it was not sent"}
            end

          with {kind, text} when kind in [:error, :info] <- reply, do: :gen_tcp.send(socket, text <> "\n")
        end

        Molt.Console.loop(socket, state)

      {:event, event} ->
        for line <- List.wrap(render(event)), do: :gen_tcp.send(socket, line <> "\n")
        Molt.Console.loop(socket, state)

      {:tcp_closed, ^socket} ->
        :ok

      {:tcp_error, ^socket, _} ->
        :ok
    end
  end
end
