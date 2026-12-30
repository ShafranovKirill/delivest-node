defmodule DelivestNode.AthenaProtocolTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{Journal, Registry}

  @fixture Path.join(__DIR__, "fixtures/athena_protocol.json") |> File.read!() |> Jason.decode!()

  setup do
    dir = Path.join(System.tmp_dir!(), "athena-protocol-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    compose = Path.join(dir, "docker-compose.yml")
    File.write!(compose, "services: {}\n")
    old = Application.get_env(:delivest_node, :state_dir)
    Application.put_env(:delivest_node, :state_dir, dir)
    registry = start_supervised!({Registry, path: Path.join(dir, "instances.json"), name: nil})
    command = @fixture["command"]

    assert {:ok, _} =
             Registry.put(%{
               instance_id: command["instance_id"], project_name: "protocol",
               project_dir: dir, compose_files: [compose], gateway_port: 18080,
               placement_revision: 1
             }, registry)

    on_exit(fn ->
      Application.put_env(:delivest_node, :state_dir, old)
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
      # An effect has completed and the socket closes before the ACK reaches Bastion.
      assert :ok = Journal.finish(path, "ok", %{"status" => "stopped"})
      assert {:ok, %{"status" => "ok"}} = Journal.result(command["operation_id"])
      # Read the durable journal with a fresh registry process, as after a restart.
      {:ok, restarted_registry} = Registry.start_link(path: Path.join(ctx.dir, "instances.json"), name: nil)
      assert {:complete, "ok", %{"status" => "stopped"}} =
               Journal.claim(command, command["node_id"], restarted_registry)
      GenServer.stop(restarted_registry)
      assert {:error, _} = Journal.claim(put_in(command, ["args", "changed"], true), command["node_id"], ctx.registry)
      assert {:error, _} = Journal.claim(%{command | "action" => "unknown_command"}, command["node_id"], ctx.registry)
      assert {:error, _} = Journal.claim(%{command | "protocol_version" => @fixture["unsupported_version"]}, command["node_id"], ctx.registry)
      assert File.exists?(path)
    end
  end
end
