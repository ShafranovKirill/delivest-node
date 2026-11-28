#!/usr/bin/env python3
"""Opt-in Docker drill for deleting one stopped managed project beside a live neighbor."""

import json
import os
from pathlib import Path
import socket
import subprocess
import tempfile
import uuid


COMPOSE = """services:
  gateway:
    image: alpine:latest
    command: ["sleep", "3600"]
    ports:
      - "127.0.0.1:${GATEWAY_PORT}:8080"
  server:
    image: alpine:latest
    command: ["sleep", "3600"]
    volumes:
      - public_site_state:/app/state
      - instance_backups:/instance-backups
  client:
    image: alpine:latest
    command: ["sleep", "3600"]
  postgres:
    image: alpine:latest
    command: ["sleep", "3600"]
    volumes:
      - postgres_prod_data:/var/lib/postgresql/data
  s3:
    image: alpine:latest
    command: ["sleep", "3600"]
    volumes:
      - s3_data:/data
volumes:
  postgres_prod_data:
  s3_data:
  public_site_state:
  instance_backups:
"""

ELIXIR = r'''
defmodule DeletionDrillRouter do
  def request(%{"action" => "owned_routes"}), do: {:ok, %{"count" => 0}}
end
root = System.fetch_env!("DELIVEST_DELETION_DRILL_ROOT")
Application.put_env(:delivest_node, :state_dir, root)
Application.put_env(:delivest_node, :router_adapter, DeletionDrillRouter)
{:ok, registry} = DelivestNode.Registry.start_link(path: Path.join(root, "instances.json"), name: nil)
target = root |> Path.join("target.json") |> File.read!() |> Jason.decode!()
neighbor = root |> Path.join("neighbor.json") |> File.read!() |> Jason.decode!()
{:ok, ^target} = DelivestNode.Registry.put(target, registry)
{:ok, ^neighbor} = DelivestNode.Registry.put(neighbor, registry)
{:ok, _} = DelivestNode.Compose.delete_preflight(target)
{:ok, %{"deleted" => true, "instance_id" => deleted_id}} =
  DelivestNode.Deletion.run(target, System.fetch_env!("DELIVEST_DELETION_DRILL_OPERATION"), fn _ -> :ok end, registry)
true = deleted_id == target["instance_id"]
:error = DelivestNode.Registry.get(target["instance_id"], registry)
{:ok, ^neighbor} = DelivestNode.Registry.get(neighbor["instance_id"], registry)
{:ok, %{"status" => "running"}} = DelivestNode.Compose.status(neighbor)
IO.puts("Node deletion and neighbor registry checks passed")
'''


def run(*args, env=None):
    return subprocess.run(args, check=True, text=True, capture_output=True, env=env)


def free_port():
    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        return listener.getsockname()[1]


def project(root, instance_id, port):
    name = "delivest-" + instance_id.replace("-", "")
    directory = root / "projects" / instance_id
    directory.mkdir(parents=True)
    compose = directory / "docker-compose.yml"
    compose.write_text(COMPOSE)
    env_file = directory / ".env"
    env_file.write_text(f"COMPOSE_PROJECT_NAME={name}\nGATEWAY_PORT={port}\n")
    (directory / "reservation.json").write_text(json.dumps({"gateway_port": port}))
    (directory / "stage.json").write_text(json.dumps({"stage": "ready"}))
    return {
        "instance_id": instance_id,
        "project_name": name,
        "project_dir": str(directory),
        "compose_files": [str(compose)],
        "env_file": str(env_file),
        "gateway_port": port,
        "placement_revision": 1,
    }


def compose_args(root, instance):
    return ("docker", "compose", "-p", instance["project_name"],
            "-f", str(root / "cleanup.yml"))


def main():
    run("docker", "info", "--format", "{{.ServerVersion}}")
    run("docker", "image", "inspect", "alpine:latest")
    with tempfile.TemporaryDirectory(prefix="delivest-deletion-drill-") as temporary:
        root = Path(temporary)
        (root / "cleanup.yml").write_text(COMPOSE)
        target = project(root, str(uuid.uuid4()), free_port())
        neighbor = project(root, str(uuid.uuid4()), free_port())
        (root / "target.json").write_text(json.dumps(target))
        (root / "neighbor.json").write_text(json.dumps(neighbor))
        projects = (target, neighbor)
        try:
            for instance in projects:
                run("docker", "compose", "-p", instance["project_name"], "-f",
                    instance["compose_files"][0], "--env-file", instance["env_file"],
                    "up", "-d", "--pull", "never")
            sentinel = "neighbor-" + uuid.uuid4().hex
            run("docker", "compose", "-p", neighbor["project_name"], "-f",
                neighbor["compose_files"][0], "--env-file", neighbor["env_file"],
                "exec", "-T", "postgres", "sh", "-c",
                f"printf '%s' '{sentinel}' > /var/lib/postgresql/data/sentinel")
            run("docker", "compose", "-p", target["project_name"], "-f",
                target["compose_files"][0], "--env-file", target["env_file"], "stop")

            env = os.environ.copy()
            env["DELIVEST_DELETION_DRILL_ROOT"] = str(root)
            env["DELIVEST_DELETION_DRILL_OPERATION"] = str(uuid.uuid4())
            result = run("mix", "run", "--no-start", "-e", ELIXIR, env=env)
            if "Node deletion and neighbor registry checks passed" not in result.stdout:
                raise AssertionError(result.stdout + result.stderr)

            persisted = run("docker", "compose", "-p", neighbor["project_name"], "-f",
                            neighbor["compose_files"][0], "--env-file", neighbor["env_file"],
                            "exec", "-T", "postgres", "cat", "/var/lib/postgresql/data/sentinel")
            if persisted.stdout != sentinel:
                raise AssertionError("neighbor volume sentinel changed")
            target_containers = run("docker", "ps", "-aq", "--filter",
                                    "label=com.docker.compose.project=" + target["project_name"])
            if target_containers.stdout.strip():
                raise AssertionError("target containers survived deletion")
            running = run("docker", "compose", "-p", neighbor["project_name"], "-f",
                          neighbor["compose_files"][0], "--env-file", neighbor["env_file"],
                          "ps", "--format", "json")
            if running.stdout.count('"State":"running"') != 5:
                raise AssertionError("neighbor containers changed state")
            volumes = run("docker", "volume", "ls", "--format", "{{.Name}}").stdout.splitlines()
            if any(name.startswith(target["project_name"] + "_") for name in volumes):
                raise AssertionError("target volume survived deletion")
            if sum(name.startswith(neighbor["project_name"] + "_") for name in volumes) != 4:
                raise AssertionError("neighbor volume missing")
            print("Deletion drill passed: target removed, neighbor 5/5 running, sentinel intact, volumes isolated")
        finally:
            cleanup_errors = []
            for instance in projects:
                env = os.environ.copy()
                env["GATEWAY_PORT"] = str(instance["gateway_port"])
                cleanup = subprocess.run(
                    (*compose_args(root, instance), "down", "--volumes", "--remove-orphans"),
                    env=env, capture_output=True, text=True,
                )
                if cleanup.returncode:
                    cleanup_errors.append("test project cleanup failed: " + cleanup.stderr)
                    continue
                containers = run("docker", "ps", "-aq", "--filter",
                                 "label=com.docker.compose.project=" + instance["project_name"])
                if containers.stdout.strip():
                    cleanup_errors.append("test project containers remain after cleanup")
                volumes = run("docker", "volume", "ls", "--format", "{{.Name}}").stdout.splitlines()
                if any(name.startswith(instance["project_name"] + "_") for name in volumes):
                    cleanup_errors.append("test project volumes remain after cleanup")
            if cleanup_errors:
                raise RuntimeError("; ".join(cleanup_errors))


if __name__ == "__main__":
    main()
