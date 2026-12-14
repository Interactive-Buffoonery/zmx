#!/usr/bin/env python3
"""A stalled Watch must not retain unlimited output or take down the session."""

from pathlib import Path
import socket
import subprocess
import sys
import tempfile

from leadership import Client, environment, wait


def check(binary):
    with tempfile.TemporaryDirectory(prefix='zmx-flow-', dir='/tmp') as tmp:
        root = Path(tmp)
        env = environment(tmp)

        def run(*args):
            return subprocess.run([binary, *args], env=env, capture_output=True,
                                  check=True, timeout=10).stdout

        run('create', 'flow', '/bin/sh', '-c',
            'while [ ! -f "$1/go" ]; do sleep 0.02; done; '
            'dd if=/dev/zero bs=65536 count=192 2>/dev/null; '
            'printf "\\033]7;file://remote.example/after\\007"; '
            'touch "$1/finished"; exec sleep 90', 'fixture', tmp)
        try:
            peer = Client(str(root / 'flow'))
            try:
                peer.sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 8192)
                peer.attach(1)
                (root / 'go').touch()
                wait((root / 'finished').exists, timeout=45)
                assert b'name=flow' in run('list'), 'the daemon exited with the slow peer'
                received = 0
                while chunk := peer.sock.recv(65536):
                    received += len(chunk)
                    assert received < 12 * 1024 * 1024, 'the daemon retained the full stream'
                assert run('reported-cwd', 'flow').endswith(b'/after'), 'lost the final OSC 7 report'
            finally:
                peer.close()
        finally:
            run('kill', 'flow')


if __name__ == '__main__':
    check(sys.argv[1])
