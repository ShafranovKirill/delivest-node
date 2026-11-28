defmodule DelivestNode.Journal do
  alias DelivestNode.{Compose, Config, Domains, Store}

  @actions ~w(status start stop domain_prepare domain_release)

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
         true <- action in @actions,
         true <- valid_args?(action, args),
         {:ok, instance} <- DelivestNode.Registry.get(instance_id, registry),
         true <- instance["placement_revision"] == revision,
         :ok <- File.mkdir_p(journal_dir()),
         :ok <- File.chmod(journal_dir(), 0o700) do
      {:ok, id, instance, action}
    else
      _ -> {:error, "command target or revision is invalid"}
    end
  end

  defp validate(_, _, _), do: {:error, "invalid command"}

  defp existing(path, fingerprint, instance, args) do
    with {:ok, %{"fingerprint" => ^fingerprint} = entry} <- Store.read(path, nil) do
      case entry do
        %{"state" => "complete", "status" => "unknown", "action" => action} ->
          reconcile(path, action, instance, args)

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

  defp reconcile(path, action, instance, _args) when action in ["start", "stop"] do
    expected = if action == "start", do: "running", else: "stopped"

    case Compose.status(instance) do
      {:ok, %{"status" => ^expected} = result} when action in ["start", "stop"] ->
        with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}

      _ ->
        {:unknown,
         %{"reason" => "operation may have applied; inspect the project before retrying"}}
    end
  end

  defp reconcile(path, "status", instance, _args), do: {:new, path, instance}

  defp reconcile(path, "domain_prepare", instance, args) do
    case Domains.inspect(instance, args) do
      {:ok, %{"verified" => true} = result} ->
        with :ok <- finish(path, "ok", result), do: {:complete, "ok", result}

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

  defp valid_args?(action, args) when action in ~w(status start stop), do: args == %{}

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

  defp fingerprint(command) do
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
