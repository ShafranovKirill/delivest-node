defmodule DelivestNode.JournalTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{Journal, Registry}

  setup do
    dir = Path.join(System.tmp_dir!(), "node-journal-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    compose = Path.join(dir, "docker-compose.yml")
    File.write!(compose, "services: {}\n")
    original_state = Application.get_env(:delivest_node, :state_dir)
    original_runner = Application.get_env(:delivest_node, :runner)
    Application.put_env(:delivest_node, :state_dir, dir)
    Application.put_env(:delivest_node, :runner, DelivestNode.FakeRunner)
    server = start_supervised!({Registry, path: Path.join(dir, "instances.json"), name: nil})
    id = "11111111-1111-4111-8111-111111111111"
    node = "99999999-9999-4999-8999-999999999999"

    assert {:ok, _} =
             Registry.put(
               %{
                 instance_id: id,
                 project_name: "first",
                 project_dir: dir,
                 compose_files: [compose],
                 gateway_port: 18080,
                 placement_revision: 1
               },
               server
             )

    on_exit(fn ->
      Application.put_env(:delivest_node, :state_dir, original_state)
      Application.put_env(:delivest_node, :runner, original_runner)
      File.rm_rf!(dir)
    end)

    %{dir: dir, server: server, id: id, node: node}
  end

  test "one operation ID retains its result and cannot target another revision", context do
    command = command(context)
    assert {:new, path, _} = Journal.claim(command, context.node, context.server)
    assert :ok = Journal.finish(path, "ok", %{"status" => "stopped"})

    assert {:complete, "ok", %{"status" => "stopped"}} =
             Journal.claim(command, context.node, context.server)

    assert {:error, _} =
             Journal.claim(%{command | "placement_revision" => 2}, context.node, context.server)

    assert {:error, _} =
             Journal.claim(%{command | "node_id" => "other"}, context.node, context.server)

    refute_received {:docker, _}
  end

  test "an interrupted stop becomes unknown when the actual state cannot prove completion",
       context do
    command = command(context)
    assert {:new, _path, _} = Journal.claim(command, context.node, context.server)
    Process.put(:docker_reply, {"broken", 1})
    assert {:unknown, %{"reason" => _}} = Journal.claim(command, context.node, context.server)
    assert_received {:docker, _}
  end

  test "a previously unknown stop becomes successful when its project is confirmed stopped",
       context do
    command = command(context)
    assert {:new, path, _} = Journal.claim(command, context.node, context.server)
    assert :ok = Journal.finish(path, "unknown", %{"reason" => "transport interrupted"})

    config = %{
      "services" =>
        Map.new(~w(gateway server client postgres s3), fn name ->
          service =
            if name == "gateway",
              do: %{"ports" => [%{"published" => 18080, "host_ip" => "127.0.0.1"}]},
              else: %{}

          {name, service}
        end)
    }

    ps = Enum.map(~w(gateway server client postgres s3), &%{"Service" => &1, "State" => "exited"})
    Process.put(:docker_replies, [{Jason.encode!(config), 0}, {Jason.encode!(ps), 0}])

    assert {:complete, "ok", %{"status" => "stopped"}} =
             Journal.claim(command, context.node, context.server)

    assert {:ok, %{"status" => "ok"}} = Journal.result(command["operation_id"])
  end

  defp command(context) do
    %{
      "protocol_version" => 1,
      "operation_id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      "node_id" => context.node,
      "instance_id" => context.id,
      "placement_revision" => 1,
      "action" => "stop",
      "args" => %{}
    }
  end
end
