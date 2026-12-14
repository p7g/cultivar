defmodule Cultivar.MixProject do
  use Mix.Project

  # Kernel file. The promoter refuses changes to it.
  def project do
    [
      app: :cultivar,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: false,
      # New protocol implementations must be loadable into a running node.
      consolidate_protocols: false,
      aliases: [test: "test --no-start"],
      # No dependencies. Adding one is a kernel change made by the owner.
      deps: []
    ]
  end

  def application do
    [
      extra_applications: [:logger, :inets, :ssl, :public_key, :crypto],
      mod: {Cultivar.Application, []}
    ]
  end
end
