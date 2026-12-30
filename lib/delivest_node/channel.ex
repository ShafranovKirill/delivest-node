defmodule DelivestNode.Channel do
  use Slipstream, restart: :permanent

  alias DelivestNode.Config
  alias __MODULE__.{Commands, Heartbeat, MobileRegistry}

  def start_link(identity), do: Slipstream.start_link(__MODULE__, identity, name: __MODULE__)

  def socket_uri(base) do
    uri = URI.parse(String.trim_trailing(base, "/"))

    if uri.scheme == "http" and uri.host not in ["localhost", "127.0.0.1", "::1"],
      do: raise(ArgumentError, "Bastion requires HTTPS outside loopback")

    scheme =
      case uri.scheme do
        "http" -> "ws"
        "https" -> "wss"
        other -> other
      end

    URI.to_string(%{uri | scheme: scheme, path: (uri.path || "") <> "/node/websocket"})
  end

  @impl Slipstream
  def init(%{"node_id" => id, "credential" => credential}) do
    socket =
      new_socket()
      |> assign(
        node_id: id,
        topic: "node:" <> id,
        connected: false
      )
      |> Commands.init()
      |> MobileRegistry.init()

    {:ok,
     connect!(socket,
       uri: socket_uri(Config.get(:bastion_url)),
       headers: [{"x-delivest-node-token", credential}],
       reconnect_after_msec: jitter([1_000, 2_000, 5_000, 10_000, 30_000]),
       rejoin_after_msec: jitter([1_000, 5_000, 30_000])
     )}
  end

  @impl Slipstream
  def handle_connect(socket),
    do: {:ok, join(socket, socket.assigns.topic, join_payload())}

  @impl Slipstream
  def handle_join(_topic, reply, socket) do
    {:ok,
     socket
     |> assign(connected: true)
     |> Heartbeat.subscribe()
     |> Commands.push_pending_credentials()
     |> MobileRegistry.joined(reply)}
  end

  @impl Slipstream
  def handle_message(topic, "ping", %{"request_id" => id}, socket)
      when topic == socket.assigns.topic and socket.assigns.connected and is_binary(id) and
             byte_size(id) <= 64 do
    push(socket, topic, "pong", %{"request_id" => id})
    {:ok, socket}
  end

  def handle_message(topic, event, payload, socket)
      when topic == socket.assigns.topic and
             event in ["mobile_registry_ack", "mobile_registry_reconcile"] do
    MobileRegistry.handle_message(topic, event, payload, socket)
  end

  def handle_message(topic, event, payload, socket)
      when topic == socket.assigns.topic and socket.assigns.connected and
             event in ["command", "bootstrap_credentials_ack"] do
    Commands.handle_message(topic, event, payload, socket)
  end

  def handle_message(_topic, _event, _payload, socket), do: {:ok, socket}

  @impl Slipstream
  def handle_info({:sample, payload}, socket), do: Heartbeat.publish(payload, socket)

  def handle_info({:mobile_registry_poll, _} = message, socket),
    do: MobileRegistry.handle_info(message, socket)

  def handle_info({:domain_progress, _, _} = message, socket),
    do: Commands.handle_info(message, socket)

  def handle_info({:claimed, _, _} = message, socket), do: Commands.handle_info(message, socket)

  def handle_info({ref, _} = message, socket) when is_reference(ref),
    do: handle_task(ref, message, socket)

  def handle_info({:DOWN, ref, :process, _, _} = message, socket),
    do: handle_task(ref, message, socket)

  def handle_info(_message, socket), do: {:noreply, socket}

  defp handle_task(ref, message, %{assigns: %{running: running}} = socket)
       when is_map_key(running, ref),
       do: Commands.handle_info(message, socket)

  defp handle_task(_ref, message, socket), do: MobileRegistry.handle_info(message, socket)

  @impl Slipstream
  def handle_disconnect(_reason, socket), do: reconnect(disconnected(socket))

  @impl Slipstream
  def handle_topic_close(topic, _reason, socket),
    do: rejoin(disconnected(socket), topic, join_payload())

  defp disconnected(socket) do
    socket
    |> assign(connected: false)
    |> Commands.disconnected()
    |> MobileRegistry.disconnected()
  end

  defp jitter(delays), do: Enum.map(delays, &(&1 + :rand.uniform(div(&1, 4))))

  defp join_payload,
    do: %{
      "protocol_version" => 1,
      "capabilities" => [
        "mobile_registry_v1",
        "ping_v1",
        "protection_http_apply_v1",
        "protection_http_revoke_v1"
      ]
    }
end
