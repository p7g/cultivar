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
end
