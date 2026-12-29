defmodule DelivestNode.Connection do
  use GenServer
  require Logger

  alias DelivestNode.{Channel, Identity}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def replace_credential(node_id, credential),
    do: GenServer.call(__MODULE__, {:replace_credential, node_id, credential})

  @impl true
  def init(_opts) do
    Process.flag(:trap_exit, true)
    send(self(), :connect)
    {:ok, %{channel: nil}}
  end

  @impl true
  def handle_info(:connect, %{channel: pid} = state) when is_pid(pid), do: {:noreply, state}

  def handle_info(:connect, state) do
    case Identity.ensure_registered() do
      {:ok, identity} ->
        case Channel.start_link(identity) do
          {:ok, pid} ->
            {:noreply, %{state | channel: pid}}

          _ ->
            retry(state)
        end

      _error ->
        Logger.warning("Node registration pending")
        retry(state)
    end
  end

  def handle_info({:EXIT, pid, _reason}, %{channel: pid} = state) do
    retry(%{state | channel: nil}, 0)
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def handle_call({:replace_credential, node_id, credential}, _from, state) do
    case Identity.replace(node_id, credential) do
      :ok ->
        if state.channel, do: Process.exit(state.channel, :shutdown)
        if is_nil(state.channel), do: send(self(), :connect)
        {:reply, :ok, state}

      error ->
        {:reply, error, state}
    end
  end

  defp retry(state, delay \\ 30_000) do
    Process.send_after(self(), :connect, delay + :rand.uniform(3000))
    {:noreply, state}
  end
end
