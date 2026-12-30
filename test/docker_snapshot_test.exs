defmodule DelivestNode.DockerSnapshotTest do
  use ExUnit.Case, async: false
  alias DelivestNode.{Compose, DockerSnapshot}

  defmodule Runner do
    def cmd("docker", ["ps", "--all", "--no-trunc" | _], _) do
      send(Process.get(:owner), :inventory)
      ids = Process.get(:ids)
      {Enum.map_join(ids, "\n", fn {id, project} -> "#{id}\t#{project}" end) <> "\n", 0}
    end

    def cmd("docker", ["inspect", "--type", "container", "--format", _format | ids], _) do
      send(Process.get(:owner), {:inspect, ids})
      project = Process.get(:project)
      ids = Enum.reject(ids, &(&1 == Process.get(:drop_id)))

      rows =
        Enum.map(Enum.with_index(ids), fn {id, index} ->
          service = Enum.at(~w(gateway server client postgres s3), rem(index, 5))
          project = Map.get(Process.get(:project_by_id, %{}), id, project)

          %{
            "Id" => id,
            "RestartCount" => 0,
            "Config" => %{
              "Labels" => %{
                "com.docker.compose.project" => project,
                "com.docker.compose.service" => service
              }
            },
            "HostConfig" => %{
              "RestartPolicy" => %{"Name" => "always"},
              "NetworkMode" => project <> "_default",
              "PortBindings" =>
                if(service == "gateway",
                  do: %{"80/tcp" => [%{"HostIp" => "127.0.0.1", "HostPort" => "18080"}]},
                  else: %{}
                )
            },
            "State" => %{"Status" => Process.get(:state, "running")}
          }
        end)

      {Enum.map_join(rows, "\n", fn row ->
         [
           row["Id"],
           row["RestartCount"],
           row["Config"]["Labels"],
           row["HostConfig"]["RestartPolicy"]["Name"],
           row["State"]["Status"],
           row["HostConfig"]["NetworkMode"],
           row["HostConfig"]["PortBindings"]
         ]
         |> Enum.map_join("\t", &Jason.encode!/1)
       end), if(Process.get(:drop_id), do: 1, else: 0)}
    end

    def cmd("docker", args, _) do
      cond do
        "config" in args ->
          services =
            Map.new(~w(gateway server client postgres s3), fn service ->
              {service,
               if(service == "gateway",
                 do: %{"ports" => [%{"published" => 18080, "host_ip" => "127.0.0.1"}]},
                 else: %{}
               )}
            end)

          {Jason.encode!(%{"services" => services}), 0}

        "ps" in args ->
          {Jason.encode!(
             Enum.map(
               ~w(gateway server client postgres s3),
               &%{"Service" => &1, "State" => Process.get(:state, "running")}
             )
           ), 0}
      end
    end
  end

  test "batch inspect excludes unrelated IDs and matches legacy Compose status" do
    previous = Application.get_env(:delivest_node, :runner)
    Application.put_env(:delivest_node, :runner, Runner)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:delivest_node, :runner, previous),
        else: Application.delete_env(:delivest_node, :runner)
    end)

    project = "snapshot-test"
    Process.put(:owner, self())
    Process.put(:project, project)
    ids = Enum.map(1..5, fn n -> String.pad_leading(Integer.to_string(n, 16), 64, "0") end)
    unrelated = String.duplicate("f", 64)
    Process.put(:ids, Enum.map(ids, &{&1, project}) ++ [{unrelated, "unrelated"}])

    instance = %{
      "project_name" => project,
      "project_dir" => "/tmp",
      "compose_files" => [],
      "env_file" => nil,
      "gateway_port" => 18080,
      "placement_revision" => 1
    }

    for {state, expected} <- [
          {"running", "running"},
          {"exited", "stopped"},
          {"paused", "degraded"}
        ] do
      Process.put(:state, state)
      assert {:ok, snapshot} = DockerSnapshot.collect([instance])

      assert {:ok, %{"status" => ^expected, "services" => shared}} =
               Compose.status(instance, snapshot: snapshot, cache_config: false)

      assert {:ok, %{"status" => ^expected, "services" => legacy}} = Compose.status(instance)
      assert Enum.sort(shared) == Enum.sort(legacy)
    end

    Process.put(:state, "running")
    assert {:ok, snapshot} = DockerSnapshot.collect([instance])
    assert_received :inventory
    assert_received {:inspect, ^ids}

    assert {:ok, %{"status" => "running", "services" => shared}} =
             Compose.status(instance, snapshot: snapshot, cache_config: false)

    assert {:ok, %{"status" => "running", "services" => legacy}} = Compose.status(instance)
    assert Enum.sort(shared) == Enum.sort(legacy)
    assert {:ok, rows} = DockerSnapshot.project(snapshot, instance)
    assert length(rows) == 5
    refute unrelated in Enum.map(rows, & &1["id"])
  end

  test "partial batch failure keeps good project and marks only missing project" do
    previous = Application.get_env(:delivest_node, :runner)
    Application.put_env(:delivest_node, :runner, Runner)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:delivest_node, :runner, previous),
        else: Application.delete_env(:delivest_node, :runner)
    end)

    Process.put(:owner, self())
    Process.put(:project, "good")
    good = String.duplicate("a", 64)
    bad = String.duplicate("b", 64)
    Process.put(:ids, [{good, "good"}, {bad, "bad"}])
    Process.put(:project_by_id, %{bad => "bad"})
    Process.put(:drop_id, bad)
    instance = fn name -> %{"project_name" => name, "gateway_port" => 18080} end
    assert {:ok, snapshot} = DockerSnapshot.collect([instance.("good"), instance.("bad")])
    assert_received {:inspect, [^good, ^bad]}
    refute_received {:inspect, _}
    assert {:ok, [%{"id" => ^good}]} = DockerSnapshot.project(snapshot, instance.("good"))
    assert {:error, :invalid_snapshot} = DockerSnapshot.project(snapshot, instance.("bad"))
  end
end
