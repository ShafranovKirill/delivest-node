defmodule DelivestNode.DomainsTest do
  use ExUnit.Case, async: false

  alias DelivestNode.Domains

  defmodule Resolver do
    def resolve(_hostname), do: Process.get(:dns_reply, {:ok, ["192.0.2.1"]})
  end

  defmodule Router do
    def request(payload) do
      send(self(), {:router, payload})
      Process.get(:router_reply, {:ok, %{"verified" => true}})
    end
  end

  setup do
    previous_resolver = Application.get_env(:delivest_node, :dns_resolver)
    previous_router = Application.get_env(:delivest_node, :router_adapter)
    Application.put_env(:delivest_node, :dns_resolver, Resolver)
    Application.put_env(:delivest_node, :router_adapter, Router)

    on_exit(fn ->
      Application.put_env(:delivest_node, :dns_resolver, previous_resolver)
      Application.put_env(:delivest_node, :router_adapter, previous_router)
    end)

    :ok
  end

  test "a stray IPv6 address prevents certificate issuance" do
    Process.put(:dns_reply, {:ok, ["192.0.2.1", "2001:db8::1"]})

    assert {:error, %{"reason" => _}} =
             Domains.run_action(instance(), "domain_prepare", args())

    refute_received {:router, _}
  end

  test "a failed public DNS lookup prevents certificate issuance" do
    Process.put(:dns_reply, {:error, :timeout})

    assert {:error, %{"reason" => _}} =
             Domains.run_action(instance(), "domain_prepare", args())

    refute_received {:router, _}
  end

  test "equivalent IPv6 forms are accepted and only the registered target reaches router" do
    Process.put(:dns_reply, {:ok, ["2001:db8:0:0:0:0:0:1"]})
    args = %{args() | "expected_addresses" => ["2001:db8::1"]}

    assert {:ok, %{"verified" => true}} =
             Domains.run_action(instance(), "domain_prepare", args)

    assert_received {:router,
                     %{
                       "action" => "prepare",
                       "instance_id" => "11111111-1111-4111-8111-111111111111",
                       "placement_revision" => 1,
                       "binding_id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
                     } = payload}

    refute Map.has_key?(payload, "gateway_port")
  end

  test "release uses the same binding and instance" do
    assert {:ok, _} = Domains.run_action(instance(), "domain_release", args())

    assert_received {:router,
                     %{
                       "action" => "release",
                       "binding_id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
                     }}
  end

  defp instance do
    %{"instance_id" => "11111111-1111-4111-8111-111111111111", "placement_revision" => 1}
  end

  defp args do
    %{
      "hostname" => "first.example.org",
      "purpose" => "site",
      "binding_id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      "expected_addresses" => ["192.0.2.1"]
    }
  end
end
