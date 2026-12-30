defmodule DelivestNode.ChannelTest do
  use ExUnit.Case, async: false

  test "maps Bastion HTTP URLs to WebSocket schemes" do
    assert DelivestNode.Channel.socket_uri("http://localhost:4000") ==
             "ws://localhost:4000/node/websocket"

    assert DelivestNode.Channel.socket_uri("https://example.org/base/") ==
             "wss://example.org/base/node/websocket"
  end

  test "an already delivered mobile registry tick cannot replace the current timer" do
    old_token = make_ref()
    socket = %{assigns: %{mobile_registry_timer: {make_ref(), make_ref()}}}

    assert {:noreply, ^socket} =
             DelivestNode.Channel.handle_info({:mobile_registry_poll, old_token}, socket)
  end

  test "an old ACK cannot clear a newer pending snapshot" do
    timer = {make_ref(), make_ref()}

    current = %{
      "placement_revision" => 2,
      "registry_revision" => 4,
      "registry_generation" => "new"
    }

    socket = %Slipstream.Socket{
      assigns: %{
        topic: "node:test",
        mobile_registry_timer: timer,
        mobile_registry_next_poll: System.monotonic_time(:millisecond) + 300_000,
        mobile_registry_queue: [],
        mobile_registry_pending: %{"instance" => {current, 0, 0}},
        mobile_registry_cache: %{"instance" => current}
      }
    }

    assert {:ok, result} =
             DelivestNode.Channel.MobileRegistry.handle_message(
               "node:test",
               "mobile_registry_ack",
               %{
                 "instance_id" => "instance",
                 "placement_revision" => 1,
                 "registry_revision" => 4,
                 "registry_generation" => "old",
                 "status" => "stale_generation"
               },
               socket
             )

    assert result.assigns.mobile_registry_pending["instance"] == {current, 0, 0}
    assert result.assigns.mobile_registry_cache["instance"] == current
  end

  test "reconcile invalidates only its instance and keeps the periodic deadline" do
    socket = %Slipstream.Socket{
      assigns: %{
        topic: "node:test",
        connected: false,
        mobile_registry?: true,
        mobile_registry_timer: nil,
        mobile_registry_queue: [],
        mobile_registry_tasks: %{},
        mobile_registry_pending: %{"one" => {%{}, 1, 1}, "two" => {%{}, 2, 2}},
        mobile_registry_cache: %{
          "one" => %{"registry_revision" => 1},
          "two" => %{"registry_revision" => 2}
        },
        mobile_registry_generations: %{},
        mobile_registry_next_poll: 123
      }
    }

    assert {:ok, result} =
             DelivestNode.Channel.MobileRegistry.handle_message(
               "node:test",
               "mobile_registry_reconcile",
               %{"instance_id" => "one", "registry_generation" => "next"},
               socket
             )

    assert result.assigns.mobile_registry_cache == %{"two" => %{"registry_revision" => 2}}
    assert Map.has_key?(result.assigns.mobile_registry_pending, "two")
    refute Map.has_key?(result.assigns.mobile_registry_pending, "one")
    assert result.assigns.mobile_registry_next_poll == 123
  end

  test "reconcile takes queue priority without exceeding two in-flight RPCs" do
    tasks = %{
      "running-a" => {%{ref: make_ref()}, {nil, 0}},
      "running-b" => {%{ref: make_ref()}, {nil, 0}}
    }

    socket = %Slipstream.Socket{
      assigns: %{
        topic: "node:test",
        connected: true,
        mobile_registry?: true,
        mobile_registry_timer: nil,
        mobile_registry_queue: ["other"],
        mobile_registry_tasks: tasks,
        mobile_registry_pending: %{},
        mobile_registry_cache: %{},
        mobile_registry_generations: %{},
        mobile_registry_next_poll: System.monotonic_time(:millisecond) + 300_000
      }
    }

    assert {:ok, result} =
             DelivestNode.Channel.MobileRegistry.handle_message(
               "node:test",
               "mobile_registry_reconcile",
               %{"instance_id" => "target", "registry_generation" => "new"},
               socket
             )

    assert result.assigns.mobile_registry_queue == ["target", "other"]
    assert result.assigns.mobile_registry_tasks == tasks
  end

  test "reconcile starts only its target while another project waits" do
    target = "11111111-1111-4111-8111-111111111111"
    other = "22222222-2222-4222-8222-222222222222"
    with_registry_instances([target, other])
    with_fake_runner()

    socket = mobile_socket(%{mobile_registry_queue: [other]})

    assert {:ok, result} =
             DelivestNode.Channel.MobileRegistry.handle_message(
               "node:test",
               "mobile_registry_reconcile",
               %{"instance_id" => target, "registry_generation" => "next"},
               socket
             )

    assert Map.keys(result.assigns.mobile_registry_tasks) == [target]
    assert result.assigns.mobile_registry_queue == [other]
  end

  test "full poll starts a fresh read even when the previous ACK was lost" do
    id = "33333333-3333-4333-8333-333333333333"
    with_registry_instances([id])
    with_fake_runner()
    now = System.monotonic_time(:millisecond)

    pending = %{
      "instance_id" => id,
      "placement_revision" => 1,
      "registry_revision" => 1,
      "applications" => []
    }

    token = make_ref()

    socket =
      mobile_socket(%{
        mobile_registry_pending: %{id => {pending, now, now - 60_000}},
        mobile_registry_timer: {make_ref(), token},
        mobile_registry_next_poll: now - 1
      })

    assert {:noreply, result} =
             DelivestNode.Channel.MobileRegistry.handle_info(
               {:mobile_registry_poll, token},
               socket
             )

    assert Map.has_key?(result.assigns.mobile_registry_tasks, id)
    assert Map.has_key?(result.assigns.mobile_registry_pending, id)
    assert result.assigns.mobile_registry_next_poll > now
    assert result.assigns.mobile_registry_timer != nil

    summary =
      DelivestNode.Channel.MobileRegistry.add_summary(
        %{"instances" => [%{"instance_id" => id, "placement_revision" => 1}]},
        result
      )

    assert get_in(summary, ["instances", Access.at(0), "mobile_registry", "pending_age_ms"]) >=
             60_000
  end

  defp mobile_socket(overrides) do
    assigns = %{
      topic: "node:test",
      connected: true,
      mobile_registry?: true,
      mobile_registry_timer: nil,
      mobile_registry_queue: [],
      mobile_registry_tasks: %{},
      mobile_registry_pending: %{},
      mobile_registry_cache: %{},
      mobile_registry_generations: %{},
      mobile_registry_epoch: 0,
      mobile_registry_errors: MapSet.new(),
      mobile_registry_next_poll: System.monotonic_time(:millisecond) + 300_000
    }

    %Slipstream.Socket{assigns: Map.merge(assigns, overrides)}
  end

  defp with_fake_runner do
    previous = Application.get_env(:delivest_node, :runner)
    Application.put_env(:delivest_node, :runner, DelivestNode.FakeRunner)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:delivest_node, :runner),
        else: Application.put_env(:delivest_node, :runner, previous)
    end)
  end

  defp with_registry_instances(ids) do
    previous = :sys.get_state(DelivestNode.Registry)

    instances =
      Map.new(ids, fn id ->
        {id,
         %{
           "instance_id" => id,
           "placement_revision" => 1,
           "project_name" => id,
           "project_dir" => "/tmp",
           "compose_files" => ["/tmp/compose.yml"],
           "env_file" => nil,
           "gateway_port" => 18_080
         }}
      end)

    :sys.replace_state(
      DelivestNode.Registry,
      &%{&1 | instances: Map.merge(&1.instances, instances)}
    )

    on_exit(fn -> :sys.replace_state(DelivestNode.Registry, fn _ -> previous end) end)
  end

  test "local registry export distinguishes confirmed empty data from a failed read" do
    previous = Application.get_env(:delivest_node, :runner)
    Application.put_env(:delivest_node, :runner, DelivestNode.FakeRunner)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:delivest_node, :runner),
        else: Application.put_env(:delivest_node, :runner, previous)
    end)

    instance = %{
      "project_name" => "pilot",
      "project_dir" => "/tmp/pilot",
      "compose_files" => ["/tmp/pilot/docker-compose.yml"],
      "env_file" => nil,
      "gateway_port" => 18_080
    }

    services =
      Map.new(~w(gateway server client postgres s3), fn service ->
        {service,
         if(service == "gateway",
           do: %{"ports" => [%{"published" => 18_080, "host_ip" => "127.0.0.1"}]},
           else: %{}
         )}
      end)

    config = {Jason.encode!(%{"services" => services}), 0}

    Process.put(:docker_replies, [
      config,
      {"some log\nDELIVEST_MOBILE_REGISTRY={\"registry_revision\":2,\"applications\":[]}\n", 0}
    ])

    assert {:ok, %{"registry_revision" => 2, "applications" => []}} =
             DelivestNode.Compose.mobile_registry(instance)

    assert_received {:docker, args}
    assert "config" in args
    assert_received {:docker, args}

    assert Enum.take(args, -6) ==
             [
               "exec",
               "-T",
               "server",
               "bin/delivest",
               "rpc",
               "Delivest.Release.export_mobile_registry()"
             ]

    Process.put(:docker_replies, [config, {"failed", 1}])
    assert {:error, :registry_unavailable} = DelivestNode.Compose.mobile_registry(instance)
  end
end
