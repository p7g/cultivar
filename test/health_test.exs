defmodule Molt.HealthTest do
  use ExUnit.Case

  test "passes on a working node" do
    T.message(T.log(), "hello")
    assert Molt.Health.check() == :ok
  end

  test "fails if the model API is reachable but no longer accepts the latest conversation" do
    # A conversation with history, so there is something to replay.
    log = T.log()
    T.message(log, "hello")
    T.await(log, &(T.texts(&1) == ["echo: hello"]))

    # A stand-in API that answers the ping and then refuses the replayed conversation.
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)

    spawn_link(fn ->
      for {status, body} <- [{200, ~s({"content":[{"type":"text","text":"ok"}]})}, {400, ~s({"type":"error","error":{"message":"this conversation is no longer valid"}})}] do
        {:ok, socket} = :gen_tcp.accept(listener, 5_000)
        read(socket, "")
        :gen_tcp.send(socket, "HTTP/1.1 #{status} X\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n#{body}")
        :gen_tcp.close(socket)
      end
    end)

    T.with_env(:backend, "anthropic", fn ->
      T.with_env(:api_base, "http://127.0.0.1:#{port}", fn ->
        assert {:error, {:conversation_no_longer_accepted, ^log, {:http, 400, _}}} = Molt.Health.check()
      end)
    end)

    Application.put_env(:molt, :backend, "fake")
  end

  defp read(socket, acc) do
    {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
    acc = acc <> data

    with [head, rest] <- String.split(acc, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(rest) >= String.to_integer(length) do
      :ok
    else
      _ -> read(socket, acc)
    end
  end
end
