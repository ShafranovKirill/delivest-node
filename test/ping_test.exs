defmodule DelivestNode.PingTest do
  use Slipstream.SocketTest

  defmodule Client do
    use Slipstream
    def start_link(arg), do: Slipstream.start_link(__MODULE__, arg)
    @impl true
    def init(_) do
      socket =
        new_socket()
        |> assign(topic: "node:test", connected: true, heartbeat_task: %{ref: make_ref()})

      {:ok, connect!(socket, uri: "ws://localhost/socket/websocket", test_mode?: true)}
    end

    @impl true
    defdelegate handle_connect(socket), to: DelivestNode.Channel
    @impl true
    defdelegate handle_message(topic, event, payload, socket), to: DelivestNode.Channel
  end

  test "answers while heartbeat task is outstanding" do
    pid = start_supervised!(Client)

    connect_and_assert_join(
      pid,
      "node:test",
      %{"capabilities" => ["mobile_registry_v1", "ping_v1"]},
      :ok
    )

    push(pid, "node:test", "ping", %{"request_id" => "abc"})
    assert_push("node:test", "pong", %{"request_id" => "abc"})
  end
end
