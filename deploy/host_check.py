#!/usr/bin/env python3
"""Read-only checks. Never print command output, account details or key material."""
import argparse
import grp
import ipaddress
import os
from pathlib import Path
import pwd
import stat
import subprocess
import sys


def listeners():
    for name in ("tcp", "tcp6"):
        path = Path("/proc/net") / name
        if name == "tcp6" and not path.exists():
            continue
        for line in path.read_text().splitlines()[1:]:
            fields = line.split()
            if fields[3] != "0A":
                continue
            host, port = fields[1].split(":")
            raw = b"".join(int(host[i:i+8], 16).to_bytes(4, sys.byteorder)
                           for i in range(0, len(host), 8))
            yield ipaddress.ip_address(raw), int(port, 16), fields[9]


def network(pid=None):
    sockets = set()
    if pid:
        for fd in Path(f"/proc/{pid}/fd").iterdir():
            try:
                sockets.add(os.readlink(fd))
            except FileNotFoundError:
                continue  # a transient connection closed during inspection
    found = set()
    for addr, port, inode in listeners():
        if port == 4369:
            found.add("epmd")
            if not addr.is_loopback:
                yield "External EPMD/4369: identify shared users, restrict EPMD to loopback and restart it separately"
        if f"socket:[{inode}]" in sockets:
            found.add("beam")
            if not addr.is_loopback:
                yield "External Node listener: check release env.sh and systemd overrides"
    if pid and found != {"epmd", "beam"}:
        yield "Missing EPMD or Node listener"


def permissions():
    uid = pwd.getpwnam("delivest-node").pw_uid
    gid = grp.getgrnam("delivest-node").gr_gid
    for path, owner, group, mode in [
        ("/opt/delivest-node", 0, gid, stat.S_IFDIR | 0o750),
        ("/opt/delivest-node/releases/.erlang.cookie", uid, gid, stat.S_IFREG | 0o400),
        ("/var/lib/delivest-node", uid, gid, stat.S_IFDIR | 0o700),
        ("/var/lib/delivest-node/identity.json", uid, gid, stat.S_IFREG | 0o600),
        ("/etc/delivest-node", 0, 0, stat.S_IFDIR | 0o700),
        ("/etc/delivest-node/environment", 0, 0, stat.S_IFREG | 0o600),
        ("/etc/delivest-node/router-environment", 0, 0, stat.S_IFREG | 0o600),
        ("/run/delivest-node/router.sock", 0, gid, stat.S_IFSOCK | 0o660),
    ]:
        try:
            info = os.lstat(path)
        except FileNotFoundError:
            yield "Missing protected path: " + path
            continue
        if (info.st_uid, info.st_gid, info.st_mode) != (owner, group, mode):
            yield "Unsafe permissions: " + path


def release_files():
    root = Path("/opt/delivest-node")

    def fail(error):
        raise error

    for directory, dirs, files in os.walk(root, onerror=fail):
        for name in dirs + files:
            path = Path(directory) / name
            if path == root / "releases/.erlang.cookie":
                continue
            info = path.lstat()
            if info.st_uid or (not stat.S_ISLNK(info.st_mode) and info.st_mode & 0o022):
                yield "Release contains non-root or writable paths"
                return


def ssh(context, keys, fingerprint):
    result = subprocess.run(["sshd", "-T", "-C", context], capture_output=True, text=True)
    config = dict(line.split(" ", 1) for line in result.stdout.splitlines() if " " in line)
    if result.returncode:
        yield "Cannot evaluate sshd Match context"
        return
    for key, value in (("passwordauthentication", "no"), ("kbdinteractiveauthentication", "no"),
                       ("pubkeyauthentication", "yes"), ("authenticationmethods", "publickey")):
        if config.get(key) != value:
            yield "Unsafe SSH setting: " + key
    if config.get("permitrootlogin") not in ("no", "without-password", "prohibit-password"):
        yield "Unsafe SSH root login"
    if "user=root" in context.split(",") and config.get("permitrootlogin") == "no":
        yield "Root login disabled for selected context"
    user = dict(item.split("=", 1) for item in context.split(","))["user"]
    account = pwd.getpwnam(user)
    paths = config.get("authorizedkeysfile", "").split()
    if not any(keys == Path(account.pw_dir) / path.replace("%h", account.pw_dir).replace("%u", user)
               for path in paths if path != "none"):
        yield "Key file not selected by sshd"
    if not keys.is_file() or keys.is_symlink() or keys.stat().st_mode & 0o022 or keys.stat().st_uid not in (0, account.pw_uid):
        yield "Missing or writable authorized_keys"
        return
    result = subprocess.run(["ssh-keygen", "-lf", keys], capture_output=True, text=True)
    if result.returncode or not any(row.split()[1:2] == [fingerprint] for row in result.stdout.splitlines()):
        yield "Expected SSH key missing"


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--epmd", action="store_true")
    parser.add_argument("--pid", type=int)
    parser.add_argument("--context")
    parser.add_argument("--keys", type=Path)
    parser.add_argument("--fingerprint")
    args = parser.parse_args()
    errors = list(network(args.pid))
    if args.pid:
        errors.extend(permissions())
    if not args.epmd:
        if not (args.context and args.keys and args.fingerprint and args.pid):
            parser.error("provide --pid --context --keys --fingerprint")
        errors.extend(release_files())
        errors.extend(ssh(args.context, args.keys, args.fingerprint))
    for error in errors:
        print(error, file=sys.stderr)
    return int(bool(errors))


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, KeyError, ValueError):
        sys.exit("Host check incomplete: verify accounts, paths, tools and privileges")
