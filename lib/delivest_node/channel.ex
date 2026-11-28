defmodule DelivestNode.Channel do
  use Slipstream, restart: :permanent

  require Logger

  alias DelivestNode.{
    Compose,
    Backup,
    Deletion,
    Config,
    Domains,
    Infrastructure,
    Journal,
    Managed,
    Metrics,
    Registry,
    RestartGuard,
    Update
  }

  def start_link(identity), do: Slipstream.start_link(__MODULE__, identity, name: __MODULE__)

  def socket_uri(base) do
    uri = URI.parse(String.trim_trailing(base, "/"))

    if uri.scheme == "http" and uri.host not in ["localhost", "127.0.0.1", "::1"],
      do: raise(ArgumentError, "Bastion requires HTTPS outside loopback")

    scheme =
      case uri.scheme do
        "http" -> "ws"
        "https" -> "wss"
        other -> other
      end

    URI.to_string(%{uri | scheme: scheme, path: (uri.path || "") <> "/node/websocket"})
  end

  @impl Slipstream
  def init(%{"node_id" => id, "credential" => credential}) do
    socket =
      new_socket()
      |> assign(
        node_id: id,
        topic: "node:" <> id,
        busy: nil,
        pending: [],
        connected: false,
        heartbeat_task: nil,
        heartbeat_timer: nil,
        previous_cpu: nil
      )

    {:ok,
     connect!(socket,
       uri: socket_uri(Config.get(:bastion_url)),
       headers: [{"x-delivest-node-token", credential}],
       reconnect_after_msec: [1_000, 2_000, 5_000, 10_000, 30_000],
       rejoin_after_msec: [1_000, 5_000, 30_000]
     )}
  end

  @impl Slipstream
  def handle_connect(socket),
    do: {:ok, join(socket, socket.assigns.topic, %{"protocol_version" => 1})}

  @impl Slipstream
  def handle_join(_topic, _reply, socket) do
    socket = socket |> assign(connected: true) |> schedule_heartbeat(0)
    Enum.each(Registry.list(), &push_credentials(socket, &1))
    {:ok, socket}
  end

  @impl Slipstream
  def handle_message(topic, "bootstrap_credentials_ack", payload, socket)
      when topic == socket.assigns.topic and socket.assigns.connected do
    with {:ok, instance} <- Registry.get(payload["instance_id"]),
         true <- instance["placement_revision"] == payload["placement_revision"] do
      _ = Managed.ack_credentials(instance)
    end

    {:ok, socket}
  end

  @impl Slipstream
  def handle_message(topic, "command", payload, socket)
      when topic == socket.assigns.topic and socket.assigns.connected do
    id = payload["operation_id"]

    cond do
      socket.assigns.busy && socket.assigns.busy.id == id ->
        push(socket, topic, "command_ack", %{"operation_id" => id})
        {:ok, socket}

      socket.assigns.busy ->
        pending = socket.assigns.pending

        pending =
          if Enum.any?(pending, &(&1["operation_id"] == id)),
            do: pending,
            else: pending ++ [payload]

        {:ok, assign(socket, pending: pending)}

      true ->
        execute_command(payload, socket)
    end
  end

  def handle_message(_topic, _event, _payload, socket), do: {:ok, socket}

  defp execute_command(payload, socket) do
    id = payload["operation_id"]

    case Journal.claim(payload, socket.assigns.node_id) do
      {:new, path, instance} ->
        push(socket, socket.assigns.topic, "command_ack", %{"operation_id" => id})

        push(socket, socket.assigns.topic, "command_progress", %{
          "operation_id" => id,
          "progress" => %{"stage" => "executing"}
        })

        channel = self()

        task =
          Task.Supervisor.async_nolink(DelivestNode.TaskSupervisor, fn ->
            case payload["action"] do
              "instance_create" ->
                Managed.create(instance, payload["args"], fn stage ->
                  send(channel, {:domain_progress, id, stage})
                end)

              "instance_cleanup" ->
                Managed.cleanup(instance, fn stage ->
                  send(channel, {:domain_progress, id, stage})
                end)

              "backup" ->
                Backup.run(instance, payload["args"], id, fn stage ->
                  send(channel, {:domain_progress, id, stage})
                end)

              "backup_database" ->
                Backup.run_database(instance, payload["args"], id, fn stage ->
                  send(channel, {:domain_progress, id, stage})
                end)

              "instance_delete" ->
                Deletion.run(instance, id, fn stage ->
                  send(channel, {:domain_progress, id, stage})
                end)

              "instance_update" ->
                Update.run(instance, payload["args"], id, fn stage ->
                  send(channel, {:domain_progress, id, stage})
                end)

              "start" ->
                RestartGuard.start(instance)

              "stop" ->
                RestartGuard.stop(instance)

              "diagnostics" ->
                Backup.diagnostics(instance)

              action
              when action in [
                     "domain_prepare",
                     "domain_release",
                     "domain_activate",
                     "domain_rollback"
                   ] ->
                Domains.run_action(instance, action, payload["args"], fn stage ->
                  send(channel, {:domain_progress, id, stage})
                end)

              action ->
                Compose.run_action(instance, action)
            end
          end)

        {:ok, assign(socket, busy: %{id: id, action: payload["action"], path: path, task: task})}

      {:complete, status, result} ->
        push(socket, socket.assigns.topic, "command_ack", %{"operation_id" => id})

        if payload["action"] == "instance_create" and status == "ok",
          do: push_credentials_for_result(socket, result)

        {:ok, send_result(socket, id, status, result)}

      {:unknown, reason} ->
        push(socket, socket.assigns.topic, "command_ack", %{"operation_id" => id})
        {:ok, send_result(socket, id, "unknown", reason)}

      {:error, reason} ->
        {:ok, send_result(socket, id, "error", %{"reason" => reason})}
    end
  end

  @impl Slipstream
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

  def handle_info({:domain_progress, id, stage}, %{assigns: %{busy: %{id: id}}} = socket) do
    push(socket, socket.assigns.topic, "command_progress", %{
      "operation_id" => id,
      "progress" => %{"stage" => stage}
    })

    {:noreply, socket}
  end

  def handle_info(:next_command, %{assigns: %{busy: busy}} = socket) when not is_nil(busy),
    do: {:noreply, socket}

  def handle_info(:next_command, %{assigns: %{connected: false}} = socket),
    do: {:noreply, socket}

  def handle_info(:next_command, socket) do
    case socket.assigns.pending do
      [payload | rest] ->
        {:ok, updated} = execute_command(payload, assign(socket, pending: rest))

        if is_nil(updated.assigns.busy) and updated.assigns.pending != [],
          do: send(self(), :next_command)

        {:noreply, updated}

      [] ->
        {:noreply, socket}
    end
  end

  def handle_info({ref, result}, %{assigns: %{busy: %{task: %{ref: ref}} = busy}} = socket) do
    Process.demonitor(ref, [:flush])
    {status, output} = outcome(result, busy.action)
    status = persist_outcome(busy.path, status, output)
    send(self(), :next_command)
    socket = socket |> send_result(busy.id, status, output) |> assign(busy: nil)

    if busy.action == "instance_create" and status == "ok",
      do: push_credentials_for_result(socket, output)

    {:noreply, socket}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, _reason},
        %{assigns: %{busy: %{task: %{ref: ref}} = busy}} = socket
      ) do
    output = %{"reason" => "command interrupted; project state requires reconciliation"}
    _ = Journal.finish(busy.path, "unknown", output)
    send(self(), :next_command)
    {:noreply, socket |> send_result(busy.id, "unknown", output) |> assign(busy: nil)}
  end

  def handle_info({ref, {payload, cpu}}, %{assigns: %{heartbeat_task: %{ref: ref}}} = socket) do
    Process.demonitor(ref, [:flush])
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

  @impl Slipstream
  def handle_disconnect(_reason, socket),
    do: reconnect(assign(socket, connected: false, pending: []))

  @impl Slipstream
  def handle_topic_close(topic, _reason, socket),
    do: rejoin(assign(socket, connected: false, pending: []), topic, %{"protocol_version" => 1})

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

  defp outcome({:ok, result}, _action), do: {"ok", result}

  defp outcome({:error, %{"reason" => reason}}, action)
       when action in ["domain_prepare", "domain_release", "domain_activate", "domain_rollback"] and
              is_binary(reason) do
    if String.contains?(reason, "rollback failed"),
      do: {"unknown", %{"reason" => "route rollback failed; inspect the host"}},
      else: {"error", %{"reason" => reason}}
  end

  defp outcome({:error, _result}, action) when action in ["start", "stop"],
    do:
      {"unknown",
       %{"reason" => "Docker action may have changed the project; awaiting reconciliation"}}

  defp outcome({:error, result}, "instance_update"), do: {"unknown", result}

  defp outcome({:error, result}, _action), do: {"error", result}
  defp outcome(_, _action), do: {"unknown", %{"reason" => "command result unavailable"}}

  defp persist_outcome(path, status, output) do
    case Journal.finish(path, status, output) do
      :ok -> status
      _ -> "unknown"
    end
  end

  defp send_result(socket, id, status, result) do
    push(socket, socket.assigns.topic, "command_result", %{
      "operation_id" => id,
      "status" => status,
      "result" => result
    })

    socket
  end

  defp push_credentials_for_result(socket, %{"instance_id" => id}) do
    case Registry.get(id) do
      {:ok, instance} -> push_credentials(socket, instance)
      _ -> :ok
    end
  end

  defp push_credentials_for_result(_, _), do: :ok

  defp push_credentials(socket, instance) do
    case Managed.credentials(instance) do
      {:ok, payload} -> push(socket, socket.assigns.topic, "bootstrap_credentials", payload)
      _ -> :ok
    end
  end

  defp schedule_heartbeat(socket, delay \\ nil) do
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
