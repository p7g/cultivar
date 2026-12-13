defmodule Molt.Trust do
  @moduledoc """
  Which event sources are trusted, and whether a log is tainted.

  A log is tainted once it holds any event from an untrusted source. A tainted
  loop is assumed to be compromised by whatever it read, so it does not get
  eval. See kernel/INVARIANTS.md.
  """

  # "eval" is trusted only while eval cannot fetch outside content. When it can,
  # results that carry such content need their own source label.
  @trusted ~w(console ui model eval promoter loop)

  @doc "True if events from this source count as coming from the owner or the system itself."
  def trusted?(source), do: source in @trusted

  @doc "True if any event in the list came from an untrusted source."
  def tainted?(events), do: Enum.any?(events, &(not trusted?(&1["source"])))
end
