defmodule DelivestNode.Update do
  @moduledoc "Forward-only managed release update with durable checkpoints."

  alias DelivestNode.{Compose, Config, Managed, Store}

  @sha ~r/\A[0-9a-f]{64}\z/
  @version ~r/\A[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?\z/

  def valid_args?(
        %{"release_url" => url, "release_sha256" => sha, "release_version" => version} = args
      ) do
    uri = if is_binary(url), do: URI.parse(url), else: %URI{}

    map_size(args) == 3 and is_binary(sha) and Regex.match?(@sha, sha) and
      is_binary(version) and Regex.match?(@version, version) and
      uri.scheme == "https" and uri.host == "github.com" and is_nil(uri.userinfo) and
      is_nil(uri.query) and is_nil(uri.fragment) and
      uri.path ==
        "/ShafranovKirill/delivest/releases/download/v#{version}/delivest-deploy-#{version}.tar.gz"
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
    expected_sha = args["release_sha256"]

    with {:ok, %{"operation_id" => operation_id}} <- Store.read(operation_path, nil) do
      reconcile_checkpoint(instance, args, operation_id, expected_sha)
    else
      _ -> {:unknown, %{"reason" => "operation journal is invalid", "stage" => "unknown"}}
    end
  end

  defp reconcile_checkpoint(instance, args, operation_id, expected_sha) do
    case Store.read(checkpoint_path(instance, operation_id), nil) do
      {:ok, %{"stage" => "ready", "release_sha256" => ^expected_sha}} ->
        if complete?(instance, args),
          do: {:complete, result(instance, args)},
          else:
            {:unknown, %{"reason" => "installed release metadata differs", "stage" => "ready"}}

      {:ok, %{"stage" => stage, "release_sha256" => ^expected_sha}}
      when stage in ["prepared", "switched", "migrated"] ->
        :resume

      {:ok, %{"stage" => "migrating"}} ->
        {:unknown, %{"reason" => "migration outcome needs inspection", "stage" => "migrating"}}

      {:ok, nil} ->
        :resume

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
         true <- source["version"] != args["release_version"],
         {:ok, %{"status" => "running"}} <- Compose.status(instance),
         {:ok, target} <- install_package(instance, args, operation_id),
         {:ok, policy} <- Store.read(Path.join(target, "managed-upgrade.json"), nil),
         {:ok, manifest} <- Store.read(Path.join(target, "release-manifest.json"), nil),
         true <- policy_valid?(policy, source, manifest),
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
      _ ->
        {:error,
         %{
           "reason" => "release package or migration compatibility check failed",
           "stage" => "preflight"
         }}
    end
  end

  defp policy_valid?(
         %{
           "base_version" => version,
           "base_server_sha" => source_sha,
           "candidate_server_sha" => target_sha,
           "compatibility" => "compatible"
         },
         source,
         target
       ) do
    version == source["version"] and source_sha == source["gitlinks"]["server"] and
      target_sha == target["gitlinks"]["server"]
  end

  defp policy_valid?(_, _, _), do: false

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
         true <-
           Enum.all?(~w(server client), fn name ->
             Regex.match?(~r/(?m)^DELIVEST_#{String.upcase(name)}_IMAGE=.+$/, env)
           end),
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
    with {:ok, %{"status" => "running"}} <- Compose.up(instance),
         :ok <- stage(path, "migrating", %{}, progress),
         {:ok, _} <- Compose.rpc(instance, "Delivest.Release.migrate()"),
         :ok <- stage(path, "migrated", %{}, progress) do
      :ok
    else
      _ ->
        {:error, %{"reason" => "migration or startup needs inspection", "stage" => "migrating"}}
    end
  end

  defp verify_if_needed(instance, id, _stage, progress) do
    with {:ok, %{"status" => "running"}} <- Compose.status(instance),
         {:ok, config} <- Compose.config(instance),
         {:ok, manifest} <- current_target_manifest(instance, id),
         true <-
           Enum.all?(~w(server client), fn name ->
             config["services"][name]["image"] ==
               "ghcr.io/shafranovkirill/delivest-#{name}@" <> manifest["images"][name]
           end),
         {:ok, reservation} <-
           Store.read(Path.join(instance["project_dir"], "reservation.json"), nil),
         true <-
           Enum.all?(~w(site api admin), fn purpose ->
             Config.get(:readiness_adapter, Managed).check(
               reservation[purpose <> "_hostname"],
               purpose
             ) == :ok
           end) do
      progress.("verified")
      :ok
    else
      _ ->
        {:error,
         %{"reason" => "updated release readiness needs inspection", "stage" => "verification"}}
    end
  end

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
