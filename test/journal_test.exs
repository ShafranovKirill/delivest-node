defmodule DelivestNode.JournalTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{Channel, Journal, Registry, Store}

  defmodule FakeRouter do
    def request(_payload),
      do: Process.get(:router_inspect, {:ok, %{"state" => "absent", "verified" => false}})
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "node-journal-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    compose = Path.join(dir, "docker-compose.yml")
    File.write!(compose, "services: {}\n")
    original_state = Application.get_env(:delivest_node, :state_dir)
    original_runner = Application.get_env(:delivest_node, :runner)
    original_router = Application.get_env(:delivest_node, :router_adapter)
    original_bastion_url = Application.get_env(:delivest_node, :bastion_url)
    Application.put_env(:delivest_node, :state_dir, dir)
    Application.put_env(:delivest_node, :runner, DelivestNode.FakeRunner)
    Application.put_env(:delivest_node, :router_adapter, FakeRouter)
    Application.put_env(:delivest_node, :bastion_url, "https://bastion.example.org")
    server = start_supervised!({Registry, path: Path.join(dir, "instances.json"), name: nil})
    id = "11111111-1111-4111-8111-111111111111"
    node = "99999999-9999-4999-8999-999999999999"

    assert {:ok, _} =
             Registry.put(
               %{
                 instance_id: id,
                 project_name: "first",
                 project_dir: dir,
                 compose_files: [compose],
                 gateway_port: 18080,
                 placement_revision: 1
               },
               server
             )

    on_exit(fn ->
      Application.put_env(:delivest_node, :state_dir, original_state)
      Application.put_env(:delivest_node, :runner, original_runner)
      Application.put_env(:delivest_node, :router_adapter, original_router)
      Application.put_env(:delivest_node, :bastion_url, original_bastion_url)
      File.rm_rf!(dir)
    end)

    %{dir: dir, server: server, id: id, node: node}
  end

  test "one operation ID retains its result and cannot target another revision", context do
    command = command(context)
    assert {:new, path, _} = Journal.claim(command, context.node, context.server)
    assert :ok = Journal.finish(path, "ok", %{"status" => "stopped"})

    assert {:complete, "ok", %{"status" => "stopped"}} =
             Journal.claim(command, context.node, context.server)

    assert {:error, _} =
             Journal.claim(%{command | "placement_revision" => 2}, context.node, context.server)

    assert {:error, _} =
             Journal.claim(%{command | "node_id" => "other"}, context.node, context.server)

    refute_received {:docker, _}
  end

  test "protection replay reconciles one ban and rejects an altered ID", context do
    args = %{
      "ban_id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      "placement_id" => context.id,
      "client_ip" => "8.8.8.8",
      "scope" => "route",
      "target" => "first.example.org",
      "route" => "staff_login",
      "reason" => "login_abuse",
      "source" => "bastion",
      "expires_at" => DateTime.utc_now() |> DateTime.add(300, :second) |> DateTime.to_iso8601()
    }

    command = %{
      "protocol_version" => 1,
      "operation_id" => "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
      "node_id" => context.node,
      "instance_id" => context.id,
      "placement_revision" => 1,
      "action" => "protection_http_apply_v1",
      "args" => args
    }

    assert {:new, path, _} = Journal.claim(command, context.node, context.server)
    Process.put(:router_inspect, {:ok, %{"state" => "active", "matches" => true}})

    assert {:complete, "ok", %{"state" => "active"}} =
             Journal.claim(command, context.node, context.server)

    assert {:ok, %{"status" => "ok"}} = Journal.result(command["operation_id"])

    assert {:error, _} =
             Journal.claim(
               put_in(command, ["args", "client_ip"], "8.8.4.4"),
               context.node,
               context.server
             )

    assert File.exists?(path)
    Process.delete(:router_inspect)
  end

  test "a result saved while disconnected is replayed without repeating the action", context do
    registry = Process.whereis(Registry)
    previous = Registry.list(registry)
    instance = Registry.get(context.id, context.server) |> elem(1)

    assert {:ok, _} = Registry.put(instance, registry)

    on_exit(fn ->
      unless Enum.any?(previous, &(&1["instance_id"] == context.id)),
        do: Registry.remove(context.id, registry)
    end)

    command = command(context)
    assert {:new, path, _} = Journal.claim(command, context.node)
    id = command["operation_id"]
    topic = "node:" <> context.node
    output = %{"status" => "stopped"}
    assert {"ok", ^output} = Channel.Commands.finish(path, "stop", {:ok, output})

    socket =
      Slipstream.new_socket()
      |> Slipstream.Socket.assign(topic: topic, node_id: context.node, connected: true)
      |> Channel.Commands.init()

    assert {:ok, socket} = Channel.handle_message(topic, "command", command, socket)
    [ref] = Map.keys(socket.assigns.running)
    assert_receive {:claimed, ^id, nil}, 1000
    assert_receive {^ref, {"ok", ^output}} = message, 1000

    assert {:noreply, socket} =
             Channel.handle_info(message, Slipstream.Socket.assign(socket, connected: false))

    assert socket.assigns.running == %{}

    assert {:ok, %{"operation_id" => ^id, "status" => "ok", "result" => ^output}} =
             Journal.result(id)
  end

  test "an interrupted stop becomes unknown when the actual state cannot prove completion",
       context do
    command = command(context)
    assert {:new, _path, _} = Journal.claim(command, context.node, context.server)
    Process.put(:docker_reply, {"broken", 1})
    assert {:unknown, %{"reason" => _}} = Journal.claim(command, context.node, context.server)
    assert_received {:docker, _}
  end

  test "an update rejected at preflight is saved as a terminal error", context do
    command = update_command(context)
    assert {:new, path, _} = Journal.claim(command, context.node, context.server)

    output = %{
      "stage" => "preflight",
      "reason" => "release package requires installed version 1.2.2"
    }

    assert {"error", ^output} = Channel.Commands.finish(path, command["action"], {:error, output})
    assert {:complete, "error", ^output} = Journal.claim(command, context.node, context.server)
  end

  test "legacy unknown preflight rejection closes on replay when no update checkpoint exists",
       context do
    command = update_command(context)
    assert {:new, path, _} = Journal.claim(command, context.node, context.server)

    result = %{
      "stage" => "preflight",
      "reason" => "release package or migration compatibility check failed"
    }

    assert :ok = Journal.finish(path, "unknown", result)

    assert {:complete, "error", ^result} = Journal.claim(command, context.node, context.server)

    assert {:ok, %{"status" => "error", "result" => ^result}} =
             Journal.result(command["operation_id"])

    refute_received {:docker, _}
  end

  test "an interrupted migration remains unknown even with a preflight result in the journal",
       context do
    command = update_command(context)
    assert {:new, path, _} = Journal.claim(command, context.node, context.server)
    assert :ok = Journal.finish(path, "unknown", %{"stage" => "preflight"})

    assert :ok =
             Store.write(Path.join(context.dir, "updates/#{command["operation_id"]}.json"), %{
               "stage" => "migrating",
               "release_sha256" => command["args"]["release_sha256"]
             })

    assert {:unknown, %{"stage" => "migrating"}} =
             Journal.claim(command, context.node, context.server)

    assert {:ok, %{"status" => "unknown"}} = Journal.result(command["operation_id"])
  end

  test "an interrupted release file switch stays unknown", context do
    command = update_command(context)
    assert {:new, _path, _} = Journal.claim(command, context.node, context.server)

    assert :ok =
             Store.write(Path.join(context.dir, "updates/#{command["operation_id"]}.json"), %{
               "stage" => "switching",
               "release_sha256" => command["args"]["release_sha256"]
             })

    assert {:unknown, %{"stage" => "switching"}} =
             Journal.claim(command, context.node, context.server)
  end

  test "a previously unknown stop becomes successful when its project is confirmed stopped",
       context do
    command = command(context)
    assert {:new, path, _} = Journal.claim(command, context.node, context.server)
    assert :ok = Journal.finish(path, "unknown", %{"reason" => "transport interrupted"})

    config = %{
      "services" =>
        Map.new(~w(gateway server client postgres s3), fn name ->
          service =
            if name == "gateway",
              do: %{"ports" => [%{"published" => 18080, "host_ip" => "127.0.0.1"}]},
              else: %{}

          {name, service}
        end)
    }

    ps = Enum.map(~w(gateway server client postgres s3), &%{"Service" => &1, "State" => "exited"})
    Process.put(:docker_replies, [{Jason.encode!(config), 0}, {Jason.encode!(ps), 0}])

    assert {:complete, "ok", %{"status" => "stopped"}} =
             Journal.claim(command, context.node, context.server)

    assert {:ok, %{"status" => "ok"}} = Journal.result(command["operation_id"])
  end

  test "domain command keeps target and arguments in the operation fingerprint", context do
    command = %{
      command(context)
      | "action" => "domain_prepare",
        "args" => %{
          "hostname" => "first.example.org",
          "purpose" => "site",
          "binding_id" => "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
          "expected_addresses" => ["192.0.2.10"]
        }
    }

    assert {:new, path, _instance} = Journal.claim(command, context.node, context.server)
    assert :ok = Journal.finish(path, "ok", %{"verified" => true})
    assert {:complete, "ok", _} = Journal.claim(command, context.node, context.server)

    assert {:error, _} =
             Journal.claim(
               put_in(command, ["args", "hostname"], "other.example.org"),
               context.node,
               context.server
             )

    assert {:error, _} =
             Journal.claim(%{command | "instance_id" => "other"}, context.node, context.server)
  end

  test "interrupted domain preparation resumes the same operation after HTTP checkpoint",
       context do
    command = domain_command(context)
    assert {:new, path, _} = Journal.claim(command, context.node, context.server)
    Process.put(:router_inspect, {:ok, %{"state" => "preparing", "verified" => false}})
    assert {:new, ^path, _} = Journal.claim(command, context.node, context.server)
    Process.put(:router_inspect, {:ok, %{"state" => "active", "verified" => true}})

    assert {:complete, "ok", %{"verified" => true}} =
             Journal.claim(command, context.node, context.server)
  end

  test "release does not mistake an HTTP checkpoint for a completed removal", context do
    command = %{domain_command(context) | "action" => "domain_release"}
    assert {:new, path, _} = Journal.claim(command, context.node, context.server)
    Process.put(:router_inspect, {:ok, %{"state" => "preparing", "verified" => false}})
    assert {:new, ^path, _} = Journal.claim(command, context.node, context.server)
    Process.put(:router_inspect, {:ok, %{"state" => "absent", "verified" => false}})

    assert {:complete, "ok", %{"released" => true}} =
             Journal.claim(command, context.node, context.server)
  end

  test "backup replay accepts a rotated token without writing it to the journal", context do
    id = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"

    args = %{
      "backup_id" => id,
      "upload_url" => "https://bastion.example.org/agent/backups/snapshots/#{id}",
      "token" => String.duplicate("a", 32)
    }

    command = %{command(context) | "action" => "backup", "args" => args}
    assert {:new, path, _} = Journal.claim(command, context.node, context.server)
    refute File.read!(path) =~ args["token"]

    rotated = put_in(command, ["args", "token"], String.duplicate("b", 32))
    assert {:new, ^path, _} = Journal.claim(rotated, context.node, context.server)

    assert {:error, _} =
             Journal.claim(
               put_in(rotated, ["args", "backup_id"], "cccccccc-cccc-4ccc-8ccc-cccccccccccc"),
               context.node,
               context.server
             )

    assert {:error, _} =
             Journal.claim(
               put_in(
                 rotated,
                 ["args", "upload_url"],
                 "https://other.example.org/agent/backups/snapshots/#{id}"
               ),
               context.node,
               context.server
             )

    assert {:error, _} =
             Journal.claim(
               put_in(rotated, ["args", "token"], "bad\nheader = bad"),
               context.node,
               context.server
             )
  end

  defp domain_command(context) do
    %{
      command(context)
      | "action" => "domain_prepare",
        "args" => %{
          "hostname" => "first.example.org",
          "purpose" => "site",
          "binding_id" => "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
          "expected_addresses" => ["192.0.2.10"]
        }
    }
  end

  defp command(context) do
    %{
      "protocol_version" => 1,
      "operation_id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      "node_id" => context.node,
      "instance_id" => context.id,
      "placement_revision" => 1,
      "action" => "stop",
      "args" => %{}
    }
  end

  defp update_command(context) do
    %{
      command(context)
      | "action" => "instance_update",
        "args" => %{
          "release_version" => "1.2.3",
          "release_url" =>
            "https://github.com/ShafranovKirill/delivest/releases/download/v1.2.3/delivest-deploy-1.2.3.tar.gz",
          "release_sha256" => String.duplicate("d", 64)
        }
    }
  end
end
