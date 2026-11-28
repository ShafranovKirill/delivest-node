# Delivest Node

One host service connects to Bastion and controls registered Delivest Compose projects. Stage 1 accepts `status`, `stop`, and `start` commands for preprovisioned projects.

Build with Elixir 1.17 or newer and Erlang/OTP compatible with the build host:

```sh
mix deps.get
mix test
scripts/build-release.sh 0.1.0
```

The archive and SHA-256 file are written to `dist/`. Install the release at `/opt/delivest-node`, install `deploy/delivest-node.service`, and set `BASTION_URL` and a one-time `DELIVEST_NODE_REGISTRATION_TOKEN` in `/etc/delivest-node/environment`. Run `systemctl enable --now delivest-node` to start it and enable startup after reboot. The service registers once and stores its individual credential in `/var/lib/delivest-node/identity.json` with private permissions. Remove the one-time token from the environment after registration. `DELIVEST_NODE_STATE_DIR` overrides the state path.

Register each existing Compose project using a local JSON file:

```json
{
  "instance_id": "11111111-1111-4111-8111-111111111111",
  "placement_revision": 1,
  "project_name": "delivest_11111111",
  "project_dir": "/srv/delivest/11111111",
  "compose_files": ["/srv/delivest/11111111/docker-compose.yml"],
  "env_file": "/srv/delivest/11111111/.env",
  "gateway_port": 18080
}
```

Run `bin/register-instance instance.json` while the service is running. The command uses the release RPC, so state changes are serialized with incoming commands. An unchanged record can be registered again. A conflicting ID, Compose project name, or gateway port is rejected. The registered project must render services `gateway`, `server`, `client`, `postgres`, `s3`; the gateway port must be bound to loopback and the other services must have no published host ports. Node forces `COMPOSE_PROJECT_NAME` and `GATEWAY_PORT` for every Docker invocation.

The initial registration request is `POST /node/register` with a one-time token and protocol version 1. Subsequent traffic uses `/node/websocket` with the individual credential in `x-delivest-node-token` and topic `node:<node_id>`. Bastion sends commands with an operation ID, instance ID, and placement revision. Node writes the command journal before Docker runs. A repeated completed operation returns its saved result. After an interrupted action, Node checks the selected project and reports an unknown result when that check cannot prove completion.

`DELIVEST_NODE_DISK_PATHS` is an optional comma-separated list of host paths for disk metrics. It defaults to `/var/lib/docker`; the registered project directories are always included. Set it to the actual Docker data root when Docker uses a different path.

When Bastion rotates the node credential, place the new `node_id` and `credential` in a JSON file accessible to the service user with mode `0600`, then run `bin/replace-credential replacement.json` on the host. Node verifies the unchanged ID, stores the replacement credential, and reconnects with it. Bastion invalidates the old credential when issuing the replacement.
