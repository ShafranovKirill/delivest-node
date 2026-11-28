#!/usr/bin/env python3
"""Verify and unpack one immutable Delivest deployment package.

The caller has already reserved the installation ID and release digest. Files are
installed under a versioned directory; persistent Compose volumes live elsewhere.
"""

import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import tarfile
import tempfile
import urllib.request


FILES = {"docker-compose.yml", "deploy/nginx/gateway.conf.template", "release-manifest.json"}
UPGRADE_FILE = "managed-upgrade.json"
VERSION = re.compile(r"[0-9]+\.[0-9]+\.[0-9]+(?:[-+][0-9A-Za-z.-]+)?\Z")
SHA = re.compile(r"[0-9a-f]{40}\Z")
DIGEST = re.compile(r"[0-9a-f]{64}\Z")
MAX_PACKAGE = 2 * 1024 * 1024


def verified_contents(archive, version, digest):
    if not VERSION.fullmatch(version) or not DIGEST.fullmatch(digest):
        raise ValueError("invalid release identity")
    if hashlib.sha256(archive).hexdigest() != digest:
        raise ValueError("release package digest mismatch")
    with tempfile.TemporaryFile() as file:
        file.write(archive)
        file.seek(0)
        with tarfile.open(fileobj=file, mode="r:gz") as package:
            members = package.getmembers()
            names = {member.name for member in members}
            if names not in (FILES, FILES | {UPGRADE_FILE}) or len(members) != len(names):
                raise ValueError("unexpected release package contents")
            if any(not member.isfile() or member.size > MAX_PACKAGE for member in members):
                raise ValueError("unsafe release package member")
            contents = {member.name: package.extractfile(member).read() for member in members}
    manifest = json.loads(contents["release-manifest.json"])
    if not isinstance(manifest, dict) or set(manifest) != {"schema_version", "version", "root_sha", "gitlinks", "images"}:
        raise ValueError("invalid release manifest")
    if manifest["schema_version"] != 2 or manifest["version"] != version or not isinstance(manifest["root_sha"], str) or not SHA.fullmatch(manifest["root_sha"]):
        raise ValueError("release manifest mismatch")
    for field, regex in (("gitlinks", SHA), ("images", re.compile(r"sha256:[0-9a-f]{64}\Z"))):
        entries = manifest[field]
        if not isinstance(entries, dict) or set(entries) != {"server", "client"} or not all(isinstance(value, str) and regex.fullmatch(value) for value in entries.values()):
            raise ValueError("invalid release component digest")
    if UPGRADE_FILE in contents:
        upgrade = json.loads(contents[UPGRADE_FILE])
        if (not isinstance(upgrade, dict) or set(upgrade) != {"base_server_sha", "candidate_server_sha", "compatibility", "base_version"}
                or not all(isinstance(upgrade[key], str) and SHA.fullmatch(upgrade[key]) for key in ("base_server_sha", "candidate_server_sha"))
                or not isinstance(upgrade["base_version"], str) or not VERSION.fullmatch(upgrade["base_version"])
                or upgrade["compatibility"] not in ("compatible", "incompatible")
                or upgrade["candidate_server_sha"] != manifest["gitlinks"]["server"]):
            raise ValueError("invalid managed upgrade policy")
    compose = contents["docker-compose.yml"].decode("utf-8")
    for component in ("server", "client"):
        reference = f"ghcr.io/shafranovkirill/delivest-{component}@{manifest['images'][component]}"
        variable = f"DELIVEST_{component.upper()}_IMAGE"
        if f"${{{variable}:-{reference}}}" not in compose:
            raise ValueError("Compose image differs from release manifest")
    if "agent:" in compose:
        raise ValueError("managed package includes legacy Agent")
    return contents, manifest


def install(url, version, digest, destination):
    if not url.startswith("https://"):
        raise ValueError("release package requires HTTPS")
    if destination.exists():
        manifest_path = destination / "release-manifest.json"
        digest_path = destination / ".package-sha256"
        files_path = destination / ".package-files.json"
        if (manifest_path.is_file() and digest_path.is_file() and
                digest_path.read_text().strip() == digest and
                files_path.is_file() and
                all((destination / name).is_file() and
                    hashlib.sha256((destination / name).read_bytes()).hexdigest() == expected
                    for name, expected in json.loads(files_path.read_text()).items()) and
                set(json.loads(files_path.read_text())) in (FILES, FILES | {UPGRADE_FILE}) and
                json.loads(manifest_path.read_text())["version"] == version):
            return json.loads(manifest_path.read_text())
        raise ValueError("installed release differs from pinned version")
    request = urllib.request.Request(url, headers={"User-Agent": "delivest-node"})
    with urllib.request.urlopen(request, timeout=30) as response:
        archive = response.read(MAX_PACKAGE + 1)
    if len(archive) > MAX_PACKAGE:
        raise ValueError("release package too large")
    contents, manifest = verified_contents(archive, version, digest)
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".release-", dir=destination.parent) as temp:
        staged = Path(temp)
        for name, payload in contents.items():
            path = staged / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(payload)
        (staged / ".package-sha256").write_text(digest + "\n")
        (staged / ".package-files.json").write_text(json.dumps({name: hashlib.sha256(payload).hexdigest()
                                                                for name, payload in contents.items()}))
        os.rename(staged, destination)
    return manifest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--url", required=True)
    parser.add_argument("--version", required=True)
    parser.add_argument("--sha256", required=True)
    parser.add_argument("--destination", type=Path, required=True)
    args = parser.parse_args()
    print(json.dumps(install(args.url, args.version, args.sha256, args.destination)))


if __name__ == "__main__":
    main()
