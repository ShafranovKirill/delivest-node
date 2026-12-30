#!/usr/bin/env python3
"""Opt-in real-Docker observation benchmark; creates and removes only its own projects."""

import argparse
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import uuid


REPO = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("fixture", REPO / "scripts/test-managed-deletion.py")
fixture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(fixture)
BENCH = REPO / "scripts/bench-observation.exs"


def command(*args, cwd=None):
    result = subprocess.run(args, cwd=cwd, text=True, capture_output=True)
    if result.returncode:
        raise RuntimeError(f"command failed ({args[:3]}): {result.stderr[-3000:]} {result.stdout[-1000:]}")
    return result


def compose(instance, *args):
    return command("docker", "compose", "-p", instance["project_name"],
                   "--project-directory", instance["project_dir"],
                   "--env-file", instance["env_file"], "-f", instance["compose_files"][0], *args)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--projects", type=int, default=4)
    parser.add_argument("--baseline", type=Path, required=True, help="394d3fb source tree with dependencies")
    parser.add_argument("--target", type=Path, required=True, help="e710a5d source tree with dependencies")
    parser.add_argument("--series", action="store_true", help="four target samples at 30 s; one 8 s project lock")
    parser.add_argument("--target-only", action="store_true", help="run target without the baseline")
    args = parser.parse_args()
    if args.projects < 1:
        parser.error("--projects must be positive")
    command("docker", "info", "--format", "{{.ServerVersion}}")
    command("docker", "image", "inspect", "alpine:latest")
    with tempfile.TemporaryDirectory(prefix="delivest-observation-bench-") as temporary:
        root = Path(temporary)
        projects = [fixture.project(root, str(uuid.uuid4()), fixture.free_port())
                    for _ in range(args.projects)]
        try:
            for project in projects:
                compose(project, "up", "--detach", "--pull", "never")
            (root / "instances.json").write_text(json.dumps({p["instance_id"]: p for p in projects}))
            container_ids = [cid for p in projects for cid in command(
                "docker", "ps", "--quiet", "--filter", "label=com.docker.compose.project=" + p["project_name"]
            ).stdout.split()]
            if len(container_ids) != 5 * args.projects:
                raise RuntimeError("expected exactly five running containers per project")
            pids = [json.loads(command("docker", "inspect", cid).stdout)[0]["State"]["Pid"]
                    for cid in container_ids]
            dockerd = command("pgrep", "-x", "dockerd").stdout.split()
            if len(dockerd) != 1:
                raise RuntimeError("expected one dockerd PID")
            sources = (("series", args.target),) if args.series else (
                (("target", args.target),) if args.target_only else
                (("baseline", args.baseline), ("target", args.target)))
            for mode, source in sources:
                result = command("mix", "run", "--no-start", str(BENCH), str(root), mode,
                                 dockerd[0], *map(str, pids), cwd=source)
                lines = [line.partition("=")[2] for line in result.stdout.splitlines()
                         if line.startswith(("BENCH_JSON=", "SCENARIO_JSON="))]
                if not lines:
                    raise RuntimeError(f"missing benchmark result for {mode}: {result.stderr}")
                for line in lines:
                    print(line, flush=True)
        finally:
            for project in projects:
                subprocess.run(["docker", "compose", "-p", project["project_name"],
                                "--project-directory", project["project_dir"],
                                "--env-file", project["env_file"], "-f", project["compose_files"][0],
                                "down", "--volumes", "--remove-orphans", "--timeout", "1"],
                               text=True, capture_output=True, check=True)


if __name__ == "__main__":
    main()
