import Config

config :delivest_node,
  state_dir:
    Path.join(System.tmp_dir!(), "delivest-node-test-#{System.get_env("USER") || "unknown"}"),
  bastion_url: nil,
  registration_token: nil
