defmodule DelivestNode.Domains do
  @moduledoc "Domain commands for one registered installation."

  import Kernel, except: [inspect: 2]

  alias DelivestNode.{Config, PublicSite, Store}

  def run_action(instance, action, args, progress \\ fn _ -> :ok end)

  def run_action(instance, "domain_prepare", args, progress) do
    progress.("checking_dns")

    case check_dns(args["hostname"], args["expected_addresses"]) do
      :ok ->
        progress.("preparing_https")

        case router("prepare", instance, args) do
          {:ok, %{"verified" => true} = result} ->
            progress.("checking_https")

            case ensure_origin(instance, args["hostname"]) do
              :ok -> {:ok, result}
              error -> error
            end

          {:error, reason} ->
            {:error, reason}

          _ ->
            {:error, %{"reason" => "domain preparation failed"}}
        end

      error ->
        error
    end
  end

  def run_action(instance, "domain_release", args, progress) do
    progress.("releasing_domain")
    router("release", instance, args)
  end

  def run_action(instance, "domain_activate", args, progress) do
    previous = args["previous_hostname"]
    hostname = args["hostname"]

    with {:ok, %{"state" => "active", "verified" => true}} <-
           inspect(instance, %{"hostname" => hostname, "binding_id" => args["binding_id"]}),
         {:ok, %{"state" => old_state}} <-
           inspect(instance, %{
             "hostname" => previous,
             "binding_id" => args["previous_binding_id"]
           }),
         true <- old_state in ~w(active redirect),
         {:ok, before} <- PublicSite.current(instance),
         true <- before["primary_url"] in ["https://" <> previous, "https://" <> hostname],
         true <- ("https://" <> hostname) in before["origins"],
         {:ok, snapshot} <- switch_snapshot(instance, args, before) do
      activate_prepared(instance, args, snapshot, progress)
    else
      error -> normalize_activation_error(error)
    end
  end

  def run_action(instance, "domain_rollback", args, progress) do
    with {:ok, snapshot} <- existing_snapshot(instance, args),
         {:ok, %{"primary_url" => primary}} <- PublicSite.current(instance),
         true <-
           primary in ["https://" <> args["previous_hostname"], "https://" <> args["hostname"]],
         :ok <- announce(progress, "restoring_previous_site"),
         :ok <- restore_switch(instance, args, snapshot),
         :ok <- verify_activated(instance, args["previous_hostname"]) do
      {:ok, %{"restored" => true, "previous_binding_id" => args["previous_binding_id"]}}
    else
      error -> normalize_activation_error(error)
    end
  end

  def activation_resumable?(instance, args) do
    with {:ok, _} <- existing_snapshot(instance, args),
         {:ok, %{"state" => "active"}} <-
           inspect(instance, %{"hostname" => args["hostname"], "binding_id" => args["binding_id"]}),
         {:ok, %{"state" => old_state}} <-
           inspect(instance, %{
             "hostname" => args["previous_hostname"],
             "binding_id" => args["previous_binding_id"]
           }),
         true <- old_state in ~w(active redirect),
         {:ok, %{"primary_url" => primary}} <- PublicSite.current(instance),
         true <-
           primary in ["https://" <> args["previous_hostname"], "https://" <> args["hostname"]] do
      true
    else
      _ -> false
    end
  end

  defp activate_prepared(instance, args, snapshot, progress) do
    hostname = args["hostname"]

    result =
      with :ok <- announce(progress, "switching_primary"),
           {:ok, current} <- PublicSite.current(instance),
           {:ok, _} <- apply_primary_if_needed(instance, current, hostname),
           :ok <- verify_activated(instance, hostname),
           :ok <- announce(progress, "redirecting_previous_site"),
           {:ok, %{"redirect" => true}} <-
             router("redirect", instance, %{
               "hostname" => args["previous_hostname"],
               "binding_id" => args["previous_binding_id"],
               "target_hostname" => hostname
             }) do
        {:ok,
         %{
           "activated" => true,
           "hostname" => hostname,
           "binding_id" => args["binding_id"],
           "previous_hostname" => args["previous_hostname"],
           "previous_binding_id" => args["previous_binding_id"]
         }}
      end

    case result do
      {:ok, _} ->
        result

      error ->
        case restore_switch(instance, args, snapshot) do
          :ok -> normalize_activation_error(error)
          _ -> {:error, %{"reason" => "domain activation failed; rollback failed"}}
        end
    end
  end

  defp switch_snapshot(instance, args, current) do
    path = switch_path(args["verification_id"])

    case Store.read(path, nil) do
      {:ok, nil} ->
        if current["primary_url"] == "https://" <> args["previous_hostname"] do
          snapshot = %{
            "instance_id" => instance["instance_id"],
            "placement_revision" => instance["placement_revision"],
            "args" => args,
            "public_site" => current
          }

          case Store.write(path, snapshot) do
            :ok -> {:ok, snapshot}
            error -> error
          end
        else
          {:error, %{"reason" => "primary URL changed before switch snapshot"}}
        end

      {:ok, _} ->
        existing_snapshot(instance, args)

      error ->
        error
    end
  end

  defp existing_snapshot(instance, args) do
    case Store.read(switch_path(args["verification_id"]), nil) do
      {:ok, %{"instance_id" => id, "placement_revision" => revision, "args" => saved} = snapshot} ->
        if id == instance["instance_id"] and revision == instance["placement_revision"] and
             saved == args,
           do: {:ok, snapshot},
           else: {:error, %{"reason" => "domain switch snapshot missing or differs"}}

      _ ->
        {:error, %{"reason" => "domain switch snapshot missing or differs"}}
    end
  end

  defp switch_path(id), do: Path.join([Config.state_dir(), "domain-switches", id <> ".json"])

  defp restore_switch(instance, args, snapshot) do
    with {:ok, %{"restored" => true}} <-
           router("restore", instance, %{
             "hostname" => args["previous_hostname"],
             "binding_id" => args["previous_binding_id"]
           }),
         {:ok, _} <- PublicSite.apply(instance, snapshot["public_site"]) do
      :ok
    else
      _ -> {:error, %{"reason" => "domain switch rollback failed"}}
    end
  end

  def inspect(instance, args), do: router("inspect", instance, args)

  def owned_routes(instance) do
    adapter = Config.get(:router_adapter, __MODULE__)

    adapter.request(%{
      "action" => "owned_routes",
      "instance_id" => instance["instance_id"],
      "placement_revision" => instance["placement_revision"]
    })
  end

  def check_dns(hostname, expected) when is_binary(hostname) and is_list(expected) do
    resolver = Config.get(:dns_resolver, __MODULE__)

    with {:ok, actual} <- resolver.resolve(hostname),
         {:ok, actual} <- normalize_addresses(actual),
         {:ok, expected} <- normalize_addresses(expected),
         true <- Enum.sort(Enum.uniq(actual)) == Enum.sort(Enum.uniq(expected)) do
      :ok
    else
      _ ->
        {:error, %{"reason" => "public DNS differs from expected addresses or lookup failed"}}
    end
  end

  def check_dns(_, _), do: {:error, %{"reason" => "invalid DNS expectation"}}

  def resolve(hostname) do
    with {:ok, first} <- resolve_with(hostname, "1.1.1.1"),
         {:ok, second} <- resolve_with(hostname, "8.8.8.8"),
         true <- Enum.sort(first) == Enum.sort(second) do
      {:ok, first}
    else
      _ -> {:error, :dns_failed}
    end
  rescue
    _ -> {:error, :dns_failed}
  end

  defp resolve_with(hostname, server) do
    [:a, :aaaa]
    |> Enum.reduce_while({:ok, []}, fn type, {:ok, values} ->
      args = [
        "+time=2",
        "+tries=1",
        "+nocmd",
        "+comments",
        "+answer",
        "@" <> server,
        hostname,
        to_string(type)
      ]

      case System.cmd("dig", args, stderr_to_stdout: true) do
        {output, 0} ->
          if String.contains?(output, "status: NOERROR") do
            records =
              output
              |> String.split("\n", trim: true)
              |> Enum.flat_map(fn line ->
                case String.split(line, ~r/\s+/, trim: true) do
                  [_host, _ttl, "IN", kind, value] when kind in ["A", "AAAA"] -> [value]
                  _ -> []
                end
              end)

            {:cont, {:ok, values ++ records}}
          else
            {:halt, {:error, :dns_status}}
          end

        _ ->
          {:halt, {:error, :dns_failed}}
      end
    end)
  end

  defp normalize_addresses(values) do
    values
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, acc} ->
      case :inet.parse_address(String.to_charlist(value)) do
        {:ok, address} -> {:cont, {:ok, [to_string(:inet.ntoa(address)) | acc]}}
        _ -> {:halt, {:error, :invalid_address}}
      end
    end)
    |> case do
      {:ok, addresses} -> {:ok, Enum.reverse(addresses)}
      error -> error
    end
  end

  defp router(action, instance, args) do
    adapter = Config.get(:router_adapter, __MODULE__)

    request = %{
      "action" => action,
      "hostname" => args["hostname"],
      "binding_id" => args["binding_id"],
      "instance_id" => instance["instance_id"],
      "placement_revision" => instance["placement_revision"]
    }

    adapter.request(
      if(args["target_hostname"],
        do: Map.put(request, "target_hostname", args["target_hostname"]),
        else: request
      )
    )
  end

  defp announce(progress, stage) do
    progress.(stage)
    :ok
  end

  defp ensure_origin(instance, hostname) do
    if is_binary(instance["project_dir"]) and
         File.regular?(Path.join(instance["project_dir"], "reservation.json")) do
      with {:ok, config} <- PublicSite.current(instance),
           origins <- Enum.uniq(config["origins"] ++ ["https://" <> hostname]),
           {:ok, _} <- PublicSite.apply(instance, %{config | "origins" => origins}) do
        :ok
      end
    else
      :ok
    end
  end

  defp verify_activated(_instance, hostname) do
    adapter = Config.get(:readiness_adapter, DelivestNode.Managed)
    if adapter.check(hostname, "site") == :ok, do: :ok, else: {:error, :new_site_unavailable}
  end

  defp apply_primary_if_needed(instance, config, hostname) do
    if config["primary_url"] == "https://" <> hostname do
      {:ok, config}
    else
      PublicSite.apply(instance, %{config | "primary_url" => "https://" <> hostname})
    end
  end

  defp normalize_activation_error({:error, %{} = reason}), do: {:error, reason}
  defp normalize_activation_error(_), do: {:error, %{"reason" => "domain activation failed"}}

  def request(payload) do
    path = Config.get(:router_socket, "/run/delivest-node/router.sock")

    case :gen_tcp.connect({:local, String.to_charlist(path)}, 0, [:binary, active: false], 10_000) do
      {:ok, socket} ->
        try do
          deadline = System.monotonic_time(:millisecond) + 300_000

          with :ok <- :gen_tcp.send(socket, Jason.encode!(payload) <> "\n"),
               {:ok, response} <- read_response(socket, <<>>, deadline),
               {:ok, decoded} <- Jason.decode(response) do
            case decoded do
              %{"ok" => result} -> {:ok, result}
              %{"error" => reason} -> {:error, %{"reason" => reason}}
              _ -> {:error, %{"reason" => "router returned an invalid response"}}
            end
          else
            _ -> {:error, %{"reason" => "host router unavailable"}}
          end
        after
          :gen_tcp.close(socket)
        end

      _ ->
        {:error, %{"reason" => "host router unavailable"}}
    end
  end

  defp read_response(socket, current, deadline) when byte_size(current) < 8192 do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    case :gen_tcp.recv(socket, 0, remaining) do
      {:ok, bytes} ->
        next = current <> bytes

        case :binary.match(next, "\n") do
          {index, _} -> {:ok, binary_part(next, 0, index)}
          :nomatch -> read_response(socket, next, deadline)
        end

      error ->
        error
    end
  end

  defp read_response(_, _, _), do: {:error, :response_too_large}
end
