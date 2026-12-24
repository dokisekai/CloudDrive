"""Isolated real FTP/FTPS range regression for the native libcurl bridge."""
import argparse
import ctypes
import os
from pathlib import Path
import random
import socket
import subprocess
import sys
import tempfile
import threading
import time

from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.handlers import DTPHandler, FTPHandler, TLS_DTPHandler, TLS_FTPHandler
from pyftpdlib.servers import FTPServer

PARSER = argparse.ArgumentParser()
PARSER.add_argument("--serve", action="store_true")
PARSER.add_argument("--root")
PARSER.add_argument("--port", type=int)
PARSER.add_argument("--mode", choices=("normal", "no-rest", "cut"), default="normal")
PARSER.add_argument("--cert")
PARSER.add_argument("--key")
PARSER.add_argument("--library")
ARGS = PARSER.parse_args()


def serve():
    """Throttle real data channels; optionally reject REST or cut a body."""
    base = TLS_FTPHandler if ARGS.cert else FTPHandler
    dtp_base = TLS_DTPHandler if ARGS.cert else DTPHandler

    class SlowData(dtp_base):
        ac_out_buffer_size = 4096

        def send(self, data):
            # Exercise cancellation and disconnect during an actual transfer.
            time.sleep(0.001)
            sent = super().send(data)
            if ARGS.mode == "cut" and self.tot_bytes_sent >= 16384:
                self.handle_close()
            return sent

    class Handler(base):
        dtp_handler = SlowData
        use_sendfile = False

        def ftp_REST(self, line):
            print(f"REST {line}", flush=True)
            if ARGS.mode == "no-rest":
                self.respond("502 REST not implemented.")
                return
            return super().ftp_REST(line)

    auth = DummyAuthorizer()
    auth.add_user("fixture", "fixturepass", ARGS.root, perm="elr")
    Handler.authorizer = auth
    if ARGS.cert:
        Handler.certfile = ARGS.cert
        Handler.keyfile = ARGS.key
        Handler.tls_control_required = True
        Handler.tls_data_required = True
    FTPServer(("127.0.0.1", ARGS.port), Handler).serve_forever()


class Result(ctypes.Structure):
    _fields_ = [("code", ctypes.c_int), ("response", ctypes.c_long), ("bytes", ctypes.c_int64)]


def check(condition, name):
    if not condition:
        raise AssertionError(name)
    print(f"FTP RANGE PASS {name}", flush=True)


def run():
    dll = ctypes.CDLL(ARGS.library)
    dll.cd_curl_control_create.restype = ctypes.c_void_p
    dll.cd_curl_control_free.argtypes = [ctypes.c_void_p]
    dll.cd_curl_control_cancel.argtypes = [ctypes.c_void_p]
    dll.cd_ftp_read_range.restype = Result
    dll.cd_ftp_read_range.argtypes = [ctypes.c_char_p] * 5 + [
        ctypes.c_int, ctypes.c_int64, ctypes.c_int64, ctypes.c_void_p,
    ]
    dll.cd_ftp_perform.restype = Result
    dll.cd_ftp_perform.argtypes = [ctypes.c_char_p] * 7 + [
        ctypes.c_int, ctypes.c_int, ctypes.c_int64, ctypes.c_void_p,
    ]
    dll.cd_ftp_rest_unsupported.argtypes = [Result]
    dll.cd_ftp_rest_unsupported.restype = ctypes.c_int

    with tempfile.TemporaryDirectory(prefix="cd-ftp-ranges-") as tmp:
        root = Path(tmp)
        server_root = root / "server"
        server_root.mkdir()
        payload = random.Random(1682).randbytes(4 * 1024 * 1024)
        (server_root / "fixture.bin").write_bytes(payload)
        cert = root / "cert.pem"
        key = root / "key.pem"
        cfg = root / "cert.cnf"
        cfg.write_text("[req]\ndistinguished_name=dn\nprompt=no\n[dn]\nCN=127.0.0.1\n"
                       "[ext]\nsubjectAltName=IP:127.0.0.1\nkeyUsage=digitalSignature,keyEncipherment,keyCertSign\n"
                       "extendedKeyUsage=serverAuth\nbasicConstraints=critical,CA:TRUE\n")
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
                        "-config", str(cfg), "-extensions", "ext", "-keyout", str(key), "-out", str(cert)],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        for tls in (False, True):
            prefix = "FTPS" if tls else "FTP"
            for mode in ("normal", "no-rest", "cut"):
                with socket.socket() as listener:
                    listener.bind(("127.0.0.1", 0))
                    port = listener.getsockname()[1]
                command = [sys.executable, __file__, "--serve", "--root", str(server_root), "--port",
                           str(port), "--mode", mode]
                if tls:
                    command += ["--cert", str(cert), "--key", str(key)]
                log = root / f"{prefix}-{mode}.log"
                with log.open("wb") as stream:
                    process = subprocess.Popen(command, stdout=stream, stderr=subprocess.STDOUT)
                    try:
                        for _ in range(100):
                            try:
                                with socket.create_connection(("127.0.0.1", port), timeout=0.1):
                                    break
                            except OSError:
                                time.sleep(0.05)
                        else:
                            raise RuntimeError("fixture did not start")
                        url = f"ftp://127.0.0.1:{port}/fixture.bin".encode()
                        ca = os.fsencode(cert) if tls else None
                        stage = root / f"{prefix}-{mode}.stage"

                        def read(offset, length, cancel=False):
                            ctrl = dll.cd_curl_control_create()
                            timer = None
                            try:
                                if cancel:
                                    timer = threading.Timer(0.1, dll.cd_curl_control_cancel, [ctrl])
                                    timer.start()
                                return dll.cd_ftp_read_range(url, b"fixture", b"fixturepass", os.fsencode(stage),
                                                             ca, int(tls), offset, length, ctrl)
                            finally:
                                if timer:
                                    timer.cancel()
                                    timer.join()
                                dll.cd_curl_control_free(ctrl)

                        if mode == "normal":
                            for offset, length in ((0, 123), (101203, 8183), (len(payload) - 17, 17)):
                                result = read(offset, length)
                                check(result.code == 0 and result.bytes == length and stage.read_bytes() ==
                                      payload[offset:offset+length], f"{prefix} bytes {offset}+{length}")
                                stage.unlink()
                            result = read(len(payload)-17, 20)
                            check(result.code != 0 and not stage.exists(), f"{prefix} short body rejected")
                            result = read(len(payload)+1, 17)
                            check(result.code != 0 and not stage.exists(), f"{prefix} out of range rejected")
                            stage.write_bytes(b"existing")
                            result = read(101203, 8183)
                            check(result.code != 0 and stage.read_bytes() == b"existing",
                                  f"{prefix} existing destination preserved")
                            stage.unlink()
                            result = read(100, len(payload)-100, cancel=True)
                            check(result.code != 0 and not stage.exists(), f"{prefix} cancellation no stage")
                            ctrl = dll.cd_curl_control_create()
                            try:
                                result = dll.cd_ftp_perform(url, b"fixture", b"fixturepass", os.fsencode(stage),
                                                           None, None, ca, 0, int(tls), len(payload), ctrl)
                            finally:
                                dll.cd_curl_control_free(ctrl)
                            check(result.code == 0 and result.bytes == len(payload) and stage.read_bytes() == payload,
                                  f"{prefix} ordinary download unchanged")
                            stage.unlink()
                        elif mode == "no-rest":
                            result = read(101203, 8183)
                            check(dll.cd_ftp_rest_unsupported(result) == 1 and not stage.exists(),
                                  f"{prefix} REST reject safely falls back (code={result.code}, response={result.response})")
                        else:
                            result = read(101203, 1024*1024)
                            check(result.code != 0 and 0 < result.bytes < 1024*1024 and not stage.exists(),
                                  f"{prefix} actual body disconnect rejects incomplete stage")
                    except Exception:
                        print(log.read_text(errors="replace"), file=sys.stderr)
                        raise
                    finally:
                        process.terminate()
                        process.wait(timeout=5)
                check("REST 101203" in log.read_text(errors="replace"), f"{prefix} {mode} wire REST offset observed")


if ARGS.serve:
    serve()
else:
    run()
