defmodule DelivestNode.Watchdog do
  use GenServer
  require Logger

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)
  @impl true
  def init(_) do
    send(self(), :check)
    {:ok, nil}
  end

  @impl true
  def handle_info(:check, state) do
    if pid = Process.whereis(DelivestNode.Channel.Heartbeat), do: check(pid, 35_000)
    Process.send_after(self(), :check, 5000)
    {:noreply, state}
  end

  def check(pid, timeout) do
    GenServer.call(pid, :progress, timeout)
  catch
    :exit, {:timeout, _} ->
      Logger.error("Local observation stalled, restarting observer")
      Process.exit(pid, :kill)
      :stalled

    :exit, _ ->
      :gone
  end
end
