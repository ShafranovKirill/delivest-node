defmodule DelivestNode.RegistryTest do
  use ExUnit.Case, async: false
  import Bitwise

  alias DelivestNode.Registry

  setup do
    dir = Path.join(System.tmp_dir!(), "node-registry-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    compose = Path.join(dir, "docker-compose.yml")
    File.write!(compose, "services: {}\n")
    path = Path.join(dir, "instances.json")
    server = start_supervised!({Registry, path: path, name: nil})

    on_exit(fn -> File.rm_rf!(dir) end)
    %{dir: dir, compose: compose, path: path, server: server}
  end

  test "persists distinct projects, rejects reused ports and changes to an existing ID",
       context do
    first = attrs(context, "11111111-1111-4111-8111-111111111111", "first", 18080)
    second = attrs(context, "22222222-2222-4222-8222-222222222222", "second", 18081)

    assert {:ok, _} = Registry.put(first, context.server)
    assert {:ok, _} = Registry.put(first, context.server)
    assert {:ok, _} = Registry.put(second, context.server)

    assert {:error, :resource_reserved} =
             Registry.put(
               attrs(context, "33333333-3333-4333-8333-333333333333", "third", 18080),
               context.server
             )

    assert {:error, :existing_instance_differs} =
             Registry.put(%{first | gateway_port: 18082}, context.server)

    assert length(Registry.list(context.server)) == 2

    contents = Jason.decode!(File.read!(context.path))
    assert map_size(contents) == 2
    assert (File.stat!(context.path).mode &&& 0o777) == 0o600
  end

  defp attrs(context, id, name, port) do
    %{
      instance_id: id,
      project_name: name,
      project_dir: context.dir,
      compose_files: [context.compose],
      gateway_port: port,
      placement_revision: 1
    }
  end
end
