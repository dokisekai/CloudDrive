#!/usr/bin/env python3
"""Standalone Baidu Pan OAuth & Token Rotation HTTP Service for CloudDrive.

Keeps BAIDU_APP_KEY and BAIDU_CLIENT_SECRET exclusively on the server side.
Clients only need the service URL and the public BAIDU_APP_ID.

Endpoints:
  GET  /healthz                 Service health & configuration status
  POST /v1/baidu/auth/device    Request Baidu OAuth device_code / user_code
  POST /v1/baidu/auth/token     Exchange device_code for access/refresh tokens
  POST /v1/baidu/auth/refresh   Rotate refresh_token for new token pair
"""

from __future__ import annotations

import hmac
import http.client
import ipaddress
import json
import os
import re
import signal
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from collections import deque
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any

BAIDU_OAUTH_BASE = "https://openapi.baidu.com/oauth/2.0"
USER_AGENT = "pan.baidu.com"
MAX_BODY_BYTES = 64 * 1024
MAX_SCOPE_LEN = 128
MAX_DEVICE_CODE_LEN = 512
MAX_REFRESH_TOKEN_LEN = 2048
MAX_RATE_LIMIT_BUCKETS = 4096
CONTROL_CHAR_RE = re.compile(r"[\x00-\x1f\x7f]")


def _env_int(name: str, default: int, minimum: int = 1) -> int:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return default
    try:
        return max(minimum, int(raw))
    except ValueError:
        return default


def _env_bool(name: str, default: bool = False) -> bool:
    raw = os.environ.get(name, "").strip().lower()
    if not raw:
        return default
    return raw in {"1", "true", "yes", "on"}


def _env_csv_set(name: str, default: tuple[str, ...] = ()) -> frozenset[str]:
    raw = os.environ.get(name, "").strip()
    items = raw.split(",") if raw else list(default)
    return frozenset(item.strip().lower() for item in items if item.strip())


class Config:
    def __init__(self) -> None:
        self.host = os.environ.get("HOST", "127.0.0.1")
        self.port = _env_int("PORT", 8787)
        self.app_id = os.environ.get("BAIDU_APP_ID", "").strip()
        self.app_key = os.environ.get("BAIDU_APP_KEY", "").strip()
        self.client_secret = os.environ.get("BAIDU_CLIENT_SECRET", "").strip()
        self.default_scope = os.environ.get("BAIDU_SCOPE", "basic,netdisk").strip() or "basic,netdisk"
        default_scopes = tuple(s.strip().lower() for s in self.default_scope.split(",") if s.strip()) or ("basic", "netdisk")
        self.allowed_scopes = _env_csv_set("ALLOWED_SCOPES", default_scopes)
        self.allowed_hosts = _env_csv_set("ALLOWED_HOSTS")
        self.api_key = os.environ.get("AUTH_SERVICE_API_KEY", "").strip()
        self.trust_proxy_headers = _env_bool("TRUST_PROXY_HEADERS", False)
        self.upstream_timeout = float(os.environ.get("UPSTREAM_TIMEOUT", "15"))
        self.max_concurrent_upstream = _env_int("MAX_CONCURRENT_UPSTREAM", 16)
        self.rate_window_seconds = _env_int("RATE_LIMIT_WINDOW_SECONDS", 60)
        self.device_per_ip = _env_int("RATE_LIMIT_DEVICE_PER_IP", 10)
        self.device_global = _env_int("RATE_LIMIT_DEVICE_GLOBAL", 120)
        self.token_per_ip = _env_int("RATE_LIMIT_TOKEN_PER_IP", 30)
        self.token_global = _env_int("RATE_LIMIT_TOKEN_GLOBAL", 300)
        self.refresh_per_ip = _env_int("RATE_LIMIT_REFRESH_PER_IP", 20)
        self.refresh_global = _env_int("RATE_LIMIT_REFRESH_GLOBAL", 300)
        self.health_per_ip = _env_int("RATE_LIMIT_HEALTH_PER_IP", 60)

    @property
    def is_configured(self) -> bool:
        return bool(self.app_key and self.client_secret)


class SlidingWindowRateLimiter:
    """Thread-safe, bounded-memory sliding window rate limiter."""

    def __init__(self, max_buckets: int = MAX_RATE_LIMIT_BUCKETS) -> None:
        self._lock = threading.Lock()
        self._buckets: dict[str, deque[float]] = {}
        self._max_buckets = max_buckets

    def reset(self) -> None:
        with self._lock:
            self._buckets.clear()

    def allow(self, key: str, limit: int, window_seconds: int) -> tuple[bool, int]:
        now = time.monotonic()
        cutoff = now - window_seconds
        with self._lock:
            bucket = self._buckets.get(key)
            if bucket is None:
                if len(self._buckets) >= self._max_buckets:
                    self._prune_locked(cutoff)
                bucket = deque()
                self._buckets[key] = bucket
            while bucket and bucket[0] <= cutoff:
                bucket.popleft()
            if len(bucket) >= limit:
                retry_after = max(1, int(window_seconds - (now - bucket[0])) + 1)
                return False, retry_after
            bucket.append(now)
            return True, 0

    def _prune_locked(self, cutoff: float) -> None:
        empty_keys = [k for k, q in self._buckets.items() if not q or q[-1] <= cutoff]
        for k in empty_keys:
            self._buckets.pop(k, None)
        if len(self._buckets) >= self._max_buckets:
            # Drop the stalest buckets first so distributed floods cannot grow memory unboundedly.
            oldest = sorted(self._buckets.items(), key=lambda item: item[1][-1] if item[1] else 0.0)
            for k, _ in oldest[: max(1, self._max_buckets // 4)]:
                self._buckets.pop(k, None)


CONFIG = Config()
RATE_LIMITER = SlidingWindowRateLimiter()
UPSTREAM_SEMAPHORE = threading.BoundedSemaphore(CONFIG.max_concurrent_upstream)


def _is_trusted_proxy_peer(peer_ip: str) -> bool:
    try:
        addr = ipaddress.ip_address(peer_ip)
        return addr.is_loopback or addr.is_private
    except ValueError:
        return False


def _validate_scope(raw_scope: str) -> str | None:
    if len(raw_scope) > MAX_SCOPE_LEN or CONTROL_CHAR_RE.search(raw_scope):
        return None
    parts = [part.strip().lower() for part in raw_scope.split(",") if part.strip()]
    if not parts:
        return None
    if any(part not in CONFIG.allowed_scopes for part in parts):
        return None
    # Preserve order while deduplicating.
    deduped = list(dict.fromkeys(parts))
    return ",".join(deduped)


def _validate_secret_input(value: str, max_len: int) -> str | None:
    cleaned = value.strip()
    if not cleaned or len(cleaned) > max_len or CONTROL_CHAR_RE.search(cleaned):
        return None
    return cleaned


def log(msg: str) -> None:
    """Minimal safe logger — never pass tokens, app_key, client_secret, or raw IPs."""
    ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    print(f"[{ts}] [baidu-auth-service] {msg}", flush=True)


def call_baidu_oauth(path: str, params: dict[str, str]) -> tuple[int, dict[str, Any]]:
    if not UPSTREAM_SEMAPHORE.acquire(blocking=False):
        return 503, {"error": "server_busy", "error_description": "Too many concurrent upstream requests"}
    try:
        query = urllib.parse.urlencode(params)
        url = f"{BAIDU_OAUTH_BASE}{path}?{query}"
        req = urllib.request.Request(url, headers={"User-Agent": USER_AGENT}, method="GET")
        try:
            response = urllib.request.urlopen(req, timeout=CONFIG.upstream_timeout)
        except urllib.error.HTTPError as exc:
            response = exc
        with response:
            status = response.status
            data = json.loads(response.read(65537).decode("utf-8"))
        if not isinstance(data, dict):
            return 502, {"error": "invalid_upstream_response"}
        return status, data
    except (ValueError, RecursionError):
        return 502, {"error": "invalid_upstream_response"}
    except (OSError, http.client.HTTPException):
        return 502, {"error": "upstream_unreachable"}
    finally:
        UPSTREAM_SEMAPHORE.release()


class AuthHandler(BaseHTTPRequestHandler):
    timeout = 15
    server_version = "CloudDriveBaiduAuth/1.1"

    def log_message(self, fmt: str, *args: Any) -> None:
        # Suppress default access log format to avoid leaking query strings.
        return

    def _client_ip(self) -> str:
        peer = self.client_address[0] if self.client_address else "unknown"
        if CONFIG.trust_proxy_headers and _is_trusted_proxy_peer(peer):
            cf_ip = (self.headers.get("CF-Connecting-IP") or "").strip()
            if cf_ip and len(cf_ip) <= 64 and not CONTROL_CHAR_RE.search(cf_ip):
                return cf_ip
        return peer

    def _check_host(self) -> bool:
        if not CONFIG.allowed_hosts:
            return True
        host = (self.headers.get("Host") or "").strip().lower()
        return host in CONFIG.allowed_hosts

    def _check_api_key(self) -> bool:
        if not CONFIG.api_key:
            return True
        auth = (self.headers.get("Authorization") or "").strip()
        if not auth.startswith("Bearer "):
            return False
        token = auth[len("Bearer "):].strip()
        return hmac.compare_digest(token, CONFIG.api_key)

    def _enforce_rate_limit(self, route: str, per_ip_limit: int, global_limit: int | None = None) -> bool:
        window = CONFIG.rate_window_seconds
        ip = self._client_ip()
        ok, retry_after = RATE_LIMITER.allow(f"ip:{route}:{ip}", per_ip_limit, window)
        if not ok:
            log(f"RATE_LIMIT {route} per-ip -> 429")
            self._send_json(
                429,
                {"error": "rate_limited", "error_description": "Too many requests, please retry later"},
                extra_headers={"Retry-After": str(retry_after)},
            )
            return False
        if global_limit is not None:
            g_ok, g_retry = RATE_LIMITER.allow(f"global:{route}", global_limit, window)
            if not g_ok:
                log(f"RATE_LIMIT {route} global -> 429")
                self._send_json(
                    429,
                    {"error": "rate_limited", "error_description": "Service busy, please retry later"},
                    extra_headers={"Retry-After": str(g_retry)},
                )
                return False
        return True

    def _send_json(self, status: int, payload: dict[str, Any], extra_headers: dict[str, str] | None = None) -> None:
        body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Referrer-Policy", "no-referrer")
        self.send_header("X-Frame-Options", "DENY")
        if CONFIG.trust_proxy_headers:
            self.send_header("Strict-Transport-Security", "max-age=31536000; includeSubDomains")
        if extra_headers:
            for key, value in extra_headers.items():
                self.send_header(key, value)
        self.end_headers()
        self.wfile.write(body)

    def _read_json(self) -> dict[str, Any] | None:
        if self.headers.get("Transfer-Encoding"):
            return None
        length_hdr = self.headers.get("Content-Length")
        if not length_hdr:
            return {}
        try:
            length = int(length_hdr)
        except ValueError:
            return None
        if length < 0 or length > MAX_BODY_BYTES:
            return None
        raw = self.rfile.read(length) if length > 0 else b"{}"
        try:
            data = json.loads(raw.decode("utf-8"))
        except (ValueError, RecursionError):
            return None
        return data if isinstance(data, dict) else None

    def _check_app_id(self, body: dict[str, Any]) -> bool:
        """If server sets BAIDU_APP_ID, reject requests declaring a different appId."""
        if not CONFIG.app_id:
            return True
        supplied = self.headers.get_all("X-App-ID", [])
        if "appId" in body:
            supplied.append(body["appId"])
        return all(isinstance(value, str) and value.strip() == CONFIG.app_id for value in supplied)

    def do_GET(self) -> None:  # noqa: N802
        if not self._check_host():
            self._send_json(403, {"error": "forbidden_host"})
            return
        path = self.path.partition("?")[0]
        if path == "/healthz":
            if not self._enforce_rate_limit("/healthz", CONFIG.health_per_ip):
                return
            self._send_json(
                200,
                {
                    "status": "ok",
                    "configured": CONFIG.is_configured,
                    "appId": CONFIG.app_id,
                },
            )
            return
        self._send_json(404, {"error": "not_found"})

    def do_POST(self) -> None:  # noqa: N802
        if not self._check_host():
            self._send_json(403, {"error": "forbidden_host"})
            return
        path = self.path.partition("?")[0]
        if path not in {"/v1/baidu/auth/device", "/v1/baidu/auth/token", "/v1/baidu/auth/refresh"}:
            self._send_json(404, {"error": "not_found"})
            return

        if not self._check_api_key():
            log(f"POST {path} -> 401 unauthorized")
            self._send_json(401, {"error": "unauthorized", "error_description": "Missing or invalid Bearer token"})
            return

        if path == "/v1/baidu/auth/device":
            if not self._enforce_rate_limit(path, CONFIG.device_per_ip, CONFIG.device_global):
                return
        elif path == "/v1/baidu/auth/token":
            if not self._enforce_rate_limit(path, CONFIG.token_per_ip, CONFIG.token_global):
                return
        elif path == "/v1/baidu/auth/refresh":
            if not self._enforce_rate_limit(path, CONFIG.refresh_per_ip, CONFIG.refresh_global):
                return

        body = self._read_json()
        if body is None:
            self._send_json(400, {"error": "invalid_json"})
            return

        if not self._check_app_id(body):
            log(f"POST {path} -> 403 appId mismatch")
            self._send_json(403, {"error": "app_id_mismatch", "error_description": "X-App-ID/appId does not match server BAIDU_APP_ID"})
            return

        if not CONFIG.is_configured:
            log(f"POST {path} -> 503 not configured")
            self._send_json(503, {"error": "not_configured", "error_description": "Server missing BAIDU_APP_KEY or BAIDU_CLIENT_SECRET"})
            return

        for field in ("scope", "device_code", "code", "refresh_token"):
            if field in body and not isinstance(body[field], str):
                self._send_json(400, {"error": "invalid_parameter"})
                return

        if path == "/v1/baidu/auth/device":
            raw_scope = (body.get("scope") or CONFIG.default_scope).strip() or CONFIG.default_scope
            scope = _validate_scope(raw_scope)
            if scope is None:
                self._send_json(400, {"error": "invalid_scope", "error_description": "Requested scope is not allowed"})
                return
            status, data = call_baidu_oauth(
                "/device/code",
                {
                    "response_type": "device_code",
                    "client_id": CONFIG.app_key,
                    "scope": scope,
                },
            )
            log(f"POST {path} -> {status}")
            self._send_json(status, data)
            return

        if path == "/v1/baidu/auth/token":
            raw_code = body.get("device_code") or body.get("code") or ""
            device_code = _validate_secret_input(raw_code, MAX_DEVICE_CODE_LEN)
            if device_code is None:
                self._send_json(400, {"error": "missing_or_invalid_device_code"})
                return
            status, data = call_baidu_oauth(
                "/token",
                {
                    "grant_type": "device_token",
                    "code": device_code,
                    "client_id": CONFIG.app_key,
                    "client_secret": CONFIG.client_secret,
                },
            )
            log(f"POST {path} -> {status}")
            self._send_json(status, data)
            return

        raw_refresh = body.get("refresh_token") or ""
        refresh_token = _validate_secret_input(raw_refresh, MAX_REFRESH_TOKEN_LEN)
        if refresh_token is None:
            self._send_json(400, {"error": "missing_or_invalid_refresh_token"})
            return
        status, data = call_baidu_oauth(
            "/token",
            {
                "grant_type": "refresh_token",
                "refresh_token": refresh_token,
                "client_id": CONFIG.app_key,
                "client_secret": CONFIG.client_secret,
            },
        )
        log(f"POST {path} -> {status}")
        self._send_json(status, data)


def main() -> int:
    server = ThreadingHTTPServer((CONFIG.host, CONFIG.port), AuthHandler)
    log(
        f"listening on http://{CONFIG.host}:{CONFIG.port} "
        f"(configured={CONFIG.is_configured}, appId={CONFIG.app_id or '-'}, "
        f"trustProxy={CONFIG.trust_proxy_headers}, apiKeyRequired={bool(CONFIG.api_key)})"
    )

    def _shutdown(signum: int, _frame: Any) -> None:
        log(f"received signal {signum}, shutting down")
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, _shutdown)
    signal.signal(signal.SIGINT, _shutdown)

    try:
        server.serve_forever()
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
