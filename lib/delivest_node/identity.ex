defmodule DelivestNode.Identity do
  alias DelivestNode.{Config, Store}

  def load do
    case Store.read(path(), nil) do
      {:ok, %{"node_id" => id, "credential" => credential} = identity}
      when is_binary(id) and is_binary(credential) and byte_size(credential) > 0 ->
        {:ok, identity}

      {:ok, nil} ->
        :missing

      _ ->
        {:error, :invalid_identity}
    end
  end

  def ensure_registered do
    case load() do
      {:ok, identity} -> {:ok, identity}
      :missing -> register()
      error -> error
    end
  end

  def replace(node_id, credential) when is_binary(node_id) and is_binary(credential) do
    with {:ok, %{"node_id" => ^node_id}} <- load(),
         true <- byte_size(credential) >= 32,
         :ok <- Store.write(path(), %{"node_id" => node_id, "credential" => credential}) do
      :ok
    else
      _ -> {:error, :invalid_replacement}
    end
  end

  defp register do
    url = Config.get(:bastion_url)
    token = Config.get(:registration_token)

    with true <- is_binary(url) and is_binary(token) and byte_size(token) > 0,
         {:ok, endpoint} <- endpoint(url),
         {:ok, %{"node_id" => id, "credential" => credential} = identity} <-
           post(endpoint, token),
         true <- is_binary(id) and is_binary(credential) and byte_size(credential) > 0,
         :ok <- Store.write(path(), Map.take(identity, ["node_id", "credential"])) do
      {:ok, %{"node_id" => id, "credential" => credential}}
    else
      _ -> {:error, :registration_failed}
    end
  end

  defp endpoint(url) do
    uri = URI.parse(String.trim_trailing(url, "/"))

    if (uri.scheme == "https" and is_binary(uri.host)) or
         (uri.scheme == "http" and uri.host in ["localhost", "127.0.0.1", "::1"]) do
      {:ok, URI.to_string(%{uri | path: (uri.path || "") <> "/node/register"})}
    else
      {:error, :invalid_bastion_url}
    end
  end

  defp post(url, token) do
    body = Jason.encode!(%{"token" => token, "protocol_version" => 1})

    request =
      {String.to_charlist(url), [{~c"content-type", ~c"application/json"}], ~c"application/json",
       body}

    host = URI.parse(url).host

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      server_name_indication: String.to_charlist(host),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    options =
      if String.starts_with?(url, "https:"),
        do: [ssl: ssl, timeout: 10_000],
        else: [timeout: 10_000]

    case :httpc.request(:post, request, options, body_format: :binary) do
      {:ok, {{_, 200, _}, _, response}} -> Jason.decode(response)
      _ -> {:error, :registration_failed}
    end
  end

  defp path, do: Path.join(Config.state_dir(), "identity.json")
end
