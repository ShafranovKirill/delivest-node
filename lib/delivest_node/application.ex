defmodule DelivestNode.Application do
  use Application

  def start(_type, _args) do
    children = [
      {DelivestNode.Registry, []},
      {DelivestNode.Shell.Stats, []},
      {DelivestNode.Infrastructure.Cache, []},
      {DelivestNode.DockerEvents, []},
      {Task.Supervisor, name: DelivestNode.TaskSupervisor},
      {Task, &DelivestNode.Backup.recover_interrupted/0},
      {DelivestNode.Channel.Heartbeat, []},
      {DelivestNode.Watchdog, []},
      {DelivestNode.Connection, []}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: DelivestNode.Supervisor)
  end
end
