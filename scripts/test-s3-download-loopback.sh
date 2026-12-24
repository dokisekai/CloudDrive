#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
pid=
cleanup() { if [[ -n "$pid" ]]; then kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi; rm -rf "$work"; }
trap cleanup EXIT
python3 - "$work" <<'PY' &
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json, sys, time
root=Path(sys.argv[1]); seen={}
class Fixture(BaseHTTPRequestHandler):
    def do_GET(self):
        name=self.path.rsplit('/',1)[-1]; condition=self.headers.get('If-Match'); r=self.headers.get('Range'); auth=self.headers.get('Authorization','')
        with (root/'requests').open('a') as f: f.write(json.dumps([name,r,condition,auth])+ '\n')
        seen[name]=seen.get(name,0)+1
        if name in ('slow','cancel'):
            status=200; data=bytes(range(256))*8192; headers={'ETag':'"stable"'}
        elif name=='redirect': status=307; data=b''; headers={'Location':'/fixture/forbidden'}
        elif name=='throttled': status=429; data=b'large error'*100; headers={'Retry-After':'30'}
        elif name=='retry' and seen[name]==1: status=503; data=b'error'; headers={}
        elif r:
            start,end=map(int,r[6:].split('-')); total=100005; end=min(end,total-1)
            status=206; data=bytes(i%251 for i in range(start,end+1)); headers={'Content-Range':f'bytes {start}-{end}/{total}','ETag':'"stable"'}
            if name=='changed': headers['ETag']='"changed"'
            if name=='weak': headers['ETag']='W/"stable"'
            if name=='bad-total': headers['Content-Range']=f'bytes {start}-{end}/{end}'
            if name=='short': data=data[:-1]
            if name=='oversize': data+=b'X'
            if name=='ignored': status=200
        else: status=404; data=b''; headers={}
        self.send_response(status)
        for k,v in headers.items(): self.send_header(k,v)
        self.send_header('Content-Length',str(len(data))); self.end_headers()
        try:
            if name in ('slow','cancel'):
                for i in range(0,len(data),131072): self.wfile.write(data[i:i+131072]); self.wfile.flush(); time.sleep(.10)
            elif name=='drop' and seen[name]==1: self.wfile.write(data[:len(data)//2]); self.wfile.flush(); self.close_connection=True
            else: self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError): pass
    def log_message(self,*args): pass
with ThreadingHTTPServer(('127.0.0.1',0),Fixture) as s:
    (root/'port').write_text(str(s.server_address[1])); s.serve_forever()
PY
pid=$!
for _ in {1..100}; do [[ -s "$work/port" ]] && break; kill -0 "$pid"; sleep .05; done
export CD_S3_DOWNLOAD_PORT=$(cat "$work/port")
if [[ $# -gt 0 ]]; then export CLOUDDRIVE_TEST_SHARED_DIRECTORY="$work/isolated"; mkdir -p "$CLOUDDRIVE_TEST_SHARED_DIRECTORY"; "$1" --s3-download-only; else ./scripts/test.sh --s3-download-only; fi
python3 - "$work/requests" <<'PY'
import sys,json,collections
requests=[json.loads(line) for line in open(sys.argv[1])]
counts=collections.Counter(r[0] for r in requests)
assert counts == {'slow':1,'cancel':1,'good':2,'retry':2,'drop':2,'changed':1,'weak':1,'bad-total':1,'short':1,'ignored':1,'redirect':1,'oversize':1,'throttled':1}, counts
for name, range_header, condition, auth in requests:
    assert condition=='"stable"' and auth.startswith('AWS4-HMAC-SHA256 ') and 'if-match' in auth, (name,range_header,condition,auth)
    if range_header: assert 'range' in auth, name
print('S3 TCP fixture verified retries preserve signed ranges, no redirect delivery, no throttle retry')
PY
