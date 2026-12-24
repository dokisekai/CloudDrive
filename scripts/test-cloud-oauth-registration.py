#!/usr/bin/env python3
"""Focused regression; synthetic inputs only, no real credential files read."""
from pathlib import Path
import contextlib
import io
import plistlib
import runpy
import tempfile
import unittest

generate = runpy.run_path(str(Path(__file__).with_name("prepare-cloud-oauth-config.py")))["generate"]

class RegistrationProfiles(unittest.TestCase):
    def test_public_empty_catalog_and_owner_only_local_registration(self):
        with tempfile.TemporaryDirectory(prefix="cd-public-oauth-test-") as temp:
            root=Path(temp)
            cfg=root/"Config"; cfg.mkdir()
            (cfg/"CloudOAuthRegistrations.plist").write_bytes(plistlib.dumps({"formatVersion":1,"production":{},"qualification":{}}))
            (cfg/"CloudOAuth.empty.plist").write_bytes(plistlib.dumps({}))
            self.assertEqual(generate(root,"production")["providers"],{})
            self.assertEqual(generate(root,"qualification")["providers"],{})
            local=cfg/"CloudOAuth.local.plist"
            client="fixture-local-google.apps.googleusercontent.com"
            data={"registrations":{"production":{"googleDrive":{"clientID":client}},"qualification":{"dropbox":{"clientID":"fixture-local-dropbox"}}},client:{"desktopClientCredential":"GOCSPX-fixture_local_google"}}
            local.write_bytes(plistlib.dumps(data)); local.chmod(0o600)
            production=generate(root,"production")
            qualification=generate(root,"qualification")
            self.assertEqual(production["providers"],{"googleDrive":{"clientID":client,"desktopClientCredential":"GOCSPX-fixture_local_google"}})
            self.assertEqual(qualification["providers"],{"dropbox":{"clientID":"fixture-local-dropbox"}})
            local.chmod(0o644)
            with self.assertRaisesRegex(ValueError,"owner-only"):
                generate(root,"production")

    def test_profile_and_credentials_are_isolated(self):
        with tempfile.TemporaryDirectory(prefix="cd-oauth-profile-test-") as temp:
            root=Path(temp)
            cfg=root/"Config"; cfg.mkdir()
            dev="fixture-developer.apps.googleusercontent.com"
            prod="fixture-production.apps.googleusercontent.com"
            public=cfg/"CloudOAuthRegistrations.plist"
            private=cfg/"CloudOAuth.local.plist"
            local={dev: {"desktopClientCredential":"GOCSPX-fixture_developer_only"}, prod: {"desktopClientCredential":"GOCSPX-fixture_production_only"}}
            def write(available):
                public.write_bytes(plistlib.dumps({"formatVersion":1, "qualification":{"googleDrive":{"clientID":dev},"dropbox":{"clientID":"fixture-dropbox"}}, "production":available}))
            private.write_bytes(plistlib.dumps(local)); private.chmod(0o600)
            write({})
            q=generate(root,"qualification"); p=generate(root,"production")
            self.assertEqual(q["providers"]["googleDrive"]["desktopClientCredential"],local[dev]["desktopClientCredential"])
            self.assertEqual(p["providers"],{})
            self.assertNotIn(dev,str(p))
            self.assertNotIn("fixture_developer_only",str(p))
            write({"googleDrive":{"clientID":prod}})
            p=generate(root,"production")
            self.assertEqual(p["providers"]["googleDrive"]["desktopClientCredential"],local[prod]["desktopClientCredential"])
            self.assertNotIn(dev,str(p))
            self.assertNotIn("fixture_developer_only",str(p))
            private.chmod(0o644)
            with self.assertRaisesRegex(ValueError,"owner-only"):
                generate(root,"qualification")
            private.chmod(0o600); private.unlink()
            with self.assertRaisesRegex(ValueError,"missing"):
                generate(root,"production")
            write({"googleDrive":{"clientID":prod,"access_token":"synthetic-prohibited-field"}})
            with self.assertRaisesRegex(ValueError,"Invalid OAuth provider registration"):
                generate(root,"production")

if __name__ == "__main__":
    unittest.main()
