defmodule DelivestNode.MetricsTest do
  use ExUnit.Case, async: false

  test "includes the configured Docker data path in each host sample" do
    old_runner = Application.get_env(:delivest_node, :runner)
    old_paths = Application.get_env(:delivest_node, :disk_paths)
    Application.put_env(:delivest_node, :runner, DelivestNode.FakeRunner)
    Application.put_env(:delivest_node, :disk_paths, ["/var/lib/docker"])

    Process.put(
      :df_reply,
      {"Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/sda1 1000 400 600 40% /\n",
       0}
    )

    on_exit(fn ->
      restore(:runner, old_runner)
      restore(:disk_paths, old_paths)
    end)

    {sample, _cpu} = DelivestNode.Metrics.collect()
    assert_received {:df, ["-Pk", "/var/lib/docker" | _]}
    assert [%{"free_kb" => 600, "used_percent" => 40}] = sample["disks"]
  end

  test "retains valid df rows when one path fails" do
    old_runner = Application.get_env(:delivest_node, :runner)
    old_paths = Application.get_env(:delivest_node, :disk_paths)
    Application.put_env(:delivest_node, :runner, DelivestNode.FakeRunner)
    Application.put_env(:delivest_node, :disk_paths, ["/valid", "/missing"])

    Process.put(
      :df_reply,
      {"Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/sda1 1000 400 600 40% /valid\ndf: /missing: No such file or directory\n",
       1}
    )

    on_exit(fn ->
      restore(:runner, old_runner)
      restore(:disk_paths, old_paths)
    end)

    {sample, _cpu} = DelivestNode.Metrics.collect()
    assert_received {:df, ["-Pk", "/valid", "/missing" | _]}
    assert [%{"filesystem" => "/dev/sda1", "free_kb" => 600}] = sample["disks"]
  end

  defp restore(key, nil), do: Application.delete_env(:delivest_node, key)
  defp restore(key, value), do: Application.put_env(:delivest_node, key, value)
end
