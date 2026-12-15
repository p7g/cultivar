defmodule Cultivar.SandboxEnvTest do
  @moduledoc """
  kernel/sandbox.sh lets into the sandbox only the CULTIVAR_* settings it lists (`node_settings`). This checks that
  every setting the node's code reads is on that list, so that a promotion which starts reading a new one fails here
  instead of the setting being dropped without a word when the node runs sandboxed. If it fails: the setting has to be
  added to `node_settings` by the owner (sandbox.sh is a kernel file), or, if the node must not get it from outside,
  to `@not_from_outside` below with the reason.
  """
  use ExUnit.Case, async: true

  # Names the node's code mentions that do not come in through sandbox.sh's list, and why.
  @not_from_outside %{
    # A provider key for a direct connection. Inside the sandbox there is no network, and keys stay outside.
    "API_KEY" => "a key",
    # Set by sandbox.sh itself, as the path of the gateway's socket inside.
    "API_SOCKET" => "set by sandbox.sh",
    # Set inside, by the promoter, for the canary's VM.
    "CANARY_LOG" => "set by the promoter",
    "CANARY_EVAL" => "set by the promoter",
    "CANARY_COMMIT" => "set by the promoter",
    # Prefixes, used to strip the cluster's settings from the environment of a fresh VM.
    "CLUSTER_" => "a prefix",
    "NODE_" => "a prefix"
  }

  # Settings that must never be let in: secrets, and what the node is deliberately not told.
  @never_inside ~w(STATE API_KEY API_SOCKET CLUSTER_PEERS CLUSTER_LISTEN CLUSTER_NAME NODE_COOKIE_FILE NODE_LINK_DIR)

  defp allowed do
    script = File.read!("kernel/sandbox.sh")
    [_, list] = Regex.run(~r/^node_settings=\(\n(.*?)^\)/ms, script)
    String.split(list)
  end

  defp read_by_node do
    for file <- Path.wildcard("lib/**/*.ex"),
        [_, name] <- Regex.scan(~r/"CULTIVAR_([A-Z0-9_]+)"/, File.read!(file)),
        into: MapSet.new(),
        do: name
  end

  test "every CULTIVAR_* setting the node reads gets into the sandbox" do
    missing = read_by_node() |> Enum.reject(&(&1 in allowed() or Map.has_key?(@not_from_outside, &1))) |> Enum.sort()

    assert missing == [],
           "the node reads #{Enum.map_join(missing, ", ", &("CULTIVAR_" <> &1))}, but kernel/sandbox.sh does not let " <>
             "it in (node_settings). Ask the owner to add it there, or list it in @not_from_outside with the reason."
  end

  test "no secret, and nothing the node is not to be told, is on the list" do
    assert allowed() != []
    assert Enum.filter(allowed(), &(&1 in @never_inside)) == []
  end
end
