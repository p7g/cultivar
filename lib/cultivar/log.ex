defmodule Cultivar.Log do
  @moduledoc """
  Append-only event logs, one JSON-lines file per log id. This is all the state
  the system has.

  A single process serialises writes. Appending an event whose id is already in
  the log does nothing, so a source that retries a delivery is harmless.
  Subscribers to a log (or to `:all`) receive `{:event, event}` after each
  append.
  """
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Appends an event. Returns `{:ok, event}`, or `{:duplicate, event}` if its id was already present."
  def append(%{"log" => log} = event) when is_binary(log), do: GenServer.call(__MODULE__, {:append, event}, 30_000)

  @doc "Returns every event in a log, oldest first."
  def read(log) when is_binary(log), do: GenServer.call(__MODULE__, {:read, log}, 30_000)

  @doc """
  Reads a log straight from its file, without going through the node's log
  process. For a separate process, such as the canary, that only needs to look.
  """
  def read_from_disk(log) when is_binary(log), do: read_file(path(log))

  @doc "Returns the ids of all logs."
  def logs, do: GenServer.call(__MODULE__, :logs, 30_000)

  @doc "Undoes `subscribe/1` for the calling process."
  def unsubscribe(log), do: Registry.unregister(Cultivar.PubSub, log)

  @doc "Subscribes the calling process to a log id, or to `:all`."
  def subscribe(log) do
    # Subscribing twice would deliver every event twice.
    if log not in Registry.keys(Cultivar.PubSub, self()), do: {:ok, _} = Registry.register(Cultivar.PubSub, log, nil)
    :ok
  end

  @doc "The file a log is stored in."
  def path(log) do
    name =
      if byte_size(log) <= 120 do
        Base.url_encode64(log, padding: false)
      else
        "h-" <> Base.encode16(:crypto.hash(:sha256, log), case: :lower)
      end

    Path.join([Cultivar.Config.get(:data_dir), "logs", name <> ".jsonl"])
  end

  @impl true
  def init(_) do
    File.mkdir_p!(Path.join(Cultivar.Config.get(:data_dir), "logs"))
    # ids: log id => the set of event ids already written, loaded on first use.
    {:ok, %{ids: %{}}}
  end

  @impl true
  def handle_call({:append, event}, _from, state) do
    log = event["log"]
    {known, state} = ids(state, log)

    if MapSet.member?(known, event["id"]) do
      {:reply, {:duplicate, event}, state}
    else
      line = JSON.encode!(event) <> "\n"

      File.open!(path(log), [:append, :binary], fn file ->
        IO.binwrite(file, line)
        :file.sync(file)
      end)

      broadcast(event)
      {:reply, {:ok, event}, put_in(state.ids[log], MapSet.put(known, event["id"]))}
    end
  end

  def handle_call({:read, log}, _from, state), do: {:reply, read_file(path(log)), state}

  def handle_call(:logs, _from, state) do
    dir = Path.join(Cultivar.Config.get(:data_dir), "logs")

    ids =
      for file <- Path.wildcard(Path.join(dir, "*.jsonl")),
          [first | _] <- [read_file(file)],
          do: first["log"]

    {:reply, Enum.sort(ids), state}
  end

  defp ids(state, log) do
    case state.ids do
      %{^log => known} ->
        {known, state}

      _ ->
        known = MapSet.new(read_file(path(log)), & &1["id"])
        {known, put_in(state.ids[log], known)}
    end
  end

  defp read_file(path) do
    case File.read(path) do
      {:ok, data} ->
        for line <- String.split(data, "\n", trim: true),
            {:ok, event} <- [JSON.decode(line)],
            do: event

      {:error, :enoent} ->
        []
    end
  end

  defp broadcast(event) do
    for key <- [event["log"], :all] do
      Registry.dispatch(Cultivar.PubSub, key, fn entries ->
        for {pid, _} <- entries, do: send(pid, {:event, event})
      end)
    end
  end
end
