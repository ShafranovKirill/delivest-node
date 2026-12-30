import Config

config :delivest_node,
  state_dir: Path.join(System.tmp_dir!(), "delivest-node-test-#{System.pid()}"),
  heartbeat_auto_sample: false,
  shared_docker: false,
  bastion_url: nil,
  registration_token: nil
