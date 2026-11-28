#!/usr/bin/env python3
"""Verify a managed snapshot on an isolated Docker host; read archive bytes from stdin."""

import hashlib
import importlib.util
import json
import os
from pathlib import Path, PurePosixPath
import subprocess
import sys
import tarfile
import tempfile
import time
from uuid import UUID, uuid4


RESTORE_PATH = Path(__file__).with_name("restore-instance.py")
spec = importlib.util.spec_from_file_location("delivest_restore_instance", RESTORE_PATH)
restore_module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(restore_module)


def docker(*args, capture=False, check=True):
    return subprocess.run(
        ["docker", *args], stdout=subprocess.PIPE if capture else subprocess.DEVNULL,
        stderr=subprocess.DEVNULL, check=check, text=capture,
    )


def copy_stdin(destination):
    with destination.open("xb") as output:
        while chunk := sys.stdin.buffer.read(1024 * 1024):
            output.write(chunk)


def database_settings(project):
    values = {}
    for line in (project / ".env").read_text().splitlines():
        if "=" in line and not line.startswith("#"):
            key, value = line.split("=", 1)
            if key in ("DB_NAME", "DB_USER"):
                values[key] = value
    database = values.get("DB_NAME")
    user = values.get("DB_USER")
    if not database or not user or not all(value.replace("_", "").isalnum() for value in (database, user)):
        raise ValueError("snapshot database settings are invalid")
    return database, user


def wait_postgres(container, user):
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        result = docker("exec", "--user", "postgres", container, "pg_isready", "-h",
                        "/var/run/postgresql", "-U", user, check=False)
        if result.returncode == 0:
            return
        time.sleep(1)
    raise RuntimeError("isolated PostgreSQL did not become ready")


def verify_database(container, database, user):
    query = (
        "select (to_regclass('public.schema_migrations') is not null) "
        "and (select count(*) from information_schema.tables "
        "where table_schema = 'public' and table_type = 'BASE TABLE') > 0"
    )
    result = docker("exec", "--user", "postgres", container, "psql", "-X", "-A", "-t",
                    "-v", "ON_ERROR_STOP=1", "-U", user, "-d", database, "-c", query,
                    capture=True)
    if result.stdout.strip() != "t":
        raise ValueError("restored application schema is incomplete")


def tar_hashes(stream):
    result = {}
    with tarfile.open(fileobj=stream, mode="r|") as archive:
        for member in archive:
            path = PurePosixPath(member.name)
            if member.isfile():
                with archive.extractfile(member) as payload:
                    digest = hashlib.sha256()
                    while chunk := payload.read(1024 * 1024):
                        digest.update(chunk)
                result[str(path)] = (member.size, digest.hexdigest())
    return result


def verify_media(staging, volume):
    with (staging / "volumes/s3_data.tar").open("rb") as original:
        expected = tar_hashes(original)
    command = ["docker", "run", "--rm", "--network", "none", "--pull", "never",
               "--mount", f"type=volume,src={volume},dst=/data,readonly",
               restore_module.HELPER_IMAGE, "tar", "-C", "/data", "-cf", "-", "."]
    process = subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    try:
        actual = tar_hashes(process.stdout)
    finally:
        process.stdout.close()
    if process.wait() != 0 or actual != expected:
        raise ValueError("restored media files differ from the snapshot")


def verify(archive, expected_sha, expected_instance, temporary):
    if not restore_module.valid_checksum(expected_sha):
        raise ValueError("invalid expected checksum")
    if str(UUID(expected_instance)) != expected_instance:
        raise ValueError("invalid instance ID")

    staging = temporary / "contents"
    staging.mkdir(mode=0o700)
    manifest = restore_module.read_archive(archive, expected_sha, staging)
    if manifest["instance_id"] != expected_instance:
        raise ValueError("snapshot belongs to another instance")

    recovery = temporary / "recovery"
    result = restore_module.restore(archive, expected_sha, recovery)
    volume = result["volumes"]["postgres_prod_data"]
    container = "delivest-drill-" + uuid4().hex
    started = False
    try:
        database, user = database_settings(recovery / "project")
        started = True
        docker("run", "-d", "--name", container, "--network", "none", "--pull", "never",
               "--user", "postgres", "--cap-drop", "ALL",
               "--security-opt", "no-new-privileges",
               "--mount", f"type=volume,src={volume},dst=/var/lib/postgresql/data",
               restore_module.HELPER_IMAGE)
        wait_postgres(container, user)
        verify_database(container, database, user)
        verify_media(staging, result["volumes"]["s3_data"])
        return {"status": "ok", "instance_id": expected_instance,
                "archive_sha256": expected_sha, "release_version": result["release_version"],
                "checks": ["archive_integrity", "postgres_boot", "application_schema", "media_files"]}
    finally:
        if started:
            docker("rm", "-f", container, check=False)
        for name in result["volumes"].values():
            docker("volume", "rm", name, check=False)


def main():
    if len(sys.argv) != 3:
        raise ValueError("expected checksum and instance ID")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="delivest-recovery-drill-") as directory:
        temporary = Path(directory)
        archive = temporary / "snapshot.tar.gz"
        copy_stdin(archive)
        result = verify(archive, sys.argv[1], sys.argv[2], temporary)
        print(json.dumps(result, separators=(",", ":")))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, RuntimeError, tarfile.TarError,
            subprocess.SubprocessError, KeyError) as error:
        print(f"isolated recovery verification failed ({type(error).__name__})", file=sys.stderr)
        sys.exit(1)
