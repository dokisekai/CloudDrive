"""Loopback FTP/explicit FTPS fixture. Only disposable data and credentials."""
import argparse
import os
from pyftpdlib.authorizers import DummyAuthorizer
from pyftpdlib.handlers import FTPHandler, TLS_FTPHandler
from pyftpdlib.servers import FTPServer
p = argparse.ArgumentParser()
p.add_argument("--root", required=True)
p.add_argument("--port", type=int, required=True)
p.add_argument("--cert")
p.add_argument("--key")
a = p.parse_args()
auth = DummyAuthorizer()
auth.add_user("fixture", "fixturepass", a.root, perm="elradfmwMT")
class DeniedListingMixin:
    def ftp_CWD(self, path):
        # A controlled permission fault for the physical-directory absence
        # proof. The directory still appears in its parent's listing.
        if os.path.basename(path.rstrip("/")) == "cd-reject-list-fixture":
            self.respond("550 Permission denied by test fixture.")
            return
        return super().ftp_CWD(path)

class FixtureFTPHandler(DeniedListingMixin, FTPHandler):
    pass

class FixtureFTPSHandler(DeniedListingMixin, TLS_FTPHandler):
    pass

handler = FixtureFTPSHandler if a.cert else FixtureFTPHandler
handler.authorizer = auth
if a.cert:
    handler.certfile = a.cert
    handler.keyfile = a.key
    handler.tls_control_required = True
    handler.tls_data_required = True
server = FTPServer(("127.0.0.1", a.port), handler)
server.serve_forever()
