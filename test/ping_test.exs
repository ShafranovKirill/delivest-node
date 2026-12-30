defmodule DelivestNode.PingTest do
  use Slipstream.SocketTest

  alias DelivestNode.RestartGuard

  defmodule Client do
    use Slipstream
    def start_link(arg), do: Slipstream.start_link(__MODULE__, arg)
    @impl true
    def init(_) do
      socket =
        new_socket()
        |> assign(topic: "node:test", node_id: "test", connected: false)
        |> DelivestNode.Channel.Commands.init()
        |> DelivestNode.Channel.MobileRegistry.init()

      {:ok, connect!(socket, uri: "ws://localhost/socket/websocket", test_mode?: true)}
    end

    @impl true
    defdelegate handle_connect(socket), to: DelivestNode.Channel
    @impl true
    defdelegate handle_join(topic, reply, socket), to: DelivestNode.Channel
    @impl true
    defdelegate handle_message(topic, event, payload, socket), to: DelivestNode.Channel
    @impl true
    defdelegate handle_info(message, socket), to: DelivestNode.Channel
  end

  test "joins an old server and answers ping while a status task waits on its instance" do
    pid = start_supervised!(Client)

    connect_and_assert_join(
      pid,
      "node:test",
      %{
        "capabilities" => [
          "mobile_registry_v1",
          "ping_v1",
          "protection_http_apply_v1",
          "protection_http_revoke_v1"
        ]
      },
      :ok
    )

    parent = self()

    unique =
      System.unique_integer([:positive]) |> Integer.to_string() |> String.pad_leading(12, "0")

    instance_id = "11111111-1111-4111-8111-" <> unique
    operation_id = "aaaaaaaa-aaaa-4aaa-8aaa-" <> unique

    holder =
      spawn(fn ->
        RestartGuard.with_lock(instance_id, fn ->
          send(parent, :lock_held)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :lock_held

    push(pid, "node:test", "command", %{
      "protocol_version" => 1,
      "operation_id" => operation_id,
      "node_id" => "test",
      "instance_id" => instance_id,
      "placement_revision" => 1,
      "action" => "status",
      "args" => %{}
    })

    push(pid, "node:test", "ping", %{"request_id" => "abc"})
    assert_push("node:test", "pong", %{"request_id" => "abc"})
    send(holder, :release)

    assert_push(
      "node:test",
      "command_result",
      %{
        "operation_id" => ^operation_id,
        "status" => "error"
      },
      _,
      3_000
    )
  end
end
