# SPDX-License-Identifier: MIT
from __future__ import annotations

import base64
import hashlib
import hmac
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import time
from urllib.parse import urlparse


def verify_webhook_signature(
    secret: str,
    headers,
    raw_body: bytes,
    now: float | None = None,
    tolerance_seconds: int = 300,
) -> bool:
    clean_secret = (secret or "").strip()
    if not clean_secret:
        return False
    hdrs = {k.lower(): v for k, v in headers.items()}
    msg_id = hdrs.get("webhook-id", "")
    msg_ts = hdrs.get("webhook-timestamp", "")
    sig_hdr = hdrs.get("webhook-signature", "")
    if not (msg_id and msg_ts and sig_hdr):
        return False
    try:
        ts_val = int(msg_ts)
        prefix, sep, b64 = clean_secret.partition("_")
        if sep and prefix == "whsec":
            if not b64:
                return False
            key = base64.b64decode(b64 + "=" * (-len(b64) % 4))
        else:
            key = clean_secret.encode("utf-8")
    except (ValueError, TypeError):
        return False
    if not key:
        return False
    if tolerance_seconds is not None and abs((time.time() if now is None else now) - ts_val) > tolerance_seconds:
        return False
    expected = base64.b64encode(
        hmac.new(key, f"{msg_id}.{msg_ts}.".encode("utf-8") + raw_body, hashlib.sha256).digest()
    ).decode("ascii")
    return any(part.startswith("v1,") and hmac.compare_digest(part[3:], expected) for part in sig_hdr.split())


def create_http_server(service, host: str = "", port: int = 8090) -> ThreadingHTTPServer:
    class Handler(BaseHTTPRequestHandler):
        timeout = 10.0

        def _reply(self, code: int, body: dict) -> None:
            raw = json.dumps(body).encode("utf-8")
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)

        def do_GET(self) -> None:
            route = urlparse(self.path).path
            self._reply(200, {"ok": True}) if route == "/healthz" else self._reply(404, {"ok": False})

        def do_POST(self) -> None:
            route = urlparse(self.path).path.rstrip("/")
            if route not in ("/webhook", "/hooks/rewind"):
                return self._reply(404, {"ok": False})
            if self.headers.get("Transfer-Encoding") is not None:
                self.close_connection = True
                return self._reply(400, {"ok": False, "error": "unsupported Transfer-Encoding"})
            content_lengths = self.headers.get_all("Content-Length") or []
            if len(content_lengths) > 1:
                self.close_connection = True
                return self._reply(400, {"ok": False, "error": "duplicate Content-Length"})
            if not content_lengths:
                content_length = 0
            else:
                stripped_len = content_lengths[0].strip()
                if not stripped_len or not stripped_len.isascii() or not stripped_len.isdigit():
                    self.close_connection = True
                    return self._reply(400, {"ok": False, "error": "invalid Content-Length"})
                content_length = int(stripped_len)
            if content_length > 1_048_576:
                self.close_connection = True
                return self._reply(413, {"ok": False, "error": "payload too large"})
            if not (service.webhook_secret or "").strip():
                self.close_connection = True
                return self._reply(401, {"ok": False, "error": "invalid webhook signature"})
            if content_length > 0:
                try:
                    raw_body = self.rfile.read(content_length)
                except (TimeoutError, OSError):
                    self.close_connection = True
                    return
                if len(raw_body) != content_length:
                    self.close_connection = True
                    return self._reply(400, {"ok": False, "error": "incomplete request body"})
            else:
                raw_body = b""
            if not verify_webhook_signature(service.webhook_secret, self.headers, raw_body):
                return self._reply(401, {"ok": False, "error": "invalid webhook signature"})
            service.on_webhook(raw_body)
            self._reply(200, {"ok": True})

        def log_message(self, fmt: str, *args) -> None:
            return

    return ThreadingHTTPServer((host, port), Handler)
