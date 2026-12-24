#!/usr/bin/env python3
"""Exercise the actual bundled SMB/NFS C transport against disposable servers."""
import ctypes as c
import errno
import os
import pathlib
import socket
import subprocess
import tempfile
import time
import uuid

ROOT = pathlib.Path(__file__).resolve().parents[3]
BRIDGE_ROOT = pathlib.Path(os.environ.get('CD_TEST_NATIVE_BRIDGE_ROOT', ROOT / '.build')).resolve()
CALLBACK = c.CFUNCTYPE(c.c_int32, c.c_void_p)


def docker(*args):
    return subprocess.check_output(['docker', *args], stderr=subprocess.STDOUT).decode().strip()


def probe(protocol):
    name = f'clouddrive-{protocol}-range-fixture-{uuid.uuid4().hex[:10]}'
    image = 'clouddrive-nas-test-' + ('samba' if protocol == 'smb' else 'unfs3') + ':3.22'
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    docker('image', 'inspect', image)
    docker('run', '--rm', '--name', name, '--label', 'clouddrive-fixture=native-range-test', '-d',
           '-p', f'127.0.0.1:{port}:' + ('445' if protocol == 'smb' else '2049'), image)
    try:
        for _ in range(40):
            try:
                with socket.create_connection(('127.0.0.1', port), timeout=0.2):
                    break
            except OSError:
                time.sleep(0.25)
        else:
            raise AssertionError('fixture not listening')
        with tempfile.TemporaryDirectory(prefix='clouddrive-native-range-') as tmp:
            tmp = pathlib.Path(tmp)
            source = tmp / 'source.bin'
            payload = bytes((i * 17 + i // 251) % 256 for i in range(2 * 1024 * 1024 + 37))
            source.write_bytes(payload)
            docker('cp', str(source), f'{name}:/fixture/blob.bin')
            docker('exec', name, 'chmod', '644', '/fixture/blob.bin')
            lib = c.CDLL(str(BRIDGE_ROOT / f'native-{protocol}/libCloudDrive{protocol.upper()}.dylib'))
            f = getattr(lib, f'cd_{protocol}_execute')
            if protocol == 'smb':
                f.argtypes = [c.c_char_p, c.c_int32, c.c_char_p, c.c_char_p, c.c_char_p, c.c_char_p,
                              c.c_int32, c.c_char_p, c.c_char_p, c.c_char_p, c.c_int64, c.c_void_p, CALLBACK]
                args = [b'127.0.0.1', port, b'fixture', b'fixture', b'fixturepass', b'']
            else:
                f.argtypes = [c.c_char_p, c.c_char_p, c.c_int32, c.c_int32, c.c_int32, c.c_uint32, c.c_uint32,
                              c.c_int32, c.c_char_p, c.c_char_p, c.c_char_p, c.c_int64, c.c_void_p, CALLBACK]
                args = [b'127.0.0.1', b'/fixture', 3, port, port, 1000, 1000]
            f.restype = c.c_int32

            def read(dest, offset, length, cancel=lambda _: 0, op=7):
                return f(*args, op, b'/blob.bin', str(offset).encode(), os.fsencode(dest), length, None, CALLBACK(cancel))

            for offset, length in [(0, 23), (65521, 70053), (1024 * 1024 + 13, 271997), (len(payload) - 37, 37)]:
                dest = tmp / f'range-{offset}'
                rc = read(dest, offset, length)
                assert rc == 0, (protocol, offset, length, rc)
                assert dest.read_bytes() == payload[offset:offset+length], (protocol, offset, length)
                assert dest.stat().st_mode & 0o777 == 0o600
            print(f'{protocol}: exact first/cross-buffer/middle/tail bytes and private mode OK', flush=True)
            sentinel = tmp / 'sentinel'
            sentinel.write_bytes(b'existing')
            assert read(sentinel, 0, 100) == -errno.EEXIST
            assert sentinel.read_bytes() == b'existing'
            for offset, length in [('bad', 4), (-1, 4), (0, 0), (0, 32*1024*1024+1), (2**63-1, 1)]:
                dest = tmp / 'invalid'
                assert read(dest, offset, length) == -errno.EINVAL
                assert not dest.exists()
            dest = tmp / 'short'
            assert read(dest, len(payload)-3, 4) == -errno.ESTALE
            assert not dest.exists()
            print(f'{protocol}: invalid/short ranges rejected and existing target preserved', flush=True)
            calls = 0
            def cancel(_):
                nonlocal calls
                calls += 1
                return int(calls >= 5)
            dest = tmp / 'cancelled'
            assert read(dest, 200, 1024*1024, cancel) == -errno.ECANCELED
            assert calls >= 5 and not dest.exists()
            print(f'{protocol}: mid-read cancellation cleaned partial segment', flush=True)
            dest = tmp / 'full'
            assert read(dest, 0, len(payload), op=1) == 0
            assert dest.read_bytes() == payload
            print(f'{protocol}: existing full read unchanged', flush=True)
            calls = 0
            def mutate(_):
                nonlocal calls
                calls += 1
                if calls == 5:
                    docker('exec', name, 'sh', '-c', "printf changed >> /fixture/blob.bin")
                return 0
            dest = tmp / 'stale'
            rc = read(dest, 0, 1024*1024, mutate)
            assert rc == -errno.ESTALE, (protocol, rc)
            assert not dest.exists()
            print(f'{protocol}: concurrent source mutation rejected and partial segment removed', flush=True)
            calls = 0
            def disconnect(_):
                nonlocal calls
                calls += 1
                if calls == 5:
                    docker('stop', '--timeout', '1', name)
                return 0
            dest = tmp / 'disconnected'
            rc = read(dest, 0, 1024*1024, disconnect)
            assert rc < 0 and not dest.exists(), (protocol, rc)
            print(f'{protocol}: interrupted connection failed cleanly without publishing', flush=True)
    finally:
        subprocess.run(['docker', 'stop', '--timeout', '1', name], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


if __name__ == '__main__':
    import sys
    for protocol in sys.argv[1:] or ['smb', 'nfs']:
        assert protocol in ('smb', 'nfs')
        probe(protocol)
