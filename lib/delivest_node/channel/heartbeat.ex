defmodule DelivestNode.Channel.Heartbeat do
  @moduledoc false

  import Slipstream, only: [push: 4]

  alias DelivestNode.{
    Compose,
    Config,
    Infrastructure,
    Metrics,
    Protection,
    Registry,
    RestartGuard
  }

  alias DelivestNode.Channel.MobileRegistry

  use GenServer

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def subscribe(socket) do
    GenServer.cast(__MODULE__, {:subscribe, self()})
    socket
  end

  def publish(payload, socket) do
    if socket.assigns.connected do
      push(socket, socket.assigns.topic, "heartbeat", MobileRegistry.add_summary(payload, socket))
    end

    {:noreply, socket}
  end

  @impl true
  def init(_) do
    if Config.get(:heartbeat_auto_sample, true), do: send(self(), :sample)
    {:ok, %{cpu: nil, subscriber: Process.whereis(DelivestNode.Channel), last: %{}, timer: nil}}
  end

  @impl true
  def handle_cast({:subscribe, pid}, state) do
    if state.timer && Process.cancel_timer(state.timer), do: send(self(), :sample)
    {:noreply, %{state | subscriber: pid}}
  end

  @impl true
  def handle_info(:sample, state) do
    started = now()
    {payload, cpu, last} = collect(Registry.list(), state.cpu, state.last)
    if state.subscriber, do: send(state.subscriber, {:sample, payload})
    delay = max(1000, Config.get(:heartbeat_ms, 30_000) - (now() - started))
    timer = Process.send_after(self(), :sample, delay)
    {:noreply, %{state | cpu: cpu, last: last, timer: timer}}
  end

  @impl true
  def handle_call(:progress, _, state), do: {:reply, :ok, state}

  defp now, do: System.monotonic_time(:millisecond)

  def collect(instances, previous_cpu, last, timeout \\ 4000) do
    deadline = now() + 18000
    shared = Config.get(:shared_docker, true)

    force =
      shared and Code.ensure_loaded?(DelivestNode.DockerEvents) and
        DelivestNode.DockerEvents.reconcile?()

    if force, do: Enum.each(instances, &Compose.invalidate_config/1)
    since = System.monotonic_time()

    snapshot =
      if shared, do: DelivestNode.DockerSnapshot.collect(instances), else: {:error, :disabled}

    jobs = [:metrics, :infrastructure, :protection | instances]

    results =
      Task.Supervisor.async_stream_nolink(
        DelivestNode.TaskSupervisor,
        jobs,
        fn job ->
          if now() < deadline do
            case job do
              :metrics -> Metrics.collect(previous_cpu)
              :infrastructure -> Infrastructure.collect()
              :protection -> Protection.status()
              instance -> sample(instance, snapshot, since, force)
            end
          end
        end,
        max_concurrency: 6,
        timeout: timeout,
        on_timeout: :kill_task
      )
      |> Enum.map(fn
        {:ok, value} -> value
        _ -> nil
      end)

    [metrics, infrastructure, protection | samples] = results
    {metrics, cpu} = metrics || {%{"reason" => "metrics_timeout"}, previous_cpu}

    {rows, updated} =
      Enum.zip(instances, samples)
      |> Enum.map_reduce(%{}, fn {instance, sample}, acc ->
        key = {instance["instance_id"], instance["placement_revision"]}

        {status, guard, reason, version, transfer, at} =
          sample || {"unknown", unknown(), "deadline", nil, nil, nil}

        checked = if reason == nil, do: at, else: last[key]

        row =
          Map.merge(Map.take(instance, ~w(instance_id placement_revision)), %{
            "status" => status,
            "release_version" => version,
            "transfer_ready" => transfer,
            "restart_guard" => guard,
            "observation" => %{
              "age_ms" => checked && now() - checked,
              "reason" => reason,
              "docker" => status,
              "readiness" => "unknown",
              "external" => "unknown"
            }
          })

        {row, Map.put(acc, key, checked)}
      end)

    payload = %{
      "sample_id" => Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
      "version" => Config.version(),
      "sampled_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "metrics" =>
        Map.put(
          metrics
          |> Map.put("external_calls", DelivestNode.Shell.Stats.snapshot_and_reset())
          |> Map.put("protection", protection || Protection.unavailable()),
          "observations",
          Enum.map(rows, &Map.take(&1, ~w(instance_id placement_revision observation)))
        ),
      "infrastructure" => infrastructure || %{"ready" => false, "reason" => "deadline"},
      "instances" => Enum.map(rows, &Map.delete(&1, "observation"))
    }

    {payload, cpu, updated}
  end

  defp unknown, do: [%{"service" => "node", "state" => "unknown"}]

  defp sample(instance, snapshot, since, force) do
    RestartGuard.with_lock(instance["instance_id"], fn ->
      case Registry.get(instance["instance_id"]) do
        {:ok, ^instance} ->
          project_snapshot =
            case snapshot do
              {:ok, value} ->
                if DelivestNode.DockerEvents.changed?(instance["project_name"], since),
                  do: fresh_project_snapshot(instance),
                  else:
                    if(
                      MapSet.member?(
                        Map.get(value, :failed_projects, MapSet.new()),
                        instance["project_name"]
                      ),
                      do: fresh_project_snapshot(instance),
                      else: value
                    )

              _ ->
                if Config.get(:shared_docker, true),
                  do: fresh_project_snapshot(instance),
                  else: nil
            end

          {status, guard, reason} = observe(instance, project_snapshot, force)

          {status, guard, reason, installed_version(instance), transfer_ready(instance, status),
           now()}

        _ ->
          {"unknown", unknown(), "placement_changed", nil, nil, nil}
      end
    end)
  end

  defp fresh_project_snapshot(instance) do
    case DelivestNode.DockerSnapshot.collect([instance]) do
      {:ok, snapshot} -> snapshot
      _ -> %{containers: [], failed_projects: MapSet.new([instance["project_name"]])}
    end
  end

  defp observe(instance, snapshot, _force) do
    guard = RestartGuard.observe(instance, System.system_time(:second), snapshot)

    opts =
      if snapshot,
        do: [timeout_seconds: 2, snapshot: snapshot, cache_config: true],
        else: [timeout_seconds: 2]

    case Compose.status(instance, opts) do
      {:ok, result} -> {result["status"], guard, if(guard == unknown(), do: "guard_unavailable")}
      _ -> {"unknown", guard, "compose_unavailable"}
    end
  end

  defp installed_version(instance) do
    path = Path.join(instance["project_dir"], "release/release-manifest.json")

    case DelivestNode.Store.read(path, nil) do
      {:ok, %{"version" => version}} when is_binary(version) -> version
      _ -> nil
    end
  end

  defp transfer_ready(instance, "running") do
    path = Path.join(instance["project_dir"], "transfer.json")

    case DelivestNode.Store.read(path, nil) do
      {:ok, %{"ready" => true, "operation_id" => id}}
      when is_binary(id) and byte_size(id) == 36 ->
        id

      _ ->
        nil
    end
  end

  defp transfer_ready(_instance, _status), do: nil
end
