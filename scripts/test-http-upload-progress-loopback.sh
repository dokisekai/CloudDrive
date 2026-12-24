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
python3 - "$work" <<'PYFIXTURE' &
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import hashlib, sys, time
root=Path(sys.argv[1])
size=16*1024*1024+37
expected=hashlib.sha256(bytes([0xA7])*size).hexdigest()
class Fixture(BaseHTTPRequestHandler):
    def do_PUT(self):
        length=int(self.headers.get('Content-Length','0'))
        auth=self.headers.get('Authorization','')
        correct_auth=(self.path.startswith('/dav/') and auth.startswith('Basic ')) or (self.path.startswith('/fixture/') and auth.startswith('AWS4-HMAC-SHA256 '))
        if length!=size or not correct_auth or self.headers.get('If-None-Match')!='*':
            self.send_response(400); self.send_header('Content-Length','0'); self.end_headers(); return
        remaining=length; digest=hashlib.sha256()
        while remaining:
            data=self.rfile.read(min(65536,remaining))
            if not data: return
            digest.update(data); remaining-=len(data)
            time.sleep(.008)
        good=digest.hexdigest()==expected
        with (root/'requests').open('a') as f: f.write(f'{self.path} {good}\n')
        # Deliberately leave a gap between body arrival and commit response.
        time.sleep(.35)
        code=201 if good and self.path.endswith('/accepted') else 412 if good else 400
        self.send_response(code)
        if code==201: self.send_header('ETag','"accepted"')
        self.send_header('Content-Length','0'); self.end_headers()
    def log_message(self,*args): pass
with ThreadingHTTPServer(('127.0.0.1',0),Fixture) as s:
    (root/'port').write_text(str(s.server_address[1])); s.serve_forever()
PYFIXTURE
pid=$!
for _ in {1..100}; do [[ -s "$work/port" ]] && break; kill -0 "$pid"; sleep .05; done
export CD_HTTP_UPLOAD_PORT=$(cat "$work/port")
export CLOUDDRIVE_TEST_SHARED_DIRECTORY="$work/isolated"; mkdir -p "$CLOUDDRIVE_TEST_SHARED_DIRECTORY"
if [[ $# -gt 0 ]]; then "$1" --http-upload-progress-only; else swift run CloudDriveTestsRunner --http-upload-progress-only; fi
python3 - "$work/requests" <<'PYFIXTURE'
import sys
assert set(open(sys.argv[1]).read().splitlines()) == {'/dav/accepted True','/dav/rejected True','/fixture/accepted True','/fixture/rejected True'}
print('HTTP upload fixture verified all four complete request bodies and independent conditional receipts')
PYFIXTURE
