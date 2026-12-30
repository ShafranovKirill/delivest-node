[root, mode, dockerd | container_pids] = System.argv()
Application.put_env(:delivest_node, :state_dir, root)
Application.put_env(:delivest_node, :heartbeat_auto_sample, false)
Application.put_env(:delivest_node, :bastion_url, nil)
Application.put_env(:delivest_node, :registration_token, nil)
{:ok, _} = Application.ensure_all_started(:delivest_node)

if mode == "baseline" do
  Code.compiler_options(ignore_module_conflict: true)
  File.read!("lib/delivest_node/shell.ex")
  |> String.replace("defmodule DelivestNode.Shell ", "defmodule BenchmarkShell ")
  |> Code.compile_string()

  :ets.new(:benchmark_calls, [:named_table, :public, :duplicate_bag])

  defmodule DelivestNode.Shell do
    def cmd(command, args, opts \\ []) do
      result = BenchmarkShell.cmd(command, args, opts)
      kind = if command == "docker", do: Enum.find(~w(inspect ps config version exec), &(&1 in args)), else: command
      :ets.insert(:benchmark_calls, {kind, elem(result, 1)})
      result
    end
  end

  File.read!("lib/delivest_node/channel/heartbeat.ex")
  |> String.replace("defp collect_heartbeat(", "def collect_heartbeat(")
  |> Code.compile_string()
end

defmodule ObservationBenchmark do
  def ticks(pid) do
    # /proc/PID/stat fields 14..17: utime, stime, cutime and cstime.
    # The latter two include the completed synchronous CLI children.
    [_head, tail] = File.read!("/proc/#{pid}/stat") |> String.split(") ", parts: 2)
    fields = String.split(tail)
    fields |> Enum.slice(11, 4) |> Enum.map(&String.to_integer/1)
  end

  def family_ticks(pid) do
    own = ticks(pid) |> Enum.sum()
    children = case File.read("/proc/#{pid}/task/#{pid}/children") do
      {:ok, data} -> String.split(data) |> Enum.map(&family_ticks/1) |> Enum.sum()
      _ -> 0
    end
    own + children
  rescue
    File.Error -> 0
  end

  def cpu(beam, dockerd, containers) do
    service = family_ticks(beam)
    daemon = ticks(dockerd) |> Enum.take(2) |> Enum.sum()
    projects = Enum.reduce(containers, 0, fn pid, sum -> sum + (ticks(pid) |> Enum.take(2) |> Enum.sum()) end)
    {service, daemon, projects}
  end

  def difference({a, b, c}, {d, e, f}), do: %{service_ticks: a-d, dockerd_ticks: b-e, container_ticks: c-f}
end

projects = DelivestNode.Registry.list()
beam = System.pid()
measure = fn index ->
  if mode == "baseline", do: :ets.delete_all_objects(:benchmark_calls)
  lock = if mode == "series" and index == 2 do
    caller = self()
    task = Task.async(fn ->
      DelivestNode.RestartGuard.with_lock(hd(projects)["instance_id"], fn ->
        send(caller, :benchmark_lock_acquired)
        Process.sleep(8_000)
      end)
    end)
    receive do
      :benchmark_lock_acquired -> :ok
    after
      1_000 -> raise "benchmark lock not acquired"
    end
    task
  end
  before = ObservationBenchmark.cpu(beam, dockerd, container_pids)
  {microseconds, {payload, _, _}} = :timer.tc(fn ->
    if mode == "baseline" do
      {p, c} = DelivestNode.Channel.Heartbeat.collect_heartbeat(nil, true)
      {p, c, %{}}
    else
      DelivestNode.Channel.Heartbeat.collect(projects, nil, %{})
    end
  end)
  after_cpu = ObservationBenchmark.cpu(beam, dockerd, container_pids)
  completed_ms = System.monotonic_time(:millisecond)
  if lock, do: Task.await(lock, 10_000)
  calls = if mode == "baseline" do
    :ets.tab2list(:benchmark_calls) |> Enum.frequencies_by(fn {kind, status} -> {kind, status} end)
  else
    payload["metrics"]["external_calls"] |> Enum.map(fn row -> {{row["type"], row["outcome"]}, row["count"]} end) |> Map.new()
  end
  statuses = Enum.frequencies_by(payload["instances"], & &1["status"])
  %{index: index, completed_ms: completed_ms, elapsed_ms: div(microseconds, 1000), cpu: ObservationBenchmark.difference(after_cpu, before),
    calls: Enum.map(calls, fn {{kind, status}, count} -> %{kind: kind, status: status, count: count} end),
    statuses: statuses}
end

rows = if mode == "series" do
  first = System.monotonic_time(:millisecond)
  Enum.map(1..4, fn i ->
    Process.sleep(max(0, first + (i - 1) * 30_000 - System.monotonic_time(:millisecond)))
    measure.(i)
  end)
else
  Enum.map(1..5, measure)
end
IO.puts("BENCH_JSON=" <> Jason.encode!(%{mode: mode, projects: length(projects), rows: rows}))

if mode in ["target", "series"] do
  [affected | _] = projects
  file = hd(affected["compose_files"])
  original = File.read!(file)
  try do
    File.write!(file, String.replace(original, "127.0.0.1", "127.0.0.2"))
    {failed, _, _} = DelivestNode.Channel.Heartbeat.collect(projects, nil, %{})
    counts = Enum.frequencies_by(failed["instances"], & &1["status"])
    true = counts == %{"unknown" => 1, "running" => length(projects) - 1}
    IO.puts("SCENARIO_JSON=" <> Jason.encode!(%{scenario: "one_project_invalid_config", statuses: counts}))
  after
    File.write!(file, original)
  end

  :ok = Supervisor.terminate_child(DelivestNode.Supervisor, DelivestNode.DockerEvents)
  {:ok, _} = Supervisor.restart_child(DelivestNode.Supervisor, DelivestNode.DockerEvents)
  {recovered, _, _} = DelivestNode.Channel.Heartbeat.collect(projects, nil, %{})
  counts = Enum.frequencies_by(recovered["instances"], & &1["status"])
  true = counts == %{"running" => length(projects)}
  IO.puts("SCENARIO_JSON=" <> Jason.encode!(%{scenario: "config_restored_and_event_stream_restarted", statuses: counts}))
end
