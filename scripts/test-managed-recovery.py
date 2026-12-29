#!/usr/bin/env python3
"""Opt-in Docker drill for consistent snapshot recovery without the source project."""

import hashlib
import importlib.util
import json
import os
import shutil
from pathlib import Path
import subprocess
import tempfile
import time
import uuid


ROOT = Path(__file__).resolve().parents[1]
SEAWEED = "chrislusf/seaweedfs:4.50@sha256:c2658820e763294a9e9de7b36c81e59b879e3459148351aee4e31a126ca64860"


def load_helper(name):
    spec = importlib.util.spec_from_file_location(name, ROOT / "priv" / (name + ".py"))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def docker(*args, check=True):
    return subprocess.run(
        ["docker", *args], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        text=True, check=check
    ).stdout.strip()


def wait(check):
    deadline = time.monotonic() + 60
    while time.monotonic() < deadline:
        if check():
            return
        time.sleep(1)
    raise RuntimeError("isolated drill service did not become ready")


def remove_container(name):
    docker("stop", name, check=False)
    docker("rm", "-v", name, check=False)


def start_pg(name, volume, postgres_image):
    docker(
        "run", "--pull", "never", "-d", "--name", name, "--network", "none",
        "-e", "POSTGRES_PASSWORD=stage4-test", "-e", "POSTGRES_DB=drill",
        "--mount", f"type=volume,src={volume},dst=/var/lib/postgresql/data", postgres_image
    )
    wait_pg(name)


def wait_pg(name):
    wait(lambda: "accepting connections" in docker(
        "exec", name, "pg_isready", "-h", "127.0.0.1", "-U", "postgres", check=False
    ))


def sql(name, query):
    return docker("exec", name, "psql", "-v", "ON_ERROR_STOP=1",
                  "-U", "postgres", "-d", "drill", "-Atc", query)


def start_s3(name, volume, config):
    docker(
        "run", "--pull", "never", "-d", "--name", name, "-p", "127.0.0.1::8333",
        "--mount", f"type=volume,src={volume},dst=/data",
        "-v", f"{config}:/config.json:ro,Z", SEAWEED,
        "server", "-s3", "-s3.port=8333", "-dir=/data", "-ip=localhost", "-ip.bind=0.0.0.0",
        "-s3.config=/config.json"
    )
    return "http://" + docker("port", name, "8333/tcp")


def aws(endpoint, *args, check=True):
    env = dict(os.environ, AWS_ACCESS_KEY_ID="stage4-test", AWS_SECRET_ACCESS_KEY="stage4-secret",
               AWS_DEFAULT_REGION="us-east-1", AWS_MAX_ATTEMPTS="1", AWS_EC2_METADATA_DISABLED="true",
               AWS_REQUEST_CHECKSUM_CALCULATION="when_required",
               AWS_RESPONSE_CHECKSUM_VALIDATION="when_required")
    return subprocess.run(
        ["aws", "--endpoint-url", endpoint, "--cli-connect-timeout", "1",
         "--cli-read-timeout", "5", "s3api", *args],
        stdout=subprocess.DEVNULL, stderr=None if check else subprocess.DEVNULL, env=env, check=check
    ).returncode == 0


def create_volumes(project, keys):
    result = {key: f"{project}_{key}" for key in keys}
    for key, name in result.items():
        docker("volume", "create", "--label", f"com.docker.compose.project={project}",
               "--label", f"com.docker.compose.volume={key}", name)
    return result


def create_project(directory, postgres_image):
    (directory / "release").mkdir(parents=True)
    (directory / "deploy/nginx").mkdir(parents=True)
    (directory / "deploy/nginx/gateway.conf.template").write_text("# synthetic package\n")
    (directory / "docker-compose.yml").write_text(f"""
services:
  postgres:
    image: {postgres_image}
    container_name: ${{COMPOSE_PROJECT_NAME}}
    network_mode: none
    environment:
      POSTGRES_USER: postgres
      POSTGRES_PASSWORD: stage4-test
      POSTGRES_DB: drill
    volumes:
      - postgres_prod_data:/var/lib/postgresql/data
volumes:
  postgres_prod_data:
""")
    (directory / ".env").write_text("SECRET_KEY_BASE=synthetic-test-only\nDB_NAME=drill\nDB_USER=postgres\nGATEWAY_PORT=18080\n")
    (directory / "release/release-manifest.json").write_text('{"version":"1.25.0"}\n')
    (directory / "release/.package-sha256").write_text("a" * 64 + "\n")
    (directory / "reservation.json").write_text(json.dumps(
        {"release_version": "1.25.0", "release_sha256": "a" * 64}
    ))


def application(db, image, migrate=False):
    # Share only the isolated PostgreSQL loopback. Never migrate the restored DB.
    opts = ["run", "--pull", "never", "--network", "container:" + db,
            "-e", "DATABASE_URL=postgres://postgres:stage4-test@127.0.0.1/drill",
            "-e", "SECRET_KEY_BASE=" + "synthetic" * 10, "-e", "PHX_SERVER=true",
            "-e", "S3_ACCESS_KEY=test", "-e", "S3_SECRET_KEY=test",
            "-e", "S3_HOST=127.0.0.1", "-e", "ERL_FLAGS=+S 2:2"]
    if migrate:
        docker(*opts, "--rm", image, "bin/delivest", "eval", "Delivest.Release.migrate")
        return
    name = db + "-app"
    docker(*opts, "-d", "--name", name, image, "bin/delivest", "start")
    try:
        def ready():
            body = docker("exec", db, "wget", "-T", "2", "-qO-", "http://127.0.0.1:4000/ready", check=False)
            return body and json.loads(body).get("checks") == {"database": "ok", "migrations": "ok"}
        wait(ready)
    finally:
        remove_container(name)


def drill(directory):
    backup = load_helper("backup-instance")
    backup_database = load_helper("backup-database")
    restore = load_helper("restore-instance")
    run_id = "delivest-stage4-" + uuid.uuid4().hex[:12]
    source = run_id + "-source"
    sibling = run_id + "-sibling"
    target = run_id + "-target"
    volumes = {}
    sibling_volumes = {}
    recovered = {}
    staged_transfer = {}
    compose = []
    began = time.monotonic()
    try:
        s3_config = directory / "s3.json"
        s3_config.write_text(json.dumps({"identities": [{
            "name": "drill",
            "credentials": [{"accessKey": "stage4-test", "secretKey": "stage4-secret"}],
            "actions": ["Admin", "Read", "List", "Tagging", "Write"],
        }]}))
        volumes = create_volumes(source, backup.VOLUMES)
        sibling_volumes = create_volumes(sibling, ["postgres_prod_data"])
        source_dir = directory / "source"
        create_project(source_dir, backup.HELPER_IMAGE)
        compose_file = source_dir / "docker-compose.yml"
        compose = ["compose", "-p", source, "--project-directory", str(source_dir), "-f", str(compose_file)]
        subprocess.run(["docker", *compose, "up", "-d", "--pull", "never", "postgres"],
                       env={**os.environ, "COMPOSE_PROJECT_NAME": source}, check=True)
        wait_pg(source)
        start_pg(sibling, sibling_volumes["postgres_prod_data"], backup.HELPER_IMAGE)
        image = os.environ.get("DRILL_SERVER_IMAGE")
        if image:
            application(source, image, migrate=True)
        else:
            sql(source, "create table schema_migrations(version bigint); "
                        "insert into schema_migrations values (20261128000000)")
        sql(source, "create table drill_orders(id int primary key, media text); "
                    "insert into drill_orders values (42, 'photo.png')")
        sql(sibling, "create table orders(id int primary key); insert into orders values (7)")
        endpoint = start_s3(source + "-s3", volumes["s3_data"], s3_config)
        wait(lambda: aws(endpoint, "list-buckets", check=False))
        media = directory / "original.png"
        media.write_bytes(b"synthetic media object for managed recovery")
        aws(endpoint, "create-bucket", "--bucket", "stage4-media")
        wait(lambda: aws(endpoint, "put-object", "--bucket", "stage4-media", "--key",
                         "photo.png", "--body", str(media), check=False))
        instance_id = str(uuid.uuid4())
        instance = dict(instance_id=instance_id, project_name=source, placement_revision=1,
                        project_dir=str(source_dir), compose_files=[str(compose_file)],
                        env_file=str(source_dir / ".env"), gateway_port=18080)
        config = {"volumes": {key: {"name": name} for key, name in volumes.items()}}

        logical_dump = directory / "database.dump"
        database_metadata = backup_database.capture(instance, logical_dump)
        assert database_metadata["size"] == logical_dump.stat().st_size
        assert sql(source, "select id from drill_orders") == "42"
        capture_started = time.monotonic()
        docker("stop", source, source + "-s3")
        archive = directory / "backup" / "snapshot.tar.gz"
        saved = backup.export(instance, config, archive, "2026-11-28T10:00:00Z")
        capture_seconds = round(time.monotonic() - capture_started, 2)
        remove_container(source)
        remove_container(source + "-s3")
        docker("volume", "rm", *volumes.values())
        volumes = {}
        damaged = directory / "damaged.tar.gz"
        shutil.copyfile(archive, damaged)
        with damaged.open("r+b") as output:
            output.truncate(damaged.stat().st_size - 1)
        try:
            restore.restore(damaged, saved["sha256"], directory / "corrupt")
        except ValueError as error:
            assert str(error) == "snapshot checksum mismatch"
        else:
            raise AssertionError("damaged archive accepted")
        assert not (directory / "corrupt").exists()

        verifier = ROOT / "priv/verify-recovery-drill.py"
        with archive.open("rb") as snapshot:
            verified = subprocess.run(
                ["python3", str(verifier), saved["sha256"], instance_id],
                stdin=snapshot, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                text=True, check=True,
            )
        assert json.loads(verified.stdout)["checks"] == [
            "archive_integrity", "postgres_boot", "application_schema", "media_files"
        ]

        transfer = ROOT / "priv/stage-placement-transfer.py"
        command = [
            "python3", str(transfer), str(archive), "--sha256", saved["sha256"],
            "--instance-id", instance_id, "--revision", "2", "--gateway-port", "18082",
            "--operation-id", str(uuid.uuid4()), "--state-dir", str(directory / "target-state"),
        ]
        staged = json.loads(subprocess.check_output(command, text=True))
        registration = staged["registration"]
        staged_transfer = {
            key: registration["project_name"] + "_" + key for key in restore.VOLUMES
        }
        assert registration["instance_id"] == instance_id
        assert registration["placement_revision"] == 2
        assert registration["gateway_port"] == 18082
        assert "GATEWAY_PORT=18082" in Path(registration["env_file"]).read_text()
        assert staged["status"] == "stopped"
        assert not docker("ps", "--all", "--quiet", "--filter",
                          "label=com.docker.compose.project=" + registration["project_name"])
        repeated = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
        assert repeated.returncode == 1
        assert all(docker("volume", "inspect", name) for name in staged_transfer.values())

        recovery_started = time.monotonic()
        result = restore.restore(archive, saved["sha256"], directory / "target")
        recovered = result["volumes"]
        assert result["instance_id"] == instance_id
        assert result["captured_at"] == saved["captured_at"]
        assert result["release_version"] == saved["release_version"]
        start_pg(target, recovered["postgres_prod_data"], backup.HELPER_IMAGE)
        object_key = sql(target, "select media from drill_orders where id = 42")
        docker("exec", target, "createdb", "-U", "postgres", "logical_drill")
        with logical_dump.open("rb") as contents:
            subprocess.run(["docker", "exec", "-i", target, "pg_restore", "-U", "postgres",
                            "--exit-on-error", "-d", "logical_drill"], stdin=contents, check=True)
        logical_order = docker("exec", target, "psql", "-U", "postgres", "-d", "logical_drill",
                               "-Atc", "select id from drill_orders")
        assert logical_order == "42"
        endpoint = start_s3(target + "-s3", recovered["s3_data"], s3_config)
        wait(lambda: aws(endpoint, "list-buckets", check=False))
        restored_media = directory / "restored.png"
        wait(lambda: aws(endpoint, "get-object", "--bucket", "stage4-media", "--key",
                         object_key, str(restored_media), check=False))
        assert hashlib.sha256(restored_media.read_bytes()).digest() == hashlib.sha256(media.read_bytes()).digest()
        assert sql(sibling, "select id from orders") == "7"
        if image:
            application(target, image)
        print(json.dumps({"application_ready": True if image else None, "verified_order": 42, "media_verified": True, "neighbor_available": True,
                          "source_removed_before_restore": True, "wrong_checksum_rejected": True, "damaged_archive_rejected": True,
                          "online_postgres_dump_restored": True, "transfer_staged": True,
                          "capture_seconds": capture_seconds,
                          "recovery_seconds": round(time.monotonic() - recovery_started, 2),
                          "elapsed_seconds": round(time.monotonic() - began, 2)}))
    except (RuntimeError, subprocess.CalledProcessError):
        for name in [source + "-s3", target + "-s3"]:
            subprocess.run(["docker", "logs", "--tail", "25", name], check=False)
        raise
    finally:
        if compose:
            subprocess.run(["docker", *compose, "down"],
                           env={**os.environ, "COMPOSE_PROJECT_NAME": source},
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False)
        for name in [source, sibling, target, source + "-s3", target + "-s3"]:
            remove_container(name)
        for existing in [volumes, sibling_volumes, recovered, staged_transfer]:
            if existing:
                docker("volume", "rm", *existing.values(), check=False)


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="delivest-managed-recovery-") as temporary:
        os.umask(0o077)
        drill(Path(temporary))
