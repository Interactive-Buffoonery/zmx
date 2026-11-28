#!/usr/bin/env python3
"""Run with the deployed zmx/amx binary and a candidate binary, in that order."""

import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time


def fixture_env(root):
    env = dict(os.environ, ZMX_DIR=str(root), SHELL="/bin/bash")
    env.pop("ZMX_SESSION", None)
    env.pop("ZMX_SESSION_PREFIX", None)
    return env


def check_write(daemon, client, destination_name):
    with tempfile.TemporaryDirectory(prefix="zmx-mixed-write-", dir="/tmp") as temporary:
        root = Path(temporary)
        env = fixture_env(root)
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


def check_split_output(client):
    header = struct.Struct("<BI3x")
    info = header.pack(6, 552) + bytes(552)

    def read_request(requests):
        tag, size = header.unpack(requests.read(header.size))
        return tag, requests.read(size)

    with tempfile.TemporaryDirectory(prefix="zmx-write-frame-", dir="/tmp") as root:
        name = "split-write"
        destination = os.fsencode(Path(root) / "destination")
        with socket.socket(socket.AF_UNIX) as listener:
            listener.bind(str(Path(root) / name))
            listener.listen()
            listener.settimeout(5)
            with subprocess.Popen(
                [client, "write", name, destination], env=fixture_env(root),
                stdin=subprocess.DEVNULL,
            ) as writer:
                try:
                    connection, _ = listener.accept()
                    with connection, connection.makefile("rb") as requests:
                        connection.settimeout(5)
                        # The CLI first checks that the named daemon exists.
                        assert read_request(requests) == (6, b"")
                        assert read_request(requests) == (18, b"")
                        connection.sendall(info + header.pack(21, 0))
                    connection, _ = listener.accept()
                    with connection, connection.makefile("rb") as requests:
                        connection.settimeout(5)
                        assert read_request(requests) == (6, b"write-sync")
                        # Info and an incomplete PTY Output frame share one read.
                        connection.sendall(info + header.pack(1, 16) + b"abc")
                        assert read_request(requests) == (12, struct.pack("<I", len(destination)) + destination)
                        connection.sendall(bytes([255]) * 13 + header.pack(10, 0))
                        assert writer.wait(timeout=5) == 0
                finally:
                    if writer.poll() is None:
                        writer.kill()
                        writer.wait()


if __name__ == "__main__":
    deployed, candidate = (Path(path).resolve(strict=True) for path in sys.argv[1:])
    check_write(deployed, candidate, "file with spaces")
    print("PASS candidate client writes to the retained deployed daemon")
    check_write(candidate, deployed, "file with a ' quote")
    print("PASS deployed client writes to the candidate daemon")
    check_split_output(candidate)
    print("PASS legacy acknowledgement after a split terminal output frame")
