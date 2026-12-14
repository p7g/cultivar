defmodule Cultivar.Application do
  @moduledoc "Starts the node's processes. Nothing here holds state that is not also on disk."
  use Application

  @impl true
  def start(_type, _args) do
    File.mkdir_p!(Cultivar.Config.get(:data_dir))

    children = [
      {Registry, keys: :unique, name: Cultivar.Loops},
      {Registry, keys: :duplicate, name: Cultivar.PubSub},
      {Task.Supervisor, name: Cultivar.Tasks},
      Cultivar.Log,
      Cultivar.Budget,
      Cultivar.Promoter,
      Cultivar.Cluster,
      {DynamicSupervisor, name: Cultivar.LoopSup, max_restarts: 100, max_seconds: 10},
      Cultivar.Heartbeat,
      Cultivar.Console,
      # Pick up any conversation that was cut off when the node last stopped.
      Supervisor.child_spec({Task, &Cultivar.Router.resume_all/0}, restart: :temporary)
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Cultivar.Supervisor)
  end
end
