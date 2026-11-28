#!/usr/bin/env python3
"""Export a stopped, registered Compose project as a portable full snapshot."""

import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tarfile
import tempfile

VOLUMES = ("postgres_prod_data", "s3_data", "public_site_state", "instance_backups")
HELPER_IMAGE = "postgres:16-alpine@sha256:0cefaabd882e42bcb2a2f3dc56d3ce4770560ba62fd7f197f1a2e008fd5731ab"
PROJECT_FILES = (
    ("docker-compose.yml", "docker-compose.yml"),
    (".env", ".env"),
    ("reservation.json", "reservation.json"),
    ("release-manifest.json", "release/release-manifest.json"),
    (".package-sha256", "release/.package-sha256"),
    ("deploy/nginx/gateway.conf.template", "deploy/nginx/gateway.conf.template"),
)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def add_bytes(archive, name, data):
    member = tarfile.TarInfo(name)
    member.size = len(data)
    member.mode = 0o600
    archive.addfile(member, io.BytesIO(data))


def export(instance, config, destination, captured_at):
    directory = Path(instance["project_dir"]).resolve(strict=True)
    destination = Path(destination)
    destination.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(destination.parent, 0o700)
    project_name = instance["project_name"]
    config_volumes = config["volumes"]
    files = {}
    payloads = {}

    for archive_name, local_name in PROJECT_FILES:
        path = directory / local_name
        if path.is_symlink() or not path.is_file() or not path.resolve().is_relative_to(directory):
            raise ValueError("required project file missing or unsafe")
        payloads["project/" + archive_name] = path.read_bytes()

    release_manifest = json.loads(payloads["project/release-manifest.json"])
    if not isinstance(release_manifest.get("version"), str):
        raise ValueError("release manifest has no version")
    package_digest = payloads["project/.package-sha256"].decode().strip()
    if len(package_digest) != 64 or any(c not in "0123456789abcdef" for c in package_digest):
        raise ValueError("invalid release package checksum")

    with tempfile.TemporaryDirectory(prefix="parts-", dir=destination.parent) as parts:
        parts = Path(parts)
        os.chmod(parts, 0o700)
        for volume_key in VOLUMES:
            volume = config_volumes[volume_key]["name"]
            expected_name = project_name + "_" + volume_key
            if volume != expected_name:
                raise ValueError("Compose volume is outside the registered project")
            result = subprocess.run(
                ["docker", "volume", "inspect", volume], capture_output=True, check=True
            )
            inspected = json.loads(result.stdout)[0]
            labels = inspected.get("Labels") or {}
            if labels.get("com.docker.compose.project") != project_name or labels.get("com.docker.compose.volume") != volume_key:
                raise ValueError("volume ownership does not match the registered project")
            volume_file = parts / (volume_key + ".tar")
            with volume_file.open("xb") as output:
                os.chmod(volume_file, 0o600)
                subprocess.run(
                    ["docker", "run", "--rm", "--network", "none",
                     "--mount", f"type=volume,src={volume},dst=/source,readonly",
                     HELPER_IMAGE, "tar", "-C", "/source", "-cf", "-", "."],
                    stdout=output, stderr=subprocess.DEVNULL, check=True,
                )
            payloads["volumes/" + volume_key + ".tar"] = volume_file

        for name, data in payloads.items():
            if isinstance(data, Path):
                with data.open("rb") as source:
                    checksum = hashlib.file_digest(source, "sha256").hexdigest()
                files[name] = {"sha256": checksum, "size": data.stat().st_size}
            else:
                files[name] = {"sha256": digest(data), "size": len(data)}

        manifest = {
            "schema_version": 1,
            "instance_id": instance["instance_id"],
            "project_name": project_name,
            "placement_revision": instance["placement_revision"],
            "captured_at": captured_at,
            "release_version": release_manifest["version"],
            "release_manifest_sha256": digest(payloads["project/release-manifest.json"]),
            "files": files,
        }
        with destination.open("xb") as output:
            os.chmod(destination, 0o600)
            with tarfile.open(fileobj=output, mode="w:gz") as archive:
                add_bytes(archive, "manifest.json", json.dumps(manifest, sort_keys=True).encode())
                for name, data in sorted(payloads.items()):
                    if isinstance(data, Path):
                        archive.add(data, arcname=name, recursive=False)
                    else:
                        add_bytes(archive, name, data)

    with destination.open("rb") as source:
        checksum = hashlib.file_digest(source, "sha256").hexdigest()
    result = {
        "sha256": checksum,
        "size": destination.stat().st_size,
        "captured_at": captured_at,
        "release_version": manifest["release_version"],
    }
    return result


if __name__ == "__main__":
    try:
        instance = json.loads(os.environ["DELIVEST_BACKUP_INSTANCE"])
        config = json.loads(os.environ["DELIVEST_BACKUP_COMPOSE"])
        result = export(instance, config, sys.argv[1], sys.argv[2])
        print(json.dumps(result))
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError) as error:
        print("backup export failed: " + type(error).__name__, file=sys.stderr)
        sys.exit(1)
