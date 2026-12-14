defmodule Cultivar.WindowTest do
  # One compaction threshold, CULTIVAR_COMPACT_AT, and the window it is measured against (see `Cultivar.Window`).
  use ExUnit.Case

  import ExUnit.CaptureLog

  @file_name "context_windows.json"

  setup do
    file = Path.join(Cultivar.Config.get(:data_dir), @file_name)
    Cultivar.Window.reset()
    File.rm(file)

    on_exit(fn ->
      Cultivar.Window.reset()
      File.rm(file)
    end)

    {:ok, windows_file: file, model: "test-model-#{System.unique_integer([:positive])}"}
  end

  defp flush_asked do
    receive do
      {:asked, _} -> flush_asked()
    after
      0 -> :ok
    end
  end

  defp with_settings(settings, fun) do
    Enum.reduce(settings, fun, fn {k, v}, inner -> fn -> T.with_env(k, v, inner) end end).()
  end

  # A stand-in for the gateway's `GET /v1/models/MODEL`: a socket file that answers every request with
  # `answer.(request_line)` = {status, body}, and tells the test which requests it got (`{:asked, request_line}`).
  defp gateway(answer) do
    path = Path.join(System.tmp_dir!(), "cultivar-window-#{System.pid()}-#{System.unique_integer([:positive])}.sock")
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :raw, active: false, ifaddr: {:local, path}])
    test = self()
    pid = spawn(fn -> serve(listener, test, answer) end)

    on_exit(fn ->
      Process.exit(pid, :kill)
      :gen_tcp.close(listener)
      File.rm(path)
    end)

    path
  end

  defp serve(listener, test, answer) do
    with {:ok, socket} <- :gen_tcp.accept(listener) do
      request = read_request(socket, "")
      [line | _] = String.split(request, "\r\n")
      send(test, {:asked, line})
      {status, body} = answer.(line)
      reply = "HTTP/1.1 #{status} X\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n#{body}"
      :gen_tcp.send(socket, reply)
      :gen_tcp.close(socket)
      serve(listener, test, answer)
    end
  end

  defp read_request(socket, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      acc
    else
      {:ok, data} = :gen_tcp.recv(socket, 0, 2_000)
      read_request(socket, acc <> data)
    end
  end

  defp info(model, max_input), do: JSON.encode!(%{"id" => model, "max_input_tokens" => max_input, "max_tokens" => 64_000})

  defp usage_event(log, size), do: Cultivar.Event.new(log, "model", "assistant", %{"text" => "x", "evals" => []}, %{"extra" => %{"usage" => %{"input_tokens" => size}}})

  describe "the setting" do
    test "reads tokens or a share of the window, and nothing else" do
      assert Cultivar.Window.parse("300000") == {:tokens, 300_000}
      assert Cultivar.Window.parse(" 5000 ") == {:tokens, 5_000}
      assert Cultivar.Window.parse(300) == {:tokens, 300}
      assert Cultivar.Window.parse("70%") == {:percent, 70}
      assert Cultivar.Window.parse("12.5%") == {:percent, 12.5}
      for bad <- ["", "abc", "0", "-5", "0%", "101%", "%", "70 percent", "1e5", nil, 0] do
        assert Cultivar.Window.parse(bad) == :error, inspect(bad)
      end
    end

    test "the default is 300000 tokens, CULTIVAR_COMPACT_AT sets it, and the old name is gone" do
      saved = for k <- [:compact_at, :context_window], do: {k, Application.fetch_env(:cultivar, k)}
      for k <- [:compact_at, :context_window], do: Application.delete_env(:cultivar, k)
      old = System.get_env("CULTIVAR_COMPACT_AT_TOKENS")
      System.put_env("CULTIVAR_COMPACT_AT_TOKENS", "5")

      on_exit(fn ->
        for {k, {:ok, v}} <- saved, do: Application.put_env(:cultivar, k, v)
        for k <- ["CULTIVAR_COMPACT_AT", "CULTIVAR_CONTEXT_WINDOW"], do: System.delete_env(k)
        if old, do: System.put_env("CULTIVAR_COMPACT_AT_TOKENS", old), else: System.delete_env("CULTIVAR_COMPACT_AT_TOKENS")
      end)

      assert Cultivar.Window.setting() == {:tokens, 300_000}
      assert Cultivar.Config.get(:context_window) == nil
      System.put_env("CULTIVAR_COMPACT_AT", "70%")
      assert Cultivar.Window.setting() == {:percent, 70}
      System.put_env("CULTIVAR_COMPACT_AT", "250000")
      assert Cultivar.Window.setting() == {:tokens, 250_000}
      # A value that is neither is the default, not a crash.
      System.put_env("CULTIVAR_COMPACT_AT", "lots")
      assert Cultivar.Window.setting() == {:tokens, 300_000}
      System.put_env("CULTIVAR_CONTEXT_WINDOW", "200000")
      assert Cultivar.Config.get(:context_window) == 200_000
    end
  end

  describe "the threshold" do
    test "a token setting is used as it is", %{model: model} do
      with_settings([model_id: model, backend: "fake", context_window: 200_000, compact_at: 150_000], fn ->
        assert %{tokens: 150_000, how: :as_set, window: 200_000, source: :setting} = Cultivar.Window.threshold()
      end)
    end

    test "a share is taken of the window", %{model: model} do
      with_settings([model_id: model, backend: "fake", context_window: 200_000, compact_at: "70%"], fn ->
        assert %{tokens: 140_000, how: :share} = Cultivar.Window.threshold()
      end)

      with_settings([model_id: model, backend: "fake", context_window: 1_000_000, compact_at: "25%"], fn ->
        assert %{tokens: 250_000, how: :share} = Cultivar.Window.threshold()
      end)
    end

    test "a token setting is capped at 90% of a known window", %{model: model} do
      with_settings([model_id: model, backend: "fake", context_window: 200_000, compact_at: 300_000], fn ->
        assert %{tokens: 180_000, how: :capped} = Cultivar.Window.threshold()
        assert Cultivar.Window.tokens() == 180_000
      end)

      # exactly at the cap is not capped
      with_settings([model_id: model, backend: "fake", context_window: 200_000, compact_at: 180_000], fn ->
        assert %{tokens: 180_000, how: :as_set} = Cultivar.Window.threshold()
      end)
    end

    test "a number of tokens is used as it is when the window is unknown, with no log", %{model: model} do
      with_settings([model_id: model, backend: "fake", context_window: nil, compact_at: 300_000], fn ->
        log =
          capture_log(fn ->
            for _ <- 1..3, do: assert(%{tokens: 300_000, how: :as_set_unknown, window: nil, source: :unknown} = Cultivar.Window.threshold())
          end)

        assert log == ""
        assert Cultivar.Window.tokens() == 300_000
      end)

      with_settings([model_id: model, backend: "fake", context_window: nil, compact_at: 5_000], fn ->
        assert %{tokens: 5_000, how: :as_set_unknown} = Cultivar.Window.threshold()
      end)

      with_settings([model_id: model, backend: "fake", context_window: nil, compact_at: 5_000_000], fn ->
        assert %{tokens: 5_000_000, how: :as_set_unknown} = Cultivar.Window.threshold()
      end)
    end

    test "a share with an unknown window is 100000 tokens, and that is logged once per model, not on every call", %{model: model} do
      with_settings([model_id: model, backend: "fake", context_window: nil, compact_at: "70%"], fn ->
        log =
          capture_log(fn ->
            for _ <- 1..5, do: assert(%{tokens: 100_000, how: :fallback, window: nil, source: :unknown} = Cultivar.Window.threshold())
          end)

        assert length(String.split(log, "unknown")) == 2
        assert log =~ model
        assert log =~ "100000"
      end)

      with_settings([model_id: model <> "-b", backend: "fake", context_window: nil, compact_at: "10%"], fn ->
        assert capture_log(fn -> assert %{tokens: 100_000, how: :fallback} = Cultivar.Window.threshold() end) =~ model <> "-b"
      end)
    end

    test "a window learned from an error caps a token setting that was used as it was", %{model: model} do
      with_settings([model_id: model, backend: "fake", context_window: nil, compact_at: 300_000], fn ->
        assert %{tokens: 300_000, how: :as_set_unknown} = Cultivar.Window.threshold()
        Cultivar.Window.learn({:http, 400, ~s({"error":{"message":"prompt is too long: 320000 tokens > 200000 maximum"}})})
        assert %{tokens: 180_000, how: :capped, source: :error} = Cultivar.Window.threshold()
      end)
    end

    test "Compact.size_due? uses it", %{model: model} do
      with_settings([model_id: model, backend: "fake", context_window: 1_000, compact_at: "50%"], fn ->
        refute Cultivar.Compact.size_due?([])
        refute Cultivar.Compact.size_due?([usage_event("l", 500)])
        assert Cultivar.Compact.size_due?([usage_event("l", 501)])
      end)

      with_settings([model_id: model, backend: "fake", context_window: 1_000, compact_at: 5_000], fn ->
        refute Cultivar.Compact.size_due?([usage_event("l", 900)])
        assert Cultivar.Compact.size_due?([usage_event("l", 901)])
      end)
    end
  end

  describe "the window" do
    test "the owner's figure comes before the provider's", %{model: model} do
      socket = gateway(fn _ -> {200, info(model, 1_000_000)} end)

      with_settings([model_id: model, backend: "anthropic", api_socket: socket, context_window: 123_000], fn ->
        assert Cultivar.Window.lookup() == {123_000, :setting}
        refute_receive {:asked, _}, 100
      end)
    end

    test "the provider is asked once per model, through the gateway's route", %{model: model} do
      socket = gateway(fn _ -> {200, info(model, 1_000_000)} end)

      with_settings([model_id: model, backend: "anthropic", api_socket: socket, context_window: nil], fn ->
        assert Cultivar.Window.lookup() == {1_000_000, :provider}
        assert_received {:asked, "GET /v1/models/" <> rest}
        assert rest =~ model
        assert Cultivar.Window.lookup() == {1_000_000, :provider}
        assert Cultivar.Window.threshold().window == 1_000_000
        refute_receive {:asked, _}, 100
      end)
    end

    test "an answer is remembered across a restart, in a small file", %{model: model, windows_file: file} do
      socket = gateway(fn _ -> {200, info(model, 500_000)} end)

      with_settings([model_id: model, backend: "anthropic", api_socket: socket, context_window: nil], fn ->
        assert Cultivar.Window.lookup() == {500_000, :provider}
        assert_received {:asked, _}
      end)

      assert %{"models" => %{^model => %{"provider" => 500_000}}} = file |> File.read!() |> JSON.decode!()

      # A restart: nothing in memory, and no gateway to ask.
      Cultivar.Window.reset()

      with_settings([model_id: model, backend: "anthropic", api_socket: nil, context_window: nil], fn ->
        assert Cultivar.Window.lookup() == {500_000, :provider}
      end)

      # ... and with a gateway, it is not asked again either.
      Cultivar.Window.reset()
      other = gateway(fn _ -> {200, info(model, 1)} end)

      with_settings([model_id: model, backend: "anthropic", api_socket: other, context_window: nil], fn ->
        assert Cultivar.Window.lookup() == {500_000, :provider}
        refute_receive {:asked, _}, 100
      end)
    end

    test "an absent gateway, or one that refuses, means unknown and is not a failure", %{model: model} do
      missing = Path.join(System.tmp_dir!(), "cultivar-window-nowhere-#{System.unique_integer([:positive])}.sock")

      with_settings([model_id: model, backend: "anthropic", api_socket: missing, context_window: nil, compact_at: 300_000], fn ->
        assert Cultivar.Window.lookup() == {nil, :unknown}
        assert %{tokens: 300_000, how: :as_set_unknown} = Cultivar.Window.threshold()
      end)

      for {status, body} <- [
            {404, ~s({"error":{"message":"not found"}})},
            {200, JSON.encode!(%{"id" => "x", "max_input_tokens" => nil, "max_tokens" => nil})},
            {200, "[1]"}
          ] do
        Cultivar.Window.reset()
        socket = gateway(fn _ -> {status, body} end)

        with_settings([model_id: model, backend: "anthropic", api_socket: socket, context_window: nil], fn ->
          assert Cultivar.Window.lookup() == {nil, :unknown}, "status #{status}: #{body}"
          assert_received {:asked, _}
          # asked once: an answer "no figure" is remembered for the life of the node
          assert Cultivar.Window.lookup() == {nil, :unknown}
          refute_receive {:asked, _}, 50
        end)
      end
    end

    test "a failure to get an answer is asked again, but not before the retry interval and not on every call", %{model: model, windows_file: file} do
      for {status, body} <- [{503, ~s({"error":{"message":"the gateway has no key"}})}, {500, "oops"}, {200, "not json"}] do
        Cultivar.Window.reset()
        File.rm(file)
        flush_asked()
        {:ok, state} = Agent.start_link(fn -> {status, body} end)
        socket = gateway(fn _ -> Agent.get(state, & &1) end)

        with_settings([model_id: model, backend: "anthropic", api_socket: socket, context_window: nil, window_retry_ms: 400], fn ->
          assert Cultivar.Window.lookup() == {nil, :unknown}
          assert_received {:asked, _}
          # within the interval: not asked, however many calls
          for _ <- 1..5, do: assert(Cultivar.Window.lookup() == {nil, :unknown})
          refute_receive {:asked, _}, 50

          # after it, the next call asks again; the gateway has a key now
          Agent.update(state, fn _ -> {200, info(model, 1_000_000)} end)
          Process.sleep(450)
          assert Cultivar.Window.lookup() == {1_000_000, :provider}
          assert_received {:asked, _}

          # ... and an answer is asked for once
          for _ <- 1..3, do: assert(Cultivar.Window.lookup() == {1_000_000, :provider})
          refute_receive {:asked, _}, 50
        end)
      end
    end

    test "a failed attempt that fails again waits another interval; a missing socket never raises", %{model: model} do
      missing = Path.join(System.tmp_dir!(), "cultivar-window-nowhere-#{System.unique_integer([:positive])}.sock")

      with_settings([model_id: model, backend: "anthropic", api_socket: missing, context_window: nil, window_retry_ms: 300_000], fn ->
        for _ <- 1..3, do: assert(Cultivar.Window.lookup() == {nil, :unknown})
        assert Cultivar.Window.query(model) == :failed
        assert Cultivar.Window.ask_provider(model) == nil
      end)

      Cultivar.Window.reset()
      socket = gateway(fn _ -> {503, "no key"} end)

      with_settings([model_id: model, backend: "anthropic", api_socket: socket, context_window: nil, window_retry_ms: 300], fn ->
        assert Cultivar.Window.lookup() == {nil, :unknown}
        assert_received {:asked, _}
        Process.sleep(350)
        assert Cultivar.Window.lookup() == {nil, :unknown}
        assert_received {:asked, _}
        assert Cultivar.Window.lookup() == {nil, :unknown}
        refute_receive {:asked, _}, 50
      end)
    end

    test "the retry interval defaults to five minutes" do
      saved = Application.fetch_env(:cultivar, :window_retry_ms)
      Application.delete_env(:cultivar, :window_retry_ms)
      old = System.get_env("CULTIVAR_WINDOW_RETRY_MS")
      System.delete_env("CULTIVAR_WINDOW_RETRY_MS")

      try do
        assert Cultivar.Config.get(:window_retry_ms) == 300_000
        System.put_env("CULTIVAR_WINDOW_RETRY_MS", "1000")
        assert Cultivar.Config.get(:window_retry_ms) == 1_000
      after
        if old, do: System.put_env("CULTIVAR_WINDOW_RETRY_MS", old), else: System.delete_env("CULTIVAR_WINDOW_RETRY_MS")
        with {:ok, v} <- saved, do: Application.put_env(:cultivar, :window_retry_ms, v)
      end
    end

    test "a 404 is an answer: asked once", %{model: model} do
      socket = gateway(fn _ -> {404, ~s({"error":{"message":"not found"}})} end)

      with_settings([model_id: model, backend: "anthropic", api_socket: socket, context_window: nil, window_retry_ms: 0], fn ->
        assert Cultivar.Window.lookup() == {nil, :unknown}
        assert_received {:asked, _}
        assert Cultivar.Window.lookup() == {nil, :unknown}
        refute_receive {:asked, _}, 50
        assert Cultivar.Window.query(model) == {:answer, nil}
      end)
    end

    test "only the anthropic backend asks", %{model: model} do
      socket = gateway(fn _ -> {200, info(model, 1_000_000)} end)

      for backend <- ["fake", "openai"] do
        Cultivar.Window.reset()

        with_settings([model_id: model, backend: backend, api_socket: socket, context_window: nil], fn ->
          assert Cultivar.Window.lookup() == {nil, :unknown}
          refute_receive {:asked, _}, 50
        end)
      end
    end

    test "a window learned from an error that states it, and nothing from one that does not", %{model: model, windows_file: file} do
      with_settings([model_id: model, backend: "fake", api_socket: nil, context_window: nil], fn ->
        # These do not state a maximum: nothing is learned.
        Cultivar.Window.learn({:http, 400, ~s({"error":{"message":"prompt is too long"}})})
        Cultivar.Window.learn({:http, 400, ~s({"error":{"message":"prompt is too long: 5000 characters > 800 maximum"}})})
        Cultivar.Window.learn({:http, 400, ~s({"error":{"code":"context_length_exceeded"}})})
        Cultivar.Window.learn({:http, 500, ~s(prompt is too long: 300000 tokens > 200000 maximum)})
        Cultivar.Window.learn(:fake_failure)
        assert Cultivar.Window.lookup() == {nil, :unknown}
        refute File.exists?(file)

        # The model call itself passes what it got to `learn`: the fake backend can say it.
        view = %{system: "s", messages: [%{role: "user", text: "[context compaction] FAKE_TOO_LONG"}]}
        assert {:error, {:http, 400, _}} = Cultivar.Model.complete(view)
        assert Cultivar.Window.lookup() == {200_000, :error}
        assert %{"models" => %{^model => %{"error" => 200_000}}} = file |> File.read!() |> JSON.decode!()

        # Restarted: still known.
        Cultivar.Window.reset()
        assert Cultivar.Window.lookup() == {200_000, :error}
        assert %{tokens: 180_000, how: :capped, source: :error} = Cultivar.Window.threshold()
      end)
    end

    test "the provider's figure comes before one learned from an error, which is kept", %{model: model, windows_file: file} do
      socket = gateway(fn _ -> {200, info(model, 1_000_000)} end)

      with_settings([model_id: model, backend: "anthropic", api_socket: socket, context_window: nil], fn ->
        Cultivar.Window.learn({:http, 400, ~s({"error":{"message":"prompt is too long: 250,000 tokens > 200,000 maximum"}})})
        assert Cultivar.Window.lookup() == {1_000_000, :provider}
        assert %{"models" => %{^model => %{"provider" => 1_000_000, "error" => 200_000}}} = file |> File.read!() |> JSON.decode!()
      end)
    end

    test "the stated maximum is read from the API's wording only" do
      assert Cultivar.Window.stated_maximum("prompt is too long: 250000 tokens > 200000 maximum") == 200_000
      assert Cultivar.Window.stated_maximum("prompt is too long: 1,250,000 tokens > 1,000,000 maximum") == 1_000_000
      assert Cultivar.Window.stated_maximum("prompt is too long") == nil
      assert Cultivar.Window.stated_maximum("maximum context length is 8192 tokens, you sent 9000") == nil
      assert Cultivar.Window.stated_maximum(nil) == nil
    end
  end

  describe "/context" do
    test "shows the model, the window and where it came from, the threshold and the last reported size", %{model: model} do
      with_settings([model_id: model, backend: "fake", context_window: 200_000, compact_at: "70%"], fn ->
        assert {_, {:info, text}} = Cultivar.Console.handle("/context", %{log: nil, token: "t"})
        assert text =~ "model: #{model}"
        assert text =~ "window: 200000 tokens (CULTIVAR_CONTEXT_WINDOW)"
        assert text =~ "compacts at: 140000 tokens (70% of the window)"
        assert text =~ "no conversation attached"

        log = Cultivar.Conversations.new_id()
        Cultivar.Log.append(Cultivar.Event.new(log, "console", "message", %{"text" => "hi"}))
        assert {_, {:info, text}} = Cultivar.Console.handle("/context", %{log: log, token: "t"})
        assert text =~ "none yet"
        Cultivar.Log.append(usage_event(log, 1234))
        assert {_, {:info, text}} = Cultivar.Console.handle("/context", %{log: log, token: "t"})
        assert text =~ "last call reported: 1234 tokens"
      end)

      with_settings([model_id: model, backend: "fake", context_window: 200_000, compact_at: 300_000], fn ->
        assert {_, {:info, text}} = Cultivar.Console.handle("/context", %{log: nil, token: "t"})
        assert text =~ "compacts at: 180000 tokens (CULTIVAR_COMPACT_AT 300000 tokens, capped at 90% of the window)"
      end)

      with_settings([model_id: model <> "-u", backend: "fake", context_window: nil, compact_at: 300_000], fn ->
        capture_log(fn ->
          assert {_, {:info, text}} = Cultivar.Console.handle("/context", %{log: nil, token: "t"})
          assert text =~ "window: unknown"
          assert text =~ "compacts at: 300000 tokens (CULTIVAR_COMPACT_AT 300000 tokens, as set; the window is unknown, so there is no cap)"
        end)
      end)

      with_settings([model_id: model <> "-p", backend: "fake", context_window: nil, compact_at: "70%"], fn ->
        capture_log(fn ->
          assert {_, {:info, text}} = Cultivar.Console.handle("/context", %{log: nil, token: "t"})
          assert text =~ "compacts at: 100000 tokens (CULTIVAR_COMPACT_AT 70% is a share and needs the window, which is unknown; the fallback)"
        end)
      end)
    end
  end
end
