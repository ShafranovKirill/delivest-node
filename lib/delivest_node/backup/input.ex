defmodule DelivestNode.Backup.Input do
  @moduledoc "Input validation for backup destinations against the configured Bastion."
  alias DelivestNode.Config

  def valid_upload_url?(url, id) when is_binary(url) and is_binary(id) do
    uri = URI.parse(url)
    bastion = Config.get(:bastion_url) |> to_string() |> URI.parse()

    uri.scheme in ["https", "http"] and is_binary(uri.host) and
      (uri.scheme == "https" or uri.host in ["localhost", "127.0.0.1", "::1"]) and
      {uri.scheme, uri.host, uri.port} == {bastion.scheme, bastion.host, bastion.port} and
      is_nil(uri.userinfo) and is_nil(uri.fragment) and is_nil(uri.query) and
      uri.path == "/agent/backups/snapshots/#{id}" and safe_curl_value?(url)
  end

  def valid_upload_url?(_, _), do: false

  def safe_curl_value?(value), do: String.match?(value, ~r/\A[A-Za-z0-9._~:\/%\[\]@+-]+\z/)
end
