#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
pid=
cleanup() {
  if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi
  rm -rf "$work"
}
trap cleanup EXIT
python3 - "$work" <<'PY' &
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
import json
import sys
import time

root = Path(sys.argv[1])

class Fixture(BaseHTTPRequestHandler):
    def do_GET(self):
        condition = self.headers.get("If-Match")
        if self.path.startswith("/dav/range-"):
            self.serve_range(condition)
            return
        if self.path.startswith("/dav/progress-"):
            self.serve_progress(condition)
            return
        with (root / "requests").open("a") as stream:
            stream.write(json.dumps([self.command, self.path, condition]) + "\n")
        data = b""
        etag = None
        if self.path == "/dav/conflict":
            status = 412
        elif self.path in ("/dav/match", "/dav/mismatch"):
            if condition == '"requested"':
                status = 500
            elif condition is None:
                status = 200
                data = b"verified bytes"
                etag = '"requested"' if self.path == "/dav/match" else '"different"'
            else:
                status = 400
        else:
            status = 404
        self.send_response(status)
        if etag is not None:
            self.send_header("ETag", etag)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def serve_progress(self, condition):
        # Explicitly paced response: progress must be observed while bytes
        # are arriving, not after the final callback.
        if condition not in (None, '"requested"'):
            self.send_response(412)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        block = bytes(range(256)) * 512
        self.send_response(200)
        self.send_header("ETag", '"requested"')
        if self.path != "/dav/progress-unknown":
            self.send_header("Content-Length", str(len(block) * 16))
        self.end_headers()
        try:
            for _ in range(16):
                self.wfile.write(block)
                self.wfile.flush()
                time.sleep(.1)
        except (BrokenPipeError, ConnectionResetError):
            pass

    def serve_range(self, condition):
        range_header = self.headers.get("Range")
        name = self.path.rsplit("/", 1)[-1]
        data = b""
        headers = {}
        status = 400
        drop_mid_body = False
        total = 9 * 1024 * 1024 + 13
        if condition != '"requested"':
            status = 412
            if name == "range-stale-body":
                data = b"stale revision"
        elif range_header and range_header.startswith("bytes="):
            start, end = map(int, range_header[6:].split("-"))
            end = min(end, total - 1)
            if name == "range-retry" and not (root / "retried").exists():
                (root / "retried").touch()
                status = 503
            elif name == "range-ignored":
                status = 200
                data = b"full body is not a valid range"
            else:
                status = 206
                data = bytes(i % 251 for i in range(start, end + 1))
                headers["Content-Range"] = f"bytes {start}-{end}/{total}"
                headers["ETag"] = '"different"' if name == "range-changed" else condition
                if name == "range-short":
                    data = data[:-1]
                if name == "range-retry" and not (root / "dropped").exists():
                    (root / "dropped").touch()
                    drop_mid_body = True
        written = len(data) // 2 if drop_mid_body else len(data)
        with (root / "ranges").open("a") as f:
            f.write(json.dumps([name, range_header, condition, status, written]) + "\n")
        self.send_response(status)
        for k, v in headers.items():
            self.send_header(k, v)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        try:
            self.wfile.write(data[:written])
            if drop_mid_body:
                self.wfile.flush()
                self.close_connection = True
        except (BrokenPipeError, ConnectionResetError):
            pass

    def log_message(self, *args):
        pass

with HTTPServer(("127.0.0.1", 0), Fixture) as server:
    (root / "port").write_text(str(server.server_address[1]))
    server.serve_forever()
PY
pid=$!
for _ in {1..100}; do
  [[ -s "$work/port" ]] && break
  kill -0 "$pid"
  sleep 0.05
done
export CLOUDDRIVE_WEBDAV_LOOPBACK_PORT
CLOUDDRIVE_WEBDAV_LOOPBACK_PORT=$(cat "$work/port")
if [[ $# -gt 0 ]]; then
  export CLOUDDRIVE_TEST_SHARED_DIRECTORY="${work}/isolated"
  mkdir -p "$CLOUDDRIVE_TEST_SHARED_DIRECTORY"
  "$1" --webdav-boundary-only
else
  ./scripts/test.sh --webdav-boundary-only
fi
python3 - "$work/requests" <<'PY'
from pathlib import Path
import json
import sys

actual = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines()]
expected = [
    ["GET", "/dav/match", '"requested"'],
    ["GET", "/dav/match", None],
    ["GET", "/dav/conflict", '"requested"'],
    ["GET", "/dav/mismatch", '"requested"'],
    ["GET", "/dav/mismatch", None],
]
if actual != expected:
    raise SystemExit(f"Unexpected requests: {actual!r}")
print("✅ TCP fixture recorded exactly 2/1/2 GET requests (match/conflict/mismatch)")
ranges = [json.loads(line) for line in (Path(sys.argv[1]).parent / "ranges").read_text().splitlines()]
expected_ranges = [
    ["range-good", "bytes=0-4095", '"requested"', 206, 4096],
    ["range-good", "bytes=4194304-4198399", '"requested"', 206, 4096],
    ["range-good", "bytes=9437184-9437196", '"requested"', 206, 13],
    ["range-retry", "bytes=65536-69631", '"requested"', 503, 0],
    ["range-retry", "bytes=65536-69631", '"requested"', 206, 2048],
    ["range-retry", "bytes=65536-69631", '"requested"', 206, 4096],
    ["range-changed", "bytes=0-4095", '"requested"', 206, 4096],
    ["range-short", "bytes=0-4095", '"requested"', 206, 4095],
    ["range-ignored", "bytes=0-4095", '"requested"', 200, 30],
    ["range-good", "bytes=0-4095", '"stale"', 412, 0],
    ["range-stale-body", "bytes=0-0", '"stale"', 412, 14],
]
if ranges != expected_ranges:
    raise SystemExit(f"Unexpected range requests: {ranges!r}")
print("✅ TCP Range: disjoint offsets, EOF, same-revision retry, changed/short/ignored/stale rejection; exact body sizes")
PY
