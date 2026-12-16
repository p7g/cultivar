defmodule Cultivar.Trust do
  @moduledoc """
  Which event sources are trusted, and whether a log is tainted.

  A log is tainted once it holds any event from an untrusted source. A tainted
  loop is assumed to be compromised by whatever it read, so it does not get
  eval. See kernel/INVARIANTS.md.
  """

  # "eval" is trusted only while eval cannot fetch outside content. When it can,
  # results that carry such content need their own source label.
  @trusted ~w(console ui model eval promoter loop)

  # The sources that are the owner's own words, as opposed to the system's.
  @owner ~w(console ui)

  @doc "True if events from this source count as coming from the owner or the system itself."
  def trusted?(source), do: source in @trusted or String.starts_with?(source, "node:")

  @doc """
  True if events from this source are the owner's own words. The gateway's judge
  compares the model's actions with these messages and with nothing else the
  conversation holds (see `Cultivar.Context`).
  """
  def owner?(source), do: source in @owner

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

  @doc "True if any event in the list came from an untrusted source."
  def tainted?(events), do: Enum.any?(events, &(not trusted?(&1["source"])))
end
