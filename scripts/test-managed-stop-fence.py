#!/usr/bin/env python3
"""Opt-in Docker check of a managed stop fence and explicit restart beside a live neighbor."""

import importlib.util
import json
import os
from pathlib import Path
import subprocess
import tempfile
import uuid


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("deletion_fixture", Path(__file__).with_name("test-managed-deletion.py"))
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)
COMPOSE = fixture.COMPOSE.replace("    command:", "    restart: always\n    command:")
SERVICES = {"gateway", "server", "client", "postgres", "s3"}


def run(*args, env=None):
    return subprocess.run(args, check=True, capture_output=True, text=True, env=env)


def compose(instance, *args):
    return run(
        "docker", "compose", "-p", instance["project_name"],
        "--project-directory", instance["project_dir"],
        "--env-file", instance["env_file"], "-f", instance["compose_files"][0], *args,
    )


def containers(instance):
    ids = run("docker", "ps", "--all", "--quiet", "--filter",
              "label=com.docker.compose.project=" + instance["project_name"]).stdout.split()
    result = {}
    for container_id in ids:
        inspected = json.loads(run("docker", "inspect", container_id).stdout)[0]
        labels = inspected["Config"]["Labels"]
        if labels.get("com.docker.compose.project") != instance["project_name"]:
            raise AssertionError("container project label changed")
        service = labels.get("com.docker.compose.service")
        if service in result:
            raise AssertionError("duplicate service container")
        result[service] = inspected
    if set(result) != SERVICES:
        raise AssertionError("managed project has missing or unexpected service containers")
    return result


def check(instance, policy, running):
    current = containers(instance)
    for service, container in current.items():
        if container["HostConfig"]["RestartPolicy"]["Name"] != policy:
            raise AssertionError(f"{service} restart policy differs from {policy}")
        if container["State"]["Running"] != running:
            raise AssertionError(f"{service} running state differs")


def node_action(root, instance, action):
    (root / "target.json").write_text(json.dumps(instance))
    env = dict(os.environ, DELIVEST_FENCE_DRILL_TARGET=str(root / "target.json"))
    expression = (
        'instance = System.fetch_env!("DELIVEST_FENCE_DRILL_TARGET") |> File.read!() |> Jason.decode!(); '
        f'{{:ok, %{{"status" => "{ "stopped" if action == "stop" else "running" }"}}}} '
        f'= DelivestNode.RestartGuard.{action}(instance); '
        'IO.puts("managed fence action passed")'
    )
    result = run("mix", "run", "--no-start", "-e", expression, env=env)
    if "managed fence action passed" not in result.stdout:
        raise AssertionError(result.stdout + result.stderr)


def offline_observer(root, projects):
    state = root / "offline"
    state.mkdir()
    (state / "instances.json").write_text(json.dumps({p["instance_id"]: p for p in projects}))
    env = dict(os.environ, DELIVEST_NODE_STATE_DIR=str(state), MIX_ENV="dev")
    for key in ("BASTION_URL", "DELIVEST_NODE_REGISTRATION_TOKEN"):
        env.pop(key, None)
    expression = """
    alias DelivestNode.{Registry, Watchdog, Channel.Heartbeat}
    :ok = GenServer.call(Heartbeat, :progress, 30000)
    for i <- Registry.list() do
      state = Path.join(i["project_dir"], "restart_guard.json") |> File.read!() |> Jason.decode!()
      5 = map_size(state)
    end
    pid = Process.whereis(Heartbeat)
    :ok = :sys.suspend(pid)
    :stalled = Watchdog.check(pid, 100)
    true = Enum.any?(1..100, fn _ ->
      Process.sleep(50)
      new = Process.whereis(Heartbeat)
      is_pid(new) and new != pid and GenServer.call(new, :progress, 30000) == :ok
    end)
    IO.puts("Offline observation and watchdog passed")
    """
    result = run("mix", "run", "-e", expression, env=env)
    assert "Offline observation and watchdog passed" in result.stdout
    print("Offline observation and watchdog passed")


def main():
    run("docker", "info", "--format", "{{.ServerVersion}}")
    run("docker", "image", "inspect", "alpine:latest")
    with tempfile.TemporaryDirectory(prefix="delivest-stop-fence-") as temporary:
        root = Path(temporary)
        target = fixture.project(root, str(uuid.uuid4()), fixture.free_port())
        neighbor = fixture.project(root, str(uuid.uuid4()), fixture.free_port())
        projects = (target, neighbor)
        for instance in projects:
            Path(instance["compose_files"][0]).write_text(COMPOSE)
        try:
            for instance in projects:
                compose(instance, "up", "--detach", "--pull", "never")
            check(target, "always", True)
            check(neighbor, "always", True)
            offline_observer(root, projects)
            check(neighbor, "always", True)
            node_action(root, target, "stop")
            check(target, "no", False)
            check(neighbor, "always", True)
            node_action(root, target, "start")
            check(target, "always", True)
            check(neighbor, "always", True)
            print("Managed stop fence passed: target 5/5 stopped with restart=no, neighbor 5/5 running, explicit start rearmed")
        finally:
            errors = []
            for instance in projects:
                cleanup = subprocess.run(
                    ["docker", "compose", "-p", instance["project_name"],
                     "--project-directory", instance["project_dir"],
                     "--env-file", instance["env_file"], "-f", instance["compose_files"][0],
                     "down", "--volumes", "--remove-orphans"],
                    capture_output=True, text=True,
                )
                if cleanup.returncode:
                    errors.append("Compose cleanup failed")
                if run("docker", "ps", "--all", "--quiet", "--filter",
                       "label=com.docker.compose.project=" + instance["project_name"]).stdout.strip():
                    errors.append("test containers remain")
            if errors:
                raise RuntimeError("; ".join(errors))


if __name__ == "__main__":
    main()
