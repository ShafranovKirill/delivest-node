# Delivest Node

One host service connects to Bastion and controls registered Delivest Compose projects. It provisions franchises from pinned release packages, manages routes and HTTPS, and takes full snapshots of managed installations.

See [Host access and rollback](deploy/access/README.md) before upgrading an existing host. The SSH, nftables and Fail2ban templates are opt-in.

Build with Elixir 1.17 or newer and Erlang/OTP compatible with the build host:

```sh
mix deps.get
mix test
scripts/build-release.sh 0.4.0
```

The archive and SHA-256 file are written to `dist/`. CI builds the deployable Linux archive on Ubuntu 24.04 amd64; an archive built locally on another distribution is only a packaging smoke check and does not establish target-host ABI compatibility. The installer is `deploy/install-node.sh` and is also included in the archive. The caller pins the installer's SHA-256 as well as the archive's SHA-256, downloads the installer over HTTPS, verifies it, and runs it as root. The one-time token is sent on standard input, never in command arguments:

```sh
deploy/install-node.sh --node-id <UUID> \
  --archive-url https://artifacts.example/delivest-node-0.4.0-linux-amd64.tar.gz \
  --archive-sha256 <64-hex-digest> --version 0.4.0 \
  --bastion-url https://bastion.example --cert-email ops@example.org
```

The supported host is a clean Ubuntu 24.04 amd64 machine with root access, at least 2 GiB RAM and 10 GiB free disk, working outbound HTTPS and public ports 80/443. Bootstrap requires `curl`, `iproute2`, Python 3, and CA certificates. The installer checks port/Nginx conflicts and then installs Ubuntu packages `docker.io`, `docker-compose-v2`, `nginx`, `certbot`, `dnsutils`, and supporting tools. It accepts the Ubuntu 24.04 Nginx 1.24.x and Certbot 2.9.x package series, with distribution security updates within those series; a changed major/minor series requires explicit compatibility review. It installs `delivest-node.service`, `delivest-node-router.service`, and a twice-daily certificate renewal timer. A retry with the same node ID uses the existing state and keeps an existing individual credential. A different node ID is rejected. The service registers once and stores its credential in `/var/lib/delivest-node/identity.json`; the installer removes the one-time token from its environment after registration or failed install. `DELIVEST_NODE_STATE_DIR` overrides the state path for local testing only.

The root router listens on `/run/delivest-node/router.sock`, accepts only the `delivest-node` Unix user, and independently checks the instance ID and placement revision in the local registry. It uses the registry gateway port. Router state and HTTP-01 files live in `/var/lib/delivest-node-router`. Each hostname has its own Certbot lineage and Nginx route. Domain preparation checks public A and AAAA through Cloudflare and Google DNS, stages an HTTP-01 webroot, validates the certificate name and key, applies HTTPS only after `nginx -t`, and checks the external route including its `X-Delivest-Binding-Id` header. Failed config or route checks restore the previous config. Renewal checks only active managed hostnames. An error is reported in heartbeat infrastructure checks.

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

Stage 2 local checks: `mix test`, `python3 -m unittest discover -s test -p 'test_*.py'`, `bash -n deploy/install-node.sh`, and `scripts/build-release.sh 0.2.0`. The clean-server SSH install, reboot reconnection, real REG.RU zone, public DNS propagation and Let's Encrypt issuance require an isolated test server and zone; these acceptance checks have not been run locally.

## Managed snapshots and recovery

A full snapshot quiesces only its target Compose project and includes PostgreSQL, SeaweedFS, public site state, the instance backup volume and the pinned deployment configuration. Node returns a previously running project to service before uploading. Bastion encrypts the archive and stores it outside the node.

For an isolated recovery, fetch the decrypted snapshot and its recorded plaintext SHA-256 through Bastion. On a Docker host with the pinned PostgreSQL helper image available, run:

```sh
python3 priv/restore-instance.py /secure/snapshot.tar.gz \
  --sha256 <recorded-plaintext-sha256> --output /secure/new-recovery-directory
```

The command verifies the archive and stages four fresh Docker volumes named in `recovery.json`. It assigns a new local recovery project name and retains the source franchise ID, placement revision, release and recovery point in the report. The staged project files include the original secrets. Restrict the directory to the operator. Containers, workers and traffic routing require a separate activation step. For a release installation, the recovery helper is in the `priv` directory of the versioned `delivest_node` application under `lib/`.

Run `python3 scripts/test-managed-recovery.py` with Docker and AWS CLI to rehearse PostgreSQL and SeaweedFS restoration into fresh volumes after loss of the source project. The drill uses synthetic data, a separate neighboring PostgreSQL and loopback-only S3 ports. It verifies a database row and its linked object bytes and rejects the wrong archive checksum.

## Managed operations

Bastion pins the release archive and its SHA-256 for each update. The deployment archive must carry a passed compatibility declaration for the exact installed predecessor. Node keeps update checkpoints in the project directory and returns an unknown outcome if migration completion cannot be verified.

For placement transfer, use `priv/stage-placement-transfer.py` on the target host with the IDs, revision, port and checksum issued by Bastion. Run it under the Node service user. Register its output with the local Node release RPC, then use `DelivestNode.Transfer.prepare_base64/1` with Bastion's prepared route request after the source has been fenced and DNS points to the target.

`priv/verify-recovery-ssh.py` can run as a forced SSH command on a separate verifier host. It accepts `verify <sha256> <instance-id>` and an archive on standard input. The host needs Docker and the pinned PostgreSQL helper image. Verification runs without application services or a network and prints one JSON result.
