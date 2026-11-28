defmodule DelivestNode.Metrics do
  alias DelivestNode.Config

  def collect(previous_cpu \\ nil) do
    cpu = read_cpu()
    memory = read_memory()
    disks = disk_usage()

    {%{
       "cpu_percent" => cpu_percent(previous_cpu, cpu),
       "cpus" => cpu && cpu.count,
       "memory" => memory,
       "disks" => disks
     }, cpu}
  end

  defp read_cpu do
    with {:ok, content} <- File.read("/proc/stat"),
         ["cpu" | fields] <- content |> String.split("\n") |> hd() |> String.split(),
         numbers <- Enum.map(fields, &String.to_integer/1),
         [_, _, _, idle, wait | _] <- numbers do
      %{
        total: Enum.sum(numbers),
        idle: idle + wait,
        count: content |> String.split("\n") |> Enum.count(&String.match?(&1, ~r/^cpu\d+\s/))
      }
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp cpu_percent(nil, _), do: nil
  defp cpu_percent(_, nil), do: nil

  defp cpu_percent(previous, current) do
    total = current.total - previous.total
    idle = current.idle - previous.idle
    if total > 0, do: Float.round((total - idle) * 100 / total, 1), else: nil
  end

  defp read_memory do
    with {:ok, content} <- File.read("/proc/meminfo"),
         values <-
           Map.new(String.split(content, "\n", trim: true), fn line ->
             [key, value | _] = String.split(line)
             {String.trim_trailing(key, ":"), value}
           end),
         {total, ""} <- Integer.parse(values["MemTotal"] || ""),
         {available, ""} <- Integer.parse(values["MemAvailable"] || "") do
      %{"total_kb" => total, "available_kb" => available}
    else
      _ -> nil
    end
  end

  defp disk_usage do
    (Config.get(:disk_paths, ["/var/lib/docker"]) ++
       Enum.map(DelivestNode.Registry.list(), & &1["project_dir"]))
    |> Enum.uniq()
    |> Enum.flat_map(fn dir ->
      case Config.get(:runner, DelivestNode.Shell).cmd("df", ["-Pk", dir]) do
        {output, 0} ->
          case String.split(output, "\n", trim: true) do
            [_header, line | _] ->
              case String.split(line) do
                [filesystem, total, used, available, percent | _] ->
                  [
                    %{
                      "filesystem" => filesystem,
                      "total_kb" => number(total),
                      "used_kb" => number(used),
                      "free_kb" => number(available),
                      "used_percent" => number(String.trim_trailing(percent, "%"))
                    }
                  ]

                _ ->
                  []
              end

            _ ->
              []
          end

        _ ->
          []
      end
    end)
    |> Enum.uniq_by(& &1["filesystem"])
  end

  defp number(value) do
    case Integer.parse(value) do
      {number, _} -> number
      _ -> nil
    end
  end
end
