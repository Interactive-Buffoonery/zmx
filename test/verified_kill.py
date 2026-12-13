#!/usr/bin/env python3
"""Verified kill ends only the daemon whose identity the caller approved."""

import os
from pathlib import Path
import socket
import struct
import subprocess
import sys
import tempfile
import time

from leadership import HEADER, environment

IDENTITY_CHANGED = 3


def identity(path):
    with socket.socket(socket.AF_UNIX) as peer:
        peer.settimeout(3)
        peer.connect(str(path))
        peer.sendall(HEADER.pack(6, 0))
        with peer.makefile('rb') as reader:
            tag, length = HEADER.unpack(reader.read(HEADER.size))
            assert tag == 6 and length == 552, f'unexpected Info reply tag={tag} length={length}'
            info = reader.read(length)
    return {
        'pid': struct.unpack_from('<i', info, 8)[0],
        'created': struct.unpack_from('<Q', info, 528)[0],
        'daemon_pid': struct.unpack_from('<i', info, 548)[0],
    }


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def wait_gone(pid):
    deadline = time.monotonic() + 5
    while alive(pid):
        assert time.monotonic() < deadline, f'pid {pid} still running'
        time.sleep(0.05)


def create(binary, env, name):
    subprocess.run([binary, 'create', name, '/bin/sh', '-c', 'exec sleep 300'], env=env,
                   check=True, capture_output=True, timeout=5)


def verified_kill(binary, env, name, ident, *extra):
    return subprocess.run([binary, 'kill', name, '--force',
                           '--expect-pid', str(ident['pid']),
                           '--expect-created', str(ident['created']),
                           '--expect-daemon-pid', str(ident['daemon_pid']), *extra],
                          env=env, capture_output=True, timeout=5)


def main(binary):
    with tempfile.TemporaryDirectory(prefix='zmx-verified-kill-', dir='/tmp') as tmp:
        root = Path(tmp)
        env = environment(tmp)
        path = root / 'swap'
        try:
            create(binary, env, 'swap')
            old = identity(path)
            subprocess.run([binary, 'kill', 'swap'], env=env, check=True, capture_output=True, timeout=5)
            wait_gone(old['daemon_pid'])
            create(binary, env, 'swap')
            new = identity(path)
            assert new['daemon_pid'] != old['daemon_pid']

            # The id now names a replacement daemon: the approved one is gone.
            refused = verified_kill(binary, env, 'swap', old)
            assert refused.returncode == IDENTITY_CHANGED, refused
            assert b'identity changed' in refused.stderr, refused.stderr
            assert alive(new['daemon_pid']) and path.is_socket(), 'replacement daemon was ended'

            # Each approved field is checked on its own.
            refused = verified_kill(binary, env, 'swap', {**new, 'daemon_pid': old['daemon_pid']})
            assert refused.returncode == IDENTITY_CHANGED, refused
            assert alive(new['daemon_pid']), 'daemon pid was not checked'

            # A misspelled check is an error, not a plain kill.
            refused = subprocess.run([binary, 'kill', 'swap', f"--expect-pid={new['pid']}",
                                      f"--expect-created={new['created']}"],
                                     env=env, capture_output=True, timeout=5)
            time.sleep(1)
            assert refused.returncode != 0 and alive(new['daemon_pid']), refused

            # Any other connection counts as an attached client.
            with socket.socket(socket.AF_UNIX) as attached:
                attached.connect(str(path))
                refused = verified_kill(binary, env, 'swap', new, '--expect-no-clients')
                assert refused.returncode == IDENTITY_CHANGED, refused
                assert alive(new['daemon_pid']), 'attached daemon was ended'

            # A socket that refuses the connection is never deleted on this path.
            path.chmod(0)
            refused = verified_kill(binary, env, 'swap', new)
            path.chmod(0o700)
            assert refused.returncode not in (0, IDENTITY_CHANGED), refused
            assert path.is_socket() and alive(new['daemon_pid']), 'verified kill removed a live socket'

            killed = verified_kill(binary, env, 'swap', new, '--expect-no-clients')
            assert killed.returncode == 0, killed
            wait_gone(new['daemon_pid'])
            wait_gone(new['pid'])
        finally:
            if path.exists():
                path.chmod(0o700)
                subprocess.run([binary, 'kill', 'swap', '--force'], env=env, capture_output=True, timeout=5)
    print('verified kill refused a replaced or attached daemon and ended the approved one')


if __name__ == '__main__':
    main(*sys.argv[1:])
