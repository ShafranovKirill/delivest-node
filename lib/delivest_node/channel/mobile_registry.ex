defmodule DelivestNode.Channel.MobileRegistry do
  @moduledoc false

  import Slipstream, only: [push: 4]
  import Slipstream.Socket, only: [assign: 2]

  alias DelivestNode.{Compose, Registry}

  @poll_interval :timer.minutes(5)
  @retry_interval :timer.seconds(30)
  @max_concurrent 2

  def init(socket) do
    assign(socket,
      mobile_registry?: false,
      mobile_registry_timer: nil,
      mobile_registry_tasks: %{},
      mobile_registry_epoch: 0,
      mobile_registry_queue: [],
      mobile_registry_next_poll: nil,
      mobile_registry_pending: %{},
      mobile_registry_cache: %{},
      mobile_registry_generations: %{},
      mobile_registry_errors: MapSet.new()
    )
  end

  def joined(socket, reply) do
    mobile? = "mobile_registry_v1" in Map.get(reply, "capabilities", [])
    generations = if mobile?, do: Map.get(reply, "mobile_registry_generations", %{}), else: %{}
    # A missing ACK before disconnect must not leave the remote state unknown forever.
    socket =
      assign(socket,
        mobile_registry?: mobile?,
        mobile_registry_generations: generations,
        mobile_registry_cache: %{},
        mobile_registry_pending: %{},
        mobile_registry_next_poll: nil
      )

    if mobile?, do: schedule_mobile_registry(socket, 0), else: socket
  end

  def disconnected(socket),
    do:
      assign(socket,
        mobile_registry?: false,
        mobile_registry_epoch: socket.assigns.mobile_registry_epoch + 1
      )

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

    status = payload["status"]

    matches? =
      match?(
        {%{"placement_revision" => ^placement, "registry_revision" => ^revision}, _, _},
        pending[id]
      ) and
        pending[id] |> elem(0) |> Map.get("registry_generation") == payload["registry_generation"]

    pending =
      if matches? and
           status in [
             "accepted",
             "duplicate",
             "stale",
             "stale_placement",
             "stale_generation",
             "package_conflict",
             "revision_conflict"
           ],
         do: Map.delete(pending, id),
         else: pending

    socket = assign(socket, mobile_registry_pending: pending)

    socket =
      if matches? and
           status in [
             "stale",
             "stale_placement",
             "stale_generation",
             "package_conflict",
             "revision_conflict"
           ] do
        assign(socket,
          mobile_registry_cache: Map.delete(socket.assigns.mobile_registry_cache, id)
        )
      else
        socket
      end

    {:ok, schedule_mobile_registry(socket, next_delay(socket, now_ms()))}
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
        mobile_registry_queue: Enum.reject(socket.assigns.mobile_registry_queue, &(&1 == id)),
        mobile_registry_generations:
          Map.put(socket.assigns.mobile_registry_generations, id, generation)
      )

    # Reconciliation touches this instance only; an in-flight older generation is ignored.
    socket = socket |> enqueue_front(id) |> start_queued(1)
    {:ok, schedule_mobile_registry(socket, next_delay(socket, now_ms()))}
  end

  def handle_message(_topic, _event, _payload, socket), do: {:ok, socket}

  def handle_info(
        {:mobile_registry_poll, token},
        %{assigns: %{mobile_registry_timer: {_timer, token}}} = socket
      ) do
    socket = assign(socket, mobile_registry_timer: nil)

    if socket.assigns.connected and socket.assigns.mobile_registry? do
      now = now_ms()

      full_poll? =
        is_nil(socket.assigns.mobile_registry_next_poll) or
          now >= socket.assigns.mobile_registry_next_poll

      instances = if full_poll?, do: Registry.list(), else: []
      active = Map.new(instances, &{&1["instance_id"], &1["placement_revision"]})

      pending =
        socket.assigns.mobile_registry_pending
        |> Enum.filter(fn {id, {snapshot, _, _}} ->
          not full_poll? or active[id] == snapshot["placement_revision"]
        end)
        |> Map.new()

      Enum.each(pending, fn {id, {snapshot, sent_at, _first_at}} ->
        if now - sent_at >= @retry_interval and current_placement?(id, snapshot),
          do: push(socket, socket.assigns.topic, "mobile_registry_snapshot", snapshot)
      end)

      pending =
        Map.new(pending, fn {id, {snapshot, sent_at, first_at}} ->
          {id, {snapshot, if(now - sent_at >= @retry_interval, do: now, else: sent_at), first_at}}
        end)

      ids = Enum.map(instances, & &1["instance_id"])

      next_poll =
        if full_poll?, do: now + @poll_interval, else: socket.assigns.mobile_registry_next_poll

      socket =
        assign(socket, mobile_registry_pending: pending, mobile_registry_next_poll: next_poll)

      socket = if full_poll?, do: enqueue(socket, ids), else: socket
      socket = start_queued(socket)
      {:noreply, schedule_mobile_registry(socket, next_delay(socket, now))}
    else
      {:noreply, socket}
    end
  end

  def handle_info({:mobile_registry_poll, _stale}, socket), do: {:noreply, socket}

  def handle_info({ref, {id, placement, {:ok, registry}}}, socket) do
    case Enum.find(socket.assigns.mobile_registry_tasks, fn {_id, {task, _}} ->
           task.ref == ref
         end) do
      {^id, {_task, {generation, epoch}}} ->
        Process.demonitor(ref, [:flush])
        tasks = Map.delete(socket.assigns.mobile_registry_tasks, id)
        current = Registry.get(id)

        if socket.assigns.mobile_registry? and socket.assigns.connected and
             socket.assigns.mobile_registry_generations[id] == generation and
             socket.assigns.mobile_registry_epoch == epoch and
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
            is_nil(previous) or Map.has_key?(socket.assigns.mobile_registry_pending, id) or
              Map.drop(previous, ["observed_at"]) !=
                Map.drop(snapshot, ["observed_at"])

          pending =
            if changed?,
              do:
                Map.put(
                  socket.assigns.mobile_registry_pending,
                  id,
                  {snapshot, now_ms(), pending_since(socket, id)}
                ),
              else: socket.assigns.mobile_registry_pending

          if changed?,
            do: push(socket, socket.assigns.topic, "mobile_registry_snapshot", snapshot)

          socket =
            assign(socket,
              mobile_registry_tasks: tasks,
              mobile_registry_pending: pending,
              mobile_registry_cache: cache,
              mobile_registry_errors: errors
            )

          {:noreply, schedule_mobile_registry(socket, next_delay(socket, now_ms()))}
        else
          socket = assign(socket, mobile_registry_tasks: tasks)

          socket =
            if socket.assigns.mobile_registry_generations[id] != generation or
                 socket.assigns.mobile_registry_epoch != epoch,
               do: enqueue(socket, [id]),
               else: socket

          {:noreply, schedule_mobile_registry(socket, next_delay(socket, now_ms()))}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({ref, {_id, _placement, {:error, _}}}, socket) do
    case Enum.find(socket.assigns.mobile_registry_tasks, fn {_id, {task, _}} ->
           task.ref == ref
         end) do
      {id, _task} ->
        Process.demonitor(ref, [:flush])

        {:noreply,
         socket
         |> assign(
           mobile_registry_tasks: Map.delete(socket.assigns.mobile_registry_tasks, id),
           mobile_registry_errors: MapSet.put(socket.assigns.mobile_registry_errors, id)
         )
         |> then(&schedule_mobile_registry(&1, next_delay(&1, now_ms())))}

      _ ->
        {:noreply, socket}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, socket) do
    tasks =
      Enum.reject(socket.assigns.mobile_registry_tasks, fn {_id, {task, _}} -> task.ref == ref end)

    socket = assign(socket, mobile_registry_tasks: Map.new(tasks))
    {:noreply, schedule_mobile_registry(socket, next_delay(socket, now_ms()))}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp enqueue(socket, ids) do
    queue = Enum.uniq(socket.assigns.mobile_registry_queue ++ ids)
    assign(socket, mobile_registry_queue: queue)
  end

  defp enqueue_front(socket, id) do
    assign(socket,
      mobile_registry_queue: [id | Enum.reject(socket.assigns.mobile_registry_queue, &(&1 == id))]
    )
  end

  defp start_queued(socket, remaining \\ @max_concurrent) do
    if remaining > 0 and socket.assigns.connected and socket.assigns.mobile_registry? and
         map_size(socket.assigns.mobile_registry_tasks) < @max_concurrent do
      case socket.assigns.mobile_registry_queue do
        [] ->
          socket

        [id | rest] ->
          socket = assign(socket, mobile_registry_queue: rest)

          cond do
            Map.has_key?(socket.assigns.mobile_registry_tasks, id) ->
              # Keep a targeted request behind the currently running generation.
              assign(socket, mobile_registry_queue: [id | rest])

            true ->
              case Registry.get(id) do
                {:ok, instance} ->
                  generation = socket.assigns.mobile_registry_generations[id]

                  task =
                    Task.Supervisor.async_nolink(DelivestNode.TaskSupervisor, fn ->
                      {id, instance["placement_revision"], Compose.mobile_registry(instance)}
                    end)

                  socket
                  |> assign(
                    mobile_registry_tasks:
                      Map.put(
                        socket.assigns.mobile_registry_tasks,
                        id,
                        {task, {generation, socket.assigns.mobile_registry_epoch}}
                      )
                  )
                  |> start_queued(remaining - 1)

                _ ->
                  start_queued(socket, remaining)
              end
          end
      end
    else
      socket
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  defp pending_since(socket, id) do
    case socket.assigns.mobile_registry_pending[id] do
      {_snapshot, _sent_at, first_at} -> first_at
      _ -> now_ms()
    end
  end

  defp current_placement?(id, snapshot) do
    case Registry.get(id) do
      {:ok, %{"placement_revision" => revision}} -> revision == snapshot["placement_revision"]
      _ -> false
    end
  end

  defp next_delay(socket, now) do
    until_poll = max((socket.assigns.mobile_registry_next_poll || now) - now, 0)

    until_retry =
      socket.assigns.mobile_registry_pending
      |> Enum.map(fn {_id, {_snapshot, sent_at, _first_at}} ->
        max(sent_at + @retry_interval - now, 0)
      end)
      |> Enum.min(fn -> until_poll end)

    until_queue = if socket.assigns.mobile_registry_queue == [], do: until_poll, else: 1_000
    min(until_poll, min(until_retry, until_queue))
  end

  defp schedule_mobile_registry(socket, delay) do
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

          summary =
            case socket.assigns.mobile_registry_pending[id] do
              {_pending, _sent_at, first_at} ->
                Map.put(summary, "pending_age_ms", max(now_ms() - first_at, 0))

              _ ->
                summary
            end

          Map.put(instance, "mobile_registry", summary)
        end)
      end)
    else
      payload
    end
  end
end
