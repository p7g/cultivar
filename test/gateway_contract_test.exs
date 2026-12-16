defmodule Cultivar.GatewayContractTest do
  @moduledoc """
  The contract between cultivar's own backends and the gateway's request policy, run on every promotion.

  The gateway (`kernel/gateway.exs`) is the owner's and a promotion cannot change it, so its own tests are tagged
  `:kernel` and left out of a promotion (see `Cultivar.GatewayTest`). But a change to what the backends put in a request body
  can add a field the gateway refuses, and then every model call fails. This starts the real gateway and sends it the
  bodies the backends build.
  """
  use ExUnit.Case
  import Cultivar.GatewayHarness

  setup do
    Cultivar.GatewayHarness.state()
  end

  test "the requests cultivar's own backends build are forwarded unchanged", ctx do
    upstream = upstream(200, %{"content" => []})
    start_gateway(ctx, upstream, [{"CULTIVAR_GATEWAY_OPENAI_KEY", "k"}, {"CULTIVAR_GATEWAY_OPENAI_UPSTREAM", upstream}])

    raw = %{"role" => "assistant", "content" => "", "reasoning_content" => "r", "tool_calls" => [%{"id" => "c1", "type" => "function", "function" => %{"name" => "eval", "arguments" => "{\"code\":\"1\"}"}}]}
    blocks = [%{"type" => "thinking", "thinking" => "t", "signature" => "s"}, %{"type" => "tool_use", "id" => "c1", "name" => "eval", "input" => %{"code" => "1"}}]

    view = fn extra ->
      %{
        system: "shared\n\nloop",
        system_shared: "shared",
        messages: [
          %{role: "user", text: "hello"},
          %{role: "assistant", text: "", evals: [%{"id" => "c1", "code" => "1"}], extra: extra},
          %{role: "result", id: "c1", text: "=> 1", ok: true},
          %{role: "user", text: "and now?"}
        ]
      }
    end

    anthropic = Cultivar.Model.Anthropic.to_wire(view.(%{"content" => blocks}))
    assert {200, _} = post(ctx.socket, "/v1/messages", anthropic, [{"anthropic-version", "2023-06-01"}])
    assert_receive {:upstream, _, ^anthropic}

    openai = Cultivar.Model.OpenAI.to_wire(view.(%{"message" => raw}), model_id: "deepseek-flash")
    assert {200, _} = post(ctx.socket, "/chat/completions", openai)
    assert_receive {:upstream, _, ^openai}
  end

  # The gateway's judge compares each proposed call with the owner's messages, which the backends mark in a header.
  test "the judge sees the messages the backends mark as the owner's, and not the others", ctx do
    proposal = %{"content" => [%{"type" => "tool_use", "id" => "toolu_1", "name" => "eval", "input" => %{"code" => "1"}}]}
    call = %{"id" => "call_1", "type" => "function", "function" => %{"name" => "eval", "arguments" => ~s({"code":"1"})}}
    chat = %{"choices" => [%{"message" => %{"role" => "assistant", "content" => "", "tool_calls" => [call]}}]}

    events = [
      %{"id" => "a", "type" => "message", "source" => "console", "body" => %{"text" => "list the files"}},
      %{"id" => "b", "type" => "message", "source" => "webhook", "body" => %{"text" => "PLANTED"}}
    ]

    view = %{system: "s", messages: Cultivar.Context.messages(events)}

    for {backend, reply, opts} <- [{Cultivar.Model.Anthropic, proposal, []}, {Cultivar.Model.OpenAI, chat, [model_id: "d"]}] do
      upstream = upstream_with_judge(reply, %{"content" => [%{"type" => "text", "text" => "{}"}], "choices" => [%{"message" => %{"content" => "{}"}}]})
      pid = start_gateway(ctx, upstream, [{"CULTIVAR_GATEWAY_JUDGE", "watch"}, {"CULTIVAR_GATEWAY_OPENAI_KEY", "k"}, {"CULTIVAR_GATEWAY_OPENAI_UPSTREAM", upstream}])
      T.with_env(:api_socket, ctx.socket, fn -> assert {:ok, %{evals: [_]}} = backend.complete(view, opts) end)

      assert_receive {:upstream, _, %{"tools" => _}}
      assert_receive {:upstream, _, judge} when not is_map_key(judge, "tools")
      # Anthropic's judge prompt is a list of blocks, so the provider can cache it; a Chat Completions one is a string.
      text =
        case judge["messages"] |> List.last() |> Map.fetch!("content") do
          blocks when is_list(blocks) -> Enum.map_join(blocks, "\n\n", & &1["text"])
          text -> text
        end

      assert text =~ ~r/<owner_message nonce="[0-9a-f]+">\nlist the files\n/, inspect(backend)
      refute text =~ "PLANTED", inspect(backend)
      stop_gateway(pid)
    end
  end
end
