defmodule DelivestNode.RestartGuard do
  @moduledoc "Persistently limits automatic restarts of exact managed Compose containers."

  alias DelivestNode.{Config, Store}

  @services ~w(gateway server client postgres s3)
  @window_seconds 300
  @limit 3

  def observe(instance) do
    observe(instance, System.system_time(:second))
  end

  def observe(instance, now, snapshot \\ nil) do
    if managed?(instance) do
      lock(instance, fn -> inspect_and_update(instance, now, snapshot) end)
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
            %{"service" => service, "state" => "tripped", "restarts" => trip_count(entry)}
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
             true <- is_map(state) do
          result =
            with :ok <- reset_policies(containers),
                 do: DelivestNode.Compose.run_action(instance, "start")

          case result do
            {:ok, result} ->
              case Store.write(path(instance), %{}) do
                :ok ->
                  {:ok, result}

                _ ->
                  _ = restore_policies(containers)
                  {:error, %{"reason" => "restart guard could not be reset"}}
              end

            error ->
              _ = restore_policies(containers)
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

  defp inspect_and_update(instance, now, snapshot) do
    with {:ok, containers} <- observed_containers(instance, snapshot),
         {:ok, state} <- Store.read(path(instance), %{}),
         true <- is_map(state),
         {:ok, next, observations} <-
           update_state(
             containers,
             state,
             instance["instance_id"],
             instance["placement_revision"],
             now
           ),
         :ok <- verify_before_trip(instance, containers, next, snapshot),
         :ok <- Store.write(path(instance), next),
         :ok <- apply_trips(instance, containers, next) do
      observations
    else
      _ -> [%{"service" => "node", "state" => "unknown"}]
    end
  end

  defp trip_count(entry), do: min(1000, max(@limit, entry["window_restarts"] || 0))

  defp update_state(containers, state, instance_id, revision, now) do
    {next, observations} =
      Enum.reduce(containers, {state, []}, fn container, {entries, items} ->
        service = container["service"]
        previous = Map.get(state, service, %{})
        count = container["restarts"]
        last = previous["checked_at"] || previous["window_started"] || now

        continuous =
          now >= last and now - last < @window_seconds and
            Map.get(previous, "instance_id", instance_id) == instance_id and
            Map.get(previous, "placement_revision", revision) == revision

        same = previous["container_id"] == container["id"]
        delta = if continuous and same, do: max(count - previous["last_count"], 0), else: 0

        # Docker supplies a cumulative counter, not event timestamps.
        history =
          previous["events"] ||
            List.duplicate(last, min(@limit, previous["window_restarts"] || 0))

        recent = if continuous, do: Enum.filter(history, &(&1 > now - @window_seconds)), else: []
        events = Enum.take(List.duplicate(now, min(delta, @limit)) ++ recent, @limit)
        tripped? = previous["tripped"] == true or length(events) >= @limit
        restarts = if tripped?, do: @limit, else: length(events)

        entry = %{
          "container_id" => container["id"],
          "instance_id" => instance_id,
          "placement_revision" => revision,
          "last_count" => count,
          "checked_at" => now,
          "events" => events,
          "window_started" => List.last(events) || now,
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
        %{"service" => service, "state" => "tripped", "restarts" => trip_count(entry)}
      end)

    {:ok, next, Enum.reverse(observations) ++ missing}
  end

  defp apply_trips(instance, containers, state) do
    needs_update =
      Enum.any?(containers, fn c -> state[c["service"]]["tripped"] and c["policy"] != "no" end)

    fresh = if needs_update, do: containers(instance), else: {:ok, containers}

    with {:ok, current} <- fresh,
         true <- same_identity?(current, containers) do
      apply_verified_trips(containers, state)
    else
      _ -> {:error, :container_changed}
    end
  end

  defp verify_before_trip(_instance, _containers, _state, nil), do: :ok

  defp verify_before_trip(instance, observed, state, _snapshot) do
    if Enum.any?(observed, fn c -> state[c["service"]]["tripped"] and c["policy"] != "no" end) do
      case containers(instance) do
        {:ok, current} ->
          if same_identity?(current, observed), do: :ok, else: {:error, :container_changed}

        _ ->
          {:error, :container_changed}
      end
    else
      :ok
    end
  end

  defp same_identity?(left, right) do
    canonical = fn rows ->
      rows |> Enum.map(&Map.take(&1, ~w(id service restarts policy))) |> Enum.sort_by(& &1["id"])
    end

    canonical.(left) == canonical.(right)
  end

  defp apply_verified_trips(containers, state) do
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

  defp restore_policies(containers) do
    Enum.each(containers, fn c ->
      if c["policy"] != "always", do: run("docker", ["update", "--restart", c["policy"], c["id"]])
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

  defp observed_containers(instance, nil), do: containers(instance)

  defp observed_containers(instance, snapshot) do
    case DelivestNode.DockerSnapshot.project(snapshot, instance) do
      {:ok, rows} -> {:ok, rows}
      error -> error
    end
  end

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

  defp run(command, args),
    do: Config.get(:runner, DelivestNode.Shell).cmd(command, args, timeout_seconds: 3)

  def managed?(instance),
    do: File.regular?(Path.join(instance["project_dir"], "reservation.json"))

  defp path(instance), do: Path.join(instance["project_dir"], "restart_guard.json")

  defp lock(instance, fun) do
    with_lock(instance["instance_id"], fn ->
      with_lock({:project_dir, Path.expand(instance["project_dir"])}, fun)
    end)
  end

  def with_lock(id, fun) do
    key = {__MODULE__, id}

    if Process.get(key) do
      fun.()
    else
      :global.trans(
        {key, self()},
        fn ->
          Process.put(key, true)

          try do
            fun.()
          after
            Process.delete(key)
          end
        end,
        [node()]
      )
    end
  end
end
