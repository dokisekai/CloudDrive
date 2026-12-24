#!/usr/bin/env python3
"""One-click release hardening regression; real adapter code, synthetic data only."""
import http.server, os, subprocess, threading
from pathlib import Path
ROOT=Path(__file__).resolve().parent.parent
def main():
    subprocess.run(["bash","scripts/test.sh","--release-hardening-only"],cwd=ROOT,check=True)
    seen={"source":0,"target":0}
    class Base(http.server.BaseHTTPRequestHandler):
        def log_message(self,*args): pass
        def discard(self):
            length=int(self.headers.get("Content-Length","0"))
            if length: self.rfile.read(length)
    class Target(Base):
        def do_PUT(self):
            seen["target"]+=1;self.discard();self.send_response(200);self.send_header("Content-Length","0");self.end_headers()
    target=http.server.ThreadingHTTPServer(("127.0.0.1",0),Target)
    class Source(Base):
        def do_PUT(self):
            seen["source"]+=1;self.discard();self.send_response(307);self.send_header("Location",f"http://127.0.0.1:{target.server_port}/sink");self.send_header("Content-Length","0");self.end_headers()
    source=http.server.ThreadingHTTPServer(("127.0.0.1",0),Source)
    for server in (target,source): threading.Thread(target=server.serve_forever,daemon=True).start()
    try:
        env=dict(os.environ,CD_AUDIT_S3_REDIRECT_PORT=str(source.server_port))
        subprocess.run(["bash","scripts/test.sh","--s3-redirect-audit"],cwd=ROOT,env=env,check=True)
        if seen != {"source":1,"target":0}: raise RuntimeError(f"Unexpected redirect requests: {seen}")
        print("All release hardening probes passed; target received no upload")
    finally:
        for server in (source,target): server.shutdown();server.server_close()
if __name__=="__main__": main()
