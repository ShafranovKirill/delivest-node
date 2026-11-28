import Config

if config_env() != :test do
  config :delivest_node,
    state_dir: System.get_env("DELIVEST_NODE_STATE_DIR", "/var/lib/delivest-node"),
    bastion_url: System.get_env("BASTION_URL"),
    registration_token: System.get_env("DELIVEST_NODE_REGISTRATION_TOKEN")
end
