defmodule DelivestNode.Backup do
  @moduledoc "Full, offline snapshots of a single managed Compose project."

  alias DelivestNode.{Compose, Config, Store}

  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/

  def valid_upload_url?(url, id) when is_binary(url) and is_binary(id) do
    uri = URI.parse(url)
    bastion = Config.get(:bastion_url) |> to_string() |> URI.parse()

    uri.scheme in ["https", "http"] and is_binary(uri.host) and
      (uri.scheme == "https" or uri.host in ["localhost", "127.0.0.1", "::1"]) and
      {uri.scheme, uri.host, uri.port} == {bastion.scheme, bastion.host, bastion.port} and
      is_nil(uri.userinfo) and is_nil(uri.fragment) and is_nil(uri.query) and
      uri.path == "/agent/backups/snapshots/#{id}" and safe_curl_value?(url)
  end

  def valid_upload_url?(_, _), do: false

  def run_database(
        instance,
        %{"backup_id" => id, "upload_url" => url, "token" => token},
        operation_id,
        progress
      ) do
    destination = Path.join(backup_dir(id), "database.dump")

    with true <- Regex.match?(@uuid, id) and valid_upload_url?(url, id),
         true <- safe_curl_value?(destination),
         :ok <- File.mkdir_p(backup_dir(id)),
         :ok <- File.chmod(backup_dir(id), 0o700) do
      case staged_database(instance, id, operation_id) do
        {:ok, metadata} ->
          upload_database(instance, id, url, token, operation_id, metadata, progress)

        :missing ->
          with {:ok, _} <- Compose.config(instance),
               {:ok, %{"status" => "running"}} <- Compose.status(instance),
               :ok <- database_checkpoint(id, instance, operation_id, "capturing"),
               {:ok, metadata} <- capture_database(instance, destination),
               :ok <- database_checkpoint(id, instance, operation_id, "captured", metadata) do
            upload_database(instance, id, url, token, operation_id, metadata, progress)
          else
            _ -> {:error, %{"reason" => "online database capture failed"}}
          end

        {:error, _} ->
          {:error, %{"reason" => "staged database dump is invalid; inspect before retry"}}
      end
    else
      _ -> {:error, %{"reason" => "database backup prerequisites failed"}}
    end
  end

  defp staged_database(instance, id, operation_id) do
    expected_id = instance["instance_id"]
    expected_name = instance["project_name"]
    expected_revision = instance["placement_revision"]

    case Store.read(checkpoint_path(id), nil) do
      {:ok, nil} ->
        :missing

      {:ok,
       %{
         "kind" => "database",
         "stage" => "capturing",
         "operation_id" => ^operation_id,
         "instance_id" => ^expected_id,
         "project_name" => ^expected_name,
         "placement_revision" => ^expected_revision
       }} ->
        :missing

      {:ok,
       %{
         "kind" => "database",
         "stage" => "captured",
         "operation_id" => ^operation_id,
         "instance_id" => ^expected_id,
         "project_name" => ^expected_name,
         "placement_revision" => ^expected_revision,
         "metadata" => %{"sha256" => digest, "size" => size} = metadata
       }} ->
        path = Path.join(backup_dir(id), "database.dump")

        with {:ok, %{size: ^size}} <- File.stat(path),
             {:ok, ^digest} <- file_digest(path) do
          {:ok, metadata}
        else
          _ -> {:error, :dump_changed}
        end

      _ ->
        {:error, :checkpoint_mismatch}
    end
  end

  defp capture_database(instance, destination) do
    File.rm(destination)
    script = Application.app_dir(:delivest_node, "priv/backup-database.py")
    runner = Config.get(:runner, DelivestNode.Shell)
    captured_at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    case runner.cmd("python3", [script, destination],
           env: [{"DELIVEST_BACKUP_INSTANCE", Jason.encode!(instance)}],
           timeout_seconds: 3_600
         ) do
      {output, 0} ->
        with {:ok, %{"sha256" => _, "size" => _} = metadata} <- Jason.decode(String.trim(output)) do
          {:ok,
           Map.merge(metadata, %{
             "captured_at" => captured_at,
             "release_version" => installed_version(instance)
           })}
        end

      _ ->
        {:error, :dump_failed}
    end
  end

  defp upload_database(instance, id, url, token, operation_id, metadata, progress) do
    progress.("uploading_database")

    with :ok <- upload(id, url, token, "database.dump"),
         :ok <- database_checkpoint(id, instance, operation_id, "uploaded", metadata) do
      File.rm(Path.join(backup_dir(id), "database.dump"))
      {:ok, Map.merge(metadata, %{"backup_id" => id, "status" => "uploaded"})}
    else
      _ -> {:error, %{"reason" => "database upload failed; local dump retained"}}
    end
  end

  defp database_checkpoint(id, instance, operation_id, stage, metadata \\ %{}) do
    Store.write(checkpoint_path(id), %{
      "kind" => "database",
      "instance_id" => instance["instance_id"],
      "project_name" => instance["project_name"],
      "placement_revision" => instance["placement_revision"],
      "operation_id" => operation_id,
      "stage" => stage,
      "metadata" => metadata
    })
  end

  def run(
        instance,
        %{"backup_id" => id, "upload_url" => url, "token" => token},
        operation_id,
        progress
      )
      when is_binary(id) and is_binary(token) do
    with true <- Regex.match?(@uuid, id) and valid_upload_url?(url, id),
         true <- safe_curl_value?(Path.join(backup_dir(id), "snapshot.tar.gz")),
         :ok <- File.mkdir_p(backup_dir(id)),
         :ok <- File.chmod(backup_dir(id), 0o700) do
      case staged_capture(instance, id, operation_id) do
        {:ok, metadata, before_state} ->
          finish_upload(instance, id, url, token, operation_id, metadata, before_state, progress)

        :missing ->
          new_capture(instance, id, url, token, operation_id, progress)

        {:error, _} ->
          {:error, %{"reason" => "staged snapshot is invalid; inspect before retry"}}
      end
    else
      _ -> {:error, %{"reason" => "snapshot prerequisites failed"}}
    end
  end

  defp new_capture(instance, id, url, token, operation_id, progress) do
    with {:ok, _config} <- Compose.config(instance),
         {:ok, %{"status" => before_state}} <- Compose.status(instance),
         true <- before_state in ~w(running stopped),
         :ok <- checkpoint(id, instance, operation_id, before_state, "stop_pending"),
         :ok <- stop_for_snapshot(instance, id, operation_id, before_state) do
      progress.("snapshotting")
      capture_result = capture(instance, id)
      restart_result = maybe_restart(instance, before_state)

      case {capture_result, restart_result} do
        {{:ok, metadata}, :ok} ->
          with :ok <- checkpoint(id, instance, operation_id, before_state, "captured", metadata) do
            finish_upload(
              instance,
              id,
              url,
              token,
              operation_id,
              metadata,
              before_state,
              progress
            )
          else
            _ -> {:error, %{"reason" => "snapshot checkpoint failed"}}
          end

        {_, {:error, _}} ->
          {:error, %{"reason" => "snapshot interrupted; project restart requires inspection"}}

        _ ->
          _ = checkpoint(id, instance, operation_id, before_state, "restarted")
          {:error, %{"reason" => "snapshot export failed; project was restarted"}}
      end
    else
      _ -> {:error, %{"reason" => "snapshot prerequisites failed"}}
    end
  end

  defp finish_upload(instance, id, url, token, operation_id, metadata, before_state, progress) do
    with :ok <- upload(id, url, token),
         :ok <- checkpoint(id, instance, operation_id, before_state, "uploaded", metadata) do
      File.rm(Path.join(backup_dir(id), "snapshot.tar.gz"))
      cleanup_parts(id)
      progress.("uploaded")
      {:ok, Map.merge(metadata, %{"backup_id" => id, "status" => "uploaded"})}
    else
      _ -> {:error, %{"reason" => "snapshot upload failed; local copy retained"}}
    end
  end

  defp staged_capture(instance, id, operation_id) do
    expected_instance_id = instance["instance_id"]
    expected_revision = instance["placement_revision"]

    case Store.read(checkpoint_path(id), nil) do
      {:ok, nil} ->
        :missing

      {:ok,
       %{
         "stage" => "captured",
         "instance_id" => instance_id,
         "placement_revision" => revision,
         "operation_id" => saved_operation,
         "before_state" => before_state,
         "metadata" => %{"sha256" => digest, "size" => size} = metadata
       }}
      when instance_id == expected_instance_id and revision == expected_revision and
             saved_operation == operation_id ->
        archive = Path.join(backup_dir(id), "snapshot.tar.gz")

        with {:ok, %{size: ^size}} <- File.stat(archive),
             {:ok, ^digest} <- file_digest(archive) do
          {:ok, metadata, before_state}
        else
          _ -> {:error, :snapshot_changed}
        end

      {:ok, %{"stage" => stage, "operation_id" => ^operation_id}}
      when stage in ~w(stop_pending stopped restarted) ->
        :missing

      _ ->
        {:error, :checkpoint_mismatch}
    end
  end

  defp file_digest(path) do
    hash =
      File.stream!(path, [], 1_048_576)
      |> Enum.reduce(:crypto.hash_init(:sha256), &:crypto.hash_update(&2, &1))
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)

    {:ok, hash}
  rescue
    _ -> {:error, :unreadable_snapshot}
  end

  def diagnostics(instance) do
    with {:ok, %{"status" => state, "services" => services}} <- Compose.status(instance),
         {:ok, config} <- Compose.config(instance) do
      images =
        config["services"]
        |> Map.take(~w(server client postgres s3 gateway))
        |> Map.new(fn {name, service} -> {name, image_digest(service["image"])} end)

      {:ok,
       %{
         "status" => state,
         "services" => services,
         "images" => images,
         "recent_log_line_count" => Compose.recent_log_line_count(instance),
         "release_version" => installed_version(instance),
         "stage" => DelivestNode.Managed.stage(instance)
       }}
    end
  end

  def reconcile(instance, %{"backup_id" => id}) do
    with {:ok, %{"instance_id" => instance_id, "project_name" => name} = checkpoint} <-
           Store.read(checkpoint_path(id), nil),
         true <-
           instance_id == instance["instance_id"] and name == instance["project_name"] and
             checkpoint["placement_revision"] == instance["placement_revision"] do
      case checkpoint do
        %{"stage" => "uploaded", "metadata" => metadata} ->
          {:complete, Map.merge(metadata, %{"backup_id" => id, "status" => "uploaded"})}

        %{"stage" => stage, "before_state" => "running"}
        when stage in ~w(stop_pending stopped) ->
          case Compose.run_action(instance, "start") do
            {:ok, _} ->
              _ = checkpoint(id, instance, checkpoint["operation_id"], "running", "restarted")
              :resume

            _ ->
              {:error, "interrupted snapshot left project stopped; restart requires inspection"}
          end

        _ ->
          :resume
      end
    else
      _ -> :resume
    end
  end

  def recover_interrupted do
    Path.wildcard(Path.join([Config.state_dir(), "backups", "*", "checkpoint.json"]))
    |> Enum.each(fn path ->
      File.rm(Path.join(Path.dirname(path), "curl.conf"))

      with {:ok, %{"instance_id" => id, "stage" => stage} = checkpoint} <- Store.read(path, nil),
           true <- stage in ~w(stop_pending stopped),
           true <- checkpoint["before_state"] == "running",
           {:ok, instance} <- DelivestNode.Registry.get(id),
           true <- checkpoint["placement_revision"] == instance["placement_revision"],
           false <- DelivestNode.Deletion.tombstoned?(id),
           {:ok, _} <- Compose.run_action(instance, "start") do
        backup_id = Path.basename(Path.dirname(path))
        _ = checkpoint(backup_id, instance, checkpoint["operation_id"], "running", "restarted")
      end
    end)
  end

  defp capture(instance, id) do
    with {:ok, config} <- Compose.config(instance) do
      script = Application.app_dir(:delivest_node, "priv/backup-instance.py")
      destination = Path.join(backup_dir(id), "snapshot.tar.gz")
      captured_at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
      runner = Config.get(:runner, DelivestNode.Shell)
      cleanup_parts(id)
      File.rm(destination)

      case runner.cmd("python3", [script, destination, captured_at],
             env: [
               {"DELIVEST_BACKUP_INSTANCE", Jason.encode!(instance)},
               {"DELIVEST_BACKUP_COMPOSE", Jason.encode!(config)}
             ],
             timeout_seconds: 3_600
           ) do
        {output, 0} -> Jason.decode(String.trim(output))
        _ -> {:error, :export_failed}
      end
    end
  end

  defp upload(id, url, token, filename \\ "snapshot.tar.gz") do
    archive = Path.join(backup_dir(id), filename)
    runner = Config.get(:runner, DelivestNode.Shell)
    # The bearer value is confined to a private temporary config, never argv or a journal.
    config =
      "request = \"PUT\"\nurl = \"#{url}\"\nupload-file = \"#{archive}\"\n" <>
        "header = \"Authorization: Bearer #{token}\"\n" <>
        "header = \"Content-Type: application/octet-stream\"\n" <>
        "fail\nsilent\nshow-error\nmax-time = 3600\n"

    # curl reads its options from a private file because the standard runner cannot pipe stdin.
    path = Path.join(backup_dir(id), "curl.conf")
    File.rm(path)

    try do
      with {:ok, file} <- File.open(path, [:write, :exclusive]),
           :ok <- File.chmod(path, 0o600),
           :ok <- IO.binwrite(file, config),
           :ok <- File.close(file),
           {_output, 0} <- runner.cmd("curl", ["--config", path], timeout_seconds: 3_600) do
        :ok
      else
        _ -> {:error, :upload_failed}
      end
    after
      File.rm(path)
    end
  end

  defp checkpoint(id, instance, operation_id, before_state, stage, metadata \\ %{}) do
    Store.write(checkpoint_path(id), %{
      "instance_id" => instance["instance_id"],
      "project_name" => instance["project_name"],
      "placement_revision" => instance["placement_revision"],
      "operation_id" => operation_id,
      "before_state" => before_state,
      "stage" => stage,
      "metadata" => metadata
    })
  end

  defp maybe_stop(instance, "running") do
    case Compose.run_action(instance, "stop") do
      {:ok, _} -> :ok
      _ -> {:error, :stop_failed}
    end
  end

  defp maybe_stop(_, "stopped"), do: :ok

  defp stop_for_snapshot(instance, id, operation_id, before_state) do
    with :ok <- maybe_stop(instance, before_state),
         :ok <- checkpoint(id, instance, operation_id, before_state, "stopped") do
      :ok
    else
      _ ->
        if maybe_restart(instance, before_state) == :ok,
          do: checkpoint(id, instance, operation_id, before_state, "restarted")

        {:error, :stop_failed}
    end
  end

  defp maybe_restart(instance, "running") do
    case Compose.run_action(instance, "start") do
      {:ok, _} -> :ok
      _ -> {:error, :start_failed}
    end
  end

  defp maybe_restart(_, "stopped"), do: :ok

  defp installed_version(instance) do
    path = Path.join(instance["project_dir"], "release/release-manifest.json")

    case Store.read(path, nil) do
      {:ok, %{"version" => version}} when is_binary(version) -> version
      _ -> nil
    end
  end

  defp image_digest(image) when is_binary(image) do
    case Regex.run(~r/@(sha256:[0-9a-f]{64})\z/, image) do
      [_, digest] -> digest
      _ -> nil
    end
  end

  defp image_digest(_), do: nil

  defp backup_dir(id), do: Path.join([Config.state_dir(), "backups", id])
  defp checkpoint_path(id), do: Path.join(backup_dir(id), "checkpoint.json")
  defp safe_curl_value?(value), do: String.match?(value, ~r/\A[A-Za-z0-9._~:\/%\[\]@+-]+\z/)

  defp cleanup_parts(id) do
    Path.wildcard(Path.join(backup_dir(id), "parts-*"))
    |> Enum.each(&File.rm_rf/1)
  end
end
