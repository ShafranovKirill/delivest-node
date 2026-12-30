defmodule DelivestNode.Shell.Stats do
  @moduledoc "Bounded, process safe counters for external command calls."
  use GenServer

  @types ~w(df nginx certbot dig systemctl other)

  def start_link(_), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  def record(command, args, status, duration_us) do
    type = type(command, args)
    outcome = if status == 0, do: "ok", else: "error"

    if Process.whereis(__MODULE__),
      do: GenServer.cast(__MODULE__, {:record, type, outcome, max(duration_us, 0)})

    :ok
  end

  defp type("docker", ["ps" | _]), do: "docker_ps"
  defp type("docker", ["inspect" | _]), do: "docker_inspect"
  defp type("docker", ["compose" | rest]), do: compose_type(rest)
  defp type("docker", _), do: "docker_other"
  defp type(command, _), do: if(command in @types, do: command, else: "other")

  defp compose_type([option, _value | tail])
       when option in [
              "-p",
              "--project-name",
              "--project-directory",
              "--env-file",
              "-f",
              "--file"
            ],
       do: compose_type(tail)

  defp compose_type(["config" | _]), do: "docker_compose_config"
  defp compose_type(["ps" | _]), do: "docker_compose_ps"
  defp compose_type(["exec" | _]), do: "docker_compose_exec"
  defp compose_type(["version" | _]), do: "docker_compose_version"
  defp compose_type(_), do: "docker_other"

  def snapshot_and_reset, do: GenServer.call(__MODULE__, :snapshot_and_reset)

  @impl true
  def init(_), do: {:ok, %{}}

  @impl true
  def handle_cast({:record, type, outcome, duration_us}, state) do
    key = {type, outcome}
    {count, total} = Map.get(state, key, {0, 0})
    {:noreply, Map.put(state, key, {count + 1, total + duration_us})}
  end

  @impl true
  def handle_call(:snapshot_and_reset, _from, state) do
    snapshot =
      Enum.map(state, fn {{type, outcome}, {count, duration_us}} ->
        %{
          "type" => type,
          "outcome" => outcome,
          "count" => count,
          "duration_ms" => Float.round(duration_us / 1000, 3)
        }
      end)

    {:reply, snapshot, %{}}
  end
end
