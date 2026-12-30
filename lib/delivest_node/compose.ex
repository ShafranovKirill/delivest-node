defmodule DelivestNode.Compose do
  alias DelivestNode.Config

  @services ~w(gateway server client postgres s3)
  @volumes ~w(postgres_prod_data s3_data public_site_state instance_backups)

  def status(instance, opts \\ []) do
    with {:ok, _config} <- status_configuration(instance, opts),
         {:ok, containers} <- status_containers(instance, opts) do
      states = Enum.map(containers, & &1["State"])
      present = Enum.map(containers, & &1["Service"])

      state =
        cond do
          states == [] ->
            "stopped"

          Enum.sort(present) == Enum.sort(@services) and Enum.all?(states, &(&1 == "running")) ->
            "running"

          Enum.all?(states, &(&1 in ["exited", "created"])) ->
            "stopped"

          true ->
            "degraded"
        end

      {:ok,
       %{
         "status" => state,
         "services" => Enum.map(containers, &Map.take(&1, ["Service", "State"]))
       }}
    end
  end

  defp status_containers(instance, opts) do
    case Keyword.get(opts, :snapshot) do
      nil ->
        with {:ok, output} <-
               run(
                 instance,
                 ["ps", "--all", "--format", "json"],
                 Keyword.drop(opts, [:snapshot, :cache_config])
               ),
             do: decode_ps(output)

      snapshot ->
        with {:ok, rows} <- DelivestNode.DockerSnapshot.project(snapshot, instance) do
          {:ok, Enum.map(rows, &%{"Service" => &1["service"], "State" => &1["state"]})}
        end
    end
  end

  defp status_configuration(instance, opts) do
    if Keyword.get(opts, :cache_config, false),
      do: cached_configuration(instance, opts),
      else: configuration(instance, Keyword.drop(opts, [:snapshot, :cache_config]))
  end

  def invalidate_config(instance),
    do: :persistent_term.erase({__MODULE__, :config_cache, instance["project_name"]})

  # Only heartbeat uses the cache. Actions always validate the current files.
  defp cached_configuration(instance, opts) do
    files = instance["compose_files"] ++ Enum.reject([instance["env_file"]], &is_nil/1)

    fingerprint =
      :crypto.hash(
        :sha256,
        :erlang.term_to_binary({
          Config.get(:runner, DelivestNode.Shell),
          instance["project_dir"],
          instance["gateway_port"],
          instance["placement_revision"],
          instance["compose_files"],
          instance["env_file"],
          Enum.map(files, fn file -> {file, File.read(file)} end),
          System.get_env()
        })
      )

    key = {__MODULE__, :config_cache, instance["project_name"]}
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(key, nil) do
      {^fingerprint, expiry} when expiry > now ->
        {:ok, :validated}

      _ ->
        case configuration(instance, Keyword.drop(opts, [:snapshot, :cache_config])) do
          {:ok, _} ->
            :persistent_term.put(key, {fingerprint, now + 60_000})
            {:ok, :validated}

          error ->
            error
        end
    end
  end

  def run_action(instance, "status"), do: status(instance)

  def run_action(instance, "stop") do
    with {:ok, _config} <- configuration(instance),
         {:ok, _output} <- run(instance, ["stop" | @services]),
         {:ok, %{"status" => "stopped"} = result} <- status(instance) do
      {:ok, result}
    else
      {:ok, result} -> {:error, %{"reason" => "stop did not finish", "observed" => result}}
      error -> error
    end
  end

  def run_action(instance, "start") do
    with {:ok, _config} <- configuration(instance),
         {:ok, _output} <-
           run(instance, ["up", "--detach", "--no-build", "--pull", "never" | @services]),
         {:ok, %{"status" => "running"} = result} <- status(instance) do
      {:ok, result}
    else
      {:ok, result} -> {:error, %{"reason" => "start did not finish", "observed" => result}}
      error -> error
    end
  end

  def up(instance, pull_policy \\ "always") when pull_policy in ["always", "never"] do
    with {:ok, _} <- configuration(instance),
         {:ok, _} <-
           run(instance, ["up", "--detach", "--no-build", "--pull", pull_policy | @services]),
         {:ok, %{"status" => "running"}} <- status(instance) do
      {:ok, %{"status" => "running"}}
    else
      _ -> {:error, %{"reason" => "Compose project did not become healthy"}}
    end
  end

  def pull_pinned_images(instance) do
    with {:ok, %{"services" => services}} <- configuration(instance) do
      Enum.reduce_while(@services, :ok, fn service, _ ->
        image = get_in(services, [service, "image"])

        cond do
          not (is_binary(image) and
                   Regex.match?(~r/\A[a-z0-9][a-z0-9._\/:\-]*@sha256:[0-9a-f]{64}\z/, image)) ->
            {:halt, {:error, %{"reason" => "#{service} image is not pinned to a digest"}}}

          true ->
            runner = Config.get(:runner, DelivestNode.Shell)

            case runner.cmd("docker", ["image", "pull", image], []) do
              {_, 0} -> {:cont, :ok}
              _ -> {:halt, {:error, %{"reason" => "#{service} image pull failed: #{image}"}}}
            end
        end
      end)
    end
  end

  def rpc(instance, expression) when is_binary(expression) do
    run(instance, ["exec", "-T", "server", "bin/delivest", "rpc", expression])
  end

  def mobile_registry(instance) do
    with {:ok, _} <- configuration(instance, timeout_seconds: 5),
         {:ok, output} <-
           run(
             instance,
             [
               "exec",
               "-T",
               "server",
               "bin/delivest",
               "rpc",
               "Delivest.Release.export_mobile_registry()"
             ],
             timeout_seconds: 5
           ),
         [body] <-
           output
           |> String.split("\n", trim: true)
           |> Enum.filter(&String.starts_with?(&1, "DELIVEST_MOBILE_REGISTRY=")),
         {:ok, registry} <-
           Jason.decode(String.replace_prefix(body, "DELIVEST_MOBILE_REGISTRY=", "")),
         true <-
           is_map(registry) and is_integer(registry["registry_revision"]) and
             is_list(registry["applications"]) do
      {:ok, registry}
    else
      _ -> {:error, :registry_unavailable}
    end
  end

  def config(instance), do: configuration(instance)

  def candidate_config(instance, compose_file, env_file) do
    configuration(%{instance | "compose_files" => [compose_file], "env_file" => env_file})
  end

  def stop_app(instance) do
    with {:ok, _} <- configuration(instance),
         {:ok, _} <- run(instance, ["stop", "gateway", "server", "client"]) do
      :ok
    end
  end

  def migrate(instance) do
    with {:ok, _} <- configuration(instance),
         {:ok, _} <-
           run(instance, [
             "run",
             "--rm",
             "--no-deps",
             "-T",
             "server",
             "bin/delivest",
             "eval",
             "Delivest.Release.migrate()"
           ]) do
      :ok
    end
  end

  def delete_preflight(instance) do
    with {:ok, config} <- configuration(instance),
         {:ok, %{"status" => "stopped"}} <- status(instance),
         {:ok, volumes} <- owned_volumes(instance, config),
         :ok <- validate_volume_labels(instance, volumes) do
      {:ok, volumes}
    else
      _ ->
        {:error, %{"reason" => "project is running or Compose volumes are not exclusively owned"}}
    end
  end

  def delete_project(instance) do
    with {:ok, _} <- configuration(instance),
         {:ok, %{"status" => "stopped"}} <- status(instance),
         {:ok, _} <- run(instance, ["down", "--volumes"]) do
      :ok
    else
      _ -> {:error, :compose_delete_failed}
    end
  end

  def delete_replay_preflight(instance, expected_volumes) do
    with {:ok, config} <- configuration(instance),
         {:ok, %{"status" => "stopped"}} <- status(instance),
         {:ok, ^expected_volumes} <- owned_volumes(instance, config),
         {:ok, existing} <- listed_volumes(),
         :ok <- validate_volume_labels(instance, Enum.filter(expected_volumes, &(&1 in existing))) do
      :ok
    else
      _ -> {:error, :replay_preflight_failed}
    end
  end

  def volumes_absent?(instance, volumes) do
    expected = Enum.map(@volumes, &(instance["project_name"] <> "_" <> &1))

    case listed_volumes() do
      {:ok, existing} ->
        Enum.sort(volumes) == Enum.sort(expected) and Enum.all?(volumes, &(&1 not in existing))

      _ ->
        false
    end
  end

  def storage_volume_absent?(instance) do
    case listed_volumes() do
      {:ok, names} -> (instance["project_name"] <> "_s3_data") not in names
      _ -> false
    end
  end

  defp listed_volumes do
    runner = Config.get(:runner, DelivestNode.Shell)

    case runner.cmd("docker", ["volume", "ls", "--format", "{{.Name}}"], []) do
      {output, 0} -> {:ok, String.split(output, "\n", trim: true)}
      _ -> {:error, :docker_unavailable}
    end
  end

  defp owned_volumes(instance, %{"volumes" => volumes}) when is_map(volumes) do
    names = Enum.map(@volumes, &(instance["project_name"] <> "_" <> &1))

    if Enum.sort(Map.keys(volumes)) == Enum.sort(@volumes) and
         Enum.all?(@volumes, fn key ->
           volumes[key]["name"] == instance["project_name"] <> "_" <> key and
             not Map.get(volumes[key], "external", false)
         end) do
      {:ok, names}
    else
      {:error, :invalid_volumes}
    end
  end

  defp owned_volumes(_, _), do: {:error, :invalid_volumes}

  defp validate_volume_labels(instance, volumes) do
    runner = Config.get(:runner, DelivestNode.Shell)

    Enum.map(volumes, fn name ->
      {String.replace_prefix(name, instance["project_name"] <> "_", ""), name}
    end)
    |> Enum.reduce_while(:ok, fn {key, name}, _ ->
      case runner.cmd("docker", ["volume", "inspect", name], []) do
        {output, 0} ->
          case Jason.decode(String.trim(output)) do
            {:ok, [%{"Labels" => labels}]} when is_map(labels) ->
              if labels["com.docker.compose.project"] == instance["project_name"] and
                   labels["com.docker.compose.volume"] == key,
                 do: {:cont, :ok},
                 else: {:halt, {:error, :invalid_volume_owner}}

            _ ->
              {:halt, {:error, :invalid_volume_owner}}
          end

        _ ->
          {:halt, {:error, :volume_missing}}
      end
    end)
  end

  def recent_log_line_count(instance) do
    case run(instance, ["logs", "--tail", "50", "--no-color", "server", "gateway"]) do
      {:ok, output} -> min(length(String.split(output, "\n", trim: true)), 100)
      _ -> nil
    end
  end

  def configuration(instance, opts \\ []) do
    with {:ok, output} <- run(instance, ["config", "--format", "json"], opts),
         {:ok, %{"services" => services} = config} <- Jason.decode(json_body(output)),
         true <- Enum.sort(Map.keys(services)) == Enum.sort(@services),
         true <- gateway_port(services["gateway"]) == instance["gateway_port"],
         true <-
           Enum.all?(@services -- ["gateway"], fn name -> no_public_port?(services[name]) end) do
      {:ok, config}
    else
      _ ->
        {:error,
         %{"reason" => "Compose services or host ports do not match the registered project"}}
    end
  end

  defp gateway_port(%{"ports" => [%{"published" => port, "host_ip" => host}]} = service)
       when host in ["127.0.0.1", "::1"] do
    if Map.get(service, "ports") |> length() == 1, do: parse_port(port)
  end

  defp gateway_port(_), do: nil

  defp parse_port(port) when is_integer(port), do: port

  defp parse_port(port) when is_binary(port) do
    case Integer.parse(port) do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp no_public_port?(service), do: Map.get(service, "ports", []) == []

  defp run(instance, args, extra_opts \\ []) do
    base = [
      "compose",
      "-p",
      instance["project_name"],
      "--project-directory",
      instance["project_dir"]
    ]

    env = if instance["env_file"], do: ["--env-file", instance["env_file"]], else: []
    files = Enum.flat_map(instance["compose_files"], &["-f", &1])
    runner = Config.get(:runner, DelivestNode.Shell)

    options = [
      cd: instance["project_dir"],
      env: [
        {"COMPOSE_PROJECT_NAME", instance["project_name"]},
        {"GATEWAY_PORT", to_string(instance["gateway_port"])}
      ]
    ]

    case runner.cmd("docker", base ++ env ++ files ++ args, options ++ extra_opts) do
      {output, 0} -> {:ok, output}
      {_output, _status} -> {:error, %{"reason" => "Docker Compose command failed"}}
    end
  end

  defp json_body(output) do
    output
    |> String.split("\n")
    |> Enum.drop_while(&(not String.starts_with?(String.trim_leading(&1), "{")))
    |> Enum.join("\n")
  end

  defp decode_ps(output) do
    body = String.trim(output)

    cond do
      body == "" ->
        {:ok, []}

      String.starts_with?(body, "[") ->
        Jason.decode(body)

      true ->
        body
        |> String.split("\n", trim: true)
        |> Enum.reduce_while({:ok, []}, fn line, {:ok, items} ->
          case Jason.decode(line) do
            {:ok, item} when is_map(item) -> {:cont, {:ok, [item | items]}}
            _ -> {:halt, {:error, %{"reason" => "invalid Compose status"}}}
          end
        end)
        |> case do
          {:ok, items} -> {:ok, Enum.reverse(items)}
          error -> error
        end
    end
  end
end
