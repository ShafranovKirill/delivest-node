defmodule DelivestNode.Deletion do
  @moduledoc "Scoped removal of an explicitly selected managed installation."

  alias DelivestNode.{Compose, Config, Domains, Managed, Registry, Store}

  def tombstoned?(id) do
    match?({:ok, %{"instance_id" => ^id}}, Store.read(tombstone_path(id), nil))
  end

  def target(id, revision, args, registry \\ Registry)

  def target(id, revision, %{"confirm_instance_id" => id} = args, registry)
      when map_size(args) == 1 do
    case Store.read(tombstone_path(id), nil) do
      {:ok, %{"instance_id" => ^id, "placement_revision" => ^revision, "instance" => instance}} ->
        {:ok, instance}

      {:ok, nil} ->
        with {:ok, instance} <- Registry.get(id, registry),
             true <- instance["placement_revision"] == revision,
             :ok <- exact_project?(instance),
             true <- Managed.stage(instance) == "ready" do
          {:ok, instance}
        else
          _ -> {:error, :delete_target_invalid}
        end

      _ ->
        {:error, :delete_target_invalid}
    end
  end

  def target(_, _, _, _), do: {:error, :delete_target_invalid}

  def run(instance, operation_id, progress \\ fn _ -> :ok end, registry \\ Registry) do
    id = instance["instance_id"]

    with {:ok, tombstone} <- authorized_tombstone(instance, operation_id),
         :ok <- remove_project(instance, tombstone, progress),
         :ok <- Registry.remove(id, registry),
         {:ok, _} <- File.rm_rf(instance["project_dir"]),
         :ok <- remove_staging(id),
         :ok <- Store.write(tombstone_path(id), %{tombstone | "stage" => "done"}) do
      {:ok, %{"deleted" => true, "instance_id" => id}}
    else
      _ -> {:error, %{"reason" => "deletion needs inspection; tombstone preserves its target"}}
    end
  end

  def completed?(instance, operation_id) do
    case Store.read(tombstone_path(instance["instance_id"]), nil) do
      {:ok,
       %{
         "stage" => "done",
         "operation_id" => ^operation_id,
         "placement_revision" => revision
       }} ->
        revision == instance["placement_revision"]

      _ ->
        false
    end
  end

  defp authorized_tombstone(instance, operation_id) do
    id = instance["instance_id"]

    case Store.read(tombstone_path(id), nil) do
      {:ok, nil} ->
        with :ok <- exact_project?(instance),
             true <- Managed.stage(instance) == "ready",
             {:ok, %{"count" => 0}} <- Domains.owned_routes(instance),
             {:ok, volumes} <- Compose.delete_preflight(instance) do
          tombstone = %{
            "instance_id" => id,
            "placement_revision" => instance["placement_revision"],
            "operation_id" => operation_id,
            "instance" => instance,
            "volumes" => volumes,
            "stage" => "authorized"
          }

          with :ok <- Store.write(tombstone_path(id), tombstone), do: {:ok, tombstone}
        else
          _ -> {:error, :preflight_failed}
        end

      {:ok,
       %{"instance_id" => ^id, "operation_id" => ^operation_id, "instance" => saved} = tombstone} ->
        if saved == instance, do: {:ok, tombstone}, else: {:error, :target_changed}

      _ ->
        {:error, :different_delete_operation}
    end
  end

  defp remove_project(instance, tombstone, progress) do
    progress.("removing_project")
    compose = hd(instance["compose_files"])

    with {:ok, %{"count" => 0}} <- Domains.owned_routes(instance),
         :ok <- maybe_delete_compose(instance, compose, tombstone["volumes"]),
         true <- Compose.volumes_absent?(instance, tombstone["volumes"]) do
      :ok
    else
      _ -> {:error, :project_removal_incomplete}
    end
  end

  defp maybe_delete_compose(instance, compose, volumes) do
    if File.regular?(compose) do
      with :ok <- Compose.delete_replay_preflight(instance, volumes),
           :ok <- Compose.delete_project(instance) do
        :ok
      end
    else
      :ok
    end
  end

  defp remove_staging(instance_id) do
    Path.wildcard(Path.join([Config.state_dir(), "backups", "*", "checkpoint.json"]))
    |> Enum.reduce_while(:ok, fn path, _ ->
      case Store.read(path, nil) do
        {:ok, %{"instance_id" => ^instance_id}} ->
          case File.rm_rf(Path.dirname(path)) do
            {:ok, _} -> {:cont, :ok}
            _ -> {:halt, {:error, :staging_cleanup_failed}}
          end

        {:ok, _} ->
          {:cont, :ok}

        _ ->
          {:halt, {:error, :staging_registry_unreadable}}
      end
    end)
  end

  defp exact_project?(instance) do
    id = instance["instance_id"]
    dir = Path.join([Config.state_dir(), "projects", id])
    name = "delivest-" <> String.replace(id, "-", "")

    with true <- instance["project_dir"] == dir and instance["project_name"] == name,
         true <- instance["compose_files"] == [Path.join(dir, "docker-compose.yml")],
         true <- instance["env_file"] == Path.join(dir, ".env"),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(dir),
         {:ok, %{"gateway_port" => port}} <- Store.read(Path.join(dir, "reservation.json"), nil),
         true <- port == instance["gateway_port"] do
      :ok
    else
      _ -> {:error, :project_path_invalid}
    end
  end

  defp tombstone_path(id), do: Path.join([Config.state_dir(), "tombstones", id <> ".json"])
end
