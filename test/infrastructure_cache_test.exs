defmodule DelivestNode.Infrastructure.CacheTest do
  use ExUnit.Case, async: false

  test "version check is reused until expiry" do
    original = :sys.get_state(DelivestNode.Infrastructure.Cache)
    :sys.replace_state(DelivestNode.Infrastructure.Cache, fn _ -> %{} end)
    on_exit(fn -> :sys.replace_state(DelivestNode.Infrastructure.Cache, fn _ -> original end) end)
    DelivestNode.Shell.Stats.snapshot_and_reset()

    assert {_, 0} = DelivestNode.Infrastructure.Cache.version("true", [])
    assert {_, 0} = DelivestNode.Infrastructure.Cache.version("true", [])
    assert 1 == count_true_calls()

    key = {"true", [], System.find_executable("true")}

    :sys.replace_state(DelivestNode.Infrastructure.Cache, fn state ->
      Map.put(state, key, {{"", 0}, System.monotonic_time(:millisecond) - 1})
    end)

    assert {_, 0} = DelivestNode.Infrastructure.Cache.version("true", [])
    assert 1 == count_true_calls()
  end

  defp count_true_calls do
    DelivestNode.Shell.Stats.snapshot_and_reset()
    |> Enum.filter(&(&1["type"] == "other" and &1["outcome"] == "ok"))
    |> Enum.reduce(0, fn row, total -> total + row["count"] end)
  end
end
