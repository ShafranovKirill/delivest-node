defmodule DelivestNode.Channel.Heartbeat do
  @moduledoc false

  import Slipstream, only: [push: 4]
  import Slipstream.Socket, only: [assign: 2]

  alias DelivestNode.{Compose, Config, Infrastructure, Metrics, Registry, RestartGuard}
  alias DelivestNode.Channel.MobileRegistry

  def init(socket),
    do: assign(socket, heartbeat_task: nil, heartbeat_timer: nil, previous_cpu: nil)

  def handle_info({:heartbeat, token}, %{assigns: %{heartbeat_timer: {_timer, token}}} = socket) do
    if socket.assigns.heartbeat_task do
      {:noreply, socket}
    else
      previous = socket.assigns.previous_cpu
      guard_enabled? = socket.assigns.busy == nil

      task =
        Task.Supervisor.async_nolink(DelivestNode.TaskSupervisor, fn ->
          collect_heartbeat(previous, guard_enabled?)
        end)

      {:noreply, assign(socket, heartbeat_task: task, heartbeat_timer: nil)}
    end
  end

  def handle_info({:heartbeat, _stale}, socket), do: {:noreply, socket}

  def handle_info({ref, {payload, cpu}}, %{assigns: %{heartbeat_task: %{ref: ref}}} = socket) do
    Process.demonitor(ref, [:flush])

    payload = MobileRegistry.add_summary(payload, socket)
    push(socket, socket.assigns.topic, "heartbeat", payload)
    {:noreply, socket |> assign(heartbeat_task: nil, previous_cpu: cpu) |> schedule_heartbeat()}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{assigns: %{heartbeat_task: %{ref: ref}}} = socket
      ) do
    {:noreply, socket |> assign(heartbeat_task: nil) |> schedule_heartbeat()}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp collect_heartbeat(previous_cpu, guard_enabled?) do
    {metrics, current_cpu} = Metrics.collect(previous_cpu)

    instances =
      Registry.list()
      |> Enum.map(fn instance ->
        observed =
          case Compose.status(instance) do
            {:ok, result} -> result["status"]
            _ -> "unknown"
          end

        %{
          "instance_id" => instance["instance_id"],
          "placement_revision" => instance["placement_revision"],
          "status" => observed,
          "release_version" => installed_version(instance),
          "transfer_ready" => transfer_ready(instance, observed),
          "restart_guard" =>
            if(guard_enabled?,
              do: RestartGuard.observe(instance),
              else: RestartGuard.current(instance)
            )
        }
      end)

    payload = %{
      "sample_id" => Base.encode16(:crypto.strong_rand_bytes(16), case: :lower),
      "version" => Config.version(),
      "sampled_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
      "metrics" => metrics,
      "infrastructure" => Infrastructure.collect(),
      "instances" => instances
    }

    {payload, current_cpu}
  end

  def schedule_heartbeat(socket, delay \\ nil) do
    if socket.assigns.heartbeat_timer,
      do: Process.cancel_timer(elem(socket.assigns.heartbeat_timer, 0))

    delay = if is_nil(delay), do: Config.get(:heartbeat_ms, 30_000), else: delay
    token = make_ref()
    timer = Process.send_after(self(), {:heartbeat, token}, delay)
    assign(socket, heartbeat_timer: {timer, token})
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
