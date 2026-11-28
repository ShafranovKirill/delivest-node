defmodule DelivestNode.CLI do
  @moduledoc "Local administrative functions called through the running release RPC."

  def register_base64(encoded) when is_binary(encoded) do
    with {:ok, json} <- Base.decode64(encoded),
         {:ok, attrs} <- Jason.decode(json) do
      DelivestNode.Registry.put(attrs)
    end
  end

  def replace_credential_file(encoded_path) when is_binary(encoded_path) do
    with {:ok, path} <- Base.decode64(encoded_path),
         true <- Path.type(path) == :absolute,
         {:ok, stat} <- File.stat(path),
         true <- stat.type == :regular and Bitwise.band(stat.mode, 0o077) == 0,
         {:ok, json} <- File.read(path),
         {:ok, %{"node_id" => id, "credential" => credential}} <- Jason.decode(json) do
      DelivestNode.Connection.replace_credential(id, credential)
    else
      _ -> {:error, :invalid_private_credential_file}
    end
  end
end
