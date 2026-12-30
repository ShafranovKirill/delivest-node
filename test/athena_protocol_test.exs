defmodule DelivestNode.AthenaProtocolTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{Compose, Journal, Registry}

  @fixture Path.join(__DIR__, "fixtures/athena_protocol.json") |> File.read!() |> Jason.decode!()

  setup do
    dir = Path.join(System.tmp_dir!(), "athena-protocol-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    compose = Path.join(dir, "docker-compose.yml")
    File.write!(compose, "services: {}\n")
    old = Application.get_env(:delivest_node, :state_dir)
    old_runner = Application.get_env(:delivest_node, :runner)
    Application.put_env(:delivest_node, :state_dir, dir)
    Application.put_env(:delivest_node, :runner, DelivestNode.FakeRunner)
    registry = start_supervised!({Registry, path: Path.join(dir, "instances.json"), name: nil})
    command = @fixture["command"]

    assert {:ok, _} =
             Registry.put(
               %{
                 instance_id: command["instance_id"],
                 project_name: "protocol",
                 project_dir: dir,
                 compose_files: [compose],
                 gateway_port: 18080,
                 placement_revision: 1
               },
               registry
             )

    on_exit(fn ->
      Application.put_env(:delivest_node, :state_dir, old)
      Application.put_env(:delivest_node, :runner, old_runner)
      File.rm_rf!(dir)
    end)

    %{registry: registry, command: command, dir: dir}
  end

  for {node_name, node} <- @fixture["nodes"], {bastion_name, bastion} <- @fixture["bastions"] do
    test "#{node_name} to #{bastion_name}: v1 restart, lost ACK and duplicate ID", ctx do
      node_caps = unquote(node["capabilities"])
      bastion_caps = unquote(bastion["capabilities"])
      negotiated = Enum.filter(node_caps, &(&1 in bastion_caps))
      assert Enum.all?(@fixture["required"], &(&1 in negotiated))
      assert "ping_v1" in negotiated == ("ping_v1" in node_caps and "ping_v1" in bastion_caps)

      command = ctx.command
      assert {:new, path, _} = Journal.claim(command, command["node_id"], ctx.registry)
      {:ok, instance} = Registry.get(command["instance_id"], ctx.registry)

      services =
        Map.new(~w(gateway server client postgres s3), fn name ->
          {name,
           if(name == "gateway",
             do: %{"ports" => [%{"published" => 18080, "host_ip" => "127.0.0.1"}]},
             else: %{}
           )}
        end)

      config = {Jason.encode!(%{"services" => services}), 0}

      ps =
        Enum.map(~w(gateway server client postgres s3), &%{"Service" => &1, "State" => "exited"})

      Process.put(:docker_replies, [config, {"", 0}, config, {Jason.encode!(ps), 0}])
      assert {:ok, result} = Compose.run_action(instance, "stop")
      assert Map.take(result, ["status"]) == @fixture["command_result"]["result"]
      assert :ok = Journal.finish(path, "ok", result)
      assert Enum.count(drain_docker([]), &("stop" in &1)) == 1

      assert {:ok, %{"operation_id" => id, "status" => status, "result" => saved}} =
               Journal.result(command["operation_id"])

      assert %{"operation_id" => id} == @fixture["command_ack"]
      assert status == "ok"
      assert saved == result

      assert Map.take(
               %{"operation_id" => id, "status" => status, "result" => saved},
               ["operation_id", "status"]
             ) ==
               Map.take(@fixture["command_result"], ["operation_id", "status"])

      # Read the durable journal with a fresh registry process, as after a restart.
      {:ok, restarted_registry} =
        Registry.start_link(path: Path.join(ctx.dir, "instances.json"), name: nil)

      assert {:complete, "ok", %{"status" => "stopped"}} =
               Journal.claim(command, command["node_id"], restarted_registry)

      assert drain_docker([]) == []
      GenServer.stop(restarted_registry)

      assert {:error, "operation ID was reused with another target or arguments"} =
               Journal.claim(
                 %{command | "action" => "start"},
                 command["node_id"],
                 ctx.registry
               )

      assert {:ok, %{"status" => "ok", "result" => ^result}} =
               Journal.result(command["operation_id"])

      assert drain_docker([]) == []

      assert {:error, _} =
               Journal.claim(
                 %{command | "action" => "unknown_command"},
                 command["node_id"],
                 ctx.registry
               )

      assert {:error, _} =
               Journal.claim(
                 %{command | "protocol_version" => @fixture["unsupported_version"]},
                 command["node_id"],
                 ctx.registry
               )

      assert File.exists?(path)
    end
  end

  defp drain_docker(acc) do
    receive do
      {:docker, args} -> drain_docker([args | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
