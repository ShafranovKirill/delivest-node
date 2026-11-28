defmodule DelivestNode.Application do
  use Application

  def start(_type, _args) do
    children = [
      {DelivestNode.Registry, []},
      {Task.Supervisor, name: DelivestNode.TaskSupervisor},
      {DelivestNode.Connection, []}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: DelivestNode.Supervisor)
  end
end
