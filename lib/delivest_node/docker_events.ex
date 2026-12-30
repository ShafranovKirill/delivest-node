defmodule DelivestNode.DockerEvents do
  @moduledoc "Docker event hints; periodic and loss-triggered reconciliation remain authoritative."
  use GenServer
  alias DelivestNode.Config

  @period_ms 300_000
  @max_projects 256

  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)
  def reconcile?, do: GenServer.call(__MODULE__, :reconcile?)
  def changed?(project, since), do: GenServer.call(__MODULE__, {:changed?, project, since})

  @impl true
  def init(_) do
    enabled = Config.get(:shared_docker, true) and Config.get(:docker_events, true)

    state = %{
      enabled: enabled,
      port: nil,
      dirty: true,
      gap_at: System.monotonic_time(),
      events: %{},
      last_sync: 0,
      backoff: 1_000,
      partial: "",
      last_docker_ns: 0
    }

    if enabled, do: send(self(), :connect)
    {:ok, state}
  end

  @impl true
  def handle_call(:reconcile?, _from, state) do
    now = System.monotonic_time(:millisecond)
    needed = state.dirty or now - state.last_sync >= @period_ms
    clear = state.port != nil or not state.enabled
    {:reply, needed, if(needed, do: %{state | dirty: not clear, last_sync: now}, else: state)}
  end

  @impl true
  def handle_call({:changed?, project, since}, _from, state) do
    gap = state.gap_at >= since

    event =
      case Map.fetch(state.events, project) do
        {:ok, at} -> at >= since
        :error -> false
      end

    {:reply, state.dirty or gap or event, state}
  end

  @impl true
  def handle_info(:connect, %{enabled: true, port: nil} = state) do
    case {System.find_executable("docker"), System.find_executable("timeout")} do
      {nil, _} ->
        {:noreply, retry(state)}

      {_, nil} ->
        {:noreply, retry(state)}

      {path, timeout} ->
        try do
          port =
            Port.open({:spawn_executable, timeout}, [
              :binary,
              :exit_status,
              {:line, 512},
              args: [
                "--signal=TERM",
                "--kill-after=5s",
                "600s",
                path,
                "events",
                "--filter",
                "type=container",
                "--filter",
                "label=com.docker.compose.project",
                "--format",
                "{{.TimeNano}} {{index .Actor.Attributes \"com.docker.compose.project\"}}"
              ]
            ])

          {:noreply,
           %{state | port: port, dirty: true, gap_at: System.monotonic_time(), partial: ""}}
        rescue
          _ -> {:noreply, retry(state)}
        end
    end
  end

  @impl true
  def handle_info({port, {:data, {:eol, line}}}, %{port: port} = state) do
    full = state.partial <> line
    state = %{state | partial: ""}

    {:noreply,
     case String.split(full, " ", parts: 2) do
       [timestamp, project] when byte_size(project) > 0 and byte_size(project) <= 128 ->
         case Integer.parse(timestamp) do
           {n, ""} when n > 0 and n >= state.last_docker_ns ->
             at = System.monotonic_time()
             events = Map.put(state.events, project, at)

             if map_size(events) > @max_projects,
               do: %{
                 state
                 | dirty: true,
                   gap_at: at,
                   events: %{},
                   last_docker_ns: n,
                   backoff: 1_000
               },
               else: %{state | events: events, last_docker_ns: n, backoff: 1_000}

           _ ->
             gap(state)
         end

       _ ->
         gap(state)
     end}
  end

  @impl true
  def handle_info({port, {:data, {:noeol, part}}}, %{port: port} = state) do
    {:noreply,
     if(byte_size(state.partial) + byte_size(part) > 512,
       do: gap(%{state | partial: ""}),
       else: %{state | partial: state.partial <> part}
     )}
  end

  @impl true
  def handle_info({port, {:exit_status, _}}, %{port: port} = state) do
    {:noreply, retry(%{gap(state) | port: nil, partial: ""})}
  end

  @impl true
  def handle_info(_, state), do: {:noreply, state}

  defp gap(state), do: %{state | dirty: true, gap_at: System.monotonic_time(), events: %{}}

  defp retry(state) do
    Process.send_after(self(), :connect, state.backoff)

    %{
      state
      | dirty: true,
        gap_at: System.monotonic_time(),
        backoff: min(state.backoff * 2, 30_000)
    }
  end

  @impl true
  def terminate(_, %{port: port}) when is_port(port), do: Port.close(port)
  def terminate(_, _), do: :ok
end
