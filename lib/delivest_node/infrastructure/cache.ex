defmodule DelivestNode.Infrastructure.Cache do
  use GenServer

  def start_link(_), do: GenServer.start_link(__MODULE__, %{}, name: __MODULE__)

  def version(name, args) do
    key = {name, args, System.find_executable(name)}
    now = System.monotonic_time(:millisecond)

    case GenServer.call(__MODULE__, {:get, key, now}) do
      {:hit, result} ->
        result

      :miss ->
        result = DelivestNode.Shell.cmd(name, args, timeout_seconds: 2)
        GenServer.cast(__MODULE__, {:put, key, result, now + 300_000})
        result
    end
  end

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call({:get, key, now}, _from, state) do
    reply =
      case Map.get(state, key) do
        {result, until} when until > now -> {:hit, result}
        _ -> :miss
      end

    {:reply, reply, state}
  end

  @impl true
  def handle_cast({:put, key, result, until}, state),
    do: {:noreply, Map.put(state, key, {result, until})}
end
