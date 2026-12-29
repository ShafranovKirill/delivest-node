defmodule DelivestNode.GuardAliasTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{RestartGuard, Store}

  defmodule Runner do
    def cmd("docker", ["ps" | _], _options) do
      send(Application.fetch_env!(:delivest_node, :guard_alias_test_parent), {:docker_ps, self()})

      if Process.get(:hold_ps) do
        receive do
          :release_ps -> :ok
        end
      end

      {"server-container\n", 0}
    end

    def cmd("docker", ["inspect", "server-container"], _options) do
      {Jason.encode!([
         %{
           "Id" => "server-container",
           "RestartCount" => Process.get(:restart_count, 0),
           "Config" => %{
             "Labels" => %{
               "com.docker.compose.project" => "guard-alias",
               "com.docker.compose.service" => "server"
             }
           },
           "HostConfig" => %{"RestartPolicy" => %{"Name" => "always"}}
         }
       ]), 0}
    end

    def cmd("docker", ["update", "--restart", "no", "server-container"], _options),
      do: {"", 0}
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "guard-alias-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "reservation.json"), "{}")
    old_runner = Application.get_env(:delivest_node, :runner)
    old_parent = Application.get_env(:delivest_node, :guard_alias_test_parent)
    Application.put_env(:delivest_node, :runner, Runner)
    Application.put_env(:delivest_node, :guard_alias_test_parent, self())

    on_exit(fn ->
      restore_env(:runner, old_runner)
      restore_env(:guard_alias_test_parent, old_parent)
      File.rm_rf!(dir)
    end)

    instance = %{
      "instance_id" => "first-id",
      "project_dir" => dir,
      "project_name" => "guard-alias",
      "placement_revision" => 1
    }

    %{dir: dir, instance: instance}
  end

  test "different IDs sharing a directory serialize observations", %{dir: dir, instance: first} do
    parent = self()

    first_task =
      Task.async(fn ->
        Process.put(:hold_ps, true)
        RestartGuard.observe(first, 1000)
      end)

    assert_receive {:docker_ps, first_pid}, 1000
    assert first_pid == first_task.pid

    second = %{first | "instance_id" => "second-id", "project_dir" => Path.join(dir, ".")}

    second_task =
      Task.async(fn ->
        send(parent, :second_started)
        RestartGuard.observe(second, 1000)
      end)

    assert_receive :second_started, 1000
    refute_receive {:docker_ps, _}, 100
    send(first_task.pid, :release_ps)
    assert [] = Task.await(first_task)
    assert_receive {:docker_ps, second_pid}, 1000
    assert second_pid == second_task.pid
    assert [] = Task.await(second_task)
  end

  test "new instance ID resets the count baseline but retains a trip", %{
    dir: dir,
    instance: first
  } do
    assert [] = RestartGuard.observe(first, 1000)
    Process.put(:restart_count, 2)
    assert [] = RestartGuard.observe(first, 1001)

    second = %{first | "instance_id" => "second-id"}
    Process.put(:restart_count, 3)
    assert [] = RestartGuard.observe(second, 1002)

    assert {:ok, %{"server" => %{"events" => [], "instance_id" => "second-id"}}} =
             Store.read(Path.join(dir, "restart_guard.json"), nil)

    Process.put(:restart_count, 6)

    assert [%{"service" => "server", "state" => "tripped"}] =
             RestartGuard.observe(second, 1003)

    third = %{first | "instance_id" => "third-id"}
    Process.put(:restart_count, 7)

    assert [%{"service" => "server", "state" => "tripped"}] =
             RestartGuard.observe(third, 1004)

    assert {:ok, %{"server" => %{"events" => [], "tripped" => true}}} =
             Store.read(Path.join(dir, "restart_guard.json"), nil)
  end

  test "explicit-time observation skips unmanaged instances", %{dir: dir, instance: instance} do
    File.rm!(Path.join(dir, "reservation.json"))
    assert [] = RestartGuard.observe(instance, 1000)
    refute_received {:docker_ps, _}
    refute File.exists?(Path.join(dir, "restart_guard.json"))
  end

  test "legacy state without instance ID keeps its restart history", %{
    dir: dir,
    instance: instance
  } do
    assert [] = RestartGuard.observe(instance, 1000)
    Process.put(:restart_count, 2)
    assert [] = RestartGuard.observe(instance, 1001)

    path = Path.join(dir, "restart_guard.json")
    assert {:ok, %{"server" => entry}} = Store.read(path, nil)
    assert :ok = Store.write(path, %{"server" => Map.delete(entry, "instance_id")})

    Process.put(:restart_count, 3)

    assert [%{"service" => "server", "state" => "tripped"}] =
             RestartGuard.observe(instance, 1002)
  end

  defp restore_env(key, nil), do: Application.delete_env(:delivest_node, key)
  defp restore_env(key, value), do: Application.put_env(:delivest_node, key, value)
end
