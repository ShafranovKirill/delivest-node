defmodule DelivestNode.Infrastructure do
  @moduledoc "Host dependency checks reported with each heartbeat."

  alias DelivestNode.Config

  def collect do
    renewal = renewal_observation()

    checks = %{
      "docker_compose" => command?("docker", ["compose", "version"]),
      "nginx" => command?("nginx", ["-v"]),
      "certbot" => command?("certbot", ["--version"]),
      "dns" => command?("dig", ["-v"]),
      "router" => router_available?(),
      "renewal" => renewal["ok"]
    }

    %{"ready" => Enum.all?(Map.values(checks), & &1), "checks" => checks, "renewal" => renewal}
  end

  defp command?(command, args) do
    {_output, status} = System.cmd(command, args, stderr_to_stdout: true)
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
