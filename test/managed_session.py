#!/usr/bin/env python3
"""Exercise managed and standalone zmx daemons over their real sockets and CLI."""

from contextlib import contextmanager
import os
from pathlib import Path
import secrets
import select
import socket
import struct
import subprocess
import sys
import tempfile
import time

from leadership import HEADER, environment


class Peer:
    def __init__(self, path):
        self.socket = socket.socket(socket.AF_UNIX)
        self.socket.settimeout(3)
        self.socket.connect(str(path))
        self.reader = self.socket.makefile('rb')

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.reader.close()
        self.socket.close()

    def send(self, tag, data=b''):
        self.socket.sendall(HEADER.pack(tag, len(data)) + data)

    def receive(self, tag):
        kind, length = HEADER.unpack(self.reader.read(HEADER.size))
        assert kind == tag, f'expected tag {tag}, received {kind}'
        return self.reader.read(length)

    def info(self, managed):
        self.send(6)
        info = self.receive(6)
        assert len(info) == 552 and info[545] == managed, 'wrong Info managed flag or size'
        return info


def read_until(process, marker):
    deadline = time.monotonic() + 4
    output = b''
    while marker not in output:
        timeout = deadline - time.monotonic()
        assert timeout > 0 and select.select([process.stdout], [], [], timeout)[0], 'attach output timed out'
        chunk = os.read(process.stdout.fileno(), 65536)
        assert chunk, 'attach closed before expected output'
        output += chunk
    return output


@contextmanager
def attach(binary, env, *args):
    with subprocess.Popen([binary, 'attach', *args], env=env, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as process:
        try:
            yield process
        finally:
            if process.poll() is None:
                process.kill()


def check_managed(binary, legacy, root, env):
    key = secrets.token_hex(12).encode() + b'\x00\xff' + secrets.token_bytes(6)
    key_path = root / 'key'
    key_path.touch(mode=0o600)
    key_path.write_bytes(key)
    path = root / 'managed'
    options = ('--managed-watch-key-file', str(key_path))

    for mode in (0o644, 0o1600):
        key_path.chmod(mode)
        refused = subprocess.run([binary, 'create', *options, 'invalid'], env=env,
                                 capture_output=True, timeout=5)
        assert refused.returncode != 0 and not (root / 'invalid').exists(), f'accepted key file mode {mode:o}'
    key_path.chmod(0o600)

    link = root / 'link'
    link.symlink_to(key_path)
    refused = subprocess.run([binary, 'create', '--managed-watch-key-file', str(link), 'invalid'],
                             env=env, capture_output=True, timeout=5)
    assert refused.returncode == 1 and not (root / 'invalid').exists(), 'accepted a symlink'

    with attach(binary, env, f'--managed-watch-key-file={key_path}', '--labels', 'purpose=fixture', 'managed',
                '/bin/sh', '-c', 'stty -echo; env; printf "MANAGED-READY\\n"; exec cat') as native:
        output = read_until(native, b'MANAGED-READY')
        assert key[:24] not in output, 'watch key reached the pane environment'
        # The daemon retains its launch key even if the supervisor removes the file.
        key_path.unlink()
        with Peer(path) as idle, Peer(path) as requests:
            info = requests.info(managed=1)
            assert key[:24] not in info, 'watch key reached Info'
            shell_pid = struct.unpack_from('<i', info, 8)[0]
            daemon_pid = struct.unpack_from('<i', info, 548)[0]
            for pid in (native.pid, shell_pid, daemon_pid):
                args = subprocess.check_output(['ps', '-o', 'command=', '-p', str(pid)], timeout=5)
                assert key[:24] not in args, 'watch key reached a process argument'

            # Full exclusion list, including negotiation for synchronous write.
            for tag, payload in (
                (22, b'BLOCKED-SEND\n'), (9, b'BLOCKED-RUN\r'), (12, b''), (36, b''),
                (1, b'BLOCKED-OUTPUT'), (35, b''), (8, b'\x00'), (34, b'\x00' * 8),
                (23, b''), (4, b''), (11, b'other'), (20, b''),
                (29, b''), (31, b''), (30, b''), (32, b''), (33, b''), (28, b''), (6, b'write-sync'),
            ):
                requests.send(tag, payload)
                assert requests.receive(255) == b'managed-session', f'tag {tag} was not refused'
                if tag in (9, 35):
                    assert requests.receive(13) == b'\x01', 'legacy run or tail would wait forever'
            requests.send(18)
            assert requests.receive(21) == b'purpose=fixture'

            for args in (('send', 'managed', 'BLOCKED-CLI\n'), ('history', 'managed'),
                         ('print', 'managed', 'BLOCKED-PRINT'), ('clear', 'managed'),
                         ('run', 'managed', 'true'), ('print-env', 'managed'),
                         ('tail', 'managed')):
                refused = subprocess.run([binary, *args], input=b'test', env=env,
                                         capture_output=True, timeout=4)
                assert refused.returncode == 1 and not refused.stdout, args[0]
                assert b'managed session' in refused.stderr, args[0]

            with subprocess.Popen([binary, 'write', 'managed', str(root / 'blocked-write')],
                                  stdin=subprocess.PIPE, stderr=subprocess.PIPE, env=env) as writer:
                try:
                    assert writer.wait(timeout=4) == 1 and b'managed session' in writer.stderr.read()
                finally:
                    if writer.poll() is None:
                        writer.kill()

            for args in (('run', 'managed', 'true'), ('tail', 'managed')):
                refused = subprocess.run([legacy, *args], env=env, capture_output=True, timeout=4)
                # The old tail CLI discards the completion code. Both versions must exit promptly.
                expected = 0 if legacy != binary and args[0] == 'tail' else 1
                assert refused.returncode == expected and not refused.stdout, args

            watch = struct.pack('<BBHH', 1, 1, 24, 80)
            authenticated = struct.pack('<BBHH', 2, 1, 24, 80)
            interactive = struct.pack('<BBHH', 2, 2, 24, 80)
            for denied in (watch, authenticated, authenticated + bytes(32), interactive + key):
                requests.send(26, denied)
                assert requests.receive(255) == b'managed-session', 'accepted an unauthorized typed role'

            with Peer(path) as observer:
                observer.info(managed=1)
                observer.send(26, authenticated + key)
                assert len(observer.receive(27)) == 16
                assert len(observer.receive(28)) == 20
                snapshot = observer.receive(1)
                assert b'MANAGED-READY' in snapshot and b'BLOCKED-' not in snapshot
                assert key[:24] not in snapshot, 'watch key reached the snapshot'

                native.stdin.write(b'MANAGED-LIVE\n')
                native.stdin.flush()
                read_until(native, b'MANAGED-LIVE')
                streamed = b''
                while b'MANAGED-LIVE' not in streamed:
                    streamed += observer.receive(1)
                assert not select.select([idle.socket, requests.socket], [], [], 0.1)[0], 'unauthorized PTY output'

        native.stdin.write(b'\x1c')  # Ctrl+\ detaches this native client only.
        native.stdin.flush()
        assert native.wait(timeout=5) == 0

    for args in (('detach',), ('attach', 'other')):
        refused = subprocess.run([binary, *args], env=dict(env, ZMX_SESSION='managed'),
                                 capture_output=True, timeout=4)
        assert refused.returncode == 1 and b'managed' in refused.stderr.lower(), args

    with attach(legacy, env, '--existing', 'managed') as restored:
        assert b'MANAGED-LIVE' in read_until(restored, b'MANAGED-LIVE')
    for log in (root / 'logs').glob('*.log'):
        assert key[:24] not in log.read_bytes(), 'watch key reached a log'


def check_standalone(binary, legacy, root, env):
    subprocess.run([legacy, 'create', 'standalone', '/bin/sh', '-c',
                    'stty -echo; printf "STANDALONE-READY\\n"; exec cat'], env=env,
                   check=True, capture_output=True, timeout=5)
    path = root / 'standalone'
    with attach(binary, env, '--managed-watch-key-file', str(root / 'unused'), 'standalone') as native:
        read_until(native, b'STANDALONE-READY')
        refused = subprocess.run([binary, 'attach', '--managed-watch-key-file', str(root / 'unused'), 'other'],
                                 env=dict(env, ZMX_SESSION='standalone'), capture_output=True, timeout=4)
        assert refused.returncode == 1 and not (root / 'other').exists(), 'nested managed attach switched'
        with Peer(path) as observer:
            observer.info(managed=0)
            observer.send(8, b'\x00')
            assert b'STANDALONE-READY' in observer.receive(8)
            observer.send(26, struct.pack('<BBHH', 1, 1, 24, 80))
            assert len(observer.receive(27)) == 16
            assert len(observer.receive(28)) == 20
            assert b'STANDALONE-READY' in observer.receive(1)
            subprocess.run([binary, 'send', 'standalone', 'STANDALONE-LIVE\n'], env=env,
                           check=True, capture_output=True, timeout=5)
            read_until(native, b'STANDALONE-LIVE')


def main(binary, legacy=None):
    legacy = legacy or binary
    with tempfile.TemporaryDirectory(prefix='zmx-managed-', dir='/tmp') as tmp:
        root = Path(tmp)
        env = environment(tmp)
        try:
            check_managed(binary, legacy, root, env)
            check_standalone(binary, legacy, root, env)
        finally:
            for name in ('managed', 'standalone', 'invalid', 'other', '--managed-watch-key-file'):
                if (root / name).is_socket():
                    subprocess.run([binary, 'kill', name], env=env, capture_output=True, timeout=5)
    print('managed policy, Watch, key isolation, native reattach and standalone compatibility passed')


if __name__ == '__main__':
    main(*sys.argv[1:])
