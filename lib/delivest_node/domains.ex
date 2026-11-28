defmodule DelivestNode.Domains do
  @moduledoc "Domain commands for one registered installation."

  alias DelivestNode.Config

  def run_action(instance, action, args, progress \\ fn _ -> :ok end)

  def run_action(instance, "domain_prepare", args, progress) do
    progress.("checking_dns")

    case check_dns(args["hostname"], args["expected_addresses"]) do
      :ok ->
        progress.("preparing_https")

        case router("prepare", instance, args) do
          {:ok, %{"verified" => true} = result} ->
            progress.("checking_https")
            {:ok, result}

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

  def inspect(instance, args), do: router("inspect", instance, args)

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

    adapter.request(%{
      "action" => action,
      "hostname" => args["hostname"],
      "binding_id" => args["binding_id"],
      "instance_id" => instance["instance_id"],
      "placement_revision" => instance["placement_revision"]
    })
  end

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
