#!/usr/bin/env python3
"""Capture an online custom-format PostgreSQL dump from one registered project."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys


def capture(instance, destination):
    directory = Path(instance["project_dir"]).resolve(strict=True)
    compose_files = [Path(path).resolve(strict=True) for path in instance["compose_files"]]
    if any(not path.is_relative_to(directory) for path in compose_files):
        raise ValueError("Compose file outside project")
    args = ["docker", "compose", "-p", instance["project_name"],
            "--project-directory", str(directory)]
    if instance.get("env_file"):
        env_file = Path(instance["env_file"]).resolve(strict=True)
        if not env_file.is_relative_to(directory):
            raise ValueError("environment outside project")
        args += ["--env-file", str(env_file)]
    for path in compose_files:
        args += ["-f", str(path)]
    args += ["exec", "-T", "postgres", "sh", "-c",
             'exec pg_dump --format=custom --username="$POSTGRES_USER" --dbname="$POSTGRES_DB"']
    environment = os.environ.copy()
    environment["COMPOSE_PROJECT_NAME"] = instance["project_name"]
    environment["GATEWAY_PORT"] = str(instance["gateway_port"])

    destination = Path(destination)
    with destination.open("xb") as output:
        os.chmod(destination, 0o600)
        subprocess.run(args, stdout=output, stderr=subprocess.DEVNULL, check=True, timeout=3500,
                       env=environment)
    with destination.open("rb") as source:
        if source.read(5) != b"PGDMP":
            raise ValueError("pg_dump did not produce a custom-format archive")
        source.seek(0)
        checksum = hashlib.file_digest(source, "sha256").hexdigest()
    return {"sha256": checksum, "size": destination.stat().st_size}


if __name__ == "__main__":
    try:
        instance = json.loads(os.environ["DELIVEST_BACKUP_INSTANCE"])
        result = capture(instance, sys.argv[1])
        print(json.dumps(result))
    except (OSError, KeyError, ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        print("database backup failed: " + type(error).__name__, file=sys.stderr)
        sys.exit(1)
