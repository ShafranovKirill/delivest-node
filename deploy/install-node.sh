#!/usr/bin/env bash
set -euo pipefail
umask 077

die() { printf 'Node install: %s\n' "$1" >&2; exit 1; }
node_id= archive_url= archive_sha256= version= bastion_url= cert_email= preflight_only=0
while (($#)); do
  case "$1" in
    --node-id|--archive-url|--archive-sha256|--version|--bastion-url|--cert-email)
      (($# >= 2)) || die "missing option value"
      case "$1" in
        --node-id) node_id=$2 ;;
        --archive-url) archive_url=$2 ;;
        --archive-sha256) archive_sha256=$2 ;;
        --version) version=$2 ;;
        --bastion-url) bastion_url=$2 ;;
        --cert-email) cert_email=$2 ;;
      esac
      shift 2 ;;
    --preflight-only) preflight_only=1; shift ;;
    *) die "unsupported option" ;;
  esac
done

[[ $EUID == 0 ]] || die "root access required"
command -v flock >/dev/null 2>&1 || die "flock is required for installation locking"
if ((!preflight_only)); then
  exec 9>/run/lock/delivest-node-install.lock
  flock -n 9 || die "another Node installation is in progress"
fi
[[ $node_id =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || die "invalid node ID"
[[ $archive_url =~ ^https://[a-zA-Z0-9.-]+(/[a-zA-Z0-9._~/%-]*)?$ ]] || die "HTTPS archive URL required"
[[ $archive_sha256 =~ ^[0-9a-f]{64}$ ]] || die "invalid archive checksum"
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "invalid version"
[[ $bastion_url =~ ^https://[a-zA-Z0-9.-]+(:[0-9]+)?(/[a-zA-Z0-9._~/%-]*)?$ ]] || die "HTTPS Bastion URL required"
[[ $cert_email =~ ^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$ ]] || die "certificate email required"
printf 'STAGE=preflight\n'
command -v curl >/dev/null 2>&1 || die "curl is required for bootstrap"
command -v python3 >/dev/null 2>&1 || die "Python 3 is required for safe archive extraction"
# Standalone bootstrap runs before the release (and its host_check.py) exists.
command -v ss >/dev/null || die "iproute2 is required to inspect EPMD"
epmd=$(ss -H -ltn 'sport = :4369') || die "cannot inspect EPMD"
if ! awk 'NF && $4 !~ /^(127[.]0[.]0[.]1|\[::1\]):4369$/ {exit 1}' <<<"$epmd"; then
  die "external EPMD/4369: identify shared users, restrict EPMD to loopback and restart separately"
fi
[[ $(uname -m) == x86_64 ]] || die "only amd64 supported"
. /etc/os-release
[[ ${ID:-} == ubuntu && ${VERSION_ID:-} == 24.04 ]] || die "only Ubuntu 24.04 supported"
[[ $(awk '/MemTotal:/ {print int($2/1024)}' /proc/meminfo) -ge 1800 ]] || die "at least 2 GiB RAM required"
[[ $(df -Pm / | awk 'NR==2 {print $4}') -ge 10240 ]] || die "at least 10 GiB free disk required"
[[ ! -e /var/lib/delivest-node/install-node-id || $(cat /var/lib/delivest-node/install-node-id) == "$node_id" ]] || die "another node owns this server"
[[ ! -e /opt/delivest-node || -e /var/lib/delivest-node/install-node-id ]] || die "existing installation is not managed by this installer"
if [[ ! -e /var/lib/delivest-node/install-node-id ]]; then
  if command -v nginx >/dev/null 2>&1 || [[ -e /etc/nginx/nginx.conf ]]; then
    die "existing Nginx requires manual conflict resolution"
  fi
  if command -v ss >/dev/null 2>&1 && ss -ltnH '( sport = :80 or sport = :443 )' | grep -q .; then
    die "ports 80 or 443 are occupied"
  fi
fi
curl --location --proto '=https' --proto-redir '=https' --fail --silent --show-error --head --max-time 10 "$archive_url" >/dev/null || die "archive is unreachable"
curl --location --proto '=https' --proto-redir '=https' --fail --silent --show-error --head --max-time 10 "$bastion_url" >/dev/null || die "Bastion is unreachable"
if ((preflight_only)); then
  printf 'Node preflight passed\n'
  exit 0
fi

# Keep the token only in this process and a root-only file until registration.
IFS= read -r registration_token || die "registration token is required on stdin"
[[ $registration_token =~ ^[A-Za-z0-9_-]{32,256}$ ]] || die "invalid registration token"
printf 'STAGE=download\n'
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl --location --proto '=https' --proto-redir '=https' --fail --silent --show-error --max-time 300 "$archive_url" -o "$work/release.tar.gz"
printf '%s  %s\n' "$archive_sha256" "$work/release.tar.gz" | sha256sum --check --status || die "archive checksum mismatch"
mkdir "$work/unpacked"
python3 - "$work/release.tar.gz" "$work/unpacked" <<'PY'
import pathlib, sys, tarfile
archive, destination = sys.argv[1:]
with tarfile.open(archive, "r:gz") as tar:
    for member in tar.getmembers():
        path = pathlib.PurePosixPath(member.name)
        if not path.parts or path.parts[0] != "delivest_node" or ".." in path.parts or path.is_absolute():
            raise SystemExit("unsafe release path")
        if not (member.isfile() or member.isdir() or member.issym() or member.islnk()):
            raise SystemExit("unsafe release member")
    tar.extractall(destination, filter="data")
PY
[[ -x $work/unpacked/delivest_node/bin/delivest_node ]] || die "archive lacks Node release"
[[ -f $work/unpacked/delivest_node/deploy/router.py ]] || die "archive lacks routing helper"
[[ -d $work/unpacked/delivest_node/releases/$version ]] || die "archive version does not match request"

release=$work/unpacked/delivest_node
[[ -f $release/deploy/host_check.py ]] || die "archive lacks host checks"
python3 -B "$release/deploy/host_check.py" --epmd
# Mix normally passes the artifact cookie on the command line. Use OTP's
# private cookie file instead, rotated for each install, including upgrades.
launcher=$release/bin/delivest_node
grep -q -- '--cookie "$RELEASE_COOKIE"' "$launcher" || die "unsupported release launcher"
sed -i '/^RELEASE_COOKIE=/d; /^export RELEASE_COOKIE/d; s/--cookie "$RELEASE_COOKIE" //g' "$launcher"
! grep -q 'RELEASE_COOKIE\|--cookie' "$launcher" || die "unexpected release cookie handling"
rm "$release/releases/COOKIE"
printf '\nexport HOME="$RELEASE_ROOT/releases"\n' >> "$release/releases/$version/env.sh"

# Release archives are built on other hosts and may carry 0700 directories or a wider
# umask, while the service owns no file in the release. Root keeps ownership; the
# service group may enter every directory and read files, and execute only binaries.
normalize_release() {
  local root=$1
  python3 - "$root" <<'PY'
import os, pathlib, sys

root = pathlib.Path(sys.argv[1])
for directory, dirs, files in os.walk(root):
    os.chmod(directory, 0o750)
    for name in files:
        path = pathlib.Path(directory) / name
        if path.is_symlink():
            continue
        executable = bool(path.stat().st_mode & 0o100)
        os.chmod(path, 0o750 if executable else 0o640)
PY
  chown -R --no-dereference root:delivest-node "$root"
  [[ -z $(find "$root" \( -type f -o -type d \) -perm /022 -print -quit) ]] ||
    die "release contains group- or world-writable paths"
  [[ -z $(find "$root" \( -type f -o -type d \) ! -user root -print -quit) ]] ||
    die "release contains paths owned by another user"
}

# Prove the service can enter the working directory, execute the release script and
# read the application and boot file, and that it cannot write into the release.
probe_release_access() {
  local dir=$1
  local app
  app=$(find "$dir/lib" -maxdepth 3 -name delivest_node.app -print -quit)
  [[ -n $app ]] || return 1
  runuser -u delivest-node -- bash -c '
    cd "$1" && test -x bin/delivest_node && test -r "$2" && test -r "$1/releases/$3/start.boot"
  ' _ "$dir" "$app" "$version" &&
    ! runuser -u delivest-node -- test -w "$dir"
}

# A verified archive commits this node ID before any package mutation. A retry
# after apt or systemd interruption therefore recognizes its own Nginx.
if [[ ! -d /var/lib/delivest-node ]]; then
  install -d -m 0700 -o root -g root /var/lib/delivest-node
fi
printf '%s\n' "$node_id" > /var/lib/delivest-node/install-node-id
chmod 0600 /var/lib/delivest-node/install-node-id

export DEBIAN_FRONTEND=noninteractive
printf 'STAGE=packages\n'
apt-get update -qq
apt-get install -y -qq docker.io docker-compose-v2 nginx certbot python3 curl openssl dnsutils
docker compose version >/dev/null || die "Docker Compose is unavailable"
nginx_version=$(nginx -v 2>&1) || die "Nginx is unavailable"
[[ $nginx_version =~ nginx/1\.24\.[0-9]+ ]] || die "unsupported Nginx version (expected Ubuntu 1.24.x)"
certbot_version=$(certbot --version) || die "Certbot is unavailable"
[[ $certbot_version =~ ^certbot\ 2\.9\.[0-9]+ ]] || die "unsupported Certbot version (expected Ubuntu 2.9.x)"
id -u delivest-node >/dev/null 2>&1 || useradd --system --home /var/lib/delivest-node --shell /usr/sbin/nologin delivest-node
usermod -aG docker delivest-node
chown delivest-node:delivest-node /var/lib/delivest-node
chmod 0700 /var/lib/delivest-node
if [[ ! -d /srv/delivest ]]; then
  install -d -m 0700 -o delivest-node -g delivest-node /srv/delivest
fi
install -d -m 0700 -o root -g root /etc/delivest-node
# Certbot and every unit that runs it keep their temporary files here: the units use
# a read-only filesystem, and /tmp is not part of the service namespace.
install -d -m 0700 -o delivest-node -g delivest-node /var/lib/delivest-node/tmp
install -d -m 0700 -o root -g root /etc/letsencrypt /var/lib/letsencrypt /var/log/letsencrypt
install -d -m 0755 -o root -g root /var/log/nginx
install -d -m 0755 -o root -g root /etc/nginx/conf.d/delivest-node
if [[ -e /etc/nginx/conf.d/delivest-node.conf ]] &&
   [[ $(cat /etc/nginx/conf.d/delivest-node.conf) != 'include /etc/nginx/conf.d/delivest-node/*.conf;' ]]; then
  die "Nginx include is owned by another service"
fi
printf 'include /etc/nginx/conf.d/delivest-node/*.conf;\n' > /etc/nginx/conf.d/delivest-node.conf
install -d -m 0755 -o root -g root /var/lib/delivest-node-router /var/lib/delivest-node-router/acme
install -d -m 0700 -o root -g root /var/lib/delivest-node-router/tmp
install -d -m 0750 -o root -g delivest-node /var/lib/delivest-node-router/state

# Allow the service to traverse the staging parent while its files stay root-owned.
chgrp delivest-node "$work" "$work/unpacked"
chmod 0750 "$work" "$work/unpacked"
normalize_release "$work/unpacked/delivest_node"
openssl rand -hex 32 > "$release/releases/.erlang.cookie"
chmod 0400 "$release/releases/.erlang.cookie"
chown delivest-node:delivest-node "$release/releases/.erlang.cookie"
probe_release_access "$work/unpacked/delivest_node" ||
  die "the Node service cannot read the unpacked release"

if [[ -e /var/lib/delivest-node/identity.json ]]; then
  python3 - "$node_id" <<'PY'
import json, sys
if json.load(open('/var/lib/delivest-node/identity.json'))['node_id'] != sys.argv[1]:
    raise SystemExit('identity belongs to another node')
PY
fi

# Preserve the previous release and configuration until every service is started.
printf 'STAGE=release\n'
rollback_install() {
  if [[ ${installed:-0} != 1 && ${replacement_started:-0} == 1 ]]; then
    systemctl stop delivest-node.service delivest-node-renew.timer delivest-node-renew.service delivest-node-router.service 2>/dev/null || true
    if [[ -d $work/previous ]]; then
      rm -rf /opt/delivest-node
      mv "$work/previous" /opt/delivest-node
      for name in delivest-node.service delivest-node-router.service delivest-node-renew.service delivest-node-renew.timer; do
        if [[ -e $work/backup/$name ]]; then
          cp "$work/backup/$name" "/etc/systemd/system/$name"
        else
          rm -f "/etc/systemd/system/$name"
        fi
      done
      if [[ -e $work/backup/environment ]]; then cp "$work/backup/environment" /etc/delivest-node/environment; fi
      if [[ -e $work/backup/router-environment ]]; then cp "$work/backup/router-environment" /etc/delivest-node/router-environment; fi
      systemctl daemon-reload
    fi
    # A failed registration must not leave the one-time credential on disk.
    if [[ -f /etc/delivest-node/environment ]]; then
      sed -i '/^DELIVEST_NODE_REGISTRATION_TOKEN=/d' /etc/delivest-node/environment
    fi
    if [[ ${had_previous:-0} == 1 ]]; then
      systemctl start delivest-node-router.service delivest-node.service delivest-node-renew.timer 2>/dev/null || true
    fi
  fi
  rm -rf "$work"
}
trap rollback_install EXIT
mkdir "$work/backup"
for name in delivest-node.service delivest-node-router.service delivest-node-renew.service delivest-node-renew.timer; do
  if [[ -e /etc/systemd/system/$name ]]; then cp "/etc/systemd/system/$name" "$work/backup/$name"; fi
done
if [[ -e /etc/delivest-node/environment ]]; then cp /etc/delivest-node/environment "$work/backup/environment"; fi
if [[ -e /etc/delivest-node/router-environment ]]; then cp /etc/delivest-node/router-environment "$work/backup/router-environment"; fi
had_previous=0
if [[ -e /opt/delivest-node ]]; then had_previous=1; fi
replacement_started=1
systemctl stop delivest-node.service delivest-node-renew.timer delivest-node-renew.service delivest-node-router.service 2>/dev/null || true
if [[ -e /opt/delivest-node ]]; then
  mv /opt/delivest-node "$work/previous"
fi
mv "$work/unpacked/delivest_node" /opt/delivest-node
install -m 0644 /opt/delivest-node/deploy/delivest-node.service /etc/systemd/system/
install -m 0644 /opt/delivest-node/deploy/delivest-node-router.service /etc/systemd/system/
install -m 0644 /opt/delivest-node/deploy/delivest-node-renew.service /etc/systemd/system/
install -m 0644 /opt/delivest-node/deploy/delivest-node-renew.timer /etc/systemd/system/
printf 'BASTION_URL=%s\n' "$bastion_url" > /etc/delivest-node/environment
if [[ ! -e /var/lib/delivest-node/identity.json ]]; then
  printf 'DELIVEST_NODE_REGISTRATION_TOKEN=%s\n' "$registration_token" >> /etc/delivest-node/environment
fi
chmod 0600 /etc/delivest-node/environment
printf 'DELIVEST_CERT_EMAIL=%s\n' "$cert_email" > /etc/delivest-node/router-environment
chmod 0600 /etc/delivest-node/router-environment
unset registration_token
systemctl daemon-reload
printf 'STAGE=systemd\n'
systemctl disable --now certbot.timer 2>/dev/null || true
systemctl enable --now docker nginx
systemctl enable delivest-node-router.service delivest-node-renew.timer delivest-node.service
systemctl restart delivest-node-router.service
systemctl start delivest-node-renew.timer
systemctl restart delivest-node.service
printf 'STAGE=registration\n'
for _ in $(seq 1 30); do
  if [[ -s /var/lib/delivest-node/identity.json ]]; then
    python3 - "$node_id" <<'PY'
import json, sys
if json.load(open('/var/lib/delivest-node/identity.json'))['node_id'] != sys.argv[1]:
    raise SystemExit('registered identity does not match requested node')
PY
    sed -i '/^DELIVEST_NODE_REGISTRATION_TOKEN=/d' /etc/delivest-node/environment
    systemctl restart delivest-node.service
    rpc_pid=
    for _ in $(seq 1 15); do
      if rpc_pid=$(timeout 5 runuser -u delivest-node -- /opt/delivest-node/bin/delivest_node pid 2>/dev/null); then
        break
      fi
      rpc_pid=
      sleep 1
    done
    pid=$(systemctl show -p MainPID --value delivest-node.service)
    [[ $pid =~ ^[1-9][0-9]*$ ]] || die "Node service did not start"
    [[ -n $rpc_pid ]] ||
      die "local RPC unavailable; inspect EPMD and Node service"
    [[ $rpc_pid == "$pid" ]] || die "unexpected RPC target"
    python3 -B /opt/delivest-node/deploy/host_check.py --epmd --pid "$pid"
    installed=1
    printf 'STAGE=ready\n'
    exit 0
  fi
  sleep 1
done
die "Node registration pending; retry with the same node ID"
