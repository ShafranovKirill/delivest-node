# Ubuntu 24.04 host access and rollback

## Before changing a VM

1. Obtain approval for a maintenance window, confirm the provider console works and keep the original SSH session open. Record current firewall and cloud rules, systemd overrides, package versions, prior installer and archive digests. Back up SSH includes, jail files and existing units privately. Never paste credentials, environment files or full diagnostic output into tickets.
2. Identify the actual admin and Bastion source addresses after NAT, login names, ports, key fingerprints, monitoring sources and any IPv6 paths. Check the trusted host key separately. Verify key-only login from **both** clients in new sessions and confirm root or noninteractive sudo for the installer. Preserve required forced commands and key restrictions. Do not remove the last usable key.
3. Run this read-only check as root for each address and login, including root, IPv6 and relevant Match exceptions. Substitute real values. Include laddr, lport and actual resolved host where relevant. On an old release run the verified new checker from staging. A missing private cookie and external listeners are expected findings on an unconverted host.

       python3 -B /opt/delivest-node/deploy/host_check.py \
         --pid "$(systemctl show -p MainPID --value delivest-node.service)" \
         --context user=root,addr=192.0.2.1,host=admin,laddr=192.0.2.10,lport=22 \
         --keys /root/.ssh/authorized_keys --fingerprint "$EXPECTED_SHA256_FINGERPRINT"

   Use the SHA256: prefix. The check compares effective sshd settings, key file and fingerprint, ownership/modes and TCP sockets. Review AllowUsers, groups, revoked or expired keys, directory modes and key options separately. It cannot prove successful login or cloud reachability. Inspect sshd -T -C locally. For an EPMD-only check run with --epmd alone.
4. Review ss -lntp, epmd -names, service owners and socket activation. A shared external EPMD blocks bootstrap and startup. Do not kill it blindly. Contain external access at the provider first, including dynamic BEAM ports. Coordinate downtime with every dependent, stop registrations and restrict the owning service **and any socket unit** to loopback before restarting. For a standalone daemon use ERL_EPMD_ADDRESS=127.0.0.1. Verify both IP families. If others require external distribution, isolate Node on a separate host. Keep external restrictions through rollback.

## Node release

Pin the new installer and archive together in Bastion after CI and approval. Run preflight with the same arguments and --preflight-only, then install with the existing node ID and token on stdin. The Node SSH installer supports root or sudo -n. SSH, packet filters and jails are never applied by Node. Keep the existing identity, state and deployment directories. Repeat the check after restart and reboot. Compare bin/delivest_node pid with MainPID, check router health, timer, Bastion heartbeat and mobile registry. The server container has its own RPC configuration.

Registration, credential replacement and placement transfer need local distribution. The release and its RPC clients use delivest_node@127.0.0.1. The installer removes the distributed build cookie and Mix cookie arguments. OTP reads a fresh 0400 service-owned releases/.erlang.cookie from the otherwise root-controlled release. HOME for OTP points to releases, DOCKER_CONFIG stays under the service state directory. Use the installed launchers as delivest-node. Never copy a cookie into a command or log. A holder can execute code on this VM. The panel must only dispatch named operations. The router checks SO_PEERCRED, action, placement, binding and registered gateway before changing routes.

The docker group grants root-equivalent control despite systemd restrictions. Limit membership to trusted principals. To separate privileges, move Docker access to a dedicated executor with a credential-checked Unix socket, allowlisted typed requests, independent validation of exact IDs, labels and revisions immediately before each change, and bounded responses. Remove docker membership from the observer after migration. Never expose the daemon socket or arbitrary shell to the panel.

A failed replacement restores the prior release, units and environment. Check identity and service health again. On a first-install failure inspect the stopped installation and retry with the same ID. For a manual rollback restore the pinned prior pair and units in the window. Before starting 0.4.3 ensure the external firewall remains restrictive and set ERL_EPMD_ADDRESS=127.0.0.1 and ERL_AFLAGS="-kernel inet_dist_use_interface {127,0,0,1}" for the legacy service and clients. Verify listeners again. An unmodified legacy rollback can restore wildcard binds.

## Optional access profile, separate change

1. Work on private copies. Replace **every** documentation address in node.nft and sshd.local. Remove unused family allow rules, keep both drops. Include all trusted SSH and Zabbix sources. Adjust every port to the real listener, including ssh.socket. Keep Fail2ban exceptions narrow, usually fixed Bastion and break-glass addresses. No bans occur for exempt clients. Confirm the systemd journal backend and firewall action are installed.
2. Use new, unused paths only. Stage sshd.conf as /etc/ssh/sshd_config.d/00-delivest.conf and sshd.local as /etc/fail2ban/jail.d/99-delivest.local. Check Include order, existing overrides and Match blocks. Run sshd -t, repeat the effective checks for every context, run fail2ban-client -t and nft -c -f node.nft. Abort on any error or unexpected effective setting. Do not replace an existing delivest_access table.
3. With the console ready, reload ssh.service and test both new logins. Apply nft -f node.nft once, then reload the active Fail2ban service or start it and verify fail2ban-client status sshd. Retest both logins, denied sources, monitoring, HTTP, HTTPS and HTTP-01 from outside on both families. The table filters host input only. Check Docker forwarding, other tables and provider ACLs separately. Persist through the host's existing rules manager only after verification. Do not flush the ruleset. Recheck after reboot.
4. If access fails, use the provider console immediately. Remove only the new persistent include and table with nft delete table inet delivest_access, restore the previous jail configuration and service state, unban affected trusted addresses with fail2ban-client set sshd unbanip ADDRESS if necessary. Remove only the new SSH drop-in, restore backups, run sshd -t and systemctl reload ssh. Confirm both paths before closing the original session.

References include [EPMD](https://www.erlang.org/doc/apps/erts/epmd_cmd.html), [Erlang kernel](https://www.erlang.org/doc/apps/kernel/kernel_app.html) and [OpenSSH](https://man.openbsd.org/sshd_config).

## Reproduce

Run bash scripts/test-service.sh after scripts/build-release.sh. Pass the current archive followed by the pinned 0.4.3 archive to exercise the upgrade. The disposable container has an isolated network, no host mounts, NET_ADMIN for nft syntax and SYS_PTRACE for socket ownership. It runs actual BEAM, EPMD, router and CLI. Registration uses a fixture. Package installation, downloads, systemd, nginx, certbot and Docker CLI are simulated. No live firewall, login, ban, reboot or external traffic is tested.
