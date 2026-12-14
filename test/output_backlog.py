#!/usr/bin/env python3
"""A stalled Watch must not retain unlimited output or take down the session."""

import fcntl
import json
import os
from pathlib import Path
import select
import struct
import termios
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
            'printf FLOWREADY; while [ ! -f "$1/go" ]; do sleep 0.02; done; '
            'dd if=/dev/zero bs=65536 count=192 2>/dev/null; '
            'printf "\\033]7;file://remote.example/after\\007"; '
            'touch "$1/finished"; exec sleep 90', 'fixture', tmp)
        try:
            status = root / 'flow.jsonl'
            status.touch(mode=0o600)
            master, slave = os.openpty()
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))
            attach = subprocess.Popen([binary, 'attach', '--existing', 'flow'],
                                      env=dict(env, AMX_STATUS_FILE=str(status), AMX_STATUS_TOKEN='flow'),
                                      stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                      start_new_session=True)
            peer = Client(str(root / 'flow'))
            try:
                output = bytearray()

                def ready():
                    if select.select([attach.stdout], [], [], 0.1)[0]:
                        output.extend(os.read(attach.stdout.fileno(), 65536))
                    return b'FLOWREADY' in output

                wait(ready)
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
                attach.communicate(timeout=5)
                events = [json.loads(line) for line in status.read_text().splitlines()]
                reasons = [e['reason'] for e in events if e['event'] == 'session-end']
                assert reasons == ['detached'], reasons
                print('PASS stalled Watch and attach evicted, same daemon available for reconnect')
            finally:
                peer.close()
                if attach.poll() is None:
                    attach.kill()
                attach.wait()
                os.close(master)
                os.close(slave)
        finally:
            run('kill', 'flow')


if __name__ == '__main__':
    check(sys.argv[1])
