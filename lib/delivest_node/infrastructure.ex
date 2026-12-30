defmodule DelivestNode.Infrastructure do
  @moduledoc "Host dependency checks reported with each heartbeat."

  alias DelivestNode.Config

  def collect do
    renewal = renewal_observation()
    certbot = certbot_status()

    checks = %{
      "docker_compose" => version_command?("docker", ["compose", "version"]),
      "nginx" => version_command?("nginx", ["-v"]),
      "certbot" => elem(certbot, 0),
      "dns" => version_command?("dig", ["-v"]),
      "router" => router_available?(),
      "renewal" => renewal["ok"]
    }

    check_errors =
      checks
      |> Enum.reject(fn {_check, ok} -> ok end)
      |> Map.new(fn
        {"certbot", false} -> {"certbot", elem(certbot, 1)}
        {"renewal", false} -> {"renewal", "Certificate renewal check failed"}
        {"router", false} -> {"router", "Host router is unavailable"}
        {check, false} -> {check, "Dependency check failed"}
      end)

    %{
      "ready" => Enum.all?(Map.values(checks), & &1),
      "checks" => checks,
      "check_errors" => check_errors,
      "renewal" => renewal
    }
  end

  defp certbot_status do
    case System.find_executable("certbot") do
      nil ->
        {false, "Certbot is not installed"}

      _ ->
        {output, status} = DelivestNode.Infrastructure.Cache.version("certbot", ["--version"])

        cond do
          status == 0 ->
            {true, nil}

          String.contains?(output, "No usable temporary directory") ->
            {false, "Certbot cannot use a temporary directory"}

          true ->
            {false, "Certbot failed inside the Node service"}
        end
    end
  rescue
    _ -> {false, "Certbot failed inside the Node service"}
  end

  defp command?(command, args) do
    {_output, status} = DelivestNode.Shell.cmd(command, args, timeout_seconds: 2)
    status == 0
  rescue
    _ -> false
  end

  defp version_command?(command, args) do
    {_output, status} = DelivestNode.Infrastructure.Cache.version(command, args)
    status == 0
  rescue
    _ -> false
  end

  def renewal_observation do
    path =
      Config.get(
        :router_renewal_status,
        "/var/lib/delivest-node-router/state/renewal-status.json"
      )

    case File.read(path) do
      {:ok, body} ->
        case Jason.decode(body) do
          {:ok,
           %{"ok" => ok, "checked_at" => checked_at, "certificates" => certificates} = status}
          when is_boolean(ok) and is_binary(checked_at) and is_map(certificates) ->
            %{
              "ok" => ok,
              "checked_at" => checked_at,
              "certificates" => certificates,
              "error" => if(is_binary(status["error"]), do: status["error"], else: nil)
            }

          _ ->
            %{
              "ok" => false,
              "checked_at" => nil,
              "certificates" => %{},
              "error" => "invalid renewal status"
            }
        end

      {:error, :enoent} ->
        %{"ok" => true, "checked_at" => nil, "certificates" => %{}, "error" => nil}

      _ ->
        %{
          "ok" => false,
          "checked_at" => nil,
          "certificates" => %{},
          "error" => "renewal status unavailable"
        }
    end
  end

  defp router_available? do
    path = Config.get(:router_socket, "/run/delivest-node/router.sock")

    if command?("systemctl", ["is-active", "--quiet", "delivest-node-router.service"]) do
      case :gen_tcp.connect(
             {:local, String.to_charlist(path)},
             0,
             [:binary, active: false],
             1_000
           ) do
        {:ok, socket} ->
          try do
            with :ok <- :gen_tcp.send(socket, "{\"action\":\"health\"}\n"),
                 {:ok, reply} <- :gen_tcp.recv(socket, 0, 1_000),
                 {:ok, %{"ok" => %{"ready" => true}}} <- Jason.decode(String.trim(reply)) do
              true
            else
              _ -> false
            end
          after
            :gen_tcp.close(socket)
          end

        _ ->
          false
      end
    else
      false
    end
  end
end
