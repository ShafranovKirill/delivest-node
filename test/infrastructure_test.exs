defmodule DelivestNode.InfrastructureTest do
  use ExUnit.Case, async: false

  alias DelivestNode.Infrastructure

  setup do
    previous = Application.get_env(:delivest_node, :router_renewal_status)
    path = Path.join(System.tmp_dir!(), "node-renewal-#{System.unique_integer([:positive])}.json")
    Application.put_env(:delivest_node, :router_renewal_status, path)

    on_exit(fn ->
      Application.put_env(:delivest_node, :router_renewal_status, previous)
      File.rm(path)
    end)

    %{path: path}
  end

  test "absence before first renewal is ready with no timestamp" do
    assert %{"ok" => true, "checked_at" => nil, "certificates" => %{}} =
             Infrastructure.renewal_observation()
  end

  test "malformed renewal status fails closed", %{path: path} do
    File.write!(path, "{broken")

    assert %{"ok" => false, "error" => "invalid renewal status"} =
             Infrastructure.renewal_observation()
  end

  test "renewal error and checked certificate expiries remain visible", %{path: path} do
    File.write!(
      path,
      Jason.encode!(%{
        "ok" => false,
        "checked_at" => "2026-11-28T14:00:00Z",
        "error" => "certbot failed",
        "certificates" => %{"first.example.org" => "2027-01-01T00:00:00Z"}
      })
    )

    assert %{
             "ok" => false,
             "checked_at" => "2026-11-28T14:00:00Z",
             "error" => "certbot failed",
             "certificates" => %{"first.example.org" => "2027-01-01T00:00:00Z"}
           } = Infrastructure.renewal_observation()

    heartbeat = Infrastructure.collect()
    assert heartbeat["renewal"]["error"] == "certbot failed"
    assert heartbeat["checks"]["renewal"] == false
    assert heartbeat["ready"] == false
  end
end
