#!/usr/bin/env python3
"""Check the CI artifact contains one safely extractable Node release."""

import re
import tarfile
import tempfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
version_match = re.search(r'version: "([0-9]+\.[0-9]+\.[0-9]+)"', (ROOT / "mix.exs").read_text())
if not version_match:
    raise SystemExit("cannot find Node release version")
version = version_match.group(1)
archive = ROOT / "dist" / f"delivest-node-{version}-linux-amd64.tar.gz"
if not archive.is_file():
    raise SystemExit("release archive missing")

with tempfile.TemporaryDirectory() as directory, tarfile.open(archive, "r:gz") as tar:
    tar.extractall(directory, filter="data")
    release = Path(directory) / "delivest_node"
    required = [
        "bin/delivest_node",
        "deploy/install-node.sh",
        "deploy/router.py",
        "deploy/host_check.py",
        "deploy/access/sshd.conf",
        f"releases/{version}/env.sh",
        "deploy/delivest-node.service",
        "deploy/delivest-node-router.service",
        "deploy/delivest-node-renew.service",
        "deploy/delivest-node-renew.timer",
        "README.md",
        f"lib/delivest_node-{version}/priv/stage-placement-transfer.py",
        f"lib/delivest_node-{version}/priv/verify-recovery-drill.py",
        f"lib/delivest_node-{version}/priv/verify-recovery-ssh.py",
        f"releases/{version}",
    ]
    if any(not (release / path).exists() for path in required):
        raise SystemExit("release artifact is incomplete")
    versions = [path.name for path in (release / "releases").iterdir() if path.is_dir()]
    if versions != [version]:
        raise SystemExit("release contains another version")

print(f"Delivest Node {version} artifact verified")
