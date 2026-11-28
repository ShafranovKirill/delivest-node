defmodule DelivestNode.RestartGuard do
  @moduledoc "Persistently limits automatic restarts of exact managed Compose containers."

  alias DelivestNode.{Config, Store}

  @services ~w(gateway server client postgres s3)
  @window_seconds 300
  @limit 3

  def observe(instance) do
    if managed?(instance) do
      lock(instance, fn -> inspect_and_update(instance) end)
    else
      []
    end
  end

  def current(instance) do
    if managed?(instance) do
      case Store.read(path(instance), %{}) do
        {:ok, state} when is_map(state) ->
          state
          |> Enum.filter(fn {_service, entry} -> entry["tripped"] == true end)
          |> Enum.map(fn {service, entry} ->
            %{"service" => service, "state" => "tripped", "restarts" => entry["window_restarts"]}
          end)

        _ ->
          [%{"service" => "node", "state" => "unknown"}]
      end
    else
      []
    end
  end

  def start(instance) do
    if managed?(instance) do
      lock(instance, fn ->
        with {:ok, containers} <- containers(instance),
             {:ok, state} <- Store.read(path(instance), %{}),
             :ok <- reset_policies(containers) do
          case DelivestNode.Compose.run_action(instance, "start") do
            {:ok, result} ->
              case Store.write(path(instance), %{}) do
                :ok ->
                  {:ok, result}

                _ ->
                  _ = apply_trips(containers, state)
                  {:error, %{"reason" => "restart guard could not be reset"}}
              end

            error ->
              _ = apply_trips(containers, state)
              error
          end
        else
          _ -> {:error, %{"reason" => "restart guard could not be reset"}}
        end
      end)
    else
      DelivestNode.Compose.run_action(instance, "start")
    end
  end

  def stop(instance) do
    if managed?(instance) do
      lock(instance, fn ->
        with {:ok, current} <- containers(instance),
             true <- complete_project?(current),
             :ok <- disable_restarts(current),
             {:ok, result} <- DelivestNode.Compose.run_action(instance, "stop"),
             true <- fenced_stopped?(instance) do
          {:ok, result}
        else
          _ -> {:error, %{"reason" => "managed stop fence or project state needs reconciliation"}}
        end
      end)
    else
      DelivestNode.Compose.run_action(instance, "stop")
    end
  end

  def fenced_stopped?(instance) do
    with {:ok, current} <- containers(instance),
         true <- complete_project?(current),
         true <- Enum.all?(current, &(&1["policy"] == "no")),
         {:ok, %{"status" => "stopped"}} <- DelivestNode.Compose.status(instance) do
      true
    else
      _ -> false
    end
  end

  defp inspect_and_update(instance) do
    with {:ok, containers} <- containers(instance),
         {:ok, state} <- Store.read(path(instance), %{}),
         true <- is_map(state),
         {:ok, next, observations} <- update_state(containers, state),
         :ok <- Store.write(path(instance), next),
         :ok <- apply_trips(containers, next) do
      observations
    else
      _ -> [%{"service" => "node", "state" => "unknown"}]
    end
  end

  defp update_state(containers, state) do
    now = System.system_time(:second)

    {next, observations} =
      Enum.reduce(containers, {state, []}, fn container, {entries, items} ->
        service = container["service"]
        previous = Map.get(state, service, %{})
        count = container["restarts"]
        same_id? = previous["container_id"] == container["id"]
        delta = if same_id?, do: max(count - (previous["last_count"] || 0), 0), else: 0
        window_started = previous["window_started"] || now
        expired? = now - window_started >= @window_seconds

        restarts =
          if same_id? and not expired?,
            do: (previous["window_restarts"] || 0) + delta,
            else: delta

        tripped? = previous["tripped"] == true or restarts >= @limit

        entry = %{
          "container_id" => container["id"],
          "last_count" => count,
          "window_started" => if(expired?, do: now, else: window_started),
          "window_restarts" => restarts,
          "tripped" => tripped?
        }

        observation =
          if tripped?,
            do: [%{"service" => service, "state" => "tripped", "restarts" => restarts} | items],
            else: items

        {Map.put(entries, service, entry), observation}
      end)

    missing =
      next
      |> Enum.filter(fn {service, entry} ->
        entry["tripped"] == true and not Enum.any?(containers, &(&1["service"] == service))
      end)
      |> Enum.map(fn {service, entry} ->
        %{"service" => service, "state" => "tripped", "restarts" => entry["window_restarts"]}
      end)

    {:ok, next, Enum.reverse(observations) ++ missing}
  end

  defp apply_trips(containers, state) do
    Enum.reduce_while(containers, :ok, fn container, _ ->
      if state[container["service"]]["tripped"] and container["policy"] != "no" do
        case run("docker", ["update", "--restart", "no", container["id"]]) do
          {_, 0} -> {:cont, :ok}
          _ -> {:halt, {:error, :restart_policy_update_failed}}
        end
      else
        {:cont, :ok}
      end
    end)
  end

  defp reset_policies(containers) do
    Enum.reduce_while(containers, :ok, fn container, _ ->
      if container["policy"] == "always" do
        {:cont, :ok}
      else
        case run("docker", ["update", "--restart", "always", container["id"]]) do
          {_, 0} -> {:cont, :ok}
          _ -> {:halt, {:error, :restart_policy_update_failed}}
        end
      end
    end)
  end

  defp disable_restarts(containers) do
    Enum.reduce_while(containers, :ok, fn container, _ ->
      if container["policy"] == "no" do
        {:cont, :ok}
      else
        case run("docker", ["update", "--restart", "no", container["id"]]) do
          {_, 0} -> {:cont, :ok}
          _ -> {:halt, {:error, :restart_policy_update_failed}}
        end
      end
    end)
  end

  defp complete_project?(containers),
    do: Enum.sort(Enum.map(containers, & &1["service"])) == Enum.sort(@services)

  defp containers(instance) do
    project = instance["project_name"]

    case run("docker", [
           "ps",
           "--all",
           "--quiet",
           "--filter",
           "label=com.docker.compose.project=#{project}"
         ]) do
      {output, 0} ->
        ids = String.split(output, "\n", trim: true)

        Enum.reduce_while(ids, {:ok, []}, fn id, {:ok, items} ->
          case inspect_container(id, project) do
            {:ok, container} -> {:cont, {:ok, [container | items]}}
            _ -> {:halt, {:error, :container_identity_invalid}}
          end
        end)
        |> case do
          {:ok, items} ->
            services = Enum.map(items, & &1["service"])

            if length(services) == length(Enum.uniq(services)),
              do: {:ok, items},
              else: {:error, :duplicate_service}

          error ->
            error
        end

      _ ->
        {:error, :docker_unavailable}
    end
  end

  defp inspect_container(id, project) do
    case run("docker", ["inspect", id]) do
      {output, 0} ->
        with {:ok,
              [
                %{
                  "Id" => exact_id,
                  "RestartCount" => count,
                  "Config" => %{"Labels" => labels},
                  "HostConfig" => %{"RestartPolicy" => %{"Name" => policy}}
                }
              ]} <-
               Jason.decode(output),
             true <- is_binary(exact_id) and String.starts_with?(exact_id, id),
             true <- is_integer(count) and count >= 0,
             true <- policy in ["always", "no", "on-failure", "unless-stopped"],
             ^project <- labels["com.docker.compose.project"],
             service when service in @services <- labels["com.docker.compose.service"] do
          {:ok,
           %{"id" => exact_id, "service" => service, "restarts" => count, "policy" => policy}}
        else
          _ -> {:error, :invalid_container}
        end

      _ ->
        {:error, :docker_unavailable}
    end
  end

  defp run(command, args), do: Config.get(:runner, DelivestNode.Shell).cmd(command, args, [])

  def managed?(instance),
    do: File.regular?(Path.join(instance["project_dir"], "reservation.json"))

  defp path(instance), do: Path.join(instance["project_dir"], "restart_guard.json")

  defp lock(instance, fun) do
    case :global.trans({__MODULE__, instance["instance_id"]}, fun) do
      :aborted -> [%{"service" => "node", "state" => "unknown"}]
      result -> result
    end
  end
end
