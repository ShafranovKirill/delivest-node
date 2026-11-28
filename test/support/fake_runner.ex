defmodule DelivestNode.FakeRunner do
  def cmd("docker", args, _options) do
    send(self(), {:docker, args})

    case Process.get(:docker_reply) do
      nil -> {"", 1}
      reply -> reply
    end
  end

  def cmd("df", _args), do: {"", 1}
end
