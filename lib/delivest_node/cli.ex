defmodule DelivestNode.CLI do
  @moduledoc "Local administrative functions called through the running release RPC."

  def register_base64(encoded) when is_binary(encoded) do
    with {:ok, json} <- Base.decode64(encoded),
         {:ok, attrs} <- Jason.decode(json) do
      DelivestNode.Registry.put(attrs)
    end
  end

  def replace_credential_base64(encoded) when is_binary(encoded) do
    with {:ok, json} <- Base.decode64(encoded),
         {:ok, %{"node_id" => id, "credential" => credential}} <- Jason.decode(json) do
      DelivestNode.Connection.replace_credential(id, credential)
    end
  end
end
