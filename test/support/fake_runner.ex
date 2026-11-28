defmodule DelivestNode.FakeRunner do
  def cmd("docker", args, _options) do
    send(self(), {:docker, args})

    reply =
      case Process.get(:docker_replies) do
        [next | rest] ->
          Process.put(:docker_replies, rest)
          next

        _ ->
          Process.get(:docker_reply)
      end

    case reply do
      nil -> {"", 1}
      reply -> reply
    end
  end

  def cmd("df", args) do
    send(self(), {:df, args})
    Process.get(:df_reply, {"", 1})
  end
end
