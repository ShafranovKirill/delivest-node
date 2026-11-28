defmodule DelivestNode.ChannelTest do
  use ExUnit.Case, async: true

  test "maps Bastion HTTP URLs to WebSocket schemes" do
    assert DelivestNode.Channel.socket_uri("http://localhost:4000") ==
             "ws://localhost:4000/node/websocket"

    assert DelivestNode.Channel.socket_uri("https://example.org/base/") ==
             "wss://example.org/base/node/websocket"
  end
end
