defmodule DelivestNode.ManagedTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{Journal, Managed, Registry, Store}

  @node "99999999-9999-4999-8999-999999999999"
  @id "11111111-1111-4111-8111-111111111111"
  @other "22222222-2222-4222-8222-222222222222"

  setup do
    state_dir = Path.join(System.tmp_dir!(), "managed-node-#{System.unique_integer([:positive])}")
    File.mkdir_p!(state_dir)
    old = Application.get_env(:delivest_node, :state_dir)
    Application.put_env(:delivest_node, :state_dir, state_dir)

    registry =
      start_supervised!({Registry, path: Path.join(state_dir, "instances.json"), name: nil})

    on_exit(fn ->
      Application.put_env(:delivest_node, :state_dir, old)
      File.rm_rf!(state_dir)
    end)

    %{state_dir: state_dir, registry: registry}
  end

  test "creation journal binds release, addresses, port and instance", context do
    args = args()
    command = command(@id, args)
    assert {:new, path, instance} = Journal.claim(command, @node, context.registry)
    assert instance["project_name"] == "delivest-11111111111141118111111111111111"
    assert instance["gateway_port"] == 18_080
    assert {:new, ^path, ^instance} = Journal.claim(command, @node, context.registry)

    assert {:error, _} =
             Journal.claim(
               put_in(command, ["args", "release_version"], "2.0.0"),
               @node,
               context.registry
             )

    assert {:error, _} =
             Journal.claim(%{command | "instance_id" => @other}, @node, context.registry)
  end

  test "failed creation resumes the same identity and reserves its gateway port", context do
    command = command(@id, args())
    assert {:new, path, instance} = Journal.claim(command, @node, context.registry)
    assert :ok = File.mkdir_p(instance["project_dir"])
    assert :ok = Store.write(Path.join(instance["project_dir"], "reservation.json"), args())

    assert :ok =
             Store.write(Path.join(instance["project_dir"], "stage.json"), %{"stage" => "started"})

    assert :ok = Journal.finish(path, "error", %{"reason" => "HTTPS unavailable"})

    assert {:new, ^path, ^instance} = Journal.claim(command, @node, context.registry)
    second = %{command(@other, args()) | "operation_id" => "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"}
    assert {:error, _} = Journal.claim(second, @node, context.registry)

    assert {:error, _} =
             Managed.target(
               @id,
               1,
               %{args() | "release_sha256" => String.duplicate("f", 64)},
               context.registry
             )
  end

  test "interrupted managed setup requires inspection before replay", context do
    command = command(@id, args())
    assert {:new, _path, instance} = Journal.claim(command, @node, context.registry)
    assert :ok = File.mkdir_p(instance["project_dir"])
    assert :ok = Store.write(Path.join(instance["project_dir"], "reservation.json"), args())

    assert :ok =
             Store.write(Path.join(instance["project_dir"], "stage.json"), %{
               "stage" => "initializing"
             })

    assert {:unknown, %{"reason" => _}} = Journal.claim(command, @node, context.registry)
  end

  test "only pre-setup installation stages can replay automatically" do
    assert DelivestNode.Managed.Recovery.replay_decision("started") == :resume

    for stage <- ~w(starting initializing initialized routes_prepared cleaned) do
      assert DelivestNode.Managed.Recovery.replay_decision(stage) == :unknown
    end
  end

  defp command(id, args) do
    %{
      "protocol_version" => 1,
      "operation_id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      "node_id" => @node,
      "instance_id" => id,
      "placement_revision" => 1,
      "action" => "instance_create",
      "args" => args
    }
  end

  defp args do
    %{
      "release_url" =>
        "https://github.com/ShafranovKirill/delivest/releases/download/v1.2.3/delivest-deploy-1.2.3.tar.gz",
      "release_sha256" => String.duplicate("a", 64),
      "release_version" => "1.2.3",
      "gateway_port" => 18_080,
      "site_hostname" => "cafe.example.org",
      "site_binding_id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      "api_hostname" => "api-cafe.example.org",
      "api_binding_id" => "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
      "admin_hostname" => "api-cafe.example.org",
      "admin_binding_id" => "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
      "media_hostname" => "media-cafe.example.org",
      "media_binding_id" => "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
      "expected_addresses" => ["192.0.2.10"]
    }
  end
end
