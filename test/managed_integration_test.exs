defmodule DelivestNode.ManagedIntegrationTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{Journal, Managed, Registry}

  @node "99999999-9999-4999-8999-999999999999"

  defmodule Runner do
    def cmd(
          "python3",
          [
            _script,
            "--url",
            _url,
            "--version",
            _version,
            "--sha256",
            _sha,
            "--destination",
            destination
          ],
          _opts
        ) do
      File.mkdir_p!(Path.join(destination, "deploy/nginx"))
      File.write!(Path.join(destination, "docker-compose.yml"), "services: {}\n")
      File.write!(Path.join(destination, "deploy/nginx/gateway.conf.template"), "gateway\n")

      manifest = %{
        "images" => %{
          "server" => "sha256:" <> String.duplicate("a", 64),
          "client" => "sha256:" <> String.duplicate("b", 64)
        }
      }

      {Jason.encode!(manifest), 0}
    end

    def cmd("docker", ["volume", "ls", "--format", "{{.Name}}"], _opts) do
      case Process.get(:storage_volume_state, :absent) do
        :absent -> {"", 0}
        :present -> {Process.get(:project_name) <> "_s3_data\n", 0}
        :error -> {"Docker unavailable", 1}
      end
    end

    def cmd("docker", ["image", "pull", image], _opts) do
      Process.put(:pulled_images, Process.get(:pulled_images, []) ++ [image])

      if Process.get(:failed_image) && String.contains?(image, Process.get(:failed_image)),
        do: {"registry error with private details", 1},
        else: {"pulled", 0}
    end

    def cmd("docker", args, _opts) do
      command =
        Enum.drop_while(args, &(&1 != "config" && &1 != "up" && &1 != "ps" && &1 != "exec"))

      case command do
        ["config" | _] ->
          port = Process.get(:gateway_port)

          services =
            Map.new(~w(gateway server client postgres s3), fn name ->
              {name,
               %{"image" => "registry.example.org/#{name}@sha256:" <> String.duplicate("a", 64)}}
            end)

          services =
            put_in(services, ["gateway", "ports"], [
              %{"host_ip" => "127.0.0.1", "published" => port}
            ])

          {Jason.encode!(%{"services" => services}), 0}

        ["up" | _] ->
          Process.put(:compose_up_count, Process.get(:compose_up_count, 0) + 1)
          {"", 0}

        ["ps" | _] ->
          {Jason.encode!(
             Enum.map(
               ~w(gateway server client postgres s3),
               &%{"Service" => &1, "State" => "running"}
             )
           ), 0}

        ["exec", "-T", "server", "bin/delivest", "rpc", expression] ->
          rpc(expression)
      end
    end

    defp rpc("IO.puts(:ready)"), do: {"ready\n", 0}
    defp rpc("Delivest.Release.setup_managed()"), do: {"ok\n", 0}

    defp rpc("Delivest.Release.check_managed_storage()") do
      case Process.get(:storage_failure) do
        nil ->
          {Jason.encode!(
             Map.new(~w(public_upload public_read private_signed internal_endpoint), &{&1, true})
           ), 0}

        stage ->
          {Jason.encode!(%{"storage_error" => stage}), 0}
      end
    end

    defp rpc("Delivest.PublicSite.current_json()"),
      do: {Jason.encode!(Process.get(:site_config)) <> "\n", 0}

    defp rpc(expression) do
      [_, encoded] = Regex.run(~r/apply_encoded\("([^"]+)"\)/, expression)
      config = encoded |> Base.decode64!() |> Jason.decode!()
      Process.put(:site_config, config)
      {Jason.encode!(config) <> "\n", 0}
    end
  end

  defmodule Router do
    def request(%{"action" => "prepare"} = request) do
      routes = Process.get(:routes, %{})
      Process.put(:routes, Map.put(routes, request["hostname"], request["binding_id"]))
      {:ok, %{"verified" => true}}
    end
  end

  defmodule Dns do
    def resolve(_), do: {:ok, ["192.0.2.10"]}
  end

  defmodule Readiness do
    def check(_, _), do: :ok
  end

  setup do
    state_dir =
      Path.join(
        System.tmp_dir!(),
        "managed-integration-#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}"
      )

    File.mkdir_p!(state_dir)
    keys = ~w(state_dir runner router_adapter dns_resolver readiness_adapter)a
    previous = Map.new(keys, &{&1, Application.get_env(:delivest_node, &1)})
    Application.put_env(:delivest_node, :state_dir, state_dir)
    Application.put_env(:delivest_node, :runner, Runner)
    Application.put_env(:delivest_node, :router_adapter, Router)
    Application.put_env(:delivest_node, :dns_resolver, Dns)
    Application.put_env(:delivest_node, :readiness_adapter, Readiness)

    Process.put(:site_config, %{
      "primary_url" => "https://cafe.example.org",
      "origins" => ["https://cafe.example.org"]
    })

    used = Registry.list() |> Enum.map(& &1["gateway_port"]) |> MapSet.new()

    port =
      Enum.find(20_000..60_000, fn value ->
        not MapSet.member?(used, value) and not MapSet.member?(used, value + 1)
      end)

    Process.put(:gateway_port, port)
    Process.put(:storage_failure, "private_internal_put")

    on_exit(fn ->
      Enum.each(previous, fn {key, value} -> Application.put_env(:delivest_node, key, value) end)
      File.rm_rf!(state_dir)
    end)

    %{state_dir: state_dir}
  end

  test "failed install resumes a new operation with stable secrets and untouched neighbor",
       context do
    id = uuid()
    neighbor_id = uuid()
    port = Process.get(:gateway_port)
    args = args(port)
    neighbor_dir = Path.join(context.state_dir, "neighbor")
    File.mkdir_p!(neighbor_dir)
    File.write!(Path.join(neighbor_dir, "compose.yml"), "neighbor")
    File.write!(Path.join(neighbor_dir, ".env"), "NEIGHBOR=unchanged")

    assert {:ok, _} =
             Registry.put(%{
               "instance_id" => neighbor_id,
               "placement_revision" => 1,
               "project_name" =>
                 "neighbor-" <> Integer.to_string(System.unique_integer([:positive])),
               "project_dir" => neighbor_dir,
               "compose_files" => [Path.join(neighbor_dir, "compose.yml")],
               "env_file" => Path.join(neighbor_dir, ".env"),
               "gateway_port" => port + 1
             })

    first = command(uuid(), id, args)
    assert Managed.valid_args?(args)
    assert {:ok, _} = Managed.target(id, 1, args)
    assert {:new, path, instance} = Journal.claim(first, @node)
    Process.put(:project_name, instance["project_name"])
    volume = Path.join(instance["project_dir"], "postgres-data")
    File.mkdir_p!(volume)
    File.write!(Path.join(volume, "sentinel"), "keep")

    assert {:error,
            %{
              "reason" =>
                "private bucket internal PUT failed; check SeaweedFS storage and free disk"
            }} =
             Managed.create(instance, args)

    assert :ok = Journal.finish(path, "error", %{"reason" => "storage check"})
    env = File.read!(instance["env_file"])
    assert String.contains?(env, "ADMIN_PASSWORD=")
    assert String.contains?(env, "SEAWEEDFS_SMALL_DISK=true")

    assert File.read!(Path.join(instance["project_dir"], "deploy/nginx/gateway.conf.template")) ==
             "gateway\n"

    assert Managed.stage(instance) == "routes_prepared"
    assert :none = Managed.credentials(instance)

    Process.put(:storage_failure, "unrecognized_stage")

    assert {:error, %{"reason" => "public or private object storage check failed"}} =
             Managed.check_storage(instance)

    Process.put(:storage_failure, nil)
    second = command(uuid(), id, args)
    assert {:new, second_path, ^instance} = Journal.claim(second, @node)
    assert {:ok, %{"stage" => "ready", "project_name" => _}} = Managed.create(instance, args)
    assert :ok = Journal.finish(second_path, "ok", %{"stage" => "ready"})
    assert File.read!(instance["env_file"]) == env
    assert File.read!(Path.join(volume, "sentinel")) == "keep"
    assert File.read!(Path.join(neighbor_dir, ".env")) == "NEIGHBOR=unchanged"
    assert Process.get(:routes) |> map_size() == 3
    assert {:ok, %{"admin_password" => password}} = Managed.credentials(instance)
    assert String.contains?(env, "ADMIN_PASSWORD=" <> password)
    assert String.match?(password, ~r/[A-Z]/)
    assert String.match?(password, ~r/[a-z]/)
    assert String.match?(password, ~r/[0-9]/)
    assert String.match?(password, ~r/[^A-Za-z0-9]/)
    assert {:ok, %{"admin_password" => ^password}} = Managed.credentials(instance)
    assert :ok = Managed.ack_credentials(instance)
    assert :none = Managed.credentials(instance)
  end

  test "existing S3 data or unavailable Docker leaves fresh env without the small-disk flag" do
    for state <- [:present, :error] do
      id = uuid()
      args = args(Process.get(:gateway_port) + if(state == :present, do: 0, else: 1))
      assert {:ok, instance} = Managed.target(id, 1, args)
      Process.put(:project_name, instance["project_name"])
      Process.put(:storage_volume_state, state)
      assert {:error, _} = Managed.create(instance, args)
      refute File.read!(instance["env_file"]) =~ "SEAWEEDFS_SMALL_DISK"
      assert :ok = Registry.remove(id)
    end
  end

  test "failed pinned image blocks Compose and a retry keeps the same placement and env" do
    id = uuid()
    args = args(Process.get(:gateway_port))
    assert {:ok, instance} = Managed.target(id, 1, args)
    Process.put(:project_name, instance["project_name"])
    Process.put(:failed_image, "/s3@")

    assert {:error, %{"reason" => reason}} = Managed.create(instance, args)
    assert reason =~ "s3 image pull failed: registry.example.org/s3@sha256:"
    refute reason =~ "private details"
    assert Process.get(:compose_up_count, 0) == 0
    assert length(Process.get(:pulled_images)) == 5
    env = File.read!(instance["env_file"])

    Process.put(:failed_image, nil)
    Process.put(:storage_failure, nil)
    assert {:ok, %{"stage" => "ready"}} = Managed.create(instance, args)
    assert Process.get(:compose_up_count) == 1
    assert File.read!(instance["env_file"]) == env
    assert :ok = Registry.remove(id)
  end

  defp uuid do
    value = :crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower)
    "33333333-3333-4333-8333-" <> value
  end

  defp command(op, id, args),
    do: %{
      "protocol_version" => 1,
      "operation_id" => op,
      "node_id" => @node,
      "instance_id" => id,
      "placement_revision" => 1,
      "action" => "instance_create",
      "args" => args
    }

  defp args(port),
    do: %{
      "release_url" =>
        "https://github.com/ShafranovKirill/delivest/releases/download/v1.2.3/delivest-deploy-1.2.3.tar.gz",
      "release_sha256" => String.duplicate("a", 64),
      "release_version" => "1.2.3",
      "gateway_port" => port,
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
