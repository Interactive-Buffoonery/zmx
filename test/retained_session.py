#!/usr/bin/env python3
"""Exercise a client upgrade against a live session and a blocked stdout pipe."""

import fcntl
import json
import time
import os
from pathlib import Path
import select
import struct
import subprocess
import sys
import tempfile
import termios

from leadership import environment, wait


def check(client, daemon):
    with tempfile.TemporaryDirectory(prefix='zmx-up-', dir='/tmp') as tmp:
        env = dict(environment(tmp), SHELL='/bin/bash', HOME=tmp)
        root = Path(tmp)
        uri = b'file://remote.example/selected%20folder'

        def run(binary, *args, check=True):
            return subprocess.run([binary, *args], env=env, capture_output=True,
                                  check=check, timeout=10)

        try:
            completed = run(client, 'run', 'status', 'false', check=False)
            assert completed.returncode == 1, completed
            assert b'success' in run(client, 'run', 'status', 'echo', 'success').stdout
            with subprocess.Popen([client, 'run', 'status', '/bin/sh', '-c', 'touch ' + tmp + '/started && sleep 30'],
                                  env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as command:
                try:
                    wait((root / 'started').exists)
                    run(client, 'kill', 'status')
                    command.communicate(timeout=5)
                    assert command.returncode != 0, 'disconnected run reported success'
                    print('PASS completed and interrupted foreground runs', flush=True)
                finally:
                    if command.poll() is None:
                        command.kill()
        finally:
            run(client, 'kill', 'status', check=False)

        run(daemon, 'create', 'upgrade', '/bin/sh', '-c', r'''
            stty raw -echo
            printf '\033]7;%s\007READY' "$2"
            while [ ! -f "$1/go" ]; do sleep 0.02; done
            dd if=/dev/zero bs=65536 count=24 2>/dev/null
            dd bs=1 count=1 of="$1/input" 2>/dev/null
            printf '\033]7;file://remote.example/%0300d\007DRAINED' 1
            while [ ! -f "$1/quit" ]; do sleep 0.02; done
            if [ "$3" = burst ]; then
                dd if=/dev/zero bs=65536 count=24 2>/dev/null
                touch "$1/exiting"
            fi
            printf FINAL-MARKER
            exit 7
        ''', 'fixture', tmp, uri, 'burst' if client == daemon else 'simple')
        status = root / 'status.jsonl'
        status.touch(mode=0o600)
        attach_env = dict(env, AMX_STATUS_FILE=str(status), AMX_STATUS_TOKEN='fixture-token')
        master, slave = os.openpty()
        try:
            wait(lambda: run(client, 'reported-cwd', 'upgrade').stdout == uri)
            print('PASS exact selected directory on retained daemon', flush=True)
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 24, 80, 0, 0))
            with subprocess.Popen([client, 'attach', '--existing', 'upgrade'], env=attach_env,
                                  stdin=slave, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  start_new_session=True) as attach:
                try:
                    output = bytearray()

                    def read_until(marker):
                        if select.select([attach.stdout], [], [], 0.1)[0]:
                            chunk = os.read(attach.stdout.fileno(), 65536)
                            assert chunk, attach.stderr.read()
                            output.extend(chunk)
                        return marker in output

                    wait(lambda: read_until(b'READY'))
                    (root / 'go').touch()
                    # The daemon can finish this burst with the client pipe full.
                    wait(lambda: (root / 'input').exists())
                    os.write(master, b'x')
                    wait(lambda: (root / 'input').read_bytes() == b'x')
                    print('PASS input delivered with stdout blocked', flush=True)
                    wait(lambda: read_until(b'DRAINED'), timeout=15)
                    assert output.count(0) == 24 * 65536, output.count(0)
                    clipped = run(client, 'reported-cwd', 'upgrade', check=False)
                    assert clipped.returncode and not clipped.stdout, clipped
                    (root / 'quit').touch()
                    if client == daemon:
                        wait((root / 'exiting').exists)
                        time.sleep(0.1)  # Keep stdout blocked across shell exit.
                    tail, errors = attach.communicate(timeout=10)
                    assert b'FINAL-MARKER' in tail, (tail[-100:], errors)
                    if client == daemon:
                        assert tail.count(0) == 24 * 65536, tail.count(0)
                        events = [json.loads(line) for line in status.read_text().splitlines()]
                        ends = [(e['reason'], e['code']) for e in events if e['event'] == 'session-end']
                        assert ends == [('shell-exit', 7)], ends
                        print('PASS exit while blocked, ordered final burst and shell status')
                    print('PASS complete burst, clipped report rejected, final output delivered')
                finally:
                    if attach.poll() is None:
                        attach.kill()
        finally:
            os.close(master)
            os.close(slave)
            run(daemon, 'kill', 'upgrade', check=False)


if __name__ == '__main__':
    check(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else sys.argv[1])
