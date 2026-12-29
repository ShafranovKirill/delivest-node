defmodule DelivestNode.UpdateTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{Store, Update}

  defmodule Runner do
    def cmd("python3", _args, _options), do: {"{}", 0}
    def cmd("docker", ["pull", _image], _options), do: {"", 0}

    def cmd("docker", args, _options) do
      cond do
        "config" in args ->
          candidate? = Enum.any?(args, &String.contains?(&1, ".candidate-"))

          services =
            Map.new(~w(gateway server client postgres s3), fn name ->
              service =
                if name == "gateway" do
                  %{"ports" => [%{"published" => 18_080, "host_ip" => "127.0.0.1"}]}
                else
                  %{}
                end

              image =
                "ghcr.io/shafranovkirill/delivest-#{name}@sha256:" <> String.duplicate("b", 64)

              service = Map.put(service, "image", image)

              service =
                if name == "postgres" and candidate? and Process.get(:stateful_change),
                  do: Map.put(service, "environment", %{"DB_NAME" => "changed"}),
                  else: service

              {name, service}
            end)

          {Jason.encode!(%{"services" => services}), 0}

        "ps" in args ->
          states =
            Enum.map(
              ~w(gateway server client postgres s3),
              &%{"Service" => &1, "State" => "running"}
            )

          {Jason.encode!(states), 0}

        "up" in args ->
          send(self(), :app_started)
          {"", 0}

        "stop" in args ->
          send(self(), :app_stopped)
          {"", 0}

        "run" in args ->
          send(self(), :migration_started)
          if Process.get(:migration_failure), do: {"failed", 1}, else: {"ok", 0}

        "exec" in args ->
          {Jason.encode!(%{
             "primary_url" => "https://new.example.org",
             "origins" => ["https://new.example.org"]
           }), 0}
      end
    end
  end

  defmodule Readiness do
    def check(hostname, purpose) do
      send(self(), {:ready_check, hostname, purpose})
      :ok
    end
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "node-update-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "release"))
    File.mkdir_p!(Path.join(dir, "deploy/nginx"))
    source = manifest("1.2.2", "a")
    target = manifest("1.2.3", "b")
    File.write!(Path.join(dir, "release/release-manifest.json"), Jason.encode!(source))
    File.write!(Path.join(dir, "release/.package-sha256"), String.duplicate("c", 64))
    File.write!(Path.join(dir, "docker-compose.yml"), "old compose")
    File.write!(Path.join(dir, "deploy/nginx/gateway.conf.template"), "old gateway")

    File.write!(
      Path.join(dir, ".env"),
      "DELIVEST_SERVER_IMAGE=old\nDELIVEST_CLIENT_IMAGE=old\nOTHER_SECRET=keep\n"
    )

    reservation = %{
      "release_version" => "1.2.2",
      "release_sha256" => String.duplicate("c", 64),
      "site_hostname" => "cafe.example.org",
      "api_hostname" => "api.example.org",
      "admin_hostname" => "api.example.org"
    }

    :ok = Store.write(Path.join(dir, "reservation.json"), reservation)
    id = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
    package = Path.join([dir, "releases", id])
    File.mkdir_p!(Path.join(package, "deploy/nginx"))
    File.write!(Path.join(package, "release-manifest.json"), Jason.encode!(target))
    File.write!(Path.join(package, ".package-sha256"), String.duplicate("d", 64))
    File.write!(Path.join(package, "docker-compose.yml"), "new compose")
    File.write!(Path.join(package, "deploy/nginx/gateway.conf.template"), "new gateway")

    policy = %{
      "base_version" => "1.2.2",
      "base_server_sha" => source["gitlinks"]["server"],
      "candidate_server_sha" => target["gitlinks"]["server"],
      "compatibility" => "compatible"
    }

    :ok = Store.write(Path.join(package, "managed-upgrade.json"), policy)

    prior =
      Map.new([:runner, :readiness_adapter], fn key ->
        {key, Application.get_env(:delivest_node, key)}
      end)

    Application.put_env(:delivest_node, :runner, Runner)
    Application.put_env(:delivest_node, :readiness_adapter, Readiness)

    on_exit(fn ->
      Enum.each(prior, fn {key, value} ->
        if is_nil(value),
          do: Application.delete_env(:delivest_node, key),
          else: Application.put_env(:delivest_node, key, value)
      end)

      File.rm_rf!(dir)
    end)

    instance = %{
      "instance_id" => "11111111-1111-4111-8111-111111111111",
      "project_name" => "delivest-test",
      "project_dir" => dir,
      "compose_files" => [Path.join(dir, "docker-compose.yml")],
      "env_file" => Path.join(dir, ".env"),
      "gateway_port" => 18_080,
      "placement_revision" => 1
    }

    args = %{
      "release_url" =>
        "https://github.com/ShafranovKirill/delivest/releases/download/v1.2.3/delivest-deploy-1.2.3.tar.gz",
      "release_sha256" => String.duplicate("d", 64),
      "release_version" => "1.2.3"
    }

    %{dir: dir, id: id, instance: instance, args: args, policy: policy, package: package}
  end

  test "updates the pinned release and retains the project identity and secrets", context do
    assert Update.valid_args?(context.args)

    assert {:ok, %{"release_version" => "1.2.3"}} =
             Update.run(context.instance, context.args, context.id)

    assert_received {:ready_check, "new.example.org", "site"}
    assert_received {:ready_check, "api.example.org", "api"}
    assert_received :app_stopped
    assert_received :migration_started
    assert_received :app_started

    assert File.read!(Path.join(context.dir, "docker-compose.yml")) == "new compose"
    assert File.read!(Path.join(context.dir, ".env")) =~ "OTHER_SECRET=keep"

    assert File.read!(Path.join(context.dir, "release/.package-sha256")) ==
             String.duplicate("d", 64)

    assert {:ok, %{"release_version" => "1.2.3"}} =
             Store.read(Path.join(context.dir, "reservation.json"), nil)

    assert {:ok, %{"stage" => "ready"}} =
             Store.read(Path.join(context.dir, "updates/#{context.id}.json"), nil)

    assert {:ok, %{"release_version" => "1.2.3"}} =
             Update.run(context.instance, context.args, context.id)
  end

  test "accepts only canonical packages from the stable channel", %{args: args} do
    assert Update.valid_args?(args)

    for version <- ["1.2.3-rc.1", "1.2.3+build", "1.2", "01.2.3"] do
      refute Update.valid_args?(%{
               args
               | "release_url" => String.replace(args["release_url"], "1.2.3", version),
                 "release_version" => version
             })
    end

    for url <- [
          String.replace(args["release_url"], "github.com", "github.com:444"),
          String.replace(args["release_url"], "delivest-deploy-1.2.3", "delivest-deploy-1.2.2"),
          args["release_url"] <> "?download=1",
          args["release_url"] <> "#archive"
        ] do
      refute Update.valid_args?(%{args | "release_url" => url})
    end

    refute Update.valid_args?(Map.put(args, "extra", true))
    refute Update.valid_args?(%{args | "release_sha256" => "bad"})
  end

  test "rejects a stale package before invoking Docker", %{args: args} = context do
    version = "1.0.0"

    args = %{
      args
      | "release_url" => String.replace(args["release_url"], "1.2.3", version),
        "release_version" => version
    }

    assert {:error, %{"stage" => "preflight"}} = Update.run(context.instance, args, context.id)
    refute_received :app_stopped
    refute_received :migration_started
    refute File.exists?(Path.join(context.dir, "updates/#{context.id}.json"))
  end

  test "incompatible migration policy fails before changing Compose or environment", context do
    :ok =
      Store.write(Path.join(context.package, "managed-upgrade.json"), %{
        context.policy
        | "compatibility" => "incompatible"
      })

    assert {:error,
            %{
              "stage" => "preflight",
              "reason" => "release package has no compatible migration policy"
            }} =
             Update.run(context.instance, context.args, context.id)

    assert File.read!(Path.join(context.dir, "docker-compose.yml")) == "old compose"
    assert File.read!(Path.join(context.dir, ".env")) =~ "DELIVEST_SERVER_IMAGE=old"
  end

  test "release identifies its required base when the installed version differs", context do
    :ok =
      Store.write(Path.join(context.package, "managed-upgrade.json"), %{
        context.policy
        | "base_version" => "1.2.1"
      })

    assert {:error,
            %{
              "stage" => "preflight",
              "reason" => "release package requires installed version 1.2.1"
            }} =
             Update.run(context.instance, context.args, context.id)

    refute File.exists?(Path.join(context.dir, "updates/#{context.id}.json"))
    refute_received :app_stopped
  end

  test "interrupted migration stays unknown on repeat", context do
    Process.put(:migration_failure, true)

    assert {:error, %{"stage" => "migrating"}} =
             Update.run(context.instance, context.args, context.id)

    assert {:error, %{"stage" => "migrating"}} =
             Update.run(context.instance, context.args, context.id)

    assert {:ok, %{"release_version" => "1.2.2"}} =
             Store.read(Path.join(context.dir, "reservation.json"), nil)
  end

  test "candidate stateful service change is rejected before application stop", context do
    Process.put(:stateful_change, true)

    assert {:error, %{"stage" => "preflight"}} =
             Update.run(context.instance, context.args, context.id)

    refute_received :app_stopped
    assert File.read!(Path.join(context.dir, "docker-compose.yml")) == "old compose"
  end

  defp manifest(version, sha) do
    %{
      "version" => version,
      "gitlinks" => %{"server" => String.duplicate(sha, 40)},
      "images" => %{
        "server" => "sha256:" <> String.duplicate(sha, 64),
        "client" => "sha256:" <> String.duplicate(sha, 64)
      }
    }
  end
end
