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

## Local observation and command recovery

Observation starts before registration and runs every 30 seconds. A join requests a fresh sample. A missing Bastion connection never stops a Compose project. The watchdog checks the local observer every five seconds and restarts that observer if a progress call takes over 35 seconds. It leaves the node service and application containers running. Run `python3 scripts/test-managed-stop-fence.py` with a cached alpine:latest image to exercise this on two disposable projects. The drill shortens the watchdog call to 100 ms.

Protocol v1 retains ping_v1 for channel responsiveness. Older peers can use heartbeat without ping. Compare sampled_at with receipt time. Each metrics.observations entry identifies an instance and placement revision. Its observation.age_ms measures time since the last successful local check at sample generation, or null until one succeeds in this observer. Investigate deadline, guard_unavailable, compose_unavailable or placement_changed before acting. Docker running describes container state only. The node leaves readiness and external reachability unknown. Bastion checks the public API /ready response and site separately.

Six concurrent sample tasks have six seconds each. New probes stop after 18 seconds, leaving up to six seconds to finish. Compose reads, version checks and df use two seconds, guard Docker calls three seconds, with a five-second kill grace for the underlying timeout utility. A killed CLI cannot cancel work already accepted by the daemon. Reconcile actual policy before retrying.

RestartGuard tracks the last three observed increments in (now − 300 seconds, now]. Docker exposes counts, so the timestamp is the observation time. First sight of a container establishes a baseline. A replacement keeps recent observed increments for that service. A gap of at least 300 seconds, backwards clock change or new placement revision starts a new baseline. A trip survives all these cases, missing services and restarts of Node. Existing fixed-window entries use window_started as the estimate for prior events. A trip persists a count of three and disables automatic restarts without killing a running process. Inspect logs and correct the cause before issuing an explicit start. Only successful start clears the guard. Stop disables restarts on every managed service and verifies the fence.

Each placement runs one command at a time. Status, diagnostics, start and stop share three light slots. Other operations share one heavy slot. At most 16 jobs wait without acknowledgement. Overflow returns an error before ACK. Disconnection drops waiting jobs. For work already claimed, reconnect with the same operation ID and arguments. The worker saves the result before delivery. Reconcile unknown outcomes against the journal and actual project state before authorizing any new operation. Local logs report wait_ms and execution_ms separately.

For an approved upgrade follow [the host procedure](deploy/access/README.md). Drain commands first, preserve identity, the operations directory and each restart_guard.json, and verify offline collection, sample age, ping where supported and actual restart policies. For rollback use the prior verified archive and retained state. Older agents read the retained window_started, window_restarts and tripped fields, but resume fixed windows and require a join to begin observation. Verify every tripped or stopped service still has restart=no. Never delete guard or journal files to clear an alert.

### Shared Docker observation and mobile registry

The observer lists Compose containers on every heartbeat and inspects registered IDs in a batch. Status and RestartGuard share that reading. Docker events flag races during collection. Startup, stream loss, malformed events and the five-minute deadline trigger full reconciliation. A silent omission is covered by the next inventory. Investigate repeated full scans and inspect failures before increasing concurrency. The configuration cache applies only to observation. Commands validate their inputs independently. Dependency versions expire after five minutes. Router health and renewal state are read each cycle.

Each heartbeat includes `metrics.external_calls`. Rows group completed Shell calls since the previous sample by allowlisted type and outcome, with a count and cumulative duration in milliseconds. Concurrent calls overlap. These counters include command and registry work and exclude the long-lived event stream. Missing tools can produce a failed attempt without spawning a process. For CPU comparisons measure the service cgroup including CLI children, dockerd and project cgroups independently over the same interval.

With `mobile_registry_v1`, Node polls every five minutes with at most two simultaneous exports. An outstanding snapshot is retried after 30 seconds. A new poll reads current data even after a lost ACK. Check `mobile_registry.pending_age_ms` in the instance summary and compare the placement revision, registry revision and generation before diagnosing a stuck delivery. A targeted reconciliation requests the selected instance.

For an approved rollout, keep the previous archive, verify the first full sample and a warm sample, then check for unknown placements and unexpected guard changes. To disable shared Docker observation, set `DELIVEST_NODE_SHARED_DOCKER=0` in the service environment and restart Node during an approved window. This also disables the event stream. Verify individual project checks and restart policies. Remove the override and restart to re-enable. For a regression in the registry scheduler or host checks, follow the archive rollback procedure above. Do not clear the journal or project state.

### HTTP and SSH protection observation

Heartbeat `metrics.protection` reports the SSH fail2ban jail state, HTTP mode, active ban IDs and node-wide login/OTP request counts from the previous five minutes of the existing Nginx access log. An unreadable log reports `auth_log_unavailable`; an unavailable router or SSH jail reports `unknown`, never a healthy zero. Counts are based on the newest 1 MB of the combined log, so busy hosts can undercount. The default log format cannot identify the franchise reliably. The ban list is capped to 20 entries and 4 KB; a new enforced ban is rejected if its ID would be hidden from this list. Older oversized sets remain readable and revocable by ID. Compare `http.active_bans` and `bans_truncated` before treating the list as complete. No client IP is sent in heartbeat or command results.

HTTP enforcement is off by default. Bastion commands may record an observed candidate but cannot block traffic. The only route policies are `staff_login` (`/staff/auth/log_in`) and `client_otp` (`/client/auth/call` and its one-segment `/confirm` route). A domain policy covers only these authentication routes; webhooks, ACME and other site traffic stay open. Nginx uses `$remote_addr`, not the caller's `X-Forwarded-For`, for a deny. A configured Nginx real-IP rewrite blocks enforcement pending separate proxy-chain review. Public client IPs, an explicit trusted/operator CIDR list, owned active domain, matching instance/revision, fixed reason/source, and expiry within one hour are required. The router owns the state and reloads only its managed site. The Node journal deduplicates by operation ID; a conflicting replay is rejected.

For a separately approved rollout, first verify that Nginx sees the client as the direct network peer and identify shared NAT addresses, operators, trusted proxies, webhook senders and ACME paths. Add the necessary address exclusions, then test only one direct-peer authentication route before enabling more policies. A shared NAT address affects every user behind it; proxy-derived client addresses require a separate trust-chain review. Put `Environment=DELIVEST_HTTP_PROTECTION_ENFORCE=1` and `Environment=DELIVEST_HTTP_PROTECTION_TRUSTED=<verified CIDRs>` in a **separate** systemd drop-in for `delivest-node-router.service`. The installer rewrites `/etc/delivest-node/router-environment`, so do not put this override there. While idle, the router checks expiry every ten seconds; a busy router checks after its current request or reload finishes, so deny removal can be delayed. If the router is down, startup reconciles expiry and rewrites managed routes. Revocation is limited to the owning placement and ban ID. To turn enforcement off, remove the drop-in, reload systemd and restart only the router in an approved window. Startup rewrites its managed routes without deny rules and changes active records to observed; verify the generated Nginx configuration and a login. Retain the state file and operation journal for audit and replay. No host firewall interface is exposed.

The local protection state retains at most 500 records across active, observed, revoked and expired bans. At that limit new records fail with `protection history capacity reached`; status, expiry and revocation of existing IDs continue. Archive the state and operation journal for audit, then use a reviewed maintenance procedure to remove only inactive records before accepting more bans. There is no automatic history purge.
