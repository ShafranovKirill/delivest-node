defmodule DelivestNode.Update.Input do
  @moduledoc "Pure input validation for update operations."
  @sha ~r/\A[0-9a-f]{64}\z/
  @version ~r/\A(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\z/
  def valid_args?(
        %{"release_url" => url, "release_sha256" => sha, "release_version" => version} = args
      ) do
    map_size(args) == 3 and is_binary(sha) and Regex.match?(@sha, sha) and
      is_binary(version) and Regex.match?(@version, version) and
      url ==
        "https://github.com/ShafranovKirill/delivest/releases/download/v#{version}/delivest-deploy-#{version}.tar.gz"
  end

  def valid_args?(_), do: false
end
