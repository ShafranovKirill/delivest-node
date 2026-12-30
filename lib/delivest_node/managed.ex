defmodule DelivestNode.Managed do
  @moduledoc "Resumable installation of one pinned, isolated release package."

  alias DelivestNode.{Compose, Config, Domains, Registry, Store}

  @hosts ~w(site admin api media)
  @uuid ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @hostname ~r/\A(?=.{1,253}\z)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\z/

  def valid_args?(args) when is_map(args) do
    required =
      ~w(release_url release_sha256 release_version gateway_port expected_addresses) ++
        Enum.map(@hosts, &(&1 <> "_hostname")) ++
        Enum.map(@hosts, &(&1 <> "_binding_id"))

    Enum.sort(Map.keys(args)) == Enum.sort(required) and
      release_url?(args["release_url"], args["release_version"]) and
      Regex.match?(~r/\A[0-9a-f]{64}\z/, args["release_sha256"]) and
      Regex.match?(~r/\A[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?\z/, args["release_version"]) and
      is_integer(args["gateway_port"]) and args["gateway_port"] in 1024..65535 and
      args["admin_hostname"] == args["api_hostname"] and
      args["admin_binding_id"] == args["api_binding_id"] and
      length(Enum.uniq(Enum.map(~w(site api media), &args[&1 <> "_binding_id"]))) == 3 and
      Enum.all?(@hosts, fn key ->
        Regex.match?(@hostname, args[key <> "_hostname"]) and
          Regex.match?(@uuid, args[key <> "_binding_id"])
      end) and
      length(Enum.uniq(Enum.map(~w(site api media), &args[&1 <> "_hostname"]))) == 3 and
      is_list(args["expected_addresses"]) and args["expected_addresses"] != [] and
      Enum.all?(args["expected_addresses"], fn value ->
        is_binary(value) and match?({:ok, _}, :inet.parse_address(String.to_charlist(value)))
      end)
  rescue
    _ -> false
  end

  def valid_args?(_), do: false

  defp release_url?(url, version) when is_binary(url) and is_binary(version) do
    uri = URI.parse(url)

    uri.scheme == "https" and uri.host == "github.com" and is_nil(uri.query) and
      uri.path ==
        "/ShafranovKirill/delivest/releases/download/v#{version}/delivest-deploy-#{version}.tar.gz"
  end

  defp release_url?(_, _), do: false

  def target(id, revision, args, registry \\ Registry) do
    with true <-
           is_binary(id) and Regex.match?(@uuid, id) and revision == 1 and valid_args?(args),
         :ok <- no_conflict(id, args["gateway_port"], registry),
         :ok <- same_reservation(id, args) do
      project_dir = Path.join([Config.state_dir(), "projects", id])

      {:ok,
       %{
         "instance_id" => id,
         "placement_revision" => revision,
         "project_name" => "delivest-" <> String.replace(id, "-", ""),
         "project_dir" => project_dir,
         "compose_files" => [Path.join(project_dir, "docker-compose.yml")],
         "env_file" => Path.join(project_dir, ".env"),
         "gateway_port" => args["gateway_port"]
       }}
    else
      _ -> {:error, :invalid_or_conflicting_installation}
    end
  end

  def create(instance, args, progress \\ fn _ -> :ok end) do
    dir = instance["project_dir"]
    reservation = Path.join(dir, "reservation.json")

    with :ok <- File.mkdir_p(dir),
         :ok <- File.chmod(dir, 0o700),
         :ok <- reserve(reservation, args),
         :ok <- checkpoint(dir, "reserved", progress),
         {:ok, manifest} <- install_package(instance, args),
         :ok <- checkpoint(dir, "package_verified", progress),
         :ok <- ensure_package_paths(instance),
         :ok <- ensure_env(instance, args, manifest),
         :ok <- Compose.pull_pinned_images(instance),
         {:ok, _} <- Registry.put(instance),
         :ok <- checkpoint(dir, "starting", progress),
         {:ok, _} <- Compose.up(instance, "never"),
         :ok <- checkpoint(dir, "started", progress),
         :ok <- wait_for_server(instance, 30),
         :ok <- checkpoint(dir, "initializing", progress),
         :ok <- setup(instance),
         :ok <- checkpoint(dir, "initialized", progress),
         :ok <- prepare_addresses(instance, args, progress),
         :ok <- checkpoint(dir, "routes_prepared", progress),
         :ok <- ready(instance, args),
         :ok <- check_storage(instance),
         :ok <- checkpoint(dir, "ready", progress) do
      {:ok,
       %{
         "instance_id" => instance["instance_id"],
         "project_name" => instance["project_name"],
         "gateway_port" => instance["gateway_port"],
         "release_version" => args["release_version"],
         "stage" => "ready",
         "urls" => Map.new(@hosts, &{&1, "https://" <> args[&1 <> "_hostname"]})
       }}
    else
      {:error, %{} = reason} -> {:error, reason}
      {:error, reason} -> {:error, %{"reason" => inspect(reason)}}
      other -> {:error, %{"reason" => inspect(other)}}
    end
  end

  def stage(instance) do
    with {:ok, %{"stage" => stage}} <-
           Store.read(Path.join(instance["project_dir"], "stage.json"), nil),
         true <-
           stage in ~w(reserved package_verified starting started initializing initialized routes_prepared ready cleaned) do
      stage
    else
      _ -> "absent"
    end
  end

  def cleanup_target(id, revision, args, registry \\ Registry) do
    with true <- args == %{"confirm_instance_id" => id, "remove_data" => false},
         {:ok, %{"gateway_port" => port} = reservation} <-
           Store.read(Path.join([Config.state_dir(), "projects", id, "reservation.json"]), nil),
         {:ok, instance} <- target(id, revision, reservation, registry),
         true <- instance["gateway_port"] == port,
         true <- stage(instance) != "ready" do
      {:ok, instance}
    else
      _ -> {:error, :cleanup_not_allowed}
    end
  end

  def cleanup(instance, progress \\ fn _ -> :ok end) do
    dir = instance["project_dir"]

    with true <- stage(instance) != "ready",
         {:ok, args} <- Store.read(Path.join(dir, "reservation.json"), nil),
         :ok <- stop_if_registered(instance),
         :ok <- release_if_registered(instance, args),
         :ok <- checkpoint(dir, "cleaned", progress) do
      {:ok,
       %{"cleaned" => true, "volumes_preserved" => true, "instance_id" => instance["instance_id"]}}
    else
      _ ->
        {:error,
         %{"reason" => "failed installation cleanup needs inspection; volumes were preserved"}}
    end
  end

  defp stop_if_registered(instance) do
    case Registry.get(instance["instance_id"]) do
      {:ok, _} ->
        case Compose.run_action(instance, "stop") do
          {:ok, _} -> :ok
          _ -> {:error, :stop_failed}
        end

      _ ->
        :ok
    end
  end

  defp release_addresses(instance, args) do
    Enum.reduce_while(~w(site api media), :ok, fn purpose, _ ->
      payload = %{
        "hostname" => args[purpose <> "_hostname"],
        "binding_id" => args[purpose <> "_binding_id"]
      }

      case Domains.run_action(instance, "domain_release", payload) do
        {:ok, _} -> {:cont, :ok}
        _ -> {:halt, {:error, :route_release_failed}}
      end
    end)
  end

  defp release_if_registered(instance, args) do
    case Registry.get(instance["instance_id"]) do
      {:ok, _} -> release_addresses(instance, args)
      _ -> :ok
    end
  end

  defp no_conflict(id, port, registry) do
    registered = Registry.list(registry)

    reservations =
      Path.join(Config.state_dir(), "projects")
      |> File.ls()
      |> case do
        {:ok, names} -> names
        _ -> []
      end
      |> Enum.reject(&(&1 == id))
      |> Enum.map(fn name ->
        Path.join([Config.state_dir(), "projects", name, "reservation.json"])
        |> Store.read(nil)
      end)

    if Enum.any?(registered, &(&1["instance_id"] != id and &1["gateway_port"] == port)) or
         Enum.any?(reservations, fn
           {:ok, %{"gateway_port" => ^port}} -> true
           _ -> false
         end),
       do: {:error, :port_reserved},
       else: :ok
  end

  defp same_reservation(id, args) do
    path = Path.join([Config.state_dir(), "projects", id, "reservation.json"])

    case Store.read(path, nil) do
      {:ok, nil} -> :ok
      {:ok, ^args} -> :ok
      _ -> {:error, :different_reservation}
    end
  end

  defp reserve(path, args) do
    case Store.read(path, nil) do
      {:ok, nil} -> Store.write(path, args)
      {:ok, ^args} -> :ok
      _ -> {:error, :different_reservation}
    end
  end

  defp checkpoint(dir, stage, progress) do
    case Store.write(Path.join(dir, "stage.json"), %{"stage" => stage}) do
      :ok ->
        progress.(stage)
        :ok

      error ->
        error
    end
  end

  defp install_package(instance, args) do
    script = Application.app_dir(:delivest_node, "priv/install-instance-package.py")
    path = Path.join(instance["project_dir"], "release")
    runner = Config.get(:runner, DelivestNode.Shell)

    case runner.cmd(
           "python3",
           [
             script,
             "--url",
             args["release_url"],
             "--version",
             args["release_version"],
             "--sha256",
             args["release_sha256"],
             "--destination",
             path
           ],
           []
         ) do
      {output, 0} ->
        output |> String.trim() |> Jason.decode()

      _ ->
        {:error, %{"reason" => "pinned release package could not be verified"}}
    end
  end

  defp ensure_env(instance, args, manifest) do
    path = instance["env_file"]

    if File.exists?(path) do
      :ok
    else
      random = fn bytes -> Base.encode16(:crypto.strong_rand_bytes(bytes), case: :lower) end
      site = args["site_hostname"]
      api = args["api_hostname"]
      media = args["media_hostname"]

      vars = %{
        "COMPOSE_PROJECT_NAME" => instance["project_name"],
        "GATEWAY_PORT" => to_string(instance["gateway_port"]),
        "DELIVEST_SERVER_IMAGE" =>
          "ghcr.io/shafranovkirill/delivest-server@" <> manifest["images"]["server"],
        "DELIVEST_CLIENT_IMAGE" =>
          "ghcr.io/shafranovkirill/delivest-client@" <> manifest["images"]["client"],
        "PHX_HOST" => api,
        "PHX_SERVER" => "true",
        "SECRET_KEY_BASE" => random.(64),
        "ADMIN_PASSWORD" => "Aa1!" <> random.(24),
        "ADMIN_LOGIN" => "admin123",
        "CLIENT_ORIGIN" => "https://" <> site,
        "DB_USER" => "delivest",
        "DB_PASSWORD" => random.(32),
        "DB_NAME" => "delivest",
        "DB_HOST" => "postgres",
        "S3_ACCESS_KEY" => random.(16),
        "S3_SECRET_KEY" => random.(32),
        "S3_HOST" => "s3",
        "S3_PUBLIC_HOST" => media,
        "S3_SCHEME" => "http://",
        "S3_PORT" => "8333",
        "S3_PUBLIC_SCHEME" => "https://",
        "S3_PUBLIC_PORT" => "443",
        "VITE_API_BASE_URL" => "https://" <> api,
        "APP_TIMEZONE" => "Europe/Moscow"
      }

      vars =
        if Compose.storage_volume_absent?(instance),
          do: Map.put(vars, "SEAWEEDFS_SMALL_DISK", "true"),
          else: vars

      content = Enum.map_join(vars, "\n", fn {key, value} -> key <> "=" <> value end) <> "\n"
      temp = path <> "." <> random.(8) <> ".new"

      with :ok <- File.write(temp, content, [:exclusive]),
           :ok <- File.chmod(temp, 0o600),
           :ok <- File.rename(temp, path) do
        :ok
      else
        error ->
          File.rm(temp)
          error
      end
    end
  end

  defp prepare_addresses(instance, args, progress) do
    Enum.reduce_while(~w(api media site), :ok, fn purpose, _ ->
      payload = %{
        "hostname" => args[purpose <> "_hostname"],
        "binding_id" => args[purpose <> "_binding_id"],
        "purpose" => purpose,
        "expected_addresses" => args["expected_addresses"]
      }

      case Domains.run_action(instance, "domain_prepare", payload, progress) do
        {:ok, %{"verified" => true}} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp ensure_package_paths(instance) do
    dir = instance["project_dir"]

    Enum.reduce_while(~w(docker-compose.yml deploy/nginx/gateway.conf.template), :ok, fn name,
                                                                                         _ ->
      source = Path.join([dir, "release", name])
      target = Path.join(dir, name)

      with {:ok, content} <- File.read(source),
           :ok <- File.mkdir_p(Path.dirname(target)),
           :ok <- same_or_absent(target, content),
           :ok <- File.write(target, content) do
        {:cont, :ok}
      else
        error -> {:halt, error}
      end
    end)
  end

  defp same_or_absent(path, expected) do
    case File.read(path) do
      {:ok, ^expected} -> :ok
      {:error, :enoent} -> :ok
      _ -> {:error, :package_files_changed}
    end
  end

  defp setup(instance) do
    case Compose.rpc(instance, "Delivest.Release.setup_managed()") do
      {:ok, _} -> :ok
      _ -> {:error, %{"reason" => "initial migrations or storage setup failed"}}
    end
  end

  defp wait_for_server(_instance, 0),
    do: {:error, %{"reason" => "server release did not become available"}}

  defp wait_for_server(instance, attempts) do
    case Compose.rpc(instance, "IO.puts(:ready)") do
      {:ok, output} when is_binary(output) ->
        if String.contains?(output, "ready") do
          :ok
        else
          Process.sleep(2_000)
          wait_for_server(instance, attempts - 1)
        end

      _ ->
        Process.sleep(2_000)
        wait_for_server(instance, attempts - 1)
    end
  end

  defp ready(_instance, args) do
    adapter = Config.get(:readiness_adapter, __MODULE__)

    if Enum.all?(~w(site api admin), fn purpose ->
         adapter.check(args[purpose <> "_hostname"], purpose) == :ok
       end),
       do: :ok,
       else: {:error, %{"reason" => "public site, API, or media readiness failed"}}
  end

  def check_storage(instance) do
    with {:ok, output} <- Compose.rpc(instance, "Delivest.Release.check_managed_storage()"),
         {:ok, checks} <- parse_rpc_json(output) do
      if Enum.all?(~w(public_upload public_read private_signed internal_endpoint), &checks[&1]) do
        :ok
      else
        {:error, %{"reason" => storage_failure_reason(checks["storage_error"])}}
      end
    else
      _ -> {:error, %{"reason" => "public or private object storage check failed"}}
    end
  end

  defp storage_failure_reason(stage) do
    Map.get(
      %{
        "public_internal_put" =>
          "public bucket internal PUT failed; check SeaweedFS storage and free disk",
        "private_internal_put" =>
          "private bucket internal PUT failed; check SeaweedFS storage and free disk",
        "public_signed_put" =>
          "public media signed PUT failed; check HTTPS media route and S3 access",
        "public_get" => "public media GET failed; check HTTPS media route",
        "private_signed_get" =>
          "private media signed GET failed; check signing and HTTPS media route",
        "private_anonymous_get" =>
          "private media anonymous GET was not denied; check bucket access policy",
        "media_url" => "media URL generation failed; check storage and public URL configuration"
      },
      stage,
      "public or private object storage check failed"
    )
  end

  def credentials(instance) do
    if stage(instance) == "ready" and
         File.regular?(Path.join(instance["project_dir"], "reservation.json")) and
         not File.regular?(credential_ack_path(instance)) do
      with {:ok, env} <- File.read(instance["env_file"]),
           %{"ADMIN_LOGIN" => login, "ADMIN_PASSWORD" => password} <-
             env
             |> String.split("\n", trim: true)
             |> Enum.map(&String.split(&1, "=", parts: 2))
             |> Enum.filter(&(length(&1) == 2))
             |> Map.new(fn [key, value] -> {key, value} end) do
        {:ok,
         %{
           "instance_id" => instance["instance_id"],
           "placement_revision" => instance["placement_revision"],
           "admin_login" => login,
           "admin_password" => password
         }}
      else
        _ -> {:error, :credentials_unavailable}
      end
    else
      :none
    end
  end

  def ack_credentials(instance) do
    if File.regular?(Path.join(instance["project_dir"], "reservation.json")) do
      Store.write(credential_ack_path(instance), %{"acknowledged" => true})
    else
      {:error, :unmanaged}
    end
  end

  defp credential_ack_path(instance), do: Path.join(instance["project_dir"], "bootstrap-ack.json")

  defp parse_rpc_json(output) do
    output
    |> String.split("\n", trim: true)
    |> Enum.reverse()
    |> Enum.find_value({:error, :rpc_output}, fn line ->
      case Jason.decode(line) do
        {:ok, value} when is_map(value) -> {:ok, value}
        _ -> nil
      end
    end)
  end

  def check(hostname, purpose) do
    path =
      case purpose do
        "api" -> "/ready"
        "admin" -> "/staff/auth/login"
        _ -> "/"
      end

    url = ~c"https://" ++ String.to_charlist(hostname) ++ String.to_charlist(path)

    ssl = [
      verify: :verify_peer,
      cacerts: :public_key.cacerts_get(),
      customize_hostname_check: [match_fun: :public_key.pkix_verify_hostname_match_fun(:https)]
    ]

    case :httpc.request(
           :get,
           {url, []},
           [timeout: 8_000, connect_timeout: 8_000, autoredirect: false, ssl: ssl],
           body_format: :binary
         ) do
      {:ok, {{_version, 200, _}, headers, body}} when purpose in ["site", "admin"] ->
        if html_response?(headers, body), do: :ok, else: {:error, :not_html}

      {:ok, {{_version, 200, _}, _headers, _body}} when purpose == "api" ->
        :ok

      _ ->
        {:error, :unreachable}
    end
  end

  defp html_response?(headers, body) do
    content_type =
      Enum.find_value(headers, "", fn
        {~c"content-type", value} -> to_string(value)
        _ -> nil
      end)

    String.contains?(String.downcase(content_type), "text/html") and
      (String.contains?(String.downcase(body), "<html") or
         String.contains?(String.downcase(body), "<!doctype"))
  end
end
