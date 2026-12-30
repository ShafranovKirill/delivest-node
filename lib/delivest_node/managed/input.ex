defmodule DelivestNode.Managed.Input do
  @moduledoc "Pure input validation for managed operations."
  @hosts ~w(site admin api media)
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @hostname ~r/\A(?=.{1,253}\z)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\z/
  def valid_args?(args) when is_map(args) do
    required =
      ~w(release_url release_sha256 release_version gateway_port expected_addresses) ++
        Enum.map(@hosts, &(&1 <> "_hostname")) ++
        Enum.map(@hosts, &(&1 <> "_binding_id"))

    Enum.sort(Map.keys(args)) == Enum.sort(required) and
      release_url?(args["release_url"], args["release_version"]) and
      Regex.match?(~r/\A[0-9a-f]{64}\z/, args["release_sha256"]) and
      Regex.match?(~r/\A[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?\z/, args["release_version"]) and
      is_integer(args["gateway_port"]) and args["gateway_port"] in 1024..65535 and
      args["admin_hostname"] == args["api_hostname"] and
      args["admin_binding_id"] == args["api_binding_id"] and
      length(Enum.uniq(Enum.map(~w(site api media), &args[&1 <> "_binding_id"]))) == 3 and
      Enum.all?(@hosts, fn key ->
        Regex.match?(@hostname, args[key <> "_hostname"]) and
          Regex.match?(@uuid, args[key <> "_binding_id"])
      end) and
      length(Enum.uniq(Enum.map(~w(site api media), &args[&1 <> "_hostname"]))) == 3 and
      is_list(args["expected_addresses"]) and args["expected_addresses"] != [] and
      Enum.all?(args["expected_addresses"], fn value ->
        is_binary(value) and match?({:ok, _}, :inet.parse_address(String.to_charlist(value)))
      end)
  rescue
    _ -> false
  end

  def valid_args?(_), do: false

  defp release_url?(url, version) when is_binary(url) and is_binary(version) do
    uri = URI.parse(url)

    uri.scheme == "https" and uri.host == "github.com" and is_nil(uri.query) and
      uri.path ==
        "/ShafranovKirill/delivest/releases/download/v#{version}/delivest-deploy-#{version}.tar.gz"
  end

  defp release_url?(_, _), do: false
end
