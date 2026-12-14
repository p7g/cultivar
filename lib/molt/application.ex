defmodule Molt.Application do
  @moduledoc "Starts the node's processes. Nothing here holds state that is not also on disk."
  use Application

  @impl true
  def start(_type, _args) do
    File.mkdir_p!(Molt.Config.get(:data_dir))

    children = [
      {Registry, keys: :unique, name: Molt.Loops},
      {Registry, keys: :duplicate, name: Molt.PubSub},
      {Task.Supervisor, name: Molt.Tasks},
      Molt.Log,
      Molt.Budget,
      Molt.Promoter,
      Molt.Cluster,
      {DynamicSupervisor, name: Molt.LoopSup, max_restarts: 100, max_seconds: 10},
      Molt.Heartbeat,
      Molt.Console,
      # Pick up any conversation that was cut off when the node last stopped.
      Supervisor.child_spec({Task, &Molt.Router.resume_all/0}, restart: :temporary)
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Molt.Supervisor)
  end
end
