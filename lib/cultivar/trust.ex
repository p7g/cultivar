defmodule Cultivar.Trust do
  @moduledoc """
  Which event sources are trusted, and whether a log is tainted.

  A log is tainted once it holds any event from an untrusted source, or a model
  reply that carries content a provider-run tool fetched (see `outside_content?/1`).
  A tainted loop is assumed to be compromised by whatever it read, so it does not
  get eval. See kernel/INVARIANTS.md.
  """

  # "eval" is trusted only while eval cannot fetch outside content. When it can,
  # results that carry such content need their own source label.
  @trusted ~w(console ui model eval promoter loop)

  @doc "True if events from this source count as coming from the owner or the system itself."
  def trusted?(source), do: source in @trusted or String.starts_with?(source, "node:")

  @doc """
  The source label for a message that arrives from a log on another node (see `Cultivar.Cluster`). This is the one place
  that decides how trust travels with it: a clean sending log gives `"node:NAME:LOG"`, which is trusted like the
  owner's own loops; a tainted one gives `"node-tainted:NAME:LOG"`, which is not, so it taints the receiving log
  like any untrusted source. `log` is nil for a message that did not come from a loop (then it is clean: it was sent
  by code the owner or a trusted loop ran). The receiving node builds the label; the sender only reports its log's state.
  """
  def remote_source(node_name, log, tainted?) do
    prefix = if tainted?, do: "node-tainted", else: "node"
    Enum.join([prefix, node_name] ++ if(log, do: [log], else: []), ":")
  end

  @doc "True for a source made by `remote_source/3`, clean or not."
  def remote?(source), do: String.starts_with?(source, "node:") or String.starts_with?(source, "node-tainted:")

  @doc "True if any event in the list came from an untrusted source, or is a model reply carrying outside content."
  def tainted?(events), do: Enum.any?(events, &(not trusted?(&1["source"]) or outside_content?(&1)))

  @doc """
  True for a model reply that holds what a provider-run tool did (web search, web fetch, code execution, a remote MCP
  server...). The source of such a reply is `model`, which is trusted, but the provider put text from outside into it,
  so it counts as untrusted content. The gateway forwards these tools only when the owner allows them
  (`CULTIVAR_GATEWAY_TOOLS`); the node's own backends do not ask for them today, so this is the guard that has to be in
  place before anything does.

  Anthropic: a `server_tool_use` block, or any block whose type ends in `_tool_result` (`web_search_tool_result`,
  `web_fetch_tool_result`, `mcp_tool_result`, ...; the node's own `tool_result` does not). Chat Completions: the raw
  message has `annotations` (url citations are how web results show), which is as close as that API comes to a mark.

  Not covered: eval can call the gateway itself with such tools allowed, and the text comes back in an `eval_result`,
  which is trusted. Allowing a provider-run tool is an owner decision that opens that path too.
  """
  def outside_content?(%{"type" => "assistant", "extra" => %{"content" => content}}) when is_list(content),
    do: Enum.any?(content, &provider_run_block?/1)

  def outside_content?(%{"type" => "assistant", "extra" => %{"message" => %{"annotations" => [_ | _]}}}), do: true
  def outside_content?(_event), do: false

  defp provider_run_block?(%{"type" => type}) when is_binary(type), do: type == "server_tool_use" or String.ends_with?(type, "_tool_result")
  defp provider_run_block?(_block), do: false
end
