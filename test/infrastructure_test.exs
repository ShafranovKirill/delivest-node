defmodule DelivestNode.InfrastructureTest do
  use ExUnit.Case, async: false

  alias DelivestNode.Infrastructure

  setup do
    previous = Application.get_env(:delivest_node, :router_renewal_status)
    path = Path.join(System.tmp_dir!(), "node-renewal-#{System.unique_integer([:positive])}.json")
    Application.put_env(:delivest_node, :router_renewal_status, path)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:delivest_node, :router_renewal_status),
        else: Application.put_env(:delivest_node, :router_renewal_status, previous)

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
    assert heartbeat["check_errors"]["renewal"] == "Certificate renewal check failed"
    assert heartbeat["ready"] == false
  end

  test "certbot temporary-directory failure has a safe reason" do
    dir = Path.join(System.tmp_dir!(), "node-certbot-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    certbot = Path.join(dir, "certbot")
    File.write!(certbot, "#!/bin/sh\nprintf 'No usable temporary directory' >&2\nexit 1\n")
    File.chmod!(certbot, 0o755)
    original_path = System.get_env("PATH")
    System.put_env("PATH", dir <> ":" <> original_path)

    on_exit(fn ->
      System.put_env("PATH", original_path)
      File.rm_rf!(dir)
    end)

    heartbeat = Infrastructure.collect()
    assert heartbeat["checks"]["certbot"] == false
    assert heartbeat["check_errors"]["certbot"] == "Certbot cannot use a temporary directory"
  end
end
