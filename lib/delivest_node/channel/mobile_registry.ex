defmodule DelivestNode.Channel.MobileRegistry do
  @moduledoc false

  import Slipstream, only: [push: 4]
  import Slipstream.Socket, only: [assign: 2]

  alias DelivestNode.{Compose, Registry}

  def init(socket) do
    assign(socket,
      mobile_registry?: false,
      mobile_registry_timer: nil,
      mobile_registry_tasks: %{},
      mobile_registry_pending: %{},
      mobile_registry_cache: %{},
      mobile_registry_generations: %{},
      mobile_registry_errors: MapSet.new()
    )
  end

  def joined(socket, reply) do
    mobile? = "mobile_registry_v1" in Map.get(reply, "capabilities", [])
    generations = if mobile?, do: Map.get(reply, "mobile_registry_generations", %{}), else: %{}
    socket = assign(socket, mobile_registry?: mobile?, mobile_registry_generations: generations)
    if mobile?, do: schedule_mobile_registry(socket, 0), else: socket
  end

  def disconnected(socket), do: assign(socket, mobile_registry?: false)

  def handle_message(
        topic,
        "mobile_registry_ack",
        %{
          "instance_id" => id,
          "placement_revision" => placement,
          "registry_revision" => revision
        } = payload,
        socket
      )
      when topic == socket.assigns.topic do
    pending = socket.assigns.mobile_registry_pending

    pending =
      if match?(
           %{"placement_revision" => ^placement, "registry_revision" => ^revision},
           pending[id]
         ) and
           Map.get(pending[id], "registry_generation") == payload["registry_generation"],
         do: Map.delete(pending, id),
         else: pending

    {:ok, assign(socket, mobile_registry_pending: pending)}
  end

  def handle_message(
        topic,
        "mobile_registry_reconcile",
        %{"instance_id" => id, "registry_generation" => generation},
        socket
      )
      when topic == socket.assigns.topic do
    socket =
      assign(socket,
        mobile_registry_cache: Map.delete(socket.assigns.mobile_registry_cache, id),
        mobile_registry_pending: Map.delete(socket.assigns.mobile_registry_pending, id),
        mobile_registry_generations:
          Map.put(socket.assigns.mobile_registry_generations, id, generation)
      )

    {:ok, schedule_mobile_registry(socket, 0)}
  end

  def handle_message(_topic, _event, _payload, socket), do: {:ok, socket}

  def handle_info(
        {:mobile_registry_poll, token},
        %{assigns: %{mobile_registry_timer: {_timer, token}}} = socket
      ) do
    socket = assign(socket, mobile_registry_timer: nil)

    if socket.assigns.connected and socket.assigns.mobile_registry? do
      instances = Registry.list()
      active = Map.new(instances, &{&1["instance_id"], &1["placement_revision"]})
      tasks = socket.assigns.mobile_registry_tasks

      pending =
        socket.assigns.mobile_registry_pending
        |> Enum.filter(fn {id, snapshot} -> active[id] == snapshot["placement_revision"] end)
        |> Map.new()

      Enum.each(pending, fn {_id, snapshot} ->
        push(socket, socket.assigns.topic, "mobile_registry_snapshot", snapshot)
      end)

      tasks =
        Enum.reduce(instances, tasks, fn instance, acc ->
          id = instance["instance_id"]

          if Map.has_key?(acc, id) or Map.has_key?(pending, id) do
            acc
          else
            task =
              Task.Supervisor.async_nolink(DelivestNode.TaskSupervisor, fn ->
                {id, instance["placement_revision"], Compose.mobile_registry(instance)}
              end)

            Map.put(acc, id, task)
          end
        end)

      socket = assign(socket, mobile_registry_tasks: tasks, mobile_registry_pending: pending)
      {:noreply, schedule_mobile_registry(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:mobile_registry_poll, _stale}, socket), do: {:noreply, socket}

  def handle_info({ref, {id, placement, {:ok, registry}}}, socket) do
    case Enum.find(socket.assigns.mobile_registry_tasks, fn {_id, task} -> task.ref == ref end) do
      {^id, _task} ->
        Process.demonitor(ref, [:flush])
        tasks = Map.delete(socket.assigns.mobile_registry_tasks, id)
        current = Registry.get(id)

        if socket.assigns.mobile_registry? and socket.assigns.connected and
             match?({:ok, %{"placement_revision" => ^placement}}, current) do
          snapshot =
            Map.merge(registry, %{
              "instance_id" => id,
              "placement_revision" => placement,
              "format_version" => 1,
              "observed_at" => DateTime.utc_now() |> DateTime.to_iso8601()
            })

          snapshot =
            case socket.assigns.mobile_registry_generations[id] do
              nil -> snapshot
              generation -> Map.put(snapshot, "registry_generation", generation)
            end

          previous = socket.assigns.mobile_registry_cache[id]
          cache = Map.put(socket.assigns.mobile_registry_cache, id, snapshot)
          errors = MapSet.delete(socket.assigns.mobile_registry_errors, id)

          changed? =
            is_nil(previous) or
              Map.drop(previous, ["observed_at"]) !=
                Map.drop(snapshot, ["observed_at"])

          pending =
            if changed?,
              do: Map.put(socket.assigns.mobile_registry_pending, id, snapshot),
              else: socket.assigns.mobile_registry_pending

          if changed?,
            do: push(socket, socket.assigns.topic, "mobile_registry_snapshot", snapshot)

          {:noreply,
           assign(socket,
             mobile_registry_tasks: tasks,
             mobile_registry_pending: pending,
             mobile_registry_cache: cache,
             mobile_registry_errors: errors
           )}
        else
          {:noreply, assign(socket, mobile_registry_tasks: tasks)}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({ref, {_id, _placement, {:error, _}}}, socket) do
    case Enum.find(socket.assigns.mobile_registry_tasks, fn {_id, task} -> task.ref == ref end) do
      {id, _task} ->
        Process.demonitor(ref, [:flush])

        {:noreply,
         assign(socket,
           mobile_registry_tasks: Map.delete(socket.assigns.mobile_registry_tasks, id),
           mobile_registry_errors: MapSet.put(socket.assigns.mobile_registry_errors, id)
         )}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, socket) do
    tasks =
      Enum.reject(socket.assigns.mobile_registry_tasks, fn {_id, task} -> task.ref == ref end)

    {:noreply, assign(socket, mobile_registry_tasks: Map.new(tasks))}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp schedule_mobile_registry(socket, delay \\ :timer.minutes(5)) do
    if socket.assigns.mobile_registry_timer,
      do: Process.cancel_timer(elem(socket.assigns.mobile_registry_timer, 0))

    token = make_ref()
    timer = Process.send_after(self(), {:mobile_registry_poll, token}, delay)
    assign(socket, mobile_registry_timer: {timer, token})
  end

  def add_summary(payload, socket) do
    if socket.assigns.mobile_registry? do
      Map.update!(payload, "instances", fn instances ->
        Enum.map(instances, fn instance ->
          id = instance["instance_id"]
          snapshot = socket.assigns.mobile_registry_cache[id]

          status =
            cond do
              MapSet.member?(socket.assigns.mobile_registry_errors, id) ->
                "unavailable"

              snapshot && snapshot["placement_revision"] == instance["placement_revision"] ->
                "ok"

              true ->
                "unavailable"
            end

          summary =
            if status == "ok",
              do: %{"status" => status, "registry_revision" => snapshot["registry_revision"]},
              else: %{"status" => status}

          Map.put(instance, "mobile_registry", summary)
        end)
      end)
    else
      payload
    end
  end
end
