import Config

if config_env() != :test do
  config :delivest_node,
    state_dir: System.get_env("DELIVEST_NODE_STATE_DIR", "/var/lib/delivest-node"),
    shared_docker: System.get_env("DELIVEST_NODE_SHARED_DOCKER", "1") != "0",
    bastion_url: System.get_env("BASTION_URL"),
    registration_token: System.get_env("DELIVEST_NODE_REGISTRATION_TOKEN"),
    disk_paths:
      System.get_env("DELIVEST_NODE_DISK_PATHS", "/var/lib/docker")
      |> String.split(",", trim: true)
end
