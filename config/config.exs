import Config

config :delivest_node,
  state_dir: "/var/lib/delivest-node",
  bastion_url: nil,
  registration_token: nil,
  heartbeat_ms: 30_000,
  runner: DelivestNode.Shell

import_config "#{config_env()}.exs"
