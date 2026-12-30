defmodule DelivestNode.Journal do
  alias DelivestNode.{
    Backup,
    CommandHandlers,
    Compose,
    Config,
    Deletion,
    Domains,
    Managed,
    PublicSite,
    Protection,
    RestartGuard,
    Store,
    Update
  }

  def claim(command, node_id, registry \\ DelivestNode.Registry) do
    with {:ok, id, instance, action} <- validate(command, node_id, registry) do
      path = path(id)
      fingerprint = fingerprint(command)

      entry = %{
        "operation_id" => id,
        "fingerprint" => fingerprint,
        "action" => action,
        "instance_id" => instance["instance_id"],
        "placement_revision" => instance["placement_revision"],
        "state" => "running",
        "started_at" => now()
      }

      case File.open(path, [:write, :binary, :exclusive]) do
        {:ok, file} ->
          File.chmod(path, 0o600)
          result = IO.binwrite(file, Jason.encode!(entry))
          sync = if result == :ok, do: :file.sync(file), else: result
          File.close(file)
          if sync == :ok, do: {:new, path, instance}, else: {:error, "cannot save operation"}

        {:error, :eexist} ->
          existing(path, fingerprint, instance, command["args"])

        _ ->
          {:error, "cannot save operation"}
      end
    end
  end

  def finish(path, status, result) when status in ["ok", "error", "unknown"] do
    with {:ok, entry} <- Store.read(path, nil),
         true <- is_map(entry) do
      Store.write(
        path,
        Map.merge(entry, %{
          "state" => "complete",
          "status" => status,
          "result" => result,
          "finished_at" => now()
        })
      )
    else
      _ -> {:error, :journal_missing}
    end
  end

  def result(id) do
    with {:ok, %{"state" => "complete"} = entry} <- Store.read(path(id), nil) do
      {:ok, %{"operation_id" => id, "status" => entry["status"], "result" => entry["result"]}}
    else
      _ -> :missing
    end
  end

  defp validate(
         %{
           "protocol_version" => 1,
           "operation_id" => id,
           "node_id" => id_node,
           "instance_id" => instance_id,
           "placement_revision" => revision,
           "action" => action,
           "args" => args
         },
         node_id,
         registry
       )
       when is_binary(id) and is_binary(instance_id) and is_integer(revision) and is_map(args) do
    with true <- id_node == node_id,
         true <- String.match?(id, ~r/\A[0-9a-fA-F-]{36}\z/),
         true <- action in CommandHandlers.actions(),
         true <- valid_args?(action, args),
         {:ok, instance} <- command_target(action, instance_id, revision, args, registry),
         :ok <- File.mkdir_p(journal_dir()),
         :ok <- File.chmod(journal_dir(), 0o700) do
      {:ok, id, instance, action}
    else
      _ -> {:error, "command target or revision is invalid"}
    end
  end

  defp validate(_, _, _), do: {:error, "invalid command"}

  defp command_target("instance_create", id, revision, args, registry) do
    with {:ok, instance} <- Managed.target(id, revision, args, registry),
         false <- Deletion.tombstoned?(id),
         true <- Managed.stage(instance) != "cleaned" do
      {:ok, instance}
    else
      _ -> {:error, :cleaned_installation}
    end
  end

  defp command_target("instance_cleanup", id, revision, args, registry),
    do: Managed.cleanup_target(id, revision, args, registry)

  defp command_target("instance_delete", id, revision, args, registry),
    do: Deletion.target(id, revision, args, registry)

  defp command_target(_action, id, revision, _args, registry) do
    with {:ok, instance} <- DelivestNode.Registry.get(id, registry),
         false <- Deletion.tombstoned?(id),
         true <- instance["placement_revision"] == revision do
      {:ok, instance}
    else
      _ -> {:error, :invalid_target}
    end
  end

  defp existing(path, fingerprint, instance, args) do
    with {:ok, %{"fingerprint" => ^fingerprint} = entry} <- Store.read(path, nil) do
      case entry do
        %{"state" => "complete", "status" => "unknown", "action" => action} ->
          reconcile(path, action, instance, args)

        %{"state" => "complete", "status" => "error", "action" => "instance_create"} ->
          reconcile(path, "instance_create", instance, args)

        %{"state" => "complete", "status" => status, "result" => result} ->
          {:complete, status, result}

        %{"state" => "running", "action" => action} ->
          reconcile(path, action, instance, args)

        _ ->
          {:unknown, %{"reason" => "operation journal is incomplete"}}
      end
    else
      _ -> {:error, "operation ID was reused with another target or arguments"}
    end
  end

  defp reconcile(path, "stop", instance, _args) do
    if RestartGuard.managed?(instance) do
      if RestartGuard.fenced_stopped?(instance) do
        {:ok, result} = Compose.status(instance)
        with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}
      else
        {:new, path, instance}
      end
    else
      reconcile_power(path, "stop", instance)
    end
  end

  defp reconcile(path, "start", instance, _args), do: reconcile_power(path, "start", instance)

  defp reconcile(path, "status", instance, _args), do: {:new, path, instance}

  defp reconcile(path, "diagnostics", instance, _args), do: {:new, path, instance}

  defp reconcile(path, action, instance, args)
       when action in ~w(protection_http_apply_v1 protection_http_revoke_v1) do
    case Protection.reconcile(action, instance, args) do
      {:complete, result} ->
        with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}

      :retry ->
        {:new, path, instance}

      _ ->
        {:unknown, %{"reason" => "protection state requires inspection"}}
    end
  end

  defp reconcile(path, action, instance, args) when action in ~w(backup backup_database) do
    case Backup.reconcile(instance, args) do
      :resume ->
        {:new, path, instance}

      {:complete, result} ->
        with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}

      {:error, reason} ->
        {:unknown, %{"reason" => reason}}
    end
  end

  defp reconcile(path, "instance_create", instance, args) do
    case Managed.Recovery.replay_decision(Managed.stage(instance)) do
      :unknown ->
        {:unknown, %{"reason" => "managed operation may have applied; inspect before retrying"}}

      :complete ->
        result = %{
          "stage" => "ready",
          "instance_id" => instance["instance_id"],
          "release_version" => args["release_version"],
          "project_name" => instance["project_name"],
          "gateway_port" => instance["gateway_port"]
        }

        with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}

      _ ->
        {:new, path, instance}
    end
  end

  defp reconcile(path, "instance_cleanup", instance, _args) do
    if Managed.stage(instance) == "cleaned" do
      result = %{
        "cleaned" => true,
        "volumes_preserved" => true,
        "instance_id" => instance["instance_id"]
      }

      with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}
    else
      {:new, path, instance}
    end
  end

  defp reconcile(path, "instance_delete", instance, _args) do
    with {:ok, %{"operation_id" => id}} <- Store.read(path, nil) do
      if Deletion.completed?(instance, id) do
        result = %{"deleted" => true, "instance_id" => instance["instance_id"]}
        with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}
      else
        {:new, path, instance}
      end
    else
      _ -> {:unknown, %{"reason" => "deletion journal is incomplete"}}
    end
  end

  defp reconcile(path, "instance_update", instance, args) do
    case Update.reconcile(instance, args, path) do
      {:complete, result} ->
        with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}

      {:failed, result} ->
        case finish(path, "error", result) do
          :ok -> {:complete, "error", result}
          _ -> {:unknown, result}
        end

      :resume ->
        {:new, path, instance}

      {:unknown, reason} ->
        {:unknown, reason}
    end
  end

  defp reconcile(path, "domain_prepare", instance, args) do
    case Domains.inspect(instance, args) do
      {:ok, %{"verified" => true} = result} ->
        if origin_confirmed?(instance, args["hostname"]) do
          with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}
        else
          {:new, path, instance}
        end

      {:ok, %{"state" => state}} when state in ["absent", "preparing"] ->
        {:new, path, instance}

      _ ->
        {:unknown, %{"reason" => "domain route could not be reconciled"}}
    end
  end

  defp reconcile(path, "domain_release", instance, args) do
    case Domains.inspect(instance, args) do
      {:ok, %{"state" => "absent"}} ->
        result = %{
          "hostname" => args["hostname"],
          "binding_id" => args["binding_id"],
          "released" => true
        }

        with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}

      {:ok, %{"state" => state}} when state in ["active", "preparing"] ->
        {:new, path, instance}

      _ ->
        {:unknown, %{"reason" => "domain release could not be reconciled"}}
    end
  end

  defp reconcile(path, "domain_activate", instance, args) do
    with {:ok, %{"state" => "redirect", "target_hostname" => target}} <-
           Domains.inspect(instance, %{
             "hostname" => args["previous_hostname"],
             "binding_id" => args["previous_binding_id"]
           }),
         true <- target == args["hostname"],
         {:ok, %{"primary_url" => primary}} <- PublicSite.current(instance),
         true <- primary == "https://" <> target do
      result = Map.take(args, ~w(hostname binding_id previous_hostname previous_binding_id))
      result = Map.put(result, "activated", true)
      with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}
    else
      _ ->
        if Domains.activation_resumable?(instance, args),
          do: {:new, path, instance},
          else:
            {:unknown, %{"reason" => "domain activation needs route and runtime reconciliation"}}
    end
  end

  defp reconcile(path, "domain_rollback", instance, args) do
    with {:ok, %{"state" => "active"}} <-
           Domains.inspect(instance, %{
             "hostname" => args["previous_hostname"],
             "binding_id" => args["previous_binding_id"]
           }),
         {:ok, %{"primary_url" => primary}} <- PublicSite.current(instance),
         true <- primary == "https://" <> args["previous_hostname"] do
      result = %{"restored" => true, "previous_binding_id" => args["previous_binding_id"]}
      with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}
    else
      _ -> {:new, path, instance}
    end
  end

  defp reconcile_power(path, action, instance) do
    expected = if action == "start", do: "running", else: "stopped"

    case Compose.status(instance) do
      {:ok, %{"status" => ^expected} = result} ->
        with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}

      _ ->
        {:unknown,
         %{"reason" => "operation may have applied; inspect the project before retrying"}}
    end
  end

  defp valid_args?(action, args) when action in ~w(status start stop diagnostics), do: args == %{}

  defp valid_args?(action, args)
       when action in ~w(protection_http_apply_v1 protection_http_revoke_v1),
       do: Protection.valid_args?(action, args)

  defp valid_args?(action, args) when action in ~w(backup backup_database) do
    Enum.sort(Map.keys(args)) == ~w(backup_id token upload_url) and
      valid_uuid?(args["backup_id"]) and is_binary(args["token"]) and
      byte_size(args["token"]) in 16..2048 and
      String.match?(args["token"], ~r/\A[A-Za-z0-9_.~-]+\z/) and
      Backup.valid_upload_url?(args["upload_url"], args["backup_id"])
  end

  defp valid_args?("instance_delete", %{"confirm_instance_id" => id} = args),
    do: map_size(args) == 1 and valid_uuid?(id)

  defp valid_args?("instance_create", args), do: Managed.valid_args?(args)
  defp valid_args?("instance_update", args), do: Update.valid_args?(args)

  defp valid_args?(
         "instance_cleanup",
         %{"confirm_instance_id" => id, "remove_data" => false} = args
       ),
       do: map_size(args) == 2 and is_binary(id)

  defp valid_args?(action, args) when action in ~w(domain_activate domain_rollback) do
    keys = ~w(hostname binding_id purpose previous_hostname previous_binding_id verification_id)

    Enum.sort(Map.keys(args)) == Enum.sort(keys) and
      args["purpose"] == "site" and
      args["hostname"] != args["previous_hostname"] and
      Enum.all?(~w(hostname previous_hostname), fn key -> valid_hostname?(args[key]) end) and
      Enum.all?(~w(binding_id previous_binding_id verification_id), fn key ->
        valid_uuid?(args[key])
      end)
  end

  defp valid_args?(action, args) when action in ~w(domain_prepare domain_release) do
    required = ~w(hostname purpose binding_id)

    allowed = required ++ ["expected_addresses"]

    hostname = args["hostname"]
    binding = args["binding_id"]
    addresses = Map.get(args, "expected_addresses", [])

    Enum.all?(required, &Map.has_key?(args, &1)) and
      Enum.all?(Map.keys(args), &(&1 in allowed)) and
      is_binary(hostname) and
      String.match?(
        hostname,
        ~r/\A(?=.{1,253}\z)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\z/
      ) and
      args["purpose"] in ~w(site admin api media) and
      is_binary(binding) and String.match?(binding, ~r/\A[0-9a-f-]{36}\z/) and
      is_list(addresses) and (action == "domain_release" or addresses != []) and
      Enum.all?(addresses, fn value ->
        is_binary(value) and match?({:ok, _}, :inet.parse_address(String.to_charlist(value)))
      end)
  end

  defp valid_args?(_, _), do: false

  defp origin_confirmed?(instance, hostname) do
    if is_binary(instance["project_dir"]) and
         File.regular?(Path.join(instance["project_dir"], "reservation.json")) do
      case PublicSite.current(instance) do
        {:ok, %{"origins" => origins}} -> ("https://" <> hostname) in origins
        _ -> false
      end
    else
      true
    end
  end

  defp valid_hostname?(value) when is_binary(value),
    do:
      String.match?(
        value,
        ~r/\A(?=.{1,253}\z)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\z/
      )

  defp valid_hostname?(_), do: false

  defp valid_uuid?(value) when is_binary(value),
    do: String.match?(value, ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/)

  defp valid_uuid?(_), do: false

  defp fingerprint(command) do
    command =
      if command["action"] in ~w(backup backup_database) do
        update_in(command, ["args"], &Map.take(&1, ["backup_id"]))
      else
        command
      end

    command
    |> Map.take(
      ~w(protocol_version operation_id node_id instance_id placement_revision action args)
    )
    |> Jason.encode!()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp journal_dir, do: Path.join(Config.state_dir(), "operations")

  defp path(id),
    do:
      Path.join(journal_dir(), Base.encode16(:crypto.hash(:sha256, id), case: :lower) <> ".json")

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end
