defmodule DelivestNode.HeartbeatTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{Registry, Store}
  alias DelivestNode.Channel.Heartbeat

  defmodule Runner do
    def cmd(_command, _args), do: {"", 1}

    def cmd("docker", args, _opts) do
      project =
        case Enum.find_index(args, &(&1 == "-p")) do
          nil -> String.replace_prefix(List.last(args), "label=com.docker.compose.project=", "")
          index -> Enum.at(args, index + 1)
        end

      if project == "heartbeat-slow", do: Process.sleep(1000)

      cond do
        "inspect" in args ->
          id = List.last(args)

          {Jason.encode!([
             %{
               "Id" => id,
               "RestartCount" => 0,
               "Config" => %{
                 "Labels" => %{
                   "com.docker.compose.project" => id,
                   "com.docker.compose.service" => "server"
                 }
               },
               "HostConfig" => %{"RestartPolicy" => %{"Name" => "always"}}
             }
           ]), 0}

        "config" in args ->
          services =
            Map.new(~w(gateway server client postgres s3), fn service ->
              {service,
               if(service == "gateway",
                 do: %{
                   "ports" => [
                     %{
                       "published" => if(project == "heartbeat-fast", do: 18_081, else: 18_080),
                       "host_ip" => "127.0.0.1"
                     }
                   ]
                 },
                 else: %{}
               )}
            end)

          {Jason.encode!(%{"services" => services}), 0}

        "ps" in args and "compose" in args ->
          {Jason.encode!(
             Enum.map(
               ~w(gateway server client postgres s3),
               &%{"Service" => &1, "State" => "running"}
             )
           ), 0}

        "ps" in args ->
          {project <> "\n", 0}

        true ->
          {"", 0}
      end
    end
  end

  test "a hung Docker project leaves its neighbour fresh and reports its own stale age" do
    previous_runner = Application.get_env(:delivest_node, :runner)
    Application.put_env(:delivest_node, :runner, Runner)
    root = Path.join(System.tmp_dir!(), "heartbeat-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)

    instances =
      Enum.map(
        [
          {"heartbeat-slow", "11111111-1111-4111-8111-111111111111"},
          {"heartbeat-fast", "22222222-2222-4222-8222-222222222222"}
        ],
        fn {project, id} ->
          dir = Path.join(root, project)
          File.mkdir_p!(dir)
          File.write!(Path.join(dir, "reservation.json"), "{}")
          compose = Path.join(dir, "docker-compose.yml")
          File.write!(compose, "services: {}")

          %{
            "instance_id" => id,
            "project_name" => project,
            "project_dir" => dir,
            "compose_files" => [compose],
            "env_file" => nil,
            "gateway_port" => if(project == "heartbeat-fast", do: 18_081, else: 18_080),
            "placement_revision" => 1
          }
        end
      )

    on_exit(fn ->
      Enum.each(instances, &Registry.remove(&1["instance_id"]))
      File.rm_rf!(root)

      if previous_runner == nil,
        do: Application.delete_env(:delivest_node, :runner),
        else: Application.put_env(:delivest_node, :runner, previous_runner)
    end)

    [slow, fast] = instances
    assert {:ok, _} = Registry.put(slow)
    assert {:ok, _} = Registry.put(fast)
    prior = %{{slow["instance_id"], 1} => System.monotonic_time(:millisecond) - 5_000}
    {payload, _cpu, updated} = Heartbeat.collect([slow, fast], nil, prior, 200)
    [slow_row, fast_row] = payload["instances"]
    assert slow_row["status"] == "unknown"
    assert fast_row["status"] == "running"
    assert slow_row["restart_guard"] == [%{"service" => "node", "state" => "unknown"}]
    assert updated[{slow["instance_id"], 1}] == prior[{slow["instance_id"], 1}]
    assert is_integer(updated[{fast["instance_id"], 1}])
    [slow_observation, fast_observation] = payload["metrics"]["observations"]
    assert slow_observation["observation"]["age_ms"] >= 5_000
    assert fast_observation["observation"]["reason"] == nil
    assert {:ok, _} = Store.read(Path.join(fast["project_dir"], "restart_guard.json"), nil)
  end
end
