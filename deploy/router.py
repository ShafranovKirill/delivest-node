#!/usr/bin/env python3
"""Privileged, narrowly scoped host routing service for Delivest Node."""

import fcntl
import hashlib
import ipaddress
import json
import os
import pwd
import re
import socket
import ssl
import subprocess
import tempfile
import time
from datetime import datetime, timedelta, timezone
from pathlib import Path


SOCKET = Path(os.environ.get("DELIVEST_ROUTER_SOCKET", "/run/delivest-node/router.sock"))
SITES = Path(os.environ.get("DELIVEST_ROUTER_SITES", "/etc/nginx/conf.d/delivest-node"))
WEBROOT = Path(os.environ.get("DELIVEST_ROUTER_WEBROOT", "/var/lib/delivest-node-router/acme"))
STATE = Path(os.environ.get("DELIVEST_ROUTER_STATE", "/var/lib/delivest-node-router/state"))
REGISTRY = Path(os.environ.get("DELIVEST_ROUTER_REGISTRY", "/var/lib/delivest-node/instances.json"))
LOCK = Path(os.environ.get("DELIVEST_ROUTER_LOCK", "/run/delivest-node/router.lock"))
CERTS = Path(os.environ.get("DELIVEST_ROUTER_CERTS", "/etc/letsencrypt/live"))
NGINX_CONFIG = Path("/etc/nginx/nginx.conf")
EMAIL = os.environ.get("DELIVEST_CERT_EMAIL", "")
HOST_RE = re.compile(r"(?=.{1,253}\Z)[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?(?:\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?)+\Z")
UUID_RE = re.compile(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\Z")
PROTECTION = STATE / "protection.json"
HTTP_ENFORCE = os.environ.get("DELIVEST_HTTP_PROTECTION_ENFORCE") == "1"
PROTECTED_ROUTES = {"staff_login", "client_otp"}
BAN_REASONS = {"login_abuse", "otp_abuse", "manual"}
AUTH_LOG = Path(os.environ.get("DELIVEST_HTTP_PROTECTION_LOG", "/var/log/nginx/access.log"))
# `nginx -t` writes its pid file before validating the configuration. Ubuntu's
# config sets an absolute /run/nginx.pid, so the test uses a private copy.
ROUTE_CHECK_TIMEOUTS = tuple(float(value) for value in os.environ.get(
    "DELIVEST_ROUTE_CHECK_TIMEOUTS", "0,2,5,10,20").split(","))


def private_tmp():
    return Path(os.environ.get("TMPDIR", "/tmp"))


def stale_certificate(message):
    text = (message or "").lower()
    return "certificate missing" in text or "checkend" in text or "will expire" in text or "expires within one day" in text


def run(*args):
    timeout = 240 if args[0] == "certbot" else 90
    result = subprocess.run([*args], capture_output=True, text=True, timeout=timeout)
    if result.returncode:
        raise RuntimeError(f"{args[0]} failed")
    return result.stdout + result.stderr


def openssl(mode, *args):
    """Run OpenSSL and keep its diagnosis, so a stale certificate is not read as a missing key.

    `-checkhost` and `-checkend` report the outcome as `x509: ...` on stderr, so the
    caller must read the output, not just the exit status.
    """
    result = subprocess.run(["openssl", mode, *args], capture_output=True, text=True, timeout=90)
    if result.returncode:
        detail = " ".join((result.stderr or result.stdout or "").split()).strip()
        raise RuntimeError(f"openssl failed ({mode} {args[2]}): {detail}")
    return result.stdout + result.stderr


def test_config():
    """Validate the live configuration with a private PID path."""
    with tempfile.TemporaryDirectory(prefix="nginx-test-", dir=private_tmp()) as prefix:
        prefix = Path(prefix)
        (prefix / "logs").mkdir()
        (prefix / "client_body_temp").mkdir()
        config = NGINX_CONFIG.read_text()
        private_pid = prefix / "nginx.pid"
        config, count = re.subn(r"(?m)^\s*pid\s+[^;]+;", f"pid {private_pid};", config)
        if not count:
            config = f"pid {private_pid};\n" + config
        private_config = prefix / "nginx.conf"
        private_config.write_text(config)
        result = subprocess.run(
            ["nginx", "-t", "-p", str(prefix), "-c", str(private_config)],
            capture_output=True, text=True, timeout=90,
            env=dict(os.environ, TMPDIR=str(prefix / "client_body_temp")))
    if result.returncode:
        output = (result.stderr or result.stdout or "").lower()
        if "no space left" in output:
            raise RuntimeError("configuration check failed: no disk space")
        if "open()" in output or "permission denied" in output:
            raise RuntimeError("configuration check failed: filesystem is not writable")
        raise RuntimeError("configuration check failed: invalid configuration")


def certbot(*args):
    work, logs = private_tmp() / "letsencrypt-work", private_tmp() / "letsencrypt-logs"
    return run("certbot", *args, "--work-dir", str(work), "--logs-dir", str(logs))


def wait_for_probe(check, timeouts=None):
    """Retry a route probe until a reload takes effect or the bounded window closes."""
    last = None
    for pause in timeouts if timeouts is not None else ROUTE_CHECK_TIMEOUTS:
        if pause:
            time.sleep(pause)
        try:
            check()
            return
        except Exception as exc:
            last = exc
    raise RuntimeError(f"route check failed after reload: {last}")


def validate(req):
    if not isinstance(req, dict) or req.get("action") not in ("prepare", "release", "inspect", "redirect", "restore"):
        raise ValueError("invalid action")
    hostname = req.get("hostname")
    binding = req.get("binding_id")
    if not isinstance(hostname, str) or not HOST_RE.fullmatch(hostname) or hostname != hostname.lower():
        raise ValueError("invalid hostname")
    if not isinstance(binding, str) or not UUID_RE.fullmatch(binding):
        raise ValueError("invalid binding")
    if not isinstance(req.get("instance_id"), str) or not UUID_RE.fullmatch(req["instance_id"]):
        raise ValueError("invalid instance")
    if type(req.get("placement_revision")) is not int or req["placement_revision"] < 1:
        raise ValueError("invalid placement revision")
    if req["action"] == "redirect":
        target = req.get("target_hostname")
        if not isinstance(target, str) or not HOST_RE.fullmatch(target) or target == hostname:
            raise ValueError("invalid redirect target")
    return hostname, binding


def key(hostname):
    return hashlib.sha256(hostname.encode("ascii")).hexdigest()


def paths(hostname):
    name = key(hostname)
    return SITES / f"{name}.conf", STATE / f"{name}.json"


def read_state(path):
    if not path.exists():
        return None
    return json.loads(path.read_text())


def write_atomic(path, content):
    tmp = path.with_suffix(path.suffix + ".tmp")
    tmp.write_text(content)
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def active_bans():
    value = read_state(PROTECTION)
    if value is None:
        return {}
    if not isinstance(value, dict):
        raise RuntimeError("invalid protection state")
    return value


def save_bans(bans):
    STATE.mkdir(parents=True, exist_ok=True)
    if len(bans) > 500:
        raise RuntimeError("protection history capacity reached")
    write_atomic(PROTECTION, json.dumps(bans, sort_keys=True))


def ban_response(ban):
    return {key: ban.get(key) for key in (
        "id", "placement_id", "scope", "target", "route", "reason", "source", "expires_at", "state")}


def visible_bans(bans):
    """The same bounded ban list is used for admission and telemetry."""
    active = [ban_response(ban) for ban in bans.values() if ban["state"] == "active"]
    visible = []
    for ban in active:
        candidate = visible + [ban]
        if len(candidate) > 20 or len(json.dumps(candidate).encode()) > 4000:
            break
        visible = candidate
    return active, visible


def validate_placement(req):
    instance_id, revision = req.get("instance_id"), req.get("placement_revision")
    if not isinstance(instance_id, str) or not UUID_RE.fullmatch(instance_id) or type(revision) is not int:
        raise ValueError("invalid placement")
    instance = json.loads(REGISTRY.read_text()).get(instance_id)
    if not isinstance(instance, dict) or instance.get("placement_revision") != revision:
        raise RuntimeError("stale or unknown placement")


def refresh_ban_route(hostname, bans):
    state = read_state(paths(hostname)[1])
    if state and state.get("state") == "active":
        apply(paths(hostname)[0], nginx_config(hostname, state["binding_id"], state["gateway_port"], True, bans))


def ssh_status():
    try:
        result = subprocess.run(["fail2ban-client", "status", "sshd"], capture_output=True, text=True, timeout=2)
        if result.returncode:
            return {"state": "unknown", "active_bans": None}
        match = re.search(r"Currently banned:\s*(\d+)", result.stdout)
        return {"state": "enforce", "active_bans": int(match.group(1)) if match else None}
    except (OSError, subprocess.TimeoutExpired):
        return {"state": "unknown", "active_bans": None}


def http_observations():
    counts = {key: {"observed": 0, "rejected": 0} for key in PROTECTED_ROUTES}
    try:
        with AUTH_LOG.open("rb") as source:
            source.seek(0, os.SEEK_END)
            source.seek(max(0, source.tell() - 1_000_000))
            lines = source.read().decode("utf-8", "replace").splitlines()
        cutoff = datetime.now(timezone.utc) - timedelta(minutes=5)
        for line in lines:
            match = re.search(r'\[([^]]+)\] "[A-Z]+ ([^ ?]+)[^\"]*" (\d{3}) ', line)
            if not match:
                continue
            try:
                at = datetime.strptime(match.group(1), "%d/%b/%Y:%H:%M:%S %z")
            except ValueError:
                continue
            if at < cutoff:
                continue
            path = match.group(2)
            policy = "staff_login" if path == "/staff/auth/log_in" else (
                "client_otp" if path == "/client/auth/call" or re.fullmatch(r"/client/auth/call/[^/]+/confirm", path) else None)
            if policy:
                counts[policy]["observed"] += 1
                if match.group(3) == "403":
                    counts[policy]["rejected"] += 1
        return {"window_seconds": 300, "routes": counts, "sampled_at": datetime.now(timezone.utc).isoformat()}
    except OSError:
        return {"window_seconds": 300, "routes": None, "reason": "auth_log_unavailable"}


def protection_host(req):
    for directory in (STATE, SITES, LOCK.parent):
        directory.mkdir(parents=True, exist_ok=True)
    with LOCK.open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        bans = active_bans()
        action = req["action"]
        if action == "protection_status_v1":
            if set(req) != {"action"}:
                raise ValueError("invalid status request")
            bans = expire_bans(bans)
            if not HTTP_ENFORCE and any(ban["state"] == "active" for ban in bans.values()):
                bans = {key: dict(ban, state="observed") if ban["state"] == "active" else ban
                        for key, ban in bans.items()}
                save_bans(bans)
                for hostname in {ban["target"] for ban in bans.values()}:
                    refresh_ban_route(hostname, bans)
            active, visible = visible_bans(bans)
            return {"ssh": ssh_status(), "http": {"state": "enforce" if HTTP_ENFORCE else "observe",
                    "active_bans": len(active) if HTTP_ENFORCE else 0, "observations": http_observations()},
                    "bans": visible, "bans_truncated": len(visible) < len(active)}
        validate_placement(req)
        if action == "protection_http_inspect_v1":
            minimal = {"action", "ban_id", "instance_id", "placement_revision", "placement_id"}
            full = minimal | {"client_ip", "scope", "target", "route", "reason", "source", "expires_at"}
            if set(req) not in (minimal, full) or not UUID_RE.fullmatch(str(req["ban_id"])) or req["placement_id"] != req["instance_id"]:
                raise ValueError("invalid inspect request")
            ban = bans.get(req["ban_id"])
            if ban and ban["placement_id"] != req["instance_id"]:
                raise RuntimeError("ban belongs to another placement")
            if not ban:
                return {"state": "absent"}
            response = ban_response(ban)
            if set(req) == full:
                response["matches"] = all(ban[key] == req[key] for key in
                                          ("placement_id", "client_ip", "scope", "target", "route", "reason", "source", "expires_at"))
            return response
        if action == "protection_http_apply_v1":
            return apply_ban(req, bans)
        if action == "protection_http_revoke_v1":
            return revoke_ban(req, bans)
    raise ValueError("invalid protection action")


def expire_bans(bans):
    now = datetime.now(timezone.utc)
    updated = {key: dict(ban, state="expired") if ban["state"] == "active" and
               datetime.fromisoformat(ban["expires_at"].replace("Z", "+00:00")) <= now
               else ban for key, ban in bans.items()}
    if updated != bans:
        save_bans(updated)
        for hostname in {bans[key]["target"] for key in bans if updated[key] != bans[key]}:
            refresh_ban_route(hostname, updated)
    return updated


def apply_ban(req, bans):
    ban_valid(req)
    route = read_state(paths(req["target"])[1])
    if not route or route.get("state") != "active" or route.get("instance_id") != req["instance_id"] or route.get("placement_revision") != req["placement_revision"]:
        raise RuntimeError("route is not owned by placement")
    ban = {"id": req["ban_id"], "placement_id": req["placement_id"], "client_ip": req["client_ip"],
           "scope": req["scope"], "target": req["target"], "route": req["route"],
           "reason": req["reason"], "source": req["source"], "expires_at": req["expires_at"],
           "binding_id": route["binding_id"], "state": "active" if HTTP_ENFORCE else "observed"}
    old = bans.get(req["ban_id"])
    if old:
        if old != ban:
            raise RuntimeError("ban ID already has different contents")
        return ban_response(old)
    updated = dict(bans, **{req["ban_id"]: ban})
    if HTTP_ENFORCE and not any(item["id"] == req["ban_id"] for item in visible_bans(updated)[1]):
        raise RuntimeError("active ban would exceed telemetry visibility capacity")
    save_bans(updated)
    if HTTP_ENFORCE:
        try:
            refresh_ban_route(req["target"], updated)
        except Exception:
            save_bans(bans)
            raise
    return ban_response(ban)


def revoke_ban(req, bans):
    if set(req) != {"action", "ban_id", "placement_id", "instance_id", "placement_revision"} or not UUID_RE.fullmatch(str(req["ban_id"])) or req["placement_id"] != req["instance_id"]:
        raise ValueError("invalid revoke request")
    ban = bans.get(req["ban_id"])
    if not ban:
        return {"state": "absent"}
    if ban["placement_id"] != req["instance_id"]:
        raise RuntimeError("ban belongs to another placement")
    if ban["state"] == "revoked":
        return ban_response(ban)
    updated = dict(bans, **{req["ban_id"]: dict(ban, state="revoked")})
    save_bans(updated)
    if HTTP_ENFORCE and ban["state"] == "active":
        try:
            refresh_ban_route(ban["target"], updated)
        except Exception:
            save_bans(bans)
            raise
    return ban_response(updated[req["ban_id"]])


def ban_valid(req):
    required = {"action", "ban_id", "placement_id", "client_ip", "scope", "target", "route",
                "reason", "source", "expires_at", "instance_id", "placement_revision"}
    if set(req) != required or not UUID_RE.fullmatch(str(req["ban_id"])) or req["placement_id"] != req["instance_id"]:
        raise ValueError("invalid protection request")
    if req["scope"] not in ("domain", "route") or not isinstance(req["target"], str) or not HOST_RE.fullmatch(req["target"]):
        raise ValueError("invalid protection target")
    if (req["route"] in ("staff_login", "client_otp")) != (req["scope"] == "route") or req["route"] not in ("", "staff_login", "client_otp"):
        raise ValueError("invalid protected route")
    if req["reason"] not in BAN_REASONS or req["source"] != "bastion":
        raise ValueError("invalid protection reason or source")
    if HTTP_ENFORCE:
        if not os.environ.get("DELIVEST_HTTP_PROTECTION_TRUSTED", "").strip():
            raise RuntimeError("trusted and operator addresses must be configured before enforcement")
        nginx_dump = run("nginx", "-T")
        if re.search(r"(?m)^\s*(?:real_ip_header|set_real_ip_from)\s+", nginx_dump):
            raise RuntimeError("real IP proxy chain requires a separate review")
    try:
        if type(req["client_ip"]) is not str:
            raise ValueError("invalid address")
        address = ipaddress.ip_address(req["client_ip"])
        if str(address) != req["client_ip"] or getattr(address, "scope_id", None):
            raise ValueError("noncanonical address")
        trusted = [ipaddress.ip_network(item.strip(), strict=False) for item in
                   os.environ.get("DELIVEST_HTTP_PROTECTION_TRUSTED", "").split(",") if item.strip()]
        if not address.is_global or address.is_multicast or any(address in network for network in trusted):
            raise ValueError("protected or non-public address")
        expires = datetime.fromisoformat(req["expires_at"].replace("Z", "+00:00"))
        seconds = (expires - datetime.now(timezone.utc)).total_seconds()
        if not 0 < seconds <= 3600:
            raise ValueError("protection lifetime must be within one hour")
    except (TypeError, AttributeError) as exc:
        raise ValueError("invalid protection address or expiry") from exc


def nginx_config(hostname, binding, port, tls, bans=None):
    # No untrusted input reaches a directive without validation.
    common = f"location /.well-known/acme-challenge/ {{ root {WEBROOT}; }}\n"
    if not tls:
        return f"server {{ listen 80; server_name {hostname}; {common} location / {{ return 503; }} }}\n"
    cert = CERTS / hostname
    proxy = ("proxy_set_header Host $host; proxy_set_header X-Real-IP $remote_addr; "
             "proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for; "
             "proxy_set_header X-Forwarded-Proto $scheme; "
             "proxy_set_header Upgrade $http_upgrade; proxy_set_header Connection $connection_upgrade; "
             "proxy_http_version 1.1;")
    # The Connection value is explicit because base Nginx installations have no map.
    proxy = proxy.replace("$connection_upgrade", '"upgrade"')
    bans = active_bans() if bans is None else bans
    owned = [ban for ban in bans.values() if ban["target"] == hostname and
             ban["binding_id"] == binding and ban["state"] == "active"] if HTTP_ENFORCE else []
    route_locations = ""
    for policy, locations in (("staff_login", ("location = /staff/auth/log_in",)),
                              ("client_otp", ("location = /client/auth/call", "location ~ ^/client/auth/call/[^/]+/confirm$"))):
        selected = [ban for ban in owned if ban["scope"] == "domain" or ban["route"] == policy]
        denies = "".join(f'deny {ban["client_ip"]}; ' for ban in selected)
        if selected:
            route_locations += "".join(
            f'{location} {{ {denies}{proxy} proxy_hide_header X-Delivest-Binding-Id; '
            f'add_header X-Delivest-Binding-Id "{binding}" always; '
            f'proxy_pass http://127.0.0.1:{port}; }} '
            for location in locations)
    return (f"server {{ listen 80; server_name {hostname}; {common} "
            "location / { return 308 https://$host$request_uri; } }\n"
            f"server {{ listen 443 ssl http2; server_name {hostname}; "
            f"ssl_certificate {cert}/fullchain.pem; ssl_certificate_key {cert}/privkey.pem; "
            f"{route_locations}location / {{ {proxy} proxy_hide_header X-Delivest-Binding-Id; "
            f"add_header X-Delivest-Binding-Id \"{binding}\" always; "
            f"proxy_pass http://127.0.0.1:{port}; }} }}\n")


def redirect_config(hostname, target):
    cert = CERTS / hostname
    return (f"server {{ listen 80; server_name {hostname}; "
            "location /.well-known/acme-challenge/ { root " + str(WEBROOT) + "; } "
            "location / { return 308 https://$host$request_uri; } }\n"
            f"server {{ listen 443 ssl http2; server_name {hostname}; "
            f"ssl_certificate {cert}/fullchain.pem; ssl_certificate_key {cert}/privkey.pem; "
            f"location / {{ return 308 https://{target}$request_uri; }} }}\n")


def duplicates(hostname, own_path):
    # nginx -T includes files outside our managed directory and exits zero on warnings.
    dump = run("nginx", "-T")
    if "conflicting server name" in dump.lower():
        raise RuntimeError("Nginx has a duplicate server name")
    matches = re.findall(r"\bserver_name\s+([^;]+);", dump)
    occurrences = sum(hostname in [name.lower() for name in names.split()] for names in matches)
    own_count = 2 if own_path.exists() and "listen 443" in own_path.read_text() else (1 if own_path.exists() else 0)
    if occurrences > own_count:
        raise RuntimeError("hostname already configured outside this binding")


def apply(path, content):
    previous = path.read_text() if path.exists() else None
    try:
        if content is None:
            path.unlink(missing_ok=True)
        else:
            write_atomic(path, content)
        test_config()
        try:
            run("systemctl", "reload", "nginx")
        except Exception as exc:
            raise RuntimeError("nginx reload failed") from exc
    except Exception:
        if previous is None:
            path.unlink(missing_ok=True)
        else:
            write_atomic(path, previous)
        try:
            test_config()
            run("systemctl", "reload", "nginx")
        except Exception:
            pass
        raise


def certificate(hostname):
    cert = CERTS / hostname / "fullchain.pem"
    key_file = CERTS / hostname / "privkey.pem"
    if not cert.is_file() or not key_file.is_file():
        raise RuntimeError("certificate missing")
    try:
        hostname_check = openssl("x509", "-in", str(cert), "-checkhost", hostname)
    except RuntimeError as exc:
        raise RuntimeError("certificate hostname does not match") from exc
    if "does match certificate" not in hostname_check:
        raise RuntimeError("certificate hostname does not match")
    try:
        expiry_check = openssl("x509", "-in", str(cert), "-checkend", "86400")
    except RuntimeError as exc:
        raise RuntimeError("certificate expires within one day") from exc
    if "will not expire" not in expiry_check:
        raise RuntimeError("certificate expires within one day")
    # Check the private key can actually be loaded with the certificate.
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(str(cert), str(key_file))
    decoded = ssl._ssl._test_decode_cert(str(cert))
    names = [name for kind, name in decoded.get("subjectAltName", []) if kind == "DNS"]
    if names != [hostname]:
        raise RuntimeError("certificate contains unexpected DNS names")
    expires = datetime.strptime(decoded["notAfter"], "%b %d %H:%M:%S %Y %Z").replace(tzinfo=timezone.utc)
    return expires.isoformat().replace("+00:00", "Z")


def probe(hostname, binding):
    context = ssl.create_default_context()
    with socket.create_connection((hostname, 443), timeout=8) as raw:
        with context.wrap_socket(raw, server_hostname=hostname) as secure:
            secure.sendall(f"GET /ready HTTP/1.1\r\nHost: {hostname}\r\nConnection: close\r\n\r\n".encode())
            response = b""
            while b"\r\n\r\n" not in response and len(response) < 8192:
                chunk = secure.recv(1024)
                if not chunk:
                    break
                response += chunk
    header = response.split(b"\r\n\r\n", 1)[0]
    lines = header.split(b"\r\n")
    expected_header = b"x-delivest-binding-id: " + binding.encode("ascii")
    if (b"\r\n\r\n" not in response or not lines[0].startswith(b"HTTP/") or
            b" 5" in lines[0][:16] or
            sum(line.lower() == expected_header for line in lines[1:]) != 1):
        raise RuntimeError("HTTPS route check failed")


def probe_redirect(hostname, target):
    context = ssl.create_default_context()
    with socket.create_connection((hostname, 443), timeout=8) as raw:
        with context.wrap_socket(raw, server_hostname=hostname) as secure:
            secure.sendall((f"GET /__delivest_redirect_probe?check=1 HTTP/1.1\r\n"
                            f"Host: {hostname}\r\nConnection: close\r\n\r\n").encode())
            response = b""
            while b"\r\n\r\n" not in response and len(response) < 8192:
                chunk = secure.recv(1024)
                if not chunk:
                    break
                response += chunk
    header = response.split(b"\r\n\r\n", 1)[0].lower()
    expected = f"location: https://{target}/__delivest_redirect_probe?check=1".encode()
    if (b" 308 " not in header.split(b"\r\n", 1)[0] or
            expected not in header.split(b"\r\n")):
        raise RuntimeError("HTTPS redirect check failed")


def same_target_owner(state, req, port):
    return (state.get("instance_id") == req["instance_id"] and
            state.get("placement_revision") == req["placement_revision"] and
            state.get("gateway_port") == port and state.get("state") == "active")


def owned_routes(req):
    if set(req) != {"action", "instance_id", "placement_revision"}:
        raise ValueError("invalid ownership query")
    instance_id = req["instance_id"]
    revision = req["placement_revision"]
    if not isinstance(instance_id, str) or not UUID_RE.fullmatch(instance_id):
        raise ValueError("invalid instance")
    if type(revision) is not int or revision < 1:
        raise ValueError("invalid placement revision")
    for directory in (SITES, STATE, LOCK.parent):
        directory.mkdir(parents=True, exist_ok=True)
    with LOCK.open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        registry = json.loads(REGISTRY.read_text())
        instance = registry.get(instance_id)
        if instance is not None and (not isinstance(instance, dict) or instance.get("placement_revision") != revision):
            raise RuntimeError("stale or unknown placement")
        states = {}
        for state_file in STATE.glob("*.json"):
            if state_file.name in ("renewal-status.json", "protection.json"):
                continue
            record = read_state(state_file)
            if not isinstance(record, dict):
                raise RuntimeError("invalid route state")
            states[state_file.stem] = record
        for site in SITES.glob("*.conf"):
            if site.stem not in states:
                raise RuntimeError("unowned route file exists")
        return {"count": sum(record.get("instance_id") == instance_id and
                             record.get("placement_revision") == revision
                             for record in states.values())}


def handle(req):
    if req == {"action": "health"}:
        return {"ready": True}
    if isinstance(req, dict) and req.get("action") in (
            "protection_status_v1", "protection_http_inspect_v1",
            "protection_http_apply_v1", "protection_http_revoke_v1"):
        return protection_host(req)
    if isinstance(req, dict) and req.get("action") == "owned_routes":
        return owned_routes(req)
    hostname, binding = validate(req)
    site, state_file = paths(hostname)
    for directory in (SITES, WEBROOT, STATE, LOCK.parent):
        directory.mkdir(parents=True, exist_ok=True)
    with LOCK.open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        registry = json.loads(REGISTRY.read_text())
        instance = registry.get(req["instance_id"])
        if not isinstance(instance, dict) or instance.get("placement_revision") != req["placement_revision"]:
            raise RuntimeError("stale or unknown placement")
        port = instance.get("gateway_port")
        if type(port) is not int or not 1024 <= port <= 65535:
            raise RuntimeError("invalid registered gateway port")
        current = read_state(state_file)
        if site.exists() and not current:
            raise RuntimeError("unowned route file exists")
        if current and current.get("binding_id") != binding:
            raise RuntimeError("hostname belongs to another binding")
        if current and (current.get("instance_id") != req["instance_id"] or current.get("placement_revision") != req["placement_revision"]):
            raise RuntimeError("hostname belongs to another placement")
        if current and current.get("gateway_port") != port:
            raise RuntimeError("gateway port changed for binding")
        if req["action"] == "inspect":
            if current and current.get("state") == "active":
                expiry = certificate(hostname)
                probe(hostname, binding)
                return {"hostname": hostname, "binding_id": binding, "certificate_expires_at": expiry, "verified": True, "state": "active"}
            if current and current.get("state") == "redirect":
                target = current["target_hostname"]
                target_state = read_state(paths(target)[1])
                if not target_state or not same_target_owner(target_state, req, port):
                    raise RuntimeError("redirect target is not active on this installation")
                expiry = certificate(hostname)
                probe_redirect(hostname, target)
                return {"hostname": hostname, "binding_id": binding, "certificate_expires_at": expiry,
                        "verified": True, "state": "redirect", "target_hostname": target}
            return {"verified": False, "state": "preparing" if current else "absent"}
        if req["action"] in ("redirect", "restore"):
            if not current or current.get("state") not in ("active", "redirect"):
                raise RuntimeError("site route is not active")
            certificate(hostname)
            if req["action"] == "redirect":
                target = req["target_hostname"]
                target_state = read_state(paths(target)[1])
                if not target_state or not same_target_owner(target_state, req, port):
                    raise RuntimeError("redirect target is not active on this installation")
                if current.get("state") == "redirect" and current.get("target_hostname") == target:
                    probe_redirect(hostname, target)
                    return {"redirect": True, "hostname": hostname, "target_hostname": target}
                previous_content = site.read_text()
                apply(site, redirect_config(hostname, target))
                try:
                    wait_for_probe(lambda: probe_redirect(hostname, target))
                except Exception:
                    apply(site, previous_content)
                    raise
                updated = dict(current, state="redirect", target_hostname=target)
                write_atomic(state_file, json.dumps(updated))
                return {"redirect": True, "hostname": hostname, "target_hostname": target}
            previous_content = site.read_text()
            apply(site, nginx_config(hostname, binding, port, True))
            try:
                wait_for_probe(lambda: probe(hostname, binding))
            except Exception:
                apply(site, previous_content)
                raise
            updated = dict(current, state="active")
            updated.pop("target_hostname", None)
            write_atomic(state_file, json.dumps(updated))
            return {"restored": True, "hostname": hostname}
        if req["action"] == "release":
            if current:
                apply(site, None)
                state_file.unlink(missing_ok=True)
            return {"hostname": hostname, "binding_id": binding, "released": True}
        if current and current.get("gateway_port") != port:
            raise RuntimeError("gateway port changed for binding")
        duplicates(hostname, site)
        if current and current.get("state") == "active":
            expiry = certificate(hostname)
            probe(hostname, binding)
            return {"hostname": hostname, "binding_id": binding, "certificate_expires_at": expiry, "verified": True}
        if not EMAIL or "@" not in EMAIL:
            raise RuntimeError("certificate contact email is not configured")
        previous = site.read_text() if site.exists() else None
        write_atomic(state_file, json.dumps({"binding_id": binding, "instance_id": req["instance_id"],
                                             "placement_revision": req["placement_revision"],
                                             "gateway_port": port, "state": "preparing"}))
        try:
            apply(site, nginx_config(hostname, binding, port, False))
            try:
                expiry = certificate(hostname)
            except RuntimeError as missing:
                if not stale_certificate(str(missing)):
                    raise
                try:
                    certbot("certonly", "--non-interactive", "--agree-tos", "--email", EMAIL,
                            "--webroot", "-w", str(WEBROOT), "--cert-name", hostname, "-d", hostname)
                except RuntimeError as exc:
                    raise RuntimeError("certificate issuance failed") from exc
                try:
                    expiry = certificate(hostname)
                except RuntimeError as exc:
                    raise RuntimeError(f"certificate issuance did not produce a usable certificate: {exc}") from exc
            apply(site, nginx_config(hostname, binding, port, True))
            wait_for_probe(lambda: probe(hostname, binding))
            write_atomic(state_file, json.dumps({"binding_id": binding, "instance_id": req["instance_id"], "placement_revision": req["placement_revision"], "gateway_port": port, "state": "active"}))
            return {"hostname": hostname, "binding_id": binding, "certificate_expires_at": expiry, "verified": True}
        except Exception as original:
            try:
                apply(site, previous)
            except Exception as rollback:
                raise RuntimeError(f"route failed; rollback failed: {rollback}") from original
            if previous is None:
                state_file.unlink(missing_ok=True)
            raise


def serve_client(client):
    with client:
        try:
            client.settimeout(10)
            peer = client.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12)
            uid = int.from_bytes(peer[4:8], "little")
            if uid != pwd.getpwnam("delivest-node").pw_uid:
                raise PermissionError("unauthorized")
            data = b""
            while b"\n" not in data and len(data) <= 8192:
                chunk = client.recv(4096)
                if not chunk:
                    break
                data += chunk
            if len(data) > 8192 or b"\n" not in data:
                raise ValueError("invalid request frame")
            response = {"ok": handle(json.loads(data.split(b"\n", 1)[0]))}
        except Exception as exc:
            response = {"error": str(exc)}
        try:
            client.sendall(json.dumps(response).encode() + b"\n")
        except OSError:
            pass


def serve():
    if os.geteuid() != 0:
        raise RuntimeError("router must run as root")
    SOCKET.parent.mkdir(parents=True, exist_ok=True)
    STATE.mkdir(parents=True, exist_ok=True)
    LOCK.parent.mkdir(parents=True, exist_ok=True)
    with LOCK.open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        bans = expire_bans(active_bans())
        if not HTTP_ENFORCE:
            bans = {key: dict(ban, state="observed") if ban["state"] == "active" else ban
                    for key, ban in bans.items()}
            save_bans(bans)
        for hostname in {ban["target"] for ban in bans.values()}:
            refresh_ban_route(hostname, bans)
    SOCKET.unlink(missing_ok=True)
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as server:
        server.bind(str(SOCKET))
        os.chmod(SOCKET, 0o660)
        import grp
        os.chown(SOCKET, 0, grp.getgrnam("delivest-node").gr_gid)
        server.listen(8)
        server.settimeout(10)
        while True:
            try:
                client, _ = server.accept()
                serve_client(client)
            except socket.timeout:
                pass
            with LOCK.open("a+") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                expire_bans(active_bans())


def renew():
    STATE.mkdir(parents=True, exist_ok=True)
    LOCK.parent.mkdir(parents=True, exist_ok=True)
    with LOCK.open("a+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        result = {"checked_at": datetime.now(timezone.utc).isoformat(), "ok": False, "certificates": {}}
        try:
            hosts = []
            for state_file in STATE.glob("*.json"):
                if state_file.name in ("renewal-status.json", "protection.json"):
                    continue
                record = read_state(state_file)
                if record and record.get("state") in ("active", "redirect"):
                    for site in SITES.glob(f"{state_file.stem}.conf"):
                        host_match = re.search(r"server_name\s+([^;]+);", site.read_text())
                        if host_match:
                            hostname = host_match.group(1)
                            hosts.append((hostname, record["binding_id"]))
            for hostname, _binding in hosts:
                try:
                    certbot("renew", "--non-interactive", "--cert-name", hostname)
                except RuntimeError as exc:
                    raise RuntimeError(f"certificate renewal failed for {hostname}") from exc
                result["certificates"][hostname] = certificate(hostname)
            test_config()
            run("systemctl", "reload", "nginx")
            for hostname, binding in hosts:
                record = read_state(paths(hostname)[1])
                if record["state"] == "redirect":
                    wait_for_probe(lambda: probe_redirect(hostname, record["target_hostname"]))
                else:
                    wait_for_probe(lambda: probe(hostname, binding))
            result["ok"] = True
        except Exception as exc:
            result["error"] = str(exc)
        write_atomic(STATE / "renewal-status.json", json.dumps(result))
        status_path = STATE / "renewal-status.json"
        import grp
        os.chown(status_path, 0, grp.getgrnam("delivest-node").gr_gid)
        os.chmod(status_path, 0o640)
        return result["ok"]


if __name__ == "__main__":
    if len(os.sys.argv) == 2 and os.sys.argv[1] == "--renew":
        raise SystemExit(0 if renew() else 1)
    serve()
