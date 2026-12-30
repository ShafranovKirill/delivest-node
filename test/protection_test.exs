defmodule DelivestNode.ProtectionTest do
  use ExUnit.Case, async: true

  alias DelivestNode.Protection

  test "HTTP ban arguments are bounded to one policy, source, and expiry" do
    args = %{
      "ban_id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      "placement_id" => "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
      "client_ip" => "8.8.8.8",
      "scope" => "route",
      "target" => "first.example.org",
      "route" => "staff_login",
      "reason" => "login_abuse",
      "source" => "bastion",
      "expires_at" => DateTime.utc_now() |> DateTime.add(300, :second) |> DateTime.to_iso8601()
    }

    assert Protection.valid_args?("protection_http_apply_v1", args)
    refute Protection.valid_args?("protection_http_apply_v1", %{args | "route" => "/anything"})
    refute Protection.valid_args?("protection_http_apply_v1", %{args | "source" => "other"})

    refute Protection.valid_args?("protection_http_apply_v1", %{
             args
             | "expires_at" =>
                 DateTime.utc_now() |> DateTime.add(4000, :second) |> DateTime.to_iso8601()
           })

    assert Protection.valid_args?(
             "protection_http_revoke_v1",
             Map.take(args, ~w(ban_id placement_id))
           )
  end
end
