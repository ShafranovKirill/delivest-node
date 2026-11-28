defmodule DelivestNode.Compose do
  alias DelivestNode.Config

  @services ~w(gateway server client postgres s3)

  def status(instance) do
    with {:ok, _config} <- configuration(instance),
         {:ok, output} <- run(instance, ["ps", "--all", "--format", "json"]),
         {:ok, containers} <- decode_ps(output) do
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

  def up(instance) do
    with {:ok, _} <- configuration(instance),
         {:ok, _} <-
           run(instance, ["up", "--detach", "--no-build", "--pull", "always" | @services]),
         {:ok, %{"status" => "running"}} <- status(instance) do
      {:ok, %{"status" => "running"}}
    else
      _ -> {:error, %{"reason" => "Compose project did not become healthy"}}
    end
  end

  def rpc(instance, expression) when is_binary(expression) do
    run(instance, ["exec", "-T", "server", "bin/delivest", "rpc", expression])
  end

  def config(instance), do: configuration(instance)

  def recent_log_line_count(instance) do
    case run(instance, ["logs", "--tail", "50", "--no-color", "server", "gateway"]) do
      {:ok, output} -> min(length(String.split(output, "\n", trim: true)), 100)
      _ -> nil
    end
  end

  def configuration(instance) do
    with {:ok, output} <- run(instance, ["config", "--format", "json"]),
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

  defp run(instance, args) do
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

    case runner.cmd("docker", base ++ env ++ files ++ args, options) do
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
