#!/usr/bin/env python3
"""Dedicated SSH forced command for Delivest recovery verification."""

import os
from pathlib import Path
import sys


def main():
    parts = os.environ.get("SSH_ORIGINAL_COMMAND", "").split()
    if len(parts) != 3 or parts[0] != "verify":
        sys.exit("unsupported recovery verification command")
    script = str(Path(__file__).with_name("verify-recovery-drill.py"))
    os.execv(sys.executable, [sys.executable, script, *parts[1:]])


if __name__ == "__main__":
    main()
