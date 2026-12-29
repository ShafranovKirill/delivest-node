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

  def init(socket), do: assign(socket, busy: nil, pending: [])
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

  def handle_info(_message, socket), do: {:noreply, socket}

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
