defmodule DelivestNode.Shell.StatsTest do
  use ExUnit.Case, async: false

  test "collects bounded command types and outcomes without arguments" do
    DelivestNode.Shell.Stats.snapshot_and_reset()
    DelivestNode.Shell.Stats.record("docker", ["ps", "--filter", "secret"], 0, 1234)
    DelivestNode.Shell.Stats.record("docker", ["inspect", "secret"], 1, 2000)
    rows = DelivestNode.Shell.Stats.snapshot_and_reset()
    assert Enum.any?(rows, &match?(%{"type" => "docker_ps", "outcome" => "ok", "count" => 1}, &1))

    assert Enum.any?(
             rows,
             &match?(%{"type" => "docker_inspect", "outcome" => "error", "count" => 1}, &1)
           )

    refute inspect(rows) =~ "secret"
    assert DelivestNode.Shell.Stats.snapshot_and_reset() == []
  end
end
