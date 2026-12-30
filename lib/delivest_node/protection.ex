defmodule DelivestNode.Protection do
  @moduledoc "Bounded HTTP protection commands and host protection telemetry."

  alias DelivestNode.{Config, Domains}

  @routes ~w(staff_login client_otp)
  @reasons ~w(login_abuse otp_abuse manual)
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @hostname ~r/\A(?=.{1,253}\z)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\z/

  def valid_args?("protection_http_revoke_v1", args),
    do:
      Map.keys(args) |> Enum.sort() == ~w(ban_id placement_id) and uuid?(args["ban_id"]) and
        uuid?(args["placement_id"])

  def valid_args?("protection_http_apply_v1", args) do
    keys = ~w(ban_id client_ip expires_at placement_id reason route scope source target)

    with true <- Enum.sort(Map.keys(args)) == keys,
         true <- Enum.all?(~w(ban_id placement_id), &uuid?(args[&1])),
         true <- args["scope"] in ~w(domain route),
         true <- is_binary(args["target"]) and Regex.match?(@hostname, args["target"]),
         true <- args["route"] == "" or args["route"] in @routes,
         true <- args["scope"] == "route" == args["route"] in @routes,
         true <- args["reason"] in @reasons and args["source"] == "bastion",
         {:ok, _} <- :inet.parse_address(to_charlist(args["client_ip"])),
         {:ok, expires, 0} <- DateTime.from_iso8601(args["expires_at"]),
         seconds <- DateTime.diff(expires, DateTime.utc_now()),
         true <- seconds <= 3600 do
      true
    else
      _ -> false
    end
  rescue
    _ -> false
  end

  def valid_args?(_, _), do: false

  def apply(instance, args) do
    if args["placement_id"] == instance["instance_id"] do
      router().request(
        Map.merge(args, %{
          "action" => "protection_http_apply_v1",
          "instance_id" => instance["instance_id"],
          "placement_revision" => instance["placement_revision"]
        })
      )
    else
      {:error, %{"reason" => "placement mismatch"}}
    end
  end

  def revoke(instance, args) do
    if args["placement_id"] == instance["instance_id"] do
      router().request(
        Map.merge(args, %{
          "action" => "protection_http_revoke_v1",
          "instance_id" => instance["instance_id"],
          "placement_revision" => instance["placement_revision"]
        })
      )
    else
      {:error, %{"reason" => "placement mismatch"}}
    end
  end

  def reconcile(action, instance, args) do
    case router().request(
           Map.merge(args, %{
             "action" => "protection_http_inspect_v1",
             "instance_id" => instance["instance_id"],
             "placement_revision" => instance["placement_revision"]
           })
         ) do
      {:ok, %{"state" => state} = result} ->
        cond do
          action == "protection_http_apply_v1" and
              state in ["active", "observed", "expired", "revoked"] ->
            if result["matches"] == true,
              do: {:complete, Map.delete(result, "matches")},
              else: :unknown

          action == "protection_http_revoke_v1" and state in ["revoked", "absent", "expired"] ->
            {:complete, result}

          state == "absent" ->
            :retry

          true ->
            :unknown
        end

      _ ->
        :unknown
    end
  end

  def status do
    case router().request(%{"action" => "protection_status_v1"}) do
      {:ok, result} -> result
      _ -> unavailable()
    end
  end

  def unavailable,
    do: %{
      "ssh" => %{"state" => "unknown", "active_bans" => nil},
      "http" => %{"state" => "unknown", "active_bans" => nil},
      "bans" => [],
      "reason" => "router_unavailable"
    }

  defp uuid?(value), do: is_binary(value) and Regex.match?(@uuid, value)

  defp router, do: Config.get(:router_adapter, Domains) || Domains
end
