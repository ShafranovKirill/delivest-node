defmodule DelivestNode.Channel.Commands do
  @moduledoc false

  import Slipstream, only: [push: 4]
  import Slipstream.Socket, only: [assign: 2]

  alias DelivestNode.{
    Backup,
    Compose,
    Deletion,
    Domains,
    Journal,
    Managed,
    Registry,
    RestartGuard,
    Update
  }

  def init(socket), do: assign(socket, running: %{}, pending: [])
  def disconnected(socket), do: assign(socket, pending: [])

  def push_pending_credentials(socket) do
    Enum.each(Registry.list(), &push_credentials(socket, &1))
    socket
  end

  def handle_message(topic, "bootstrap_credentials_ack", payload, socket)
      when topic == socket.assigns.topic and socket.assigns.connected do
    with {:ok, instance} <- Registry.get(payload["instance_id"]),
         true <- instance["placement_revision"] == payload["placement_revision"] do
      _ = Managed.ack_credentials(instance)
    end

    {:ok, socket}
  end

  def handle_message(topic, "command", payload, socket)
      when topic == socket.assigns.topic and socket.assigns.connected do
    id = payload["operation_id"]

    running = Map.values(socket.assigns.running)
    pending = socket.assigns.pending

    cond do
      Enum.any?(running, &(&1.payload == payload and &1.acked)) ->
        push(socket, topic, "command_ack", %{"operation_id" => id})
        {:ok, socket}

      Enum.any?(running, &(&1.payload["operation_id"] == id)) or
          Enum.any?(pending, &(&1.payload["operation_id"] == id)) ->
        {:ok, socket}

      length(pending) >= 16 ->
        {:ok, send_result(socket, id, "error", %{"reason" => "node overloaded"})}

      true ->
        job = %{payload: payload, queued: now(), acked: false}
        {:ok, dispatch(assign(socket, pending: pending ++ [job]))}
    end
  end

  @light ~w(status diagnostics start stop)
  defp heavy?(job), do: job.payload["action"] not in @light

  def available?(job, running) do
    not Enum.any?(running, &(&1.payload["instance_id"] == job.payload["instance_id"])) and
      if heavy?(job),
        do: not Enum.any?(running, &heavy?/1),
        else: Enum.count(running, &(not heavy?(&1))) < 3
  end

  defp dispatch(%{assigns: %{connected: false}} = socket), do: socket

  defp dispatch(socket) do
    %{pending: pending, running: running, node_id: node_id} = socket.assigns

    case Enum.find(pending, &available?(&1, Map.values(running))) do
      nil ->
        socket

      job ->
        channel = self()

        task =
          Task.Supervisor.async_nolink(DelivestNode.TaskSupervisor, fn ->
            fun = fn ->
              RestartGuard.with_lock(job.payload["instance_id"], fn ->
                execute(job, node_id, channel)
              end)
            end

            if heavy?(job), do: :global.trans({__MODULE__, self()}, fun, [node()]), else: fun.()
          end)

        dispatch(
          assign(socket,
            pending: List.delete(pending, job),
            running: Map.put(running, task.ref, job)
          )
        )
    end
  end

  def handle_info({:claimed, id, stage}, socket) do
    running =
      Map.new(socket.assigns.running, fn {ref, job} ->
        if job.payload["operation_id"] == id do
          if socket.assigns.connected do
            push(socket, socket.assigns.topic, "command_ack", %{"operation_id" => id})
            if stage, do: progress(socket, id, stage)
          end

          {ref, %{job | acked: true}}
        else
          {ref, job}
        end
      end)

    {:noreply, assign(socket, running: running)}
  end

  def handle_info({:domain_progress, id, stage}, socket) do
    if socket.assigns.connected, do: progress(socket, id, stage)
    {:noreply, socket}
  end

  def handle_info({ref, {status, output}}, socket) do
    Process.demonitor(ref, [:flush])
    {job, running} = Map.pop(socket.assigns.running, ref)

    if socket.assigns.connected do
      send_result(socket, job.payload["operation_id"], status, output)

      if job.payload["action"] == "instance_create" and status == "ok",
        do: push_credentials_for_result(socket, output)
    end

    {:noreply, dispatch(assign(socket, running: running))}
  end

  def handle_info({:DOWN, ref, :process, _, _}, socket) do
    handle_info(
      {ref, {"unknown", %{"reason" => "command interrupted; reconcile project"}}},
      socket
    )
  end

  defp progress(socket, id, stage) do
    push(socket, socket.assigns.topic, "command_progress", %{
      "operation_id" => id,
      "progress" => %{"stage" => stage}
    })
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp execute(%{payload: payload, queued: queued}, node_id, channel) do
    started = now()
    id = payload["operation_id"]

    try do
      case Journal.claim(payload, node_id) do
        {:new, path, instance} ->
          send(channel, {:claimed, id, "executing"})
          finish(path, payload["action"], perform(payload, instance, channel, id))

        {:complete, status, result} ->
          send(channel, {:claimed, id, nil})
          {status, result}

        {:unknown, reason} ->
          send(channel, {:claimed, id, nil})
          {"unknown", reason}

        {:error, reason} ->
          {"error", %{"reason" => reason}}
      end
    after
      require Logger
      Logger.info("Node command wait_ms=#{started - queued} execution_ms=#{now() - started}")
    end
  end

  defp perform(payload, instance, channel, id) do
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

  defp outcome({:error, %{"stage" => "preflight"} = result}, "instance_update"),
    do: {"error", result}

  defp outcome({:error, result}, "instance_update"), do: {"unknown", result}

  defp outcome({:error, result}, _action), do: {"error", result}
  defp outcome(_, _action), do: {"unknown", %{"reason" => "command result unavailable"}}

  @doc false
  def finish(path, action, result) do
    {status, output} = outcome(result, action)
    {persist_outcome(path, status, output), output}
  end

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
end
