defmodule DelivestNode.RestartGuardTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{Journal, Registry, RestartGuard, Store}

  defmodule Runner do
    def cmd("docker", ["ps" | _], _options),
      do:
        {Enum.join(Process.get(:container_ids, [Process.get(:container_id, "first")]), "\n") <>
           "\n", 0}

    def cmd("docker", ["inspect", id], _options) do
      response = %{
        "Id" => id,
        "RestartCount" => Process.get(:restart_count, 0),
        "Config" => %{
          "Labels" => %{
            "com.docker.compose.project" => Process.get(:container_project, "delivest-test"),
            "com.docker.compose.service" =>
              Process.get(:container_service, %{}) |> Map.get(id, "server")
          }
        },
        "HostConfig" => %{
          "RestartPolicy" => %{"Name" => Process.get(:policies, %{}) |> Map.get(id, "always")}
        }
      }

      {Jason.encode!([response]), 0}
    end

    def cmd("docker", ["update", "--restart", policy, id], _options) do
      send(self(), {:restart_policy, policy, id})
      Process.put(:policies, Map.put(Process.get(:policies, %{}), id, policy))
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
              &%{"Service" => &1, "State" => Process.get(:compose_state, "running")}
            )

          {Jason.encode!(containers), 0}

        "up" in args ->
          Process.put(:compose_state, "running")
          {"", 0}

        "stop" in args ->
          Process.put(:compose_state, "exited")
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
    old_state = Application.get_env(:delivest_node, :state_dir)
    Application.put_env(:delivest_node, :runner, Runner)
    Application.put_env(:delivest_node, :state_dir, dir)

    on_exit(fn ->
      if is_nil(old),
        do: Application.delete_env(:delivest_node, :runner),
        else: Application.put_env(:delivest_node, :runner, old)

      if is_nil(old_state),
        do: Application.delete_env(:delivest_node, :state_dir),
        else: Application.put_env(:delivest_node, :state_dir, old_state)

      File.rm_rf!(dir)
    end)

    %{
      instance: %{
        "instance_id" => "11111111-1111-4111-8111-111111111111",
        "project_name" => "delivest-test",
        "project_dir" => dir,
        "compose_files" => [Path.join(dir, "docker-compose.yml")],
        "env_file" => nil,
        "gateway_port" => 18_080,
        "placement_revision" => 1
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

    assert [%{"service" => "server", "state" => "tripped"}] =
             RestartGuard.current(context.instance)

    Process.put(:container_id, "second")
    Process.put(:restart_count, 0)

    assert [%{"service" => "server", "state" => "tripped"}] =
             RestartGuard.observe(context.instance)

    assert_received {:restart_policy, "no", "second"}

    assert {:ok, %{"server" => %{"tripped" => true}}} =
             Store.read(Path.join(context.dir, "restart_guard.json"), nil)
  end

  defp shared_snapshot(id, count) do
    %{
      ids: [id],
      containers: [
        %{
          "Id" => id,
          "RestartCount" => count,
          "Config" => %{
            "Labels" => %{
              "com.docker.compose.project" => "delivest-test",
              "com.docker.compose.service" => "server"
            }
          },
          "HostConfig" => %{
            "RestartPolicy" => %{"Name" => "always"},
            "NetworkMode" => "delivest-test_default",
            "PortBindings" => %{}
          },
          "State" => %{"Status" => "running"}
        }
      ]
    }
  end

  test "shared trip rechecks exact identity before persisting or changing policy", context do
    assert [] = RestartGuard.observe(context.instance, 1000, shared_snapshot("first", 0))
    Process.put(:restart_count, 3)
    Process.put(:container_id, "second")

    assert [%{"service" => "node", "state" => "unknown"}] =
             RestartGuard.observe(context.instance, 1001, shared_snapshot("first", 3))

    refute_received {:restart_policy, "no", _}

    assert {:ok, %{"server" => %{"tripped" => false}}} =
             Store.read(Path.join(context.dir, "restart_guard.json"), nil)

    Process.put(:container_id, "first")

    assert [%{"service" => "server", "state" => "tripped"}] =
             RestartGuard.observe(context.instance, 1001, shared_snapshot("first", 3))

    assert_received {:restart_policy, "no", "first"}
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

  test "confirmed managed stop fences every service across daemon restart", context do
    services = ~w(gateway server client postgres s3)
    Process.put(:container_ids, services)
    Process.put(:container_service, Map.new(services, &{&1, &1}))

    assert {:ok, %{"status" => "stopped"}} = RestartGuard.stop(context.instance)
    assert RestartGuard.fenced_stopped?(context.instance)
    assert Enum.all?(services, &(Process.get(:policies)[&1] == "no"))
    assert {:ok, %{"status" => "running"}} = RestartGuard.start(context.instance)
    assert Enum.all?(services, &(Process.get(:policies)[&1] == "always"))
  end

  test "interrupted stop is only reconciled after Docker restart policy is disabled", context do
    services = ~w(gateway server client postgres s3)
    Process.put(:container_ids, services)
    Process.put(:container_service, Map.new(services, &{&1, &1}))

    registry =
      start_supervised!({Registry, path: Path.join(context.dir, "instances.json"), name: nil})

    assert {:ok, _} = Registry.put(context.instance, registry)

    command = %{
      "protocol_version" => 1,
      "operation_id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      "node_id" => "99999999-9999-4999-8999-999999999999",
      "instance_id" => context.instance["instance_id"],
      "placement_revision" => 1,
      "action" => "stop",
      "args" => %{}
    }

    assert {:new, path, _} = Journal.claim(command, command["node_id"], registry)
    Process.put(:compose_state, "exited")
    assert {:new, ^path, _} = Journal.claim(command, command["node_id"], registry)
    assert {:ok, _} = RestartGuard.stop(context.instance)

    assert {:complete, "ok", %{"status" => "stopped"}} =
             Journal.claim(command, command["node_id"], registry)
  end

  test "same instance serializes callers and another instance progresses independently" do
    parent = self()

    first =
      Task.async(fn ->
        RestartGuard.with_lock("one", fn ->
          send(parent, :one_entered)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :one_entered

    second =
      Task.async(fn -> RestartGuard.with_lock("one", fn -> send(parent, :one_second) end) end)

    other =
      Task.async(fn -> RestartGuard.with_lock("two", fn -> send(parent, :two_entered) end) end)

    assert_receive :two_entered, 1000
    refute_receive :one_second, 100
    send(first.pid, :release)
    assert :ok = Task.await(first)
    assert_receive :one_second, 3000
    Task.await(second)
    Task.await(other)
  end

  test "a dead lock owner releases the instance" do
    parent = self()

    owner =
      spawn(fn ->
        RestartGuard.with_lock("dead", fn ->
          send(parent, :owner_entered)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :owner_entered
    ref = Process.monitor(owner)
    Process.exit(owner, :kill)
    assert_receive {:DOWN, ^ref, :process, ^owner, :killed}
    task = Task.async(fn -> RestartGuard.with_lock("dead", fn -> :released end) end)
    assert :released = Task.await(task, 1000)
  end

  test "managed stop waits for an observation of the same instance", context do
    parent = self()

    observer =
      Task.async(fn ->
        RestartGuard.with_lock(context.instance["instance_id"], fn ->
          send(parent, :observation_started)

          receive do
            :finish_observation -> :ok
          end

          RestartGuard.observe(context.instance)
        end)
      end)

    assert_receive :observation_started

    stopper =
      Task.async(fn ->
        services = ~w(gateway server client postgres s3)
        Process.put(:container_ids, services)
        Process.put(:container_service, Map.new(services, &{&1, &1}))
        RestartGuard.stop(context.instance)
      end)

    stop_ref = stopper.ref
    refute_receive {^stop_ref, _}, 100
    send(observer.pid, :finish_observation)
    assert [] = Task.await(observer, 3000)
    assert {:ok, %{"status" => "stopped"}} = Task.await(stopper, 3000)
  end

  test "sliding window expires events at 300 seconds and survives short gaps", context do
    assert [] = RestartGuard.observe(context.instance, 1000)
    Process.put(:restart_count, 1)
    assert [] = RestartGuard.observe(context.instance, 1001)
    Process.put(:restart_count, 2)
    assert [] = RestartGuard.observe(context.instance, 1299)
    Process.put(:restart_count, 3)
    assert [] = RestartGuard.observe(context.instance, 1301)
    Process.put(:restart_count, 4)

    assert [%{"service" => "server", "state" => "tripped"}] =
             RestartGuard.observe(context.instance, 1302)
  end

  test "long observation gap, revision and container identity do not invent restarts", context do
    assert [] = RestartGuard.observe(context.instance, 1000)
    Process.put(:restart_count, 2)
    assert [] = RestartGuard.observe(context.instance, 1001)
    Process.put(:restart_count, 30)
    assert [] = RestartGuard.observe(context.instance, 1400)
    changed = %{context.instance | "placement_revision" => 2}
    Process.put(:restart_count, 80)
    assert [] = RestartGuard.observe(changed, 1401)
    Process.put(:container_id, "second")
    Process.put(:restart_count, 200)
    assert [] = RestartGuard.observe(changed, 1402)
    refute_received {:restart_policy, "no", _}
  end
end
