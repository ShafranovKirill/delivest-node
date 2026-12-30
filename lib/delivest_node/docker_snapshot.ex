defmodule DelivestNode.DockerSnapshot do
  @moduledoc "One Docker inventory and batch inspect for a heartbeat cycle. Never used to authorize mutations."
  alias DelivestNode.Config
  @services ~w(gateway server client postgres s3)

  def collect(instances) do
    projects = MapSet.new(Enum.map(instances, & &1["project_name"]))

    with {text, 0} <-
           run([
             "ps",
             "--all",
             "--no-trunc",
             "--filter",
             "label=com.docker.compose.project",
             "--format",
             "{{.ID}}\t{{.Label \"com.docker.compose.project\"}}"
           ]),
         {:ok, pairs} <- parse_ps(text, projects),
         ids <- Enum.map(pairs, &elem(&1, 0)),
         {:ok, inspected, failed} <- inspect_projects(pairs, ids) do
      {:ok,
       %{ids: ids, containers: inspected, failed_projects: failed, at: System.monotonic_time()}}
    else
      _ -> {:error, :docker_unavailable}
    end
  end

  defp inspect_projects(pairs, ids) do
    expected = Map.new(pairs)
    {output, _status} = inspect_output(ids)

    rows =
      output
      |> String.split("\n", trim: true)
      |> Enum.flat_map(fn line ->
        case parse_line(line) do
          {:ok, row} -> [row]
          _ -> []
        end
      end)

    counts = Enum.frequencies_by(rows, & &1["Id"])

    valid =
      Enum.filter(rows, fn row ->
        id = row["Id"]

        Map.get(expected, id) == get_in(row, ["Config", "Labels", "com.docker.compose.project"]) and
          counts[id] == 1
      end)

    valid_ids = MapSet.new(Enum.map(valid, & &1["Id"]))

    failed =
      Enum.reduce(pairs, MapSet.new(), fn {id, project}, acc ->
        if MapSet.member?(valid_ids, id), do: acc, else: MapSet.put(acc, project)
      end)

    {:ok,
     Enum.reject(valid, fn row ->
       MapSet.member?(failed, get_in(row, ["Config", "Labels", "com.docker.compose.project"]))
     end), failed}
  end

  defp parse_ps(text, projects) do
    text
    |> String.split("\n", trim: true)
    |> Enum.reduce_while({:ok, []}, fn line, {:ok, ids} ->
      case String.split(line, "\t") do
        [id, project] when byte_size(id) == 64 ->
          if MapSet.member?(projects, project),
            do: {:cont, {:ok, [{id, project} | ids]}},
            else: {:cont, {:ok, ids}}

        _ ->
          {:halt, {:error, :invalid_ps}}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, Enum.reverse(ids)}
      error -> error
    end
  end

  def project(snapshot, %{"project_name" => project} = instance) do
    with {:ok, rows} <- project(snapshot, project),
         true <- Enum.all?(rows, &safe_network_and_ports?(&1, project, instance)) do
      {:ok, rows}
    else
      _ -> {:error, :invalid_snapshot}
    end
  end

  def project(%{containers: containers} = snapshot, project) when is_binary(project) do
    selected =
      Enum.filter(
        containers,
        &(get_in(&1, ["Config", "Labels", "com.docker.compose.project"]) == project)
      )

    services = Enum.map(selected, &get_in(&1, ["Config", "Labels", "com.docker.compose.service"]))
    exact = Enum.map(selected, & &1["Id"])

    if not MapSet.member?(Map.get(snapshot, :failed_projects, MapSet.new()), project) and
         Enum.all?(services, &(&1 in @services)) and
         length(services) == length(Enum.uniq(services)) and
         length(exact) == length(Enum.uniq(exact)) and Enum.all?(selected, &valid?/1) do
      {:ok,
       Enum.map(
         selected,
         &%{
           "id" => &1["Id"],
           "service" => get_in(&1, ["Config", "Labels", "com.docker.compose.service"]),
           "restarts" => &1["RestartCount"],
           "policy" => get_in(&1, ["HostConfig", "RestartPolicy", "Name"]),
           "state" => get_in(&1, ["State", "Status"]),
           "network" => get_in(&1, ["HostConfig", "NetworkMode"]),
           "bindings" => get_in(&1, ["HostConfig", "PortBindings"])
         }
       )}
    else
      {:error, :invalid_snapshot}
    end
  end

  defp safe_network_and_ports?(row, project, instance) do
    network = row["network"]
    bindings = row["bindings"] || %{}
    network_ok = is_binary(network) and String.starts_with?(network, project <> "_")

    ports_ok =
      if row["service"] == "gateway" do
        Enum.all?(bindings, fn {_port, hosts} ->
          is_list(hosts) and length(hosts) == 1 and
            Enum.all?(hosts, fn host ->
              host["HostIp"] in ["127.0.0.1", "::1"] and
                to_string(host["HostPort"]) == to_string(instance["gateway_port"])
            end)
        end) and map_size(bindings) == 1
      else
        bindings == %{}
      end

    network_ok and ports_ok
  end

  @format ~s({{json .Id}}\t{{json .RestartCount}}\t{{json .Config.Labels}}\t{{json .HostConfig.RestartPolicy.Name}}\t{{json .State.Status}}\t{{json .HostConfig.NetworkMode}}\t{{json .HostConfig.PortBindings}})
  defp inspect_output([]), do: {"", 0}
  defp inspect_output(ids), do: run(["inspect", "--type", "container", "--format", @format | ids])

  defp parse_line(line) do
    with [id, count, labels, policy, state, network, bindings] <- String.split(line, "\t"),
         {:ok, id} <- Jason.decode(id),
         {:ok, count} <- Jason.decode(count),
         {:ok, labels} <- Jason.decode(labels),
         {:ok, policy} <- Jason.decode(policy),
         {:ok, state} <- Jason.decode(state),
         {:ok, network} <- Jason.decode(network),
         {:ok, bindings} <- Jason.decode(bindings) do
      row = %{
        "Id" => id,
        "RestartCount" => count,
        "Config" => %{"Labels" => labels},
        "HostConfig" => %{
          "RestartPolicy" => %{"Name" => policy},
          "NetworkMode" => network,
          "PortBindings" => bindings
        },
        "State" => %{"Status" => state}
      }

      if valid?(row), do: {:ok, row}, else: {:error, :invalid_inspect}
    else
      _ -> {:error, :invalid_inspect}
    end
  end

  defp valid?(%{
         "Id" => id,
         "RestartCount" => count,
         "Config" => %{"Labels" => labels},
         "HostConfig" => %{"RestartPolicy" => %{"Name" => policy}},
         "State" => %{"Status" => state}
       }) do
    is_binary(id) and byte_size(id) > 0 and is_integer(count) and count >= 0 and
      is_map(labels) and is_binary(labels["com.docker.compose.project"]) and
      labels["com.docker.compose.service"] in @services and
      policy in ~w(always no on-failure unless-stopped) and
      state in ~w(running exited created paused restarting dead)
  end

  defp valid?(_), do: false

  defp run(args),
    do: Config.get(:runner, DelivestNode.Shell).cmd("docker", args, timeout_seconds: 3)
end
