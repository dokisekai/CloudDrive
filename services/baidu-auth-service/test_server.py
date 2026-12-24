import http.client
import io
import json
import threading
import unittest
import urllib.error
import urllib.parse
from types import SimpleNamespace
from unittest.mock import patch

import server


class ServiceTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.httpd = server.ThreadingHTTPServer(("127.0.0.1", 0), server.AuthHandler)
        threading.Thread(target=cls.httpd.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.httpd.shutdown()
        cls.httpd.server_close()

    def setUp(self):
        config = SimpleNamespace(
            app_id="123",
            app_key="fake",
            client_secret="dummy",
            is_configured=True,
            default_scope="basic,netdisk",
            allowed_scopes=frozenset({"basic", "netdisk"}),
            allowed_hosts=frozenset(),
            api_key="",
            trust_proxy_headers=True,
            upstream_timeout=2,
            rate_window_seconds=60,
            device_per_ip=10,
            device_global=120,
            token_per_ip=30,
            token_global=300,
            refresh_per_ip=20,
            refresh_global=300,
            health_per_ip=60,
        )
        server.RATE_LIMITER.reset()
        self.config = self.enterContext(patch.object(server, "CONFIG", config))
        self.urlopen = self.enterContext(patch("urllib.request.urlopen"))
        self.log = self.enterContext(patch.object(server, "log"))

    def request(self, route, body=None, headers=None):
        conn = http.client.HTTPConnection(*self.httpd.server_address, timeout=3)
        self.addCleanup(conn.close)
        if body is None:
            conn.request("GET", "/healthz", headers=headers or {})
        else:
            conn.request("POST", "/v1/baidu/auth/" + route, json.dumps(body), headers or {})
        response = conn.getresponse()
        self.assertEqual(response.getheader("Cache-Control"), "no-store")
        self.assertEqual(response.getheader("X-Content-Type-Options"), "nosniff")
        self.assertEqual(response.getheader("Referrer-Policy"), "no-referrer")
        self.assertEqual(response.getheader("X-Frame-Options"), "DENY")
        return response.status, json.load(response)

    def test_unconfigured(self):
        self.config.is_configured = False
        self.assertFalse(self.request("")[1]["configured"])
        self.assertEqual(self.request("device", {})[0], 503)
        self.urlopen.assert_not_called()

    def test_invalid_inputs(self):
        for route, body in [
            ("token", {}),
            ("refresh", {}),
            ("refresh", {"refresh_token": 123}),
            ("refresh", {"refresh_token": "x" * 3000}),
            ("token", {"device_code": "a\nb"}),
            ("device", []),
            ("device", {"scope": "x" * 65536}),
            ("device", {"scope": "basic,admin"}),
        ]:
            self.assertEqual(self.request(route, body)[0], 400)
        self.assertEqual(self.request("device", {"appId": "123"}, {"X-App-ID": "456"})[0], 403)
        self.urlopen.assert_not_called()

    def test_transfer_encoding_rejected(self):
        self.assertEqual(self.request("device", {}, {"Transfer-Encoding": "chunked"})[0], 400)
        self.urlopen.assert_not_called()

    def test_rate_limiting_and_cf_ip(self):
        self.config.device_per_ip = 2
        def ok_resp(*_args, **_kwargs):
            buf = io.BytesIO(json.dumps({"device_code": "ok"}).encode())
            buf.status = 200
            return buf
        self.urlopen.side_effect = ok_resp
        self.assertEqual(self.request("device", {}, {"CF-Connecting-IP": "198.51.100.1"})[0], 200)
        self.assertEqual(self.request("device", {}, {"CF-Connecting-IP": "198.51.100.1"})[0], 200)
        self.assertEqual(self.request("device", {}, {"CF-Connecting-IP": "198.51.100.1"})[0], 429)
        # Different client IP behind trusted proxy gets its own bucket.
        self.assertEqual(self.request("device", {}, {"CF-Connecting-IP": "198.51.100.2"})[0], 200)
        # Untrusted proxy mode must ignore spoofed CF-Connecting-IP headers.
        self.config.trust_proxy_headers = False
        server.RATE_LIMITER.reset()
        self.assertEqual(self.request("device", {}, {"CF-Connecting-IP": "203.0.113.1"})[0], 200)
        self.assertEqual(self.request("device", {}, {"CF-Connecting-IP": "203.0.113.2"})[0], 200)
        self.assertEqual(self.request("device", {}, {"CF-Connecting-IP": "203.0.113.3"})[0], 429)

    def test_optional_api_key_and_allowed_hosts(self):
        self.config.api_key = "private-token"
        self.config.allowed_hosts = frozenset({"auth.example.com"})
        self.assertEqual(self.request("device", {}, {"Host": "evil.example.com"})[0], 403)
        self.assertEqual(self.request("device", {}, {"Host": "auth.example.com"})[0], 401)
        def ok_resp(*_args, **_kwargs):
            buf = io.BytesIO(json.dumps({"device_code": "ok"}).encode())
            buf.status = 200
            return buf
        self.urlopen.side_effect = ok_resp
        self.assertEqual(
            self.request("device", {}, {"Host": "auth.example.com", "Authorization": "Bearer private-token"})[0],
            200,
        )

    def test_concurrency_limit(self):
        with patch.object(server, "UPSTREAM_SEMAPHORE", threading.BoundedSemaphore(1)):
            server.UPSTREAM_SEMAPHORE.acquire()
            try:
                self.assertEqual(self.request("device", {})[0], 503)
            finally:
                server.UPSTREAM_SEMAPHORE.release()

    def test_flow(self):
        for route, body, grant, result in [
            ("device", {}, "device_code", {"device_code": "test-code", "user_code": "test-user"}),
            ("token", {"device_code": "test-code"}, "device_token", {"access_token": "test-access"}),
            ("refresh", {"refresh_token": "old"}, "refresh_token", {"refresh_token": "new"})]:
            response = io.BytesIO(json.dumps(result).encode())
            response.status = 200
            self.urlopen.return_value = response
            self.assertEqual(self.request(route, body, {"X-App-ID": "123"}), (200, result))
            url = urllib.parse.urlsplit(self.urlopen.call_args.args[0].full_url)
            self.assertEqual(url.hostname, "openapi.baidu.com")
            params = urllib.parse.parse_qs(url.query)
            self.assertEqual(params.get("grant_type", params.get("response_type")), [grant])
            if route != "device":
                self.assertEqual(params["client_secret"], ["dummy"])
        self.assertNotIn("test-access", str(self.log.call_args_list))

    def test_upstream_errors(self):
        self.urlopen.side_effect = urllib.error.HTTPError(
            "https://example.invalid", 400, "", {}, io.BytesIO(b'{"error":"authorization_pending"}'))
        self.assertEqual(self.request("token", {"code": "test"}), (400, {"error": "authorization_pending"}))
        self.assertNotIn("authorization_pending", str(self.log.call_args_list))
        self.urlopen.side_effect = TimeoutError()
        self.assertEqual(self.request("device", {})[0], 502)
        self.urlopen.side_effect = None
        for raw in (b"[]", b"<html>"):
            response = io.BytesIO(raw)
            response.status = 200
            self.urlopen.return_value = response
            self.assertEqual(self.request("device", {})[0], 502)


if __name__ == "__main__":
    unittest.main()
