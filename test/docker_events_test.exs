defmodule DelivestNode.DockerEventsTest do
  use ExUnit.Case, async: false

  test "disabled stream still requests a startup reconciliation without false project hints" do
    original = :sys.get_state(DelivestNode.DockerEvents)

    :sys.replace_state(DelivestNode.DockerEvents, fn state ->
      %{state | dirty: true, gap_at: System.monotonic_time()}
    end)

    on_exit(fn -> :sys.replace_state(DelivestNode.DockerEvents, fn _ -> original end) end)
    assert DelivestNode.DockerEvents.reconcile?()
    refute DelivestNode.DockerEvents.changed?("unseen-project", System.monotonic_time())
  end

  test "malformed, reversed and overflowing event lines force reconciliation" do
    original = :sys.get_state(DelivestNode.DockerEvents)
    marker = make_ref()

    :sys.replace_state(DelivestNode.DockerEvents, fn state ->
      %{
        state
        | port: marker,
          dirty: false,
          gap_at: 0,
          events: %{},
          last_sync: System.monotonic_time(:millisecond),
          last_docker_ns: 0
      }
    end)

    on_exit(fn -> :sys.replace_state(DelivestNode.DockerEvents, fn _ -> original end) end)

    send(DelivestNode.DockerEvents, {marker, {:data, {:eol, "invalid"}}})
    assert DelivestNode.DockerEvents.reconcile?()

    send(DelivestNode.DockerEvents, {marker, {:data, {:eol, "200 project-a"}}})

    assert DelivestNode.DockerEvents.changed?(
             "project-a",
             System.monotonic_time() - 1_000_000_000
           )

    send(DelivestNode.DockerEvents, {marker, {:data, {:eol, "100 project-b"}}})
    assert DelivestNode.DockerEvents.reconcile?()

    send(DelivestNode.DockerEvents, {marker, {:data, {:noeol, String.duplicate("x", 513)}}})
    assert DelivestNode.DockerEvents.reconcile?()
  end

  test "periodic reconciliation is independent of event hints" do
    original = :sys.get_state(DelivestNode.DockerEvents)

    :sys.replace_state(DelivestNode.DockerEvents, fn state ->
      %{state | dirty: false, last_sync: System.monotonic_time(:millisecond) - 300_001}
    end)

    on_exit(fn -> :sys.replace_state(DelivestNode.DockerEvents, fn _ -> original end) end)
    assert DelivestNode.DockerEvents.reconcile?()
  end
end
