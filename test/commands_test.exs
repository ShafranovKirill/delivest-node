defmodule DelivestNode.CommandsTest do
  use Slipstream.SocketTest

  alias DelivestNode.{Channel.Commands, Journal, Registry}

  defmodule Client do
    use Slipstream
    def start_link(arg), do: Slipstream.start_link(__MODULE__, arg)

    @impl true
    def init(%{node: node}) do
      socket =
        new_socket()
        |> assign(topic: "node:" <> node, node_id: node, connected: true)
        |> Commands.init()

      {:ok, connect!(socket, uri: "ws://localhost/socket/websocket", test_mode?: true)}
    end

    @impl true
    def handle_connect(socket), do: {:ok, join(socket, socket.assigns.topic)}
    @impl true
    defdelegate handle_message(topic, event, payload, socket), to: Commands
    @impl true
    def handle_info({:connection_state, caller, connected}, socket) do
      socket = Slipstream.Socket.assign(socket, connected: connected)
      socket = if connected, do: socket, else: Commands.disconnected(socket)
      send(caller, {:connection_state, connected})
      {:noreply, socket}
    end

    defdelegate handle_info(message, socket), to: Commands
  end

  defmodule Runner do
    def cmd("docker", args, _opts) do
      send(:persistent_term.get({__MODULE__, :owner}), {:docker, self(), args})

      receive do
        {:docker_reply, reply} -> reply
      after
        5_000 -> {"", 1}
      end
    end
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "node-commands-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    compose = Path.join(dir, "docker-compose.yml")
    File.write!(compose, "services: {}\n")
    old_state = Application.get_env(:delivest_node, :state_dir)
    old_runner = Application.get_env(:delivest_node, :runner)
    Application.put_env(:delivest_node, :state_dir, dir)
    Application.put_env(:delivest_node, :runner, Runner)
    :persistent_term.put({Runner, :owner}, self())
    node = "99999999-9999-4999-8999-999999999999"
    id = "11111111-1111-4111-8111-111111111111"
    registry = Process.whereis(Registry)
    previous = Registry.list(registry)

    assert {:ok, _} =
             Registry.put(%{
               instance_id: id,
               project_name: "commands_test_#{System.unique_integer([:positive])}",
               project_dir: dir,
               compose_files: [compose],
               gateway_port: 18080,
               placement_revision: 1
             })

    on_exit(fn ->
      unless Enum.any?(previous, &(&1["instance_id"] == id)), do: Registry.remove(id)
      Application.put_env(:delivest_node, :state_dir, old_state)
      Application.put_env(:delivest_node, :runner, old_runner)
      :persistent_term.erase({Runner, :owner})
      File.rm_rf!(dir)
    end)

    %{node: node, id: id, dir: dir}
  end

  test "pending queue stops at sixteen and overloads before ACK", context do
    pid = start_supervised!({Client, %{node: context.node}})
    topic = "node:" <> context.node
    connect_and_assert_join(pid, ^topic, %{}, :ok)

    first = command(context, 1, "status")
    push(pid, topic, "command", first)
    assert_receive {:docker, worker, _}, 1_000
    first_id = first["operation_id"]
    assert_push(^topic, "command_ack", %{"operation_id" => ^first_id})

    assert_push(^topic, "command_progress", %{
      "operation_id" => ^first_id,
      "progress" => %{"stage" => "executing"}
    })

    for number <- 2..17 do
      push(pid, topic, "command", command(context, number, "status"))
    end

    overloaded = command(context, 18, "status")
    overloaded_id = overloaded["operation_id"]
    push(pid, topic, "command", overloaded)

    assert_push(^topic, "command_result", %{
      "operation_id" => ^overloaded_id,
      "status" => "error",
      "result" => %{"reason" => "node overloaded"}
    })

    refute_push(^topic, "command_ack", %{"operation_id" => ^overloaded_id})
    send(pid, {:connection_state, self(), false})
    assert_receive {:connection_state, false}, 1_000
    send(worker, {:docker_reply, {"", 1}})
    assert_eventually(fn -> match?({:ok, %{"status" => "error"}}, Journal.result(first_id)) end)
    refute_receive {:docker, _, _}, 50
  end

  test "one heavy and three light jobs can run together", context do
    socket = socket(context)

    running =
      for {number, action} <- [{1, "backup"}, {2, "status"}, {3, "diagnostics"}, {4, "start"}],
          into: %{} do
        {make_ref(),
         %{
           payload:
             command(context, number, action) |> Map.put("instance_id", "instance-#{number}"),
           queued: 0,
           acked: true
         }}
      end

    assert Enum.count(running, fn {_, job} -> job.payload["action"] == "backup" end) == 1
    refute Commands.available?(job(context, 5, "backup", "other"), Map.values(running))
    refute Commands.available?(job(context, 6, "status", "other"), Map.values(running))

    assert Commands.available?(
             job(context, 7, "stop", "other"),
             Map.values(
               Map.delete(
                 running,
                 Enum.find_value(running, fn {ref, job} ->
                   if job.payload["action"] == "start", do: ref
                 end)
               )
             )
           )

    assert socket.assigns.pending == []
  end

  test "disconnect drops unacked queue and completed result replays", context do
    socket = socket(context)
    queued = job(context, 2, "status", context.id)
    socket = Slipstream.Socket.assign(socket, pending: [queued])
    assert Commands.disconnected(socket).assigns.pending == []

    command = command(context, 1, "status")
    assert {:new, path, _} = Journal.claim(command, context.node)
    assert :ok = Journal.finish(path, "ok", %{"status" => "stopped"})
    assert {:complete, "ok", %{"status" => "stopped"}} = Journal.claim(command, context.node)
    refute_received {:docker, _, _}
  end

  test "after ACK a duplicate does not start another worker, and completion replays", context do
    pid = start_supervised!({Client, %{node: context.node}})
    topic = "node:" <> context.node
    connect_and_assert_join(pid, ^topic, %{}, :ok)
    command = command(context, 1, "status")
    id = command["operation_id"]

    push(pid, topic, "command", command)
    assert_receive {:docker, worker, _}, 1_000
    assert_push(^topic, "command_ack", %{"operation_id" => ^id})
    assert_push(^topic, "command_progress", %{"operation_id" => ^id})

    push(pid, topic, "command", command)
    assert_push(^topic, "command_ack", %{"operation_id" => ^id})
    refute_receive {:docker, _, _}, 50

    send(worker, {:docker_reply, {"", 1}})
    assert_push(^topic, "command_result", %{"operation_id" => ^id, "status" => "error"})
    assert {:ok, %{"status" => "error"}} = Journal.result(id)

    push(pid, topic, "command", command)
    assert_push(^topic, "command_ack", %{"operation_id" => ^id})
    assert_push(^topic, "command_result", %{"operation_id" => ^id, "status" => "error"})
    refute_receive {:docker, _, _}, 50
  end

  test "a conflicting payload with a running operation ID is rejected", context do
    pid = start_supervised!({Client, %{node: context.node}})
    topic = "node:" <> context.node
    connect_and_assert_join(pid, ^topic, %{}, :ok)
    command = command(context, 31, "status")
    id = command["operation_id"]

    push(pid, topic, "command", command)
    assert_receive {:docker, worker, _}, 1_000
    assert_push(^topic, "command_ack", %{"operation_id" => ^id})
    assert_push(^topic, "command_progress", %{"operation_id" => ^id})

    push(pid, topic, "command", %{command | "placement_revision" => 2})

    refute_push(^topic, "command_ack", %{"operation_id" => ^id})
    refute_push(^topic, "command_result", %{"operation_id" => ^id})
    refute_receive {:docker, _, _}, 50
    send(worker, {:docker_reply, {"", 1}})
    assert_push(^topic, "command_result", %{"operation_id" => ^id, "status" => "error"})
    assert {:ok, %{"status" => "error"}} = Journal.result(id)
  end

  test "stop completes after disconnect and replay does not repeat the effect", context do
    pid = start_supervised!({Client, %{node: context.node}})
    topic = "node:" <> context.node
    connect_and_assert_join(pid, ^topic, %{}, :ok)
    command = command(context, 21, "stop")
    id = command["operation_id"]

    config = %{
      "services" =>
        Map.new(~w(gateway server client postgres s3), fn service ->
          {service,
           if(service == "gateway",
             do: %{"ports" => [%{"published" => 18080, "host_ip" => "127.0.0.1"}]},
             else: %{}
           )}
        end)
    }

    push(pid, topic, "command", command)
    assert_push(^topic, "command_ack", %{"operation_id" => ^id})
    assert_push(^topic, "command_progress", %{"operation_id" => ^id})
    assert_receive {:docker, worker, args}, 1_000
    assert Enum.take(args, -3) == ["config", "--format", "json"]
    send(worker, {:docker_reply, {Jason.encode!(config), 0}})
    assert_receive {:docker, ^worker, args}, 1_000
    assert Enum.take(args, -6) == ["stop", "gateway", "server", "client", "postgres", "s3"]

    send(pid, {:connection_state, self(), false})
    assert_receive {:connection_state, false}, 1_000
    send(worker, {:docker_reply, {"", 0}})
    assert_receive {:docker, ^worker, args}, 1_000
    assert Enum.take(args, -3) == ["config", "--format", "json"]
    send(worker, {:docker_reply, {Jason.encode!(config), 0}})
    assert_receive {:docker, ^worker, args}, 1_000
    assert Enum.take(args, -4) == ["ps", "--all", "--format", "json"]
    send(worker, {:docker_reply, {"[]", 0}})

    assert_eventually(fn -> match?({:ok, %{"status" => "ok"}}, Journal.result(id)) end)
    send(pid, {:connection_state, self(), true})
    assert_receive {:connection_state, true}, 1_000
    push(pid, topic, "command", command)
    assert_push(^topic, "command_ack", %{"operation_id" => ^id})
    assert_push(^topic, "command_result", %{"operation_id" => ^id, "status" => "ok"})
    refute_receive {:docker, _, _}, 50
  end

  defp assert_eventually(fun, attempts \\ 100)
  defp assert_eventually(fun, 0), do: assert(fun.())

  defp assert_eventually(fun, attempts) do
    if fun.(),
      do: :ok,
      else:
        (
          Process.sleep(10)
          assert_eventually(fun, attempts - 1)
        )
  end

  defp socket(context) do
    Slipstream.new_socket()
    |> Slipstream.Socket.assign(
      topic: "node:" <> context.node,
      node_id: context.node,
      connected: false
    )
    |> Commands.init()
  end

  defp job(context, number, action, instance_id),
    do: %{
      payload: command(context, number, action) |> Map.put("instance_id", instance_id),
      queued: 0,
      acked: false
    }

  defp command(context, number, action) do
    %{
      "protocol_version" => 1,
      "operation_id" =>
        "aaaaaaaa-aaaa-4aaa-8aaa-#{String.pad_leading(Integer.to_string(number), 12, "0")}",
      "node_id" => context.node,
      "instance_id" => context.id,
      "placement_revision" => 1,
      "action" => action,
      "args" => %{}
    }
  end
end
