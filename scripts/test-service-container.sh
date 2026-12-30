#!/usr/bin/env bash
# Run only inside a disposable Ubuntu container with no network or host mounts.
set -euo pipefail
[[ -f /.dockerenv && ! -e /opt/delivest-node && -f /archive.tar.gz ]]
mkdir -p /root/.ssh /run/{lock,sshd,delivest-node} /etc/systemd/system /mock
export LANG=C.UTF-8
export PATH=/mock:$PATH
if [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
  mkdir -p /etc/ssl/certs
  openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
    -subj '/CN=Delivest isolated test CA' \
    -keyout /tmp/node-test-ca.key -out /etc/ssl/certs/ca-certificates.crt \
    >/tmp/node-test-ca.log 2>&1
fi
export SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
tar -xOf /archive.tar.gz delivest_node/deploy/install-node.sh > /installer
export NODE_ID=aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa
args=(--node-id "$NODE_ID" --version "$1" --archive-url https://local/node
      --archive-sha256 "$(sha256sum /archive.tar.gz|cut -d' ' -f1)"
      --bastion-url https://localhost --cert-email test@example.org)
cat >/mock/curl <<'SH'
#!/bin/bash
if [[ $* != *--head* ]]; then cp /archive.tar.gz "${!#}"; fi
SH
cat >/mock/apt-get <<'SH'
#!/bin/bash
getent group docker >/dev/null || groupadd docker
echo -e '#!/bin/sh\necho nginx/1.24.0' >/mock/nginx
chmod +x /mock/nginx
SH
echo -e '#!/bin/sh\necho certbot 2.9.0' >/mock/certbot
ln -s /bin/true /mock/docker
cat >/mock/systemctl <<'SH'
#!/bin/bash
set -eu
cd /opt/delivest-node || exit 0
pid_live() {
  local stat rest state
  [[ -r /proc/$1/stat ]] || return 1
  IFS= read -r stat </proc/"$1"/stat || return 1
  rest=${stat##*) }
  state=${rest%% *}
  [[ $state != Z && $state != X ]] && kill -0 "$1" 2>/dev/null
}
stop_previous() {
  local previous deadline
  [[ -s /run/node.pid ]] || return 0
  previous=$(cat /run/node.pid)
  [[ $previous =~ ^[0-9]+$ ]] || { echo 'invalid mock node PID' >&2; return 1; }
  if pid_live "$previous"; then kill "$previous"; fi
  deadline=$((SECONDS + 30))
  while pid_live "$previous"; do
    if (( SECONDS >= deadline )); then
      echo "mock node PID $previous did not stop" >&2
      return 1
    fi
    sleep .1
  done
  rm -f /run/node.pid
}
wait_ready() {
  local launched=$1 deadline rpc_pid
  deadline=$((SECONDS + 45))
  : >/tmp/node-readiness.log
  while (( SECONDS < deadline )); do
    if ! pid_live "$launched"; then
      echo "mock node PID $launched exited before release became ready" >&2
      echo 'readiness RPC details remain in isolated /tmp/node-readiness.log' >&2
      return 1
    fi
    if rpc_pid=$(timeout 5 runuser -u delivest-node -- /opt/delivest-node/bin/delivest_node pid 2>>/tmp/node-readiness.log) && [[ $rpc_pid == "$launched" ]]; then
      return 0
    fi
    sleep .2
  done
  echo "mock node PID $launched did not become ready" >&2
  echo 'readiness RPC details remain in isolated /tmp/node-readiness.log' >&2
  return 1
}
case "$1 ${2:-}" in
  'show -p') cat /run/node.pid ;;
  'restart delivest-node-router.service')
    chgrp delivest-node /run/delivest-node
    python3 deploy/router.py 9>&- >/tmp/router.log 2>&1 & echo $! >/run/router.pid ;;
  'stop delivest-node.service'|'restart delivest-node.service'|'start delivest-node-router.service')
    stop_previous
    if [[ $1 == stop ]]; then
      if test -f /run/router.pid; then kill "$(cat /run/router.pid)"; fi
      exit 0
    fi
    if test -e /fail && [[ $1 == restart ]]; then exit 1; fi
    if [[ $1 == start ]]; then
      chgrp delivest-node /run/delivest-node
      python3 deploy/router.py 9>&- >/tmp/router.log 2>&1 & echo $! >/run/router.pid
    fi
    state=/var/lib/delivest-node
    if ! test -s "$state/identity.json"; then
      printf '{"node_id":"%s","credential":"%s"}' "$NODE_ID" "$(openssl rand -hex 32)" > "$state/identity.json"
      chown delivest-node: "$state/identity.json"
      chmod 600 "$state/identity.json"
    fi
    export TMPDIR=$state/tmp BASTION_URL=https://localhost
    setpriv --reuid=delivest-node --regid=delivest-node --init-groups bin/delivest_node start 9>&- >/tmp/node.log 2>&1 &
    echo $! >/run/node.pid
    wait_ready "$!" ;;
esac
SH
chmod +x /mock/{curl,apt-get,certbot,systemctl}
run_install() { openssl rand -hex 32 | bash /installer "${args[@]}"; }
python3 -m http.server 4369 >/dev/null 2>&1 &
occupied=$!
sleep .3
if bash /installer "${args[@]}" --preflight-only 2>/tmp/msg; then exit 1; fi
grep -q 'external EPMD' /tmp/msg
kill "$occupied"
wait "$occupied" || true
bash /installer "${args[@]}" --preflight-only
test ! -e /run/lock/delivest-node-install.lock
if [[ -f /previous.tar.gz ]]; then
  mv /archive.tar.gz /new.tar.gz
  mv /previous.tar.gz /archive.tar.gz
  tar -xOf /archive.tar.gz delivest_node/deploy/install-node.sh >/legacy
  old=("${args[@]}")
  old[3]=0.4.3
  old[7]=$(sha256sum /archive.tar.gz | cut -d' ' -f1)
  # Model the operator's prior containment of a legacy node.
  openssl rand -hex 32 | ERL_EPMD_ADDRESS=127.0.0.1 ERL_AFLAGS='-kernel inet_dist_use_interface {127,0,0,1}' bash /legacy "${old[@]}"
  test -d /opt/delivest-node/releases/0.4.3
  mv /new.tar.gz /archive.tar.gz
  sha256sum /var/lib/delivest-node/identity.json >/tmp/identity.sha
fi
run_install
if [[ -f /tmp/identity.sha ]]; then sha256sum -c /tmp/identity.sha; fi
cd /opt/delivest-node
ss -lnt
ssh-keygen -q -t ed25519 -N '' -f /tmp/test
check() {
  python3 -B deploy/host_check.py --pid "$(cat /run/node.pid)" --context user=root,addr=192.0.2.1,host=test \
    --keys /root/.ssh/authorized_keys --fingerprint "$(ssh-keygen -lf /tmp/test.pub | awk '{print $2}')"
}
if check 2>/tmp/msg; then exit 1; fi
grep -q 'Unsafe SSH' /tmp/msg
cp deploy/access/sshd.conf /etc/ssh/sshd_config.d/00-node.conf
sshd -t
if check 2>/tmp/msg; then exit 1; fi
grep -q 'Missing or writable' /tmp/msg
install -m 600 /tmp/test.pub /root/.ssh/authorized_keys
check
echo -e 'Match Address 192.0.2.1\n PasswordAuthentication yes' >> /etc/ssh/sshd_config
if check 2>/tmp/msg; then exit 1; fi
grep -q passwordauthentication /tmp/msg
sed -i '/^Match Address 192.0.2.1/,$d' /etc/ssh/sshd_config
check
cp deploy/access/sshd.local /etc/fail2ban/jail.d/
fail2ban-client -t
nft -c -f deploy/access/node.nft
printf '{"node_id":"%s","credential":"%s"}' "$NODE_ID" "$(openssl rand -hex 32)" >/tmp/replacement
chown delivest-node: /tmp/replacement
chmod 600 /tmp/replacement
bin/replace-credential /tmp/replacement
python3 -c 'import json; assert json.load(open("/tmp/replacement")) == json.load(open("/var/lib/delivest-node/identity.json"))'
echo 'services: {}' >/srv/delivest/demo.yml
chmod 644 /srv/delivest/demo.yml
echo '{"instance_id":"11111111-1111-4111-8111-111111111111","project_dir":"/srv/delivest","project_name":"demo","compose_files":["/srv/delivest/demo.yml"],"gateway_port":19000,"placement_revision":1}' >/tmp/demo
bin/register-instance /tmp/demo
grep -q demo /var/lib/delivest-node/instances.json
python3 - <<'CHECK'
from pathlib import Path
cookie = Path("releases/.erlang.cookie").read_bytes().strip()
pid = Path("/run/node.pid").read_text().strip()
assert cookie not in Path(f"/proc/{pid}/cmdline").read_bytes()
assert b"REGISTRATION_TOKEN" not in Path("/etc/delivest-node/environment").read_bytes()
CHECK
touch previous
cd /
run_install
test ! -e /opt/delivest-node/previous
touch /opt/delivest-node/previous /fail
if run_install; then exit 1; fi
cd /opt/delivest-node
test -e previous
check
bin/delivest_node pid
echo PASS
