defmodule DelivestNode.DomainSwitchTest do
  use ExUnit.Case, async: false

  alias DelivestNode.{Domains, Store}

  @instance %{
    "instance_id" => "11111111-1111-4111-8111-111111111111",
    "placement_revision" => 1,
    "project_name" => "first",
    "project_dir" => "/tmp",
    "compose_files" => ["/tmp/docker-compose.yml"],
    "env_file" => "/tmp/.env",
    "gateway_port" => 18_080
  }

  defmodule Router do
    def request(%{"action" => "inspect", "hostname" => "new.example.org"}),
      do: {:ok, %{"state" => "active", "verified" => true}}

    def request(%{"action" => "inspect", "hostname" => "old.example.org"}),
      do: {:ok, %{"state" => Process.get(:old_route, "active"), "verified" => true}}

    def request(%{"action" => "redirect"}) do
      if Process.get(:router_fail) do
        {:error, %{"reason" => "Nginx failed"}}
      else
        Process.put(:old_route, "redirect")
        {:ok, %{"redirect" => true}}
      end
    end

    def request(%{"action" => "restore"}) do
      Process.put(:old_route, "active")
      {:ok, %{"restored" => true}}
    end
  end

  defmodule Readiness do
    def check(_hostname, "site"), do: :ok
  end

  defmodule RpcRunner do
    def cmd("docker", args, _opts) do
      expression = List.last(args)

      cond do
        expression == "Delivest.PublicSite.current_json()" ->
          {Jason.encode!(Process.get(:public_site)) <> "\n", 0}

        String.starts_with?(expression, "Delivest.PublicSite.apply_encoded(") ->
          [_, encoded] = Regex.run(~r/apply_encoded\("([^"]+)"\)/, expression)
          config = encoded |> Base.decode64!() |> Jason.decode!()
          Process.put(:public_site, config)
          {Jason.encode!(config) <> "\n", 0}
      end
    end
  end

  setup do
    state_dir =
      Path.join(System.tmp_dir!(), "domain-switch-#{System.unique_integer([:positive])}")

    File.mkdir_p!(state_dir)

    previous =
      Map.new(~w(state_dir runner router_adapter readiness_adapter), fn key ->
        atom = String.to_existing_atom(key)
        {atom, Application.get_env(:delivest_node, atom)}
      end)

    Application.put_env(:delivest_node, :state_dir, state_dir)
    Application.put_env(:delivest_node, :runner, RpcRunner)
    Application.put_env(:delivest_node, :router_adapter, Router)
    Application.put_env(:delivest_node, :readiness_adapter, Readiness)

    Process.put(:public_site, %{
      "primary_url" => "https://old.example.org",
      "origins" => ["https://old.example.org", "https://new.example.org"]
    })

    on_exit(fn ->
      Enum.each(previous, fn {key, value} -> Application.put_env(:delivest_node, key, value) end)
      File.rm_rf!(state_dir)
    end)

    %{state_dir: state_dir}
  end

  test "failed redirect restores the saved runtime config and old route", context do
    Process.put(:router_fail, true)

    assert {:error, %{"reason" => "Nginx failed"}} =
             Domains.run_action(@instance, "domain_activate", args())

    assert Process.get(:public_site)["primary_url"] == "https://old.example.org"
    assert Process.get(:old_route, "active") == "active"
    assert {:ok, %{"public_site" => snapshot}} = Store.read(snapshot_path(context), nil)
    assert snapshot["primary_url"] == "https://old.example.org"
  end

  test "activation and independent rollback preserve the same site and placement", context do
    assert {:ok, %{"activated" => true}} =
             Domains.run_action(@instance, "domain_activate", args())

    assert Process.get(:old_route) == "redirect"
    assert Process.get(:public_site)["primary_url"] == "https://new.example.org"
    assert {:ok, %{"restored" => true}} = Domains.run_action(@instance, "domain_rollback", args())
    assert Process.get(:old_route) == "active"
    assert Process.get(:public_site)["primary_url"] == "https://old.example.org"
    assert {:ok, _} = Store.read(snapshot_path(context), nil)
  end

  test "late rollback rejects a later primary switch without changing route or runtime",
       _context do
    assert {:ok, %{"activated" => true}} =
             Domains.run_action(@instance, "domain_activate", args())

    later = %{
      "primary_url" => "https://third.example.org",
      "origins" => [
        "https://old.example.org",
        "https://new.example.org",
        "https://third.example.org"
      ]
    }

    Process.put(:public_site, later)
    assert {:error, _} = Domains.run_action(@instance, "domain_rollback", args())
    assert Process.get(:public_site) == later
    assert Process.get(:old_route) == "redirect"
  end

  defp snapshot_path(context),
    do: Path.join([context.state_dir, "domain-switches", args()["verification_id"] <> ".json"])

  defp args do
    %{
      "hostname" => "new.example.org",
      "binding_id" => "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
      "previous_hostname" => "old.example.org",
      "previous_binding_id" => "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb",
      "verification_id" => "cccccccc-cccc-4ccc-8ccc-cccccccccccc",
      "purpose" => "site"
    }
  end
end
