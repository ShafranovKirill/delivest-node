defmodule DelivestNode.Update do
  @moduledoc """
  Forward-only managed release update with durable checkpoints.

  Automated updates require a compatible migration policy and identical rendered
  PostgreSQL, S3, and volume declarations. Changes to those resources need a
  separate migration procedure.
  """

  alias DelivestNode.{Compose, Config, Managed, PublicSite, Store}

  @sha ~r/\A[0-9a-f]{64}\z/
  @version ~r/\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\z/

  def valid_args?(
        %{"release_url" => url, "release_sha256" => sha, "release_version" => version} = args
      ) do
    map_size(args) == 3 and is_binary(sha) and Regex.match?(@sha, sha) and
      is_binary(version) and Regex.match?(@version, version) and
      url ==
        "https://github.com/ShafranovKirill/delivest/releases/download/v#{version}/delivest-deploy-#{version}.tar.gz"
  end

  def valid_args?(_), do: false

  def run(instance, args, operation_id, progress \\ fn _ -> :ok end) do
    with true <- valid_args?(args),
         {:ok, checkpoint} <- checkpoint(instance, args, operation_id),
         :ok <- continue(instance, args, operation_id, checkpoint, progress) do
      {:ok, result(instance, args)}
    else
      {:error, %{} = reason} -> {:error, reason}
      _ -> {:error, %{"reason" => "release update needs reconciliation", "stage" => "unknown"}}
    end
  end

  def reconcile(instance, args, operation_path) do
    with {:ok, %{"operation_id" => _} = operation} <- Store.read(operation_path, nil) do
      reconcile_checkpoint(instance, args, operation)
    else
      _ -> {:unknown, %{"reason" => "operation journal is invalid", "stage" => "unknown"}}
    end
  end

  defp reconcile_checkpoint(instance, args, %{"operation_id" => operation_id} = operation) do
    expected_sha = args["release_sha256"]

    case Store.read(checkpoint_path(instance, operation_id), nil) do
      {:ok, %{"stage" => "ready", "release_sha256" => ^expected_sha}} ->
        if complete?(instance, args),
          do: {:complete, result(instance, args)},
          else:
            {:unknown, %{"reason" => "installed release metadata differs", "stage" => "ready"}}

      {:ok, %{"stage" => stage, "release_sha256" => ^expected_sha}}
      when stage in ["prepared", "switched", "migrated"] ->
        :resume

      {:ok, %{"stage" => "switching", "release_sha256" => ^expected_sha}} ->
        {:unknown,
         %{"reason" => "release files may have changed; inspect project", "stage" => "switching"}}

      {:ok, %{"stage" => "migrating"}} ->
        {:unknown, %{"reason" => "migration outcome needs inspection", "stage" => "migrating"}}

      {:ok, nil} ->
        case operation do
          %{"status" => "unknown", "result" => %{"stage" => "preflight"} = result} ->
            {:failed, result}

          _ ->
            :resume
        end

      _ ->
        {:unknown, %{"reason" => "release update checkpoint is invalid", "stage" => "unknown"}}
    end
  end

  defp checkpoint(instance, args, operation_id) do
    path = checkpoint_path(instance, operation_id)
    expected_sha = args["release_sha256"]

    case Store.read(path, nil) do
      {:ok, nil} ->
        prepare(instance, args, operation_id, path)

      {:ok, %{"release_sha256" => ^expected_sha} = checkpoint} ->
        {:ok, checkpoint}

      _ ->
        {:error, %{"reason" => "update checkpoint differs from command", "stage" => "unknown"}}
    end
  end

  defp prepare(instance, args, operation_id, path) do
    dir = instance["project_dir"]

    with true <- File.regular?(Path.join(dir, "reservation.json")),
         {:ok, reservation} <- Store.read(Path.join(dir, "reservation.json"), nil),
         {:ok, source} <- Store.read(Path.join(dir, "release/release-manifest.json"), nil),
         {:ok, current_sha} <- File.read(Path.join(dir, "release/.package-sha256")),
         true <- source["version"] == reservation["release_version"],
         true <- String.trim(current_sha) == reservation["release_sha256"],
         current when is_binary(current) <- source["version"],
         {:ok, current_version} <- Version.parse(current),
         :gt <- Version.compare(args["release_version"], current_version),
         {:ok, %{"status" => "running"}} <- Compose.status(instance),
         {:ok, current_config} <- Compose.config(instance),
         {:ok, target} <- install_package(instance, args, operation_id),
         {:ok, policy} <- Store.read(Path.join(target, "managed-upgrade.json"), nil),
         {:ok, manifest} <- Store.read(Path.join(target, "release-manifest.json"), nil),
         :ok <- validate_policy(policy, source, manifest),
         {:ok, candidate_config} <- candidate_configuration(instance, target, manifest),
         true <- stateful_safe?(current_config, candidate_config, manifest),
         :ok <- pull_images(manifest),
         :ok <-
           Store.write(path, %{
             "stage" => "prepared",
             "release_sha256" => args["release_sha256"],
             "release_version" => args["release_version"],
             "source_version" => source["version"],
             "source_server_sha" => source["gitlinks"]["server"]
           }) do
      Store.read(path, nil)
    else
      {:policy_error, reason} -> preflight_error(reason)
      _ -> preflight_error("release package or migration compatibility check failed")
    end
  end

  defp validate_policy(
         %{
           "base_version" => version,
           "base_server_sha" => source_sha,
           "candidate_server_sha" => target_sha,
           "compatibility" => "compatible"
         },
         source,
         target
       ) do
    cond do
      target_sha != target["gitlinks"]["server"] ->
        {:policy_error, "release package migration policy does not match the target server"}

      version != source["version"] ->
        {:policy_error, base_version_error(version)}

      source_sha != source["gitlinks"]["server"] ->
        {:policy_error, "installed server does not match the release package migration base"}

      true ->
        :ok
    end
  end

  defp validate_policy(_, _, _),
    do: {:policy_error, "release package has no compatible migration policy"}

  defp base_version_error(version) do
    if is_binary(version) and byte_size(version) <= 64 and Regex.match?(@version, version),
      do: "release package requires installed version #{version}",
      else: "installed version does not match the release package migration base"
  end

  defp preflight_error(reason), do: {:error, %{"reason" => reason, "stage" => "preflight"}}

  defp candidate_configuration(instance, target, manifest) do
    env_path =
      Path.join(
        target,
        ".candidate-#{Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)}.env"
      )

    try do
      with {:ok, env} <- File.read(instance["env_file"]),
           true <- image_variables_present?(env),
           :ok <- File.write(env_path, updated_env(env, manifest), [:exclusive]),
           :ok <- File.chmod(env_path, 0o600) do
        Compose.candidate_config(instance, Path.join(target, "docker-compose.yml"), env_path)
      else
        _ -> {:error, :candidate_configuration_invalid}
      end
    after
      File.rm(env_path)
    end
  end

  defp stateful_safe?(current, candidate, manifest) do
    services = candidate["services"]

    Enum.all?(~w(postgres s3), &(current["services"][&1] == services[&1])) and
      current["volumes"] == candidate["volumes"] and
      Enum.all?(~w(server client), fn name ->
        services[name]["image"] ==
          "ghcr.io/shafranovkirill/delivest-#{name}@" <> manifest["images"][name]
      end)
  end

  defp continue(instance, args, id, checkpoint, progress) do
    case checkpoint["stage"] do
      "ready" ->
        if complete?(instance, args),
          do: :ok,
          else: {:error, %{"reason" => "installed release metadata differs", "stage" => "ready"}}

      "migrating" ->
        {:error, %{"reason" => "migration outcome needs inspection", "stage" => "migrating"}}

      _ ->
        continue_stages(instance, args, id, checkpoint["stage"], progress)
    end
  end

  defp continue_stages(instance, args, id, stage, progress) do
    path = checkpoint_path(instance, id)

    with :ok <- switch_if_needed(instance, args, id, stage, path, progress),
         :ok <- migrate_if_needed(instance, stage, path, progress),
         :ok <- verify_if_needed(instance, id, stage, progress),
         :ok <- commit_if_needed(instance, args, id, stage, path, progress) do
      :ok
    else
      {:error, %{} = reason} -> {:error, reason}
      _ -> {:error, %{"reason" => "release update needs reconciliation", "stage" => stage}}
    end
  end

  defp switch_if_needed(_instance, _args, _id, stage, _path, _progress)
       when stage in ["switched", "migrated"],
       do: :ok

  defp switch_if_needed(instance, args, id, "prepared", path, progress) do
    dir = instance["project_dir"]
    target = package_dir(instance, id)

    with {:ok, env} <- File.read(instance["env_file"]),
         {:ok, manifest} <- Store.read(Path.join(target, "release-manifest.json"), nil),
         {:ok, compose} <- File.read(Path.join(target, "docker-compose.yml")),
         {:ok, gateway} <- File.read(Path.join(target, "deploy/nginx/gateway.conf.template")),
         true <- image_variables_present?(env),
         :ok <- stage(path, "switching", args, progress),
         :ok <- replace_file(Path.join(dir, "docker-compose.yml"), compose),
         :ok <- replace_file(Path.join(dir, "deploy/nginx/gateway.conf.template"), gateway),
         :ok <- replace_file(instance["env_file"], updated_env(env, manifest)),
         :ok <- stage(path, "switched", args, progress) do
      :ok
    else
      _ ->
        {:error, %{"reason" => "release files changed; inspect project", "stage" => "switching"}}
    end
  end

  defp migrate_if_needed(_instance, "migrated", _path, _progress), do: :ok

  defp migrate_if_needed(instance, _stage, path, progress) do
    with :ok <- Compose.stop_app(instance),
         :ok <- stage(path, "migrating", %{}, progress),
         :ok <- Compose.migrate(instance),
         :ok <- stage(path, "migrated", %{}, progress) do
      :ok
    else
      _ ->
        {:error, %{"reason" => "migration or startup needs inspection", "stage" => "migrating"}}
    end
  end

  defp verify_if_needed(instance, id, _stage, progress) do
    with {:ok, %{"status" => "running"}} <- Compose.run_action(instance, "start"),
         {:ok, config} <- Compose.config(instance),
         {:ok, manifest} <- current_target_manifest(instance, id),
         true <-
           Enum.all?(~w(server client), fn name ->
             config["services"][name]["image"] ==
               "ghcr.io/shafranovkirill/delivest-#{name}@" <> manifest["images"][name]
           end),
         {:ok, reservation} <-
           Store.read(Path.join(instance["project_dir"], "reservation.json"), nil),
         {:ok, %{"primary_url" => primary}} <- PublicSite.current(instance),
         {:ok, site_host} <- canonical_hostname(primary),
         :ok <- Config.get(:readiness_adapter, Managed).check(site_host, "site"),
         :ok <- Config.get(:readiness_adapter, Managed).check(reservation["api_hostname"], "api"),
         :ok <-
           Config.get(:readiness_adapter, Managed).check(reservation["admin_hostname"], "admin") do
      progress.("verified")
      :ok
    else
      _ ->
        {:error,
         %{"reason" => "updated release readiness needs inspection", "stage" => "verification"}}
    end
  end

  defp canonical_hostname(primary) when is_binary(primary) do
    uri = URI.parse(primary)

    if uri.scheme == "https" and is_binary(uri.host) and uri.host != "" and
         uri.port in [nil, 443] and is_nil(uri.userinfo) and uri.path in [nil, ""] and
         is_nil(uri.query) and is_nil(uri.fragment) and URI.to_string(uri) == primary do
      {:ok, uri.host}
    else
      {:error, :invalid_primary_url}
    end
  end

  defp canonical_hostname(_), do: {:error, :invalid_primary_url}

  defp current_target_manifest(instance, id) do
    target = Path.join(package_dir(instance, id), "release-manifest.json")
    active = Path.join(instance["project_dir"], "release/release-manifest.json")

    if File.regular?(target), do: Store.read(target, nil), else: Store.read(active, nil)
  end

  defp commit_if_needed(instance, args, id, _stage, path, progress) do
    dir = instance["project_dir"]
    active = Path.join(dir, "release")
    previous = Path.join([dir, "releases", "previous-" <> id])
    target = package_dir(instance, id)

    with :ok <- archive_previous(active, previous),
         :ok <- activate_package(target, active),
         {:ok, reservation} <- Store.read(Path.join(dir, "reservation.json"), nil),
         :ok <- Store.write(Path.join(dir, "reservation.json"), Map.merge(reservation, args)),
         :ok <- stage(path, "ready", args, progress) do
      :ok
    else
      _ ->
        {:error, %{"reason" => "release metadata needs reconciliation", "stage" => "committing"}}
    end
  end

  defp archive_previous(active, previous) do
    cond do
      File.dir?(previous) -> :ok
      File.dir?(active) -> File.rename(active, previous)
      true -> {:error, :missing_release}
    end
  end

  defp activate_package(target, active) do
    cond do
      File.dir?(target) and not File.exists?(active) -> File.rename(target, active)
      File.dir?(active) and not File.exists?(target) -> :ok
      true -> {:error, :ambiguous_release}
    end
  end

  defp stage(path, name, _args, progress) do
    with {:ok, checkpoint} <- Store.read(path, nil),
         :ok <- Store.write(path, Map.put(checkpoint, "stage", name)) do
      progress.(name)
      :ok
    end
  end

  defp install_package(instance, args, id) do
    target = package_dir(instance, id)
    script = Application.app_dir(:delivest_node, "priv/install-instance-package.py")
    runner = Config.get(:runner, DelivestNode.Shell)

    case runner.cmd(
           "python3",
           [
             script,
             "--url",
             args["release_url"],
             "--version",
             args["release_version"],
             "--sha256",
             args["release_sha256"],
             "--destination",
             target
           ],
           []
         ) do
      {_output, 0} -> {:ok, target}
      _ -> {:error, :package_invalid}
    end
  end

  defp pull_images(manifest) do
    runner = Config.get(:runner, DelivestNode.Shell)

    Enum.reduce_while(~w(server client), :ok, fn name, _ ->
      image = "ghcr.io/shafranovkirill/delivest-#{name}@" <> manifest["images"][name]

      case runner.cmd("docker", ["pull", image], []) do
        {_, 0} -> {:cont, :ok}
        _ -> {:halt, {:error, :image_pull_failed}}
      end
    end)
  end

  defp updated_env(env, manifest) do
    Enum.reduce(~w(server client), env, fn name, content ->
      key = "DELIVEST_#{String.upcase(name)}_IMAGE"
      value = "ghcr.io/shafranovkirill/delivest-#{name}@" <> manifest["images"][name]
      Regex.replace(~r/(?m)^#{key}=.*$/, content, key <> "=" <> value)
    end)
  end

  defp image_variables_present?(env) do
    Enum.all?(~w(server client), fn name ->
      Regex.match?(~r/(?m)^DELIVEST_#{String.upcase(name)}_IMAGE=.+$/, env)
    end)
  end

  defp replace_file(path, content) do
    temp = path <> ".new"

    with :ok <- File.write(temp, content),
         :ok <- File.chmod(temp, 0o600),
         :ok <- File.rename(temp, path),
         do: :ok
  end

  defp result(instance, args),
    do: %{
      "instance_id" => instance["instance_id"],
      "release_version" => args["release_version"],
      "stage" => "ready"
    }

  defp complete?(instance, args) do
    dir = instance["project_dir"]

    with {:ok, manifest} <- Store.read(Path.join(dir, "release/release-manifest.json"), nil),
         {:ok, reservation} <- Store.read(Path.join(dir, "reservation.json"), nil),
         {:ok, digest} <- File.read(Path.join(dir, "release/.package-sha256")) do
      manifest["version"] == args["release_version"] and
        reservation["release_version"] == args["release_version"] and
        reservation["release_sha256"] == args["release_sha256"] and
        String.trim(digest) == args["release_sha256"]
    else
      _ -> false
    end
  end

  defp package_dir(instance, id), do: Path.join([instance["project_dir"], "releases", id])

  defp checkpoint_path(instance, id),
    do: Path.join([instance["project_dir"], "updates", id <> ".json"])
end
