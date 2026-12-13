defmodule Molt.Console do
  @moduledoc """
  A plain-text console on a localhost TCP port: the first interface, and the one
  to fall back on. Connect with `nc 127.0.0.1 4040`.

  Each line you send becomes a message in the `console` log. `/cancel` stops the
  running turn. Everything that happens in that log is printed back.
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
  def render(%{"type" => "assistant", "body" => body}) do
    text = if (body["text"] || "") == "", do: [], else: ["molt> " <> indent(body["text"])]
    text ++ for(eval <- body["evals"] || [], do: "[eval] " <> indent(eval["code"]))
  end

  def render(%{"type" => "eval_result", "body" => body}), do: "[result #{if body["ok"], do: "ok", else: "error"}] " <> indent(body["text"] || "")
  def render(%{"type" => "code_changed", "body" => body}), do: "[code changed] #{body["summary"]} (#{body["commit"]})"
  def render(%{"type" => "error", "body" => body}), do: "[error] " <> indent(body["reason"] || "")
  def render(%{"type" => "cancelled"}), do: "[cancelled]"
  def render(%{"type" => "message", "source" => "console"}), do: nil
  def render(%{"type" => "message", "source" => source, "body" => %{"text" => text}}), do: "[#{source}] " <> indent(text)
  def render(_), do: nil

  defp indent(text), do: String.replace(text, "\n", "\n      ")

  @impl true
  def init(_) do
    case Molt.Config.get(:console_port) do
      0 ->
        :ignore

      port ->
        {:ok, listener} = :gen_tcp.listen(port, [:binary, packet: :line, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
        send(self(), :accept)
        {:ok, listener}
    end
  end

  @impl true
  def handle_info(:accept, listener) do
    case :gen_tcp.accept(listener, 1_000) do
      {:ok, socket} ->
        {:ok, pid} = Task.Supervisor.start_child(Molt.Tasks, Molt.Console, :serve, [socket])
        :gen_tcp.controlling_process(socket, pid)
        send(pid, :ready)

      {:error, :timeout} ->
        :ok
    end

    send(self(), :accept)
    {:noreply, listener}
  end

  @doc false
  def serve(socket) do
    receive do
      :ready -> :ok
    end

    Molt.Log.subscribe(@log)
    :inet.setopts(socket, active: true)
    :gen_tcp.send(socket, "molt console. Type a message, or /cancel to stop the current turn.\n")
    loop(socket)
  end

  @doc false
  def loop(socket) do
    receive do
      {:tcp, ^socket, line} ->
        case String.trim(line) do
          "" -> :ok
          "/cancel" -> Molt.Router.deliver(%{"source" => "console", "type" => "cancel"})
          text -> Molt.Router.deliver(%{"source" => "console", "type" => "message", "body" => %{"text" => text}})
        end

        Molt.Console.loop(socket)

      {:event, event} ->
        for line <- List.wrap(render(event)), do: :gen_tcp.send(socket, line <> "\n")
        Molt.Console.loop(socket)

      {:tcp_closed, ^socket} ->
        :ok

      {:tcp_error, ^socket, _} ->
        :ok
    end
  end
end
