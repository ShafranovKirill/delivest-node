defmodule DelivestNode.DeletionTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{Deletion, Journal, Registry, Store}

  @id "11111111-1111-4111-8111-111111111111"
  @operation "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  @volumes ~w(postgres_prod_data s3_data public_site_state instance_backups)

  defmodule Runner do
    def cmd("docker", args, _options) do
      cond do
        "config" in args ->
          {Jason.encode!(Process.get(:compose_config)), 0}

        "ps" in args ->
          {Jason.encode!(Process.get(:compose_ps)), 0}

        "down" in args ->
          Process.put(:project_down, true)
          send(self(), :project_down)
          {"", 0}

        Enum.take(args, 2) == ["volume", "ls"] ->
          if Process.get(:volume_ls_failed) do
            {"Docker unavailable", 1}
          else
            names =
              if Process.get(:project_down),
                do: [],
                else:
                  Enum.map(
                    ~w(postgres_prod_data s3_data public_site_state instance_backups),
                    &(Process.get(:project_name) <> "_" <> &1)
                  )

            {Enum.join(names, "\n"), 0}
          end

        Enum.take(args, 2) == ["volume", "inspect"] ->
          if Process.get(:project_down) do
            {"missing", 1}
          else
            name = List.last(args)
            key = String.replace_prefix(name, Process.get(:project_name) <> "_", "")

            labels = %{
              "com.docker.compose.project" => Process.get(:project_name),
              "com.docker.compose.volume" => key
            }

            {Jason.encode!([%{"Labels" => labels}]), 0}
          end

        true ->
          {"unexpected", 1}
      end
    end
  end

  defmodule Router do
    def request(%{"action" => "owned_routes"}),
      do: {:ok, %{"count" => Process.get(:route_count, 0)}}
  end

  setup do
    root = Path.join(System.tmp_dir!(), "node-delete-#{System.unique_integer([:positive])}")
    dir = Path.join([root, "projects", @id])
    File.mkdir_p!(dir)
    compose = Path.join(dir, "docker-compose.yml")
    env = Path.join(dir, ".env")
    File.write!(compose, "services: {}")
    File.write!(env, "SECRET=private")
    :ok = Store.write(Path.join(dir, "reservation.json"), %{"gateway_port" => 18_080})
    :ok = Store.write(Path.join(dir, "stage.json"), %{"stage" => "ready"})
    old_state = Application.get_env(:delivest_node, :state_dir)
    old_runner = Application.get_env(:delivest_node, :runner)
    old_router = Application.get_env(:delivest_node, :router_adapter)
    Application.put_env(:delivest_node, :state_dir, root)
    Application.put_env(:delivest_node, :runner, Runner)
    Application.put_env(:delivest_node, :router_adapter, Router)
    registry = start_supervised!({Registry, path: Path.join(root, "instances.json"), name: nil})
    name = "delivest-" <> String.replace(@id, "-", "")

    instance = %{
      "instance_id" => @id,
      "project_name" => name,
      "project_dir" => dir,
      "compose_files" => [compose],
      "env_file" => env,
      "gateway_port" => 18_080,
      "placement_revision" => 1
    }

    assert {:ok, ^instance} = Registry.put(instance, registry)
    Process.put(:project_name, name)
    Process.put(:compose_config, config(name))

    Process.put(
      :compose_ps,
      Enum.map(~w(gateway server client postgres s3), &%{"Service" => &1, "State" => "exited"})
    )

    Process.put(:project_down, false)
    Process.put(:route_count, 0)
    Process.put(:volume_ls_failed, false)

    on_exit(fn ->
      Application.put_env(:delivest_node, :state_dir, old_state)
      Application.put_env(:delivest_node, :runner, old_runner)
      Application.put_env(:delivest_node, :router_adapter, old_router)
      File.rm_rf!(root)
    end)

    %{instance: instance, registry: registry, root: root}
  end

  test "refuses wrong confirmation, running project, foreign volume and live route", context do
    assert {:error, _} =
             Deletion.target(
               @id,
               1,
               %{"confirm_instance_id" => "22222222-2222-4222-8222-222222222222"},
               context.registry
             )

    Process.put(
      :compose_ps,
      Enum.map(~w(gateway server client postgres s3), &%{"Service" => &1, "State" => "running"})
    )

    assert {:error, _} =
             Deletion.run(context.instance, @operation, fn _ -> :ok end, context.registry)

    Process.put(
      :compose_ps,
      Enum.map(~w(gateway server client postgres s3), &%{"Service" => &1, "State" => "exited"})
    )

    Process.put(
      :compose_config,
      put_in(config(context.instance["project_name"]), ["volumes", "s3_data", "external"], true)
    )

    assert {:error, _} =
             Deletion.run(context.instance, @operation, fn _ -> :ok end, context.registry)

    Process.put(:compose_config, config(context.instance["project_name"]))

    Process.put(:route_count, 1)

    assert {:error, _} =
             Deletion.run(context.instance, @operation, fn _ -> :ok end, context.registry)

    refute_received :project_down
    assert File.dir?(context.instance["project_dir"])
  end

  test "Docker volume listing failure never confirms deletion", context do
    Process.put(:volume_ls_failed, true)

    assert {:error, _} =
             Deletion.run(context.instance, @operation, fn _ -> :ok end, context.registry)

    refute_received :project_down
    assert File.dir?(context.instance["project_dir"])
  end

  test "deletes one exact project and replays from its tombstone", context do
    target_backup = Path.join([context.root, "backups", "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"])
    neighbor_backup = Path.join([context.root, "backups", "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"])
    :ok = Store.write(Path.join(target_backup, "checkpoint.json"), %{"instance_id" => @id})

    :ok =
      Store.write(Path.join(neighbor_backup, "checkpoint.json"), %{
        "instance_id" => "22222222-2222-4222-8222-222222222222"
      })

    File.write!(Path.join(target_backup, "snapshot.tar.gz"), "private data")
    File.write!(Path.join(neighbor_backup, "snapshot.tar.gz"), "neighbor data")

    command = %{
      "protocol_version" => 1,
      "operation_id" => @operation,
      "node_id" => "99999999-9999-4999-8999-999999999999",
      "instance_id" => @id,
      "placement_revision" => 1,
      "action" => "instance_delete",
      "args" => %{"confirm_instance_id" => @id}
    }

    assert {:new, _journal_path, _} = Journal.claim(command, command["node_id"], context.registry)

    assert {:ok, %{"deleted" => true, "instance_id" => @id}} =
             Deletion.run(context.instance, @operation, fn _ -> :ok end, context.registry)

    assert_received :project_down
    refute File.exists?(context.instance["project_dir"])
    refute File.exists?(target_backup)
    assert File.read!(Path.join(neighbor_backup, "snapshot.tar.gz")) == "neighbor data"
    assert :error = Registry.get(@id, context.registry)
    assert Deletion.completed?(context.instance, @operation)

    assert {:complete, "ok", %{"deleted" => true, "instance_id" => @id}} =
             Journal.claim(command, command["node_id"], context.registry)

    assert {:error, :deleted_instance} = Registry.put(context.instance, context.registry)

    assert {:ok, %{"deleted" => true}} =
             Deletion.run(context.instance, @operation, fn _ -> :ok end, context.registry)

    assert {:error, _} =
             Deletion.run(
               context.instance,
               "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
               fn _ -> :ok end,
               context.registry
             )
  end

  defp config(name) do
    services =
      Map.new(~w(gateway server client postgres s3), fn service ->
        data =
          if service == "gateway",
            do: %{"ports" => [%{"host_ip" => "127.0.0.1", "published" => 18_080}]},
            else: %{}

        {service, data}
      end)

    %{
      "services" => services,
      "volumes" => Map.new(@volumes, &{&1, %{"name" => name <> "_" <> &1}})
    }
  end
end
