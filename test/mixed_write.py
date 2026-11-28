#!/usr/bin/env python3
"""Run with the deployed zmx/amx binary and a candidate binary, in that order."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time


def check_write(daemon, client, destination_name):
    with tempfile.TemporaryDirectory(prefix="zmx-mixed-write-", dir="/tmp") as temporary:
        root = Path(temporary)
        env = dict(os.environ, ZMX_DIR=str(root), SHELL="/bin/bash")
        env.pop("ZMX_SESSION", None)
        env.pop("ZMX_SESSION_PREFIX", None)
        name = "mixed-write"
        destination = root / destination_name
        content = b"mixed write\x00\x01\xff\n"

        def call(binary, *args, stdin=None):
            return subprocess.run(
                [binary, *args], env=env, input=stdin,
                capture_output=True, check=True, timeout=8,
            )

        try:
            call(daemon, "run", name, "echo", "mixed-write-ready")
            socket = root / name
            identity = socket.stat().st_ino
            call(client, "write", name, str(destination), stdin=content)
            # Legacy Write acknowledges admission, so its file may arrive later.
            deadline = time.monotonic() + 5
            while not destination.exists() or destination.read_bytes() != content:
                if time.monotonic() >= deadline:
                    raise AssertionError("destination did not receive the exact bytes")
                time.sleep(0.02)
            assert socket.stat().st_ino == identity, "daemon socket was replaced"
        finally:
            if (root / name).exists():
                call(daemon, "kill", "--force", name)


if __name__ == "__main__":
    deployed, candidate = (Path(path).resolve(strict=True) for path in sys.argv[1:])
    check_write(deployed, candidate, "file with spaces")
    print("PASS candidate client writes to the retained deployed daemon")
    check_write(candidate, deployed, "file with a ' quote")
    print("PASS deployed client writes to the candidate daemon")
