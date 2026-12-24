"""Real TCP WebDAV MOVE fault fixture; only synthetic on-disk data."""
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from urllib.parse import urlsplit
import json
import os
import socket
import sys

root = Path(sys.argv[1])
names = ("success201", "success204", "lost", "tag", "stale")
files = root / "physical"
files.mkdir()
for name in names:
    body = os.urandom(32768)
    (files / f"{name}-source").write_bytes(body)
    (root / f"{name}.expected").write_bytes(body)


class Server(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_MOVE(self):
        source = urlsplit(self.path).path.removeprefix("/dav/")
        target = urlsplit(self.headers.get("Destination", "")).path.removeprefix("/dav/")
        condition = self.headers.get("If-Match")
        overwrite = self.headers.get("Overwrite")
        valid = (
            source in [f"{name}-source" for name in names]
            and target == source.replace("-source", "-target")
            and self.headers.get("Destination", "").startswith(f"http://127.0.0.1:{self.server.server_port}/dav/")
            and overwrite == "F"
            and self.headers.get("Authorization") == "Basic Zml4dHVyZTpmaXh0dXJl"
        )
        outcome = "rejected"
        if not valid:
            status = 400
        elif condition != '"source-v1"':
            status = 412
        elif not (files / source).is_file():
            status = 404  # records any unintentional automatic retransmission
        elif (files / target).exists():
            status = 412
        else:
            (files / source).rename(files / target)
            outcome = "committed"
            status = 204 if source.startswith("success204") else 201
        with (root / "events.jsonl").open("a") as f:
            f.write(json.dumps([source, target, condition, overwrite, outcome, status]) + "\n")
        if outcome == "committed" and source == "lost-source":
            # Commit already persisted: intentionally deliver zero response bytes.
            self.close_connection = True
            self.connection.shutdown(socket.SHUT_RDWR)
            self.connection.close()
            return
        self.send_response(status)
        self.send_header("Content-Length", "0")
        if status == 201 and source == "tag-source":
            self.send_header("ETag", '"target-v2"')
        self.end_headers()

    def do_GET(self):
        self.send_error(405)


with HTTPServer(("127.0.0.1", 0), Server) as server:
    (root / "port").write_text(str(server.server_port))
    server.serve_forever()
