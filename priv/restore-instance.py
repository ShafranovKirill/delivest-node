#!/usr/bin/env python3
"""Stage a verified managed snapshot for isolated recovery on a Docker host."""

import argparse
from datetime import datetime
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shutil
import subprocess
import tarfile
import tempfile
from uuid import UUID, uuid4


VOLUMES = ("postgres_prod_data", "s3_data", "public_site_state", "instance_backups")
HELPER_IMAGE = "postgres:16-alpine@sha256:0cefaabd882e42bcb2a2f3dc56d3ce4770560ba62fd7f197f1a2e008fd5731ab"
PROJECT_FILES = (
    "docker-compose.yml",
    ".env",
    "reservation.json",
    "release-manifest.json",
    ".package-sha256",
    "deploy/nginx/gateway.conf.template",
)
MEMBERS = {f"project/{name}" for name in PROJECT_FILES}
MEMBERS.update(f"volumes/{name}.tar" for name in VOLUMES)
SHA256 = re.compile(r"[a-f0-9]{64}\Z")


def valid_checksum(value):
    return isinstance(value, str) and SHA256.fullmatch(value) is not None


def checksum(source):
    return hashlib.file_digest(source, "sha256").hexdigest()


def read_archive(path, expected, staging):
    with path.open("rb") as source:
        if checksum(source) != expected:
            raise ValueError("snapshot checksum mismatch")
        source.seek(0)
        with tarfile.open(fileobj=source, mode="r|gz") as archive:
            return read_members(archive, staging)


def read_members(archive, staging):
    files = {}
    manifest = None
    for member in archive:
        name = member.name
        if not member.isfile():
            raise ValueError("snapshot contains a non-file member")
        if name == "manifest.json" and manifest is None and member.size <= 65536:
            manifest = json.load(archive.extractfile(member))
        elif name in MEMBERS and name not in files:
            if name.startswith("project/") and member.size > 2 * 1024 * 1024:
                raise ValueError("snapshot project file exceeds its limit")
            target = staging / name
            target.parent.mkdir(mode=0o700, exist_ok=True, parents=True)
            with archive.extractfile(member) as incoming, target.open("xb") as output:
                shutil.copyfileobj(incoming, output)
            with target.open("rb") as checked:
                files[name] = {"sha256": checksum(checked), "size": target.stat().st_size}
        else:
            raise ValueError("unexpected or duplicate snapshot member")

    if not isinstance(manifest, dict) or manifest.get("schema_version") != 1:
        raise ValueError("unsupported snapshot schema")
    if set(files) != MEMBERS or manifest.get("files") != files:
        raise ValueError("snapshot member integrity check failed")
    if manifest.get("release_manifest_sha256") != files["project/release-manifest.json"]["sha256"]:
        raise ValueError("release manifest digest mismatch")
    release = json.loads((staging / "project/release-manifest.json").read_text())
    reservation = json.loads((staging / "project/reservation.json").read_text())
    package_sha = (staging / "project/.package-sha256").read_text().strip()
    if (not isinstance(release, dict) or not isinstance(reservation, dict)
            or not isinstance(manifest.get("release_version"), str)
            or release.get("version") != manifest["release_version"]
            or reservation.get("release_version") != manifest["release_version"]
            or not valid_checksum(package_sha) or reservation.get("release_sha256") != package_sha):
        raise ValueError("snapshot release identity mismatch")
    instance_id = manifest.get("instance_id")
    revision = manifest.get("placement_revision")
    captured_at = manifest.get("captured_at")
    if (not isinstance(instance_id, str) or str(UUID(instance_id)) != instance_id
            or type(revision) is not int or revision < 1
            or not isinstance(captured_at, str)
            or datetime.fromisoformat(captured_at.replace("Z", "+00:00")).tzinfo is None):
        raise ValueError("snapshot recovery point is invalid")
    return manifest


def check_volume_archive(path):
    names = set()
    with tarfile.open(path, mode="r|") as archive:
        for member in archive:
            relative = PurePosixPath(member.name)
            if (relative.is_absolute() or ".." in relative.parts or relative in names
                    or not (member.isfile() or member.isdir())
                    or (relative == PurePosixPath(".") and not member.isdir())):
                raise ValueError("unsafe volume archive member")
            names.add(relative)
    if PurePosixPath(".") not in names:
        raise ValueError("volume archive root is missing")


def docker(*args, stdin=None):
    return subprocess.run(
        ["docker", *args], stdin=stdin, stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, check=True
    )


def stage_volumes(staging, project, created):
    for key in VOLUMES:
        check_volume_archive(staging / "volumes" / f"{key}.tar")
    for key in VOLUMES:
        name = project + "_" + key
        docker(
            "volume", "create", "--label", f"com.docker.compose.project={project}",
            "--label", f"com.docker.compose.volume={key}",
            "--label", "delivest.recovery=staged", name
        )
        created.append(name)
        with (staging / "volumes" / f"{key}.tar").open("rb") as data:
            docker(
                "run", "--rm", "--interactive", "--network", "none", "--pull", "never",
                "--mount", f"type=volume,src={name},dst=/restore",
                HELPER_IMAGE, "tar", "-C", "/restore", "-xpf", "-", stdin=data
            )


def restore(archive, expected, output):
    if not valid_checksum(expected):
        raise ValueError("expected SHA256 must be 64 lowercase hex digits")
    output.mkdir(mode=0o700)
    project = "delivest-recovery-" + uuid4().hex
    created = []
    try:
        with tempfile.TemporaryDirectory(dir=output) as temporary:
            staging = Path(temporary)
            manifest = read_archive(archive, expected, staging)
            stage_volumes(staging, project, created)
            (staging / "project").rename(output / "project")
        result = {
            "instance_id": manifest["instance_id"],
            "source_placement_revision": manifest["placement_revision"],
            "captured_at": manifest["captured_at"],
            "release_version": manifest["release_version"],
            "archive_sha256": expected,
            "recovery_project": project,
            "volumes": dict(zip(VOLUMES, created)),
            "status": "staged",
        }
        (output / "recovery.json").write_text(json.dumps(result, indent=2) + "\n")
        return result
    except BaseException:
        for name in created:
            try:
                docker("volume", "rm", name)
            except (OSError, subprocess.SubprocessError):
                pass
        shutil.rmtree(output)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--sha256", required=True, help="checksum from the external backup registry")
    parser.add_argument("--output", required=True, type=Path, help="a new private staging directory")
    args = parser.parse_args()
    os.umask(0o077)
    try:
        print(json.dumps(restore(args.archive, args.sha256, args.output)))
    except (ValueError, OSError, tarfile.TarError, subprocess.SubprocessError) as error:
        parser.exit(1, f"isolated recovery failed ({type(error).__name__})\n")


if __name__ == "__main__":
    main()
