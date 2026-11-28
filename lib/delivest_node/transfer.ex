defmodule DelivestNode.Transfer do
  @moduledoc "Activates a locally staged transfer after the operator has fenced the source."

  alias DelivestNode.{Compose, Config, Domains, Managed, PublicSite, Registry, Store}

  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @hostname ~r/\A(?=.{1,253}\z)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\z/

  def prepare_base64(encoded) when is_binary(encoded) and byte_size(encoded) <= 65_536 do
    with {:ok, json} <- Base.decode64(encoded),
         {:ok, args} <- Jason.decode(json),
         true <- valid_request?(args),
         {:ok, instance} <- Registry.get(args["instance_id"]),
         true <- instance["placement_revision"] == args["placement_revision"],
         marker = Path.join(instance["project_dir"], "transfer.json"),
         {:ok, %{"operation_id" => operation}} <- Store.read(marker, nil),
         true <- operation == args["operation_id"] do
      activate(instance, args, marker)
    else
      _ -> {:error, :invalid_staged_placement}
    end
  end

  def prepare_base64(_), do: {:error, :invalid_staged_placement}

  defp activate(instance, args, marker) do
    site = args["primary_hostname"]
    bindings = args["bindings"]
    api = Enum.find(bindings, &(&1["purpose"] == "api"))

    with :ok <- check_dns(bindings),
         {:ok, %{"status" => "running"}} <- Compose.up(instance),
         :ok <- check_primary(instance, site, 30),
         :ok <- prepare_routes(instance, bindings),
         :ok <- restore_redirects(instance, site, bindings),
         :ok <- check_public(site, api["hostname"]),
         :ok <- Managed.check_storage(instance),
         :ok <- Store.write(marker, %{"operation_id" => args["operation_id"], "ready" => true}) do
      {:ok, %{"status" => "running", "operation_id" => args["operation_id"]}}
    end
  end

  defp check_dns(bindings) do
    each(binding_order(bindings), &Domains.check_dns(&1["hostname"], &1["expected_addresses"]))
  end

  defp check_primary(_instance, _site, 0), do: {:error, :restored_primary_hostname_mismatch}

  defp check_primary(instance, site, attempts) do
    expected = "https://" <> site

    case PublicSite.current(instance) do
      {:ok, %{"primary_url" => ^expected}} ->
        :ok

      {:ok, _} ->
        {:error, :restored_primary_hostname_mismatch}

      _ ->
        Process.sleep(2_000)
        check_primary(instance, site, attempts - 1)
    end
  end

  defp prepare_routes(instance, bindings) do
    each(binding_order(bindings), fn binding ->
      case Domains.inspect(instance, binding) do
        {:ok, %{"verified" => true}} ->
          :ok

        _ ->
          case Domains.run_action(instance, "domain_prepare", binding) do
            {:ok, %{"verified" => true}} -> :ok
            error -> {:error, {:route_preparation_failed, binding["hostname"], error}}
          end
      end
    end)
  end

  defp restore_redirects(instance, site, bindings) do
    redirects = Enum.filter(bindings, &(&1["routing"] == "redirect"))

    each(redirects, fn binding ->
      request = %{
        "action" => "redirect",
        "hostname" => binding["hostname"],
        "binding_id" => binding["binding_id"],
        "instance_id" => instance["instance_id"],
        "placement_revision" => instance["placement_revision"],
        "target_hostname" => site
      }

      adapter = Config.get(:router_adapter, Domains)

      case adapter.request(request) do
        {:ok, %{"redirect" => true}} -> :ok
        _ -> {:error, {:redirect_failed, binding["hostname"]}}
      end
    end)
  end

  defp check_public(site, api) do
    adapter = Config.get(:readiness_adapter, Managed)

    each([{site, "site"}, {api, "api"}, {api, "admin"}], fn {hostname, purpose} ->
      case adapter.check(hostname, purpose) do
        :ok -> :ok
        _ -> {:error, {:public_check_failed, purpose}}
      end
    end)
  end

  defp binding_order(bindings), do: Enum.sort_by(bindings, &(&1["routing"] == "redirect"))

  defp each(items, action) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case action.(item) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp valid_request?(%{
         "operation_id" => operation,
         "instance_id" => instance,
         "placement_revision" => revision,
         "primary_hostname" => primary,
         "bindings" => bindings
       }) do
    matches?(@uuid, operation) and matches?(@uuid, instance) and is_integer(revision) and
      revision >= 2 and matches?(@hostname, primary) and is_list(bindings) and
      length(bindings) in 3..60 and Enum.all?(bindings, &valid_binding?/1) and
      unique?(bindings, "hostname") and unique?(bindings, "binding_id") and
      Enum.count(bindings, &(&1["purpose"] == "api")) == 1 and
      Enum.count(bindings, &(&1["purpose"] == "media")) == 1 and
      Enum.any?(
        bindings,
        &(&1["hostname"] == primary and &1["purpose"] == "site" and &1["routing"] == "serve")
      )
  end

  defp valid_request?(_), do: false

  defp valid_binding?(%{
         "hostname" => host,
         "binding_id" => id,
         "purpose" => purpose,
         "routing" => routing,
         "expected_addresses" => addresses
       }) do
    matches?(@hostname, host) and matches?(@uuid, id) and purpose in ~w(site api admin media) and
      (routing == "serve" or (routing == "redirect" and purpose == "site")) and
      is_list(addresses) and length(addresses) in 1..2 and
      Enum.all?(addresses, fn ip ->
        is_binary(ip) and match?({:ok, _}, :inet.parse_address(String.to_charlist(ip)))
      end)
  end

  defp valid_binding?(_), do: false
  defp unique?(bindings, key), do: length(Enum.uniq_by(bindings, & &1[key])) == length(bindings)
  defp matches?(pattern, value), do: is_binary(value) and Regex.match?(pattern, value)
end
