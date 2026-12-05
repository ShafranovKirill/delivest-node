defmodule DelivestNode.ChannelTest do
  use ExUnit.Case, async: true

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
