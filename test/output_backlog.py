#!/usr/bin/env python3
"""A stalled Watch must not retain unlimited output or take down the session."""

import fcntl
import json
import os
from pathlib import Path
import select
import struct
import termios
import subprocess
import sys
import tempfile

from leadership import environment, wait


def check(binary):
    with tempfile.TemporaryDirectory(prefix='zmx-flow-', dir='/tmp') as tmp:
        root = Path(tmp)
        env = environment(tmp)

        def run(*args):
            return subprocess.run([binary, *args], env=env, capture_output=True,
                                  check=True, timeout=10).stdout

        run('create', 'flow', '/bin/sh', '-c',
            'await_file() { n=0; while [ ! -f "$1" ]; do n=$((n+1)); '
            '[ "$n" -lt 3000 ] || exit 2; sleep 0.02; done; }; '
            'printf FLOWREADY; await_file "$1/go"; '
            'dd if=/dev/zero bs=65536 count=192 2>/dev/null; '
            'printf "\\033]7;file://remote.example/after\\007"; '
            'printf AFTERBURST; touch "$1/finished"; await_file "$1/quit"; printf DONE', 'fixture', tmp)
        try:
            status = root / 'flow.jsonl'
            status.touch(mode=0o600)
            master, slave = os.openpty()
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))
            attach = subprocess.Popen([binary, 'attach', '--existing', 'flow'],
                                      env=dict(env, AMX_STATUS_FILE=str(status), AMX_STATUS_TOKEN='flow'),
                                      stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                      start_new_session=True)

            def watch():
                return subprocess.Popen([binary, 'watch', 'flow'], env=env,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)

            def await_ready(process, marker=b'FLOWREADY'):
                output = bytearray()

                def ready():
                    if select.select([process.stdout], [], [], 0.1)[0]:
                        chunk = os.read(process.stdout.fileno(), 65536)
                        assert chunk, 'client exited before the initial snapshot'
                        output.extend(chunk)
                    return marker in output

                wait(ready)

            peer = watch()
            try:
                await_ready(attach)
                await_ready(peer)
                (root / 'go').touch()
                wait((root / 'finished').exists, timeout=45)
                assert b'name=flow' in run('list'), 'the daemon exited with the slow peer'
                received, errors = peer.communicate(timeout=5)
                assert len(received) < 12 * 1024 * 1024, 'the daemon retained the full stream'
                assert peer.returncode == 1 and b'reconnect' in errors, (peer.returncode, errors)
                assert run('reported-cwd', 'flow').endswith(b'/after'), 'lost the final OSC 7 report'
                attach.communicate(timeout=5)
                events = [json.loads(line) for line in status.read_text().splitlines()]
                reasons = [e['reason'] for e in events if e['event'] == 'session-end']
                assert reasons == ['detached'], reasons
                peer = watch()
                await_ready(peer, b'AFTERBURST')
                subprocess.run([binary, 'detach'], env=dict(env, ZMX_SESSION='flow'),
                               check=True, capture_output=True, timeout=5)
                _, errors = peer.communicate(timeout=5)
                assert peer.returncode == 1 and b'reconnect' in errors, (peer.returncode, errors)
                print('PASS explicit detach interrupted the watcher')
                peer = watch()
                await_ready(peer, b'AFTERBURST')
                (root / 'quit').touch()
                final, errors = peer.communicate(timeout=5)
                assert peer.returncode == 0 and b'DONE' in final, (peer.returncode, errors)
                wait(lambda: not (root / 'flow').exists())
                print('PASS interrupted Watch failed, reconnect delivered final output and exited cleanly')
                print('PASS stalled Watch and attach evicted, same daemon available for reconnect')
            finally:
                if peer.poll() is None:
                    peer.kill()
                peer.wait()
                if attach.poll() is None:
                    attach.kill()
                attach.wait()
                os.close(master)
                os.close(slave)
        finally:
            if b'name=flow' in run('list'):
                run('kill', 'flow')


if __name__ == '__main__':
    check(sys.argv[1])
