defmodule DelivestNode.RestartGuardTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{RestartGuard, Store}

  defmodule Runner do
    def cmd("docker", ["ps" | _], _options), do: {Process.get(:container_id, "first") <> "\n", 0}

    def cmd("docker", ["inspect", id], _options) do
      response = %{
        "Id" => id,
        "RestartCount" => Process.get(:restart_count, 0),
        "Config" => %{
          "Labels" => %{
            "com.docker.compose.project" => Process.get(:container_project, "delivest-test"),
            "com.docker.compose.service" => "server"
          }
        }
      }

      {Jason.encode!([response]), 0}
    end

    def cmd("docker", ["update", "--restart", policy, id], _options) do
      send(self(), {:restart_policy, policy, id})
      {"", 0}
    end

    def cmd("docker", args, _options) do
      cond do
        "config" in args ->
          services =
            Map.new(~w(gateway server client postgres s3), fn name ->
              {name,
               if(name == "gateway",
                 do: %{"ports" => [%{"published" => 18_080, "host_ip" => "127.0.0.1"}]},
                 else: %{}
               )}
            end)

          {Jason.encode!(%{"services" => services}), 0}

        "ps" in args ->
          containers =
            Enum.map(
              ~w(gateway server client postgres s3),
              &%{"Service" => &1, "State" => "running"}
            )

          {Jason.encode!(containers), 0}

        "up" in args ->
          {"", 0}
      end
    end
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "restart-guard-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "reservation.json"), "{}")
    File.write!(Path.join(dir, "docker-compose.yml"), "services: {}")
    old = Application.get_env(:delivest_node, :runner)
    Application.put_env(:delivest_node, :runner, Runner)

    on_exit(fn ->
      if is_nil(old),
        do: Application.delete_env(:delivest_node, :runner),
        else: Application.put_env(:delivest_node, :runner, old)

      File.rm_rf!(dir)
    end)

    %{
      instance: %{
        "instance_id" => "11111111-1111-4111-8111-111111111111",
        "project_name" => "delivest-test",
        "project_dir" => dir,
        "compose_files" => [Path.join(dir, "docker-compose.yml")],
        "env_file" => nil,
        "gateway_port" => 18_080
      },
      dir: dir
    }
  end

  test "third automatic restart trips only its exact service and persists across recreation",
       context do
    assert [] = RestartGuard.observe(context.instance)
    Process.put(:restart_count, 2)
    assert [] = RestartGuard.observe(context.instance)
    Process.put(:restart_count, 3)

    assert [%{"service" => "server", "state" => "tripped", "restarts" => 3}] =
             RestartGuard.observe(context.instance)

    assert_received {:restart_policy, "no", "first"}

    Process.put(:container_id, "second")
    Process.put(:restart_count, 0)

    assert [%{"service" => "server", "state" => "tripped"}] =
             RestartGuard.observe(context.instance)

    assert_received {:restart_policy, "no", "second"}

    assert {:ok, %{"server" => %{"tripped" => true}}} =
             Store.read(Path.join(context.dir, "restart_guard.json"), nil)
  end

  test "explicit start clears the persisted trip", context do
    RestartGuard.observe(context.instance)
    Process.put(:restart_count, 3)
    RestartGuard.observe(context.instance)
    assert {:ok, %{"status" => "running"}} = RestartGuard.start(context.instance)
    assert_received {:restart_policy, "always", "first"}
    assert {:ok, %{}} = Store.read(Path.join(context.dir, "restart_guard.json"), nil)
  end

  test "rejects a container with another Compose project label", context do
    Process.put(:container_project, "another-project")

    assert [%{"service" => "node", "state" => "unknown"}] =
             RestartGuard.observe(context.instance)

    refute_received {:restart_policy, _, _}
  end
end
