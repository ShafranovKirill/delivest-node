#!/usr/bin/env python3
"""Import a managed snapshot into a reserved target placement without starting it."""

import argparse
import base64
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
from uuid import UUID

spec = importlib.util.spec_from_file_location(
    "restore_instance", Path(__file__).with_name("restore-instance.py")
)
restore = importlib.util.module_from_spec(spec)
spec.loader.exec_module(restore)


def canonical_uuid(value):
    try:
        if str(UUID(value)) == value:
            return value
    except ValueError:
        pass
    raise argparse.ArgumentTypeError("expected a canonical UUID")


def docker(*args, stdin=None):
    return subprocess.run(
        ["docker", *args], stdin=stdin, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=True
    ).stdout


def registered_ports(state_dir):
    registry = state_dir / "instances.json"
    if not registry.exists():
        return set()
    entries = json.loads(registry.read_text())
    if not isinstance(entries, dict):
        raise ValueError("invalid target registry")
    return {entry["gateway_port"] for entry in entries.values()}


def stage_volume(project, key, archive, operation, created):
    name = project + "_" + key
    labels = {
        "com.docker.compose.project": project,
        "com.docker.compose.volume": key,
        "delivest.transfer": operation,
    }
    flat = [part for label, value in labels.items() for part in ("--label", f"{label}={value}")]
    docker("volume", "create", *flat, name)
    observed = json.loads(docker("volume", "inspect", name))
    metadata = observed[0]["Labels"]
    if not isinstance(metadata, dict) or any(metadata.get(label) != value for label, value in labels.items()):
        raise ValueError("target volume belongs to another project or operation")
    created.append(name)
    with archive.open("rb") as source:
        docker(
            "run", "--rm", "--interactive", "--network", "none", "--pull", "never",
            "--mount", f"type=volume,src={name},dst=/restore",
            restore.HELPER_IMAGE, "tar", "-C", "/restore", "-xpf", "-", stdin=source
        )


def project_files(source, destination, port, operation):
    paths = ("docker-compose.yml", "deploy/nginx/gateway.conf.template")
    for relative in paths:
        local = destination / relative
        local.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source / relative, local)

    release = destination / "release"
    (release / "deploy/nginx").mkdir(parents=True)
    for relative in paths + ("release-manifest.json", ".package-sha256"):
        shutil.copyfile(source / relative, release / relative)

    env = (source / ".env").read_text()
    env, replaced = re.subn(r"(?m)^GATEWAY_PORT=[^\r\n]*$", f"GATEWAY_PORT={port}", env)
    if replaced != 1:
        raise ValueError("snapshot has no unique gateway port setting")
    (destination / ".env").write_text(env)

    reservation = json.loads((source / "reservation.json").read_text())
    reservation["gateway_port"] = port
    for name, payload in {
        "reservation.json": reservation,
        "stage.json": {"stage": "ready"},
        "bootstrap-ack.json": {"acknowledged": True},
        "transfer.json": {"operation_id": operation},
    }.items():
        (destination / name).write_text(json.dumps(payload) + "\n")


def stage(args):
    if not restore.valid_checksum(args.sha256) or not 1_024 <= args.gateway_port <= 65_535:
        raise ValueError("invalid checksum or port")
    if args.revision < 2:
        raise ValueError("target revision must advance the placement")
    state_dir = args.state_dir.resolve()
    project = "delivest-" + args.instance_id.replace("-", "")
    parent = state_dir / "projects"
    parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    directory = parent / args.instance_id
    lock = parent / (".transfer-" + args.instance_id)

    registration = {
        "instance_id": args.instance_id,
        "placement_revision": args.revision,
        "project_name": project,
        "project_dir": str(directory),
        "compose_files": [str(directory / "docker-compose.yml")],
        "env_file": str(directory / ".env"),
        "gateway_port": args.gateway_port,
    }
    created = []
    lock.mkdir(mode=0o700)
    try:
        if directory.exists() or directory.is_symlink():
            raise ValueError("target project directory exists")
        if args.gateway_port in registered_ports(state_dir):
            raise ValueError("target port is already registered")
        existing = docker("volume", "ls", "--format", "{{.Name}}").decode().splitlines()
        if any(project + "_" + key in existing for key in restore.VOLUMES):
            raise ValueError("target project volumes already exist")
        if docker("ps", "--all", "--quiet", "--filter", "label=com.docker.compose.project=" + project).strip():
            raise ValueError("target project containers already exist")

        with tempfile.TemporaryDirectory(prefix=".placement-", dir=parent) as temporary:
            staging = Path(temporary)
            manifest = restore.read_archive(args.archive, args.sha256, staging)
            if manifest["instance_id"] != args.instance_id or manifest["placement_revision"] >= args.revision:
                raise ValueError("snapshot does not belong to an earlier placement of this franchise")
            for key in restore.VOLUMES:
                restore.check_volume_archive(staging / "volumes" / f"{key}.tar")

            prepared = staging / "prepared"
            prepared.mkdir(mode=0o700)
            project_files(staging / "project", prepared, args.gateway_port, args.operation_id)

            for key in restore.VOLUMES:
                stage_volume(project, key, staging / "volumes" / f"{key}.tar", args.operation_id, created)

            prepared.rename(directory)
    except BaseException:
        for name in reversed(created):
            try:
                docker("volume", "rm", name)
            except (OSError, subprocess.SubprocessError):
                pass
        raise
    finally:
        lock.rmdir()

    return {
        "release_version": manifest["release_version"],
        "registration": registration,
        "registration_base64": base64.b64encode(json.dumps(registration).encode()).decode(),
        "status": "stopped",
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("archive", type=Path)
    parser.add_argument("--sha256", required=True)
    parser.add_argument("--instance-id", required=True, type=canonical_uuid)
    parser.add_argument("--operation-id", required=True, type=canonical_uuid)
    parser.add_argument("--revision", required=True, type=int)
    parser.add_argument("--gateway-port", required=True, type=int)
    parser.add_argument(
        "--state-dir", type=Path, default=Path(os.environ.get("DELIVEST_NODE_STATE_DIR", "/var/lib/delivest-node"))
    )
    args = parser.parse_args()
    os.umask(0o077)
    try:
        print(json.dumps(stage(args)))
    except (OSError, ValueError, KeyError, tarfile.TarError, subprocess.SubprocessError) as error:
        parser.exit(1, f"placement staging failed ({type(error).__name__})\n")


if __name__ == "__main__":
    main()
