# SPDX-License-Identifier: MIT
from __future__ import annotations

import http.client
import io
import json
import ssl
import threading
import time
from typing import Callable
from urllib.error import HTTPError
from urllib.parse import urlparse

DEFAULT_TIMEOUT_SECONDS = 20.0
DEFAULT_IDLE_TTL_SECONDS = 55.0
DEFAULT_MAX_IDLE_PER_ORIGIN = 4
MAX_RESPONSE_BYTES = 16 * 1024 * 1024
MAX_ERROR_BODY_BYTES = 64 * 1024
USER_AGENT = "coding-rewind-enricher/1.1"

_RECOVERABLE_REUSE_ERRORS = (
    http.client.RemoteDisconnected,
    http.client.BadStatusLine,
    http.client.CannotSendRequest,
    BrokenPipeError,
    ConnectionResetError,
)
_IDEMPOTENT_METHODS = frozenset({"GET", "HEAD", "PUT", "PATCH", "DELETE"})
_POST_STALE_RETRY_WINDOW_SECONDS = 1.0


def _parse_origin(url: str) -> tuple[tuple[str, str, int], str]:
    parsed = urlparse(url)
    scheme = (parsed.scheme or "").lower()
    if scheme not in ("http", "https"):
        raise ValueError(f"Unsupported URL scheme: {scheme or '<empty>'}")
    host = parsed.hostname
    if not host:
        raise ValueError("URL is missing hostname")
    port = parsed.port or (443 if scheme == "https" else 80)
    target = parsed.path or "/"
    if parsed.query:
        target = f"{target}?{parsed.query}"
    return (scheme, host.lower(), port), target


class KeepAliveJSONClient:
    """Thread-safe HTTP/1.1 Keep-Alive JSON client that blocks all 3xx redirects."""

    def __init__(
        self,
        *,
        idle_ttl: float = DEFAULT_IDLE_TTL_SECONDS,
        max_idle_per_origin: int = DEFAULT_MAX_IDLE_PER_ORIGIN,
        ssl_context: ssl.SSLContext | None = None,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self._idle_ttl = idle_ttl
        self._max_idle = max(1, max_idle_per_origin)
        self._ssl_context = ssl_context or ssl.create_default_context()
        self._clock = clock
        self._lock = threading.Lock()
        self._pool: dict[tuple[str, str, int], list[tuple[http.client.HTTPConnection, float]]] = {}

    def _new_connection(self, origin: tuple[str, str, int], timeout: float) -> http.client.HTTPConnection:
        scheme, host, port = origin
        if scheme == "https":
            return http.client.HTTPSConnection(host, port, timeout=timeout, context=self._ssl_context)
        return http.client.HTTPConnection(host, port, timeout=timeout)

    def _checkout(self, origin: tuple[str, str, int], timeout: float) -> tuple[http.client.HTTPConnection, bool]:
        now = self._clock()
        stale: list[http.client.HTTPConnection] = []
        chosen: http.client.HTTPConnection | None = None
        with self._lock:
            bucket = self._pool.get(origin)
            while bucket:
                conn, stored_at = bucket.pop()
                if now - stored_at <= self._idle_ttl and conn.sock is not None:
                    chosen = conn
                    break
                stale.append(conn)
            if bucket is not None and not bucket:
                self._pool.pop(origin, None)
        for conn in stale:
            self._safe_close(conn)
        if chosen is not None:
            chosen.timeout = timeout
            if chosen.sock is not None:
                chosen.sock.settimeout(timeout)
            return chosen, True
        return self._new_connection(origin, timeout), False

    def _checkin(self, origin: tuple[str, str, int], conn: http.client.HTTPConnection) -> None:
        if conn.sock is None:
            self._safe_close(conn)
            return
        overflow: http.client.HTTPConnection | None = None
        with self._lock:
            bucket = self._pool.setdefault(origin, [])
            if len(bucket) >= self._max_idle:
                overflow, _ = bucket.pop(0)
            bucket.append((conn, self._clock()))
        if overflow is not None:
            self._safe_close(overflow)

    @staticmethod
    def _safe_close(conn: http.client.HTTPConnection) -> None:
        try:
            conn.close()
        except Exception:
            pass

    def close(self) -> None:
        with self._lock:
            buckets = list(self._pool.values())
            self._pool.clear()
        for bucket in buckets:
            for conn, _ in bucket:
                self._safe_close(conn)

    def _send_once(
        self,
        origin: tuple[str, str, int],
        target: str,
        method: str,
        url: str,
        headers: dict[str, str],
        body: bytes | None,
        timeout: float,
    ) -> tuple[int, str, http.client.HTTPMessage, bytes, bool]:
        conn, reused = self._checkout(origin, timeout)
        keep_conn = False
        try:
            started = self._clock()
            try:
                conn.request(method, target, body=body, headers=headers)
                resp = conn.getresponse()
            except _RECOVERABLE_REUSE_ERRORS as exc:
                self._safe_close(conn)
                can_retry = reused and (
                    method.upper() in _IDEMPOTENT_METHODS
                    or isinstance(exc, (BrokenPipeError, http.client.CannotSendRequest))
                    or (self._clock() - started) < _POST_STALE_RETRY_WINDOW_SECONDS
                )
                if not can_retry:
                    raise
                conn = self._new_connection(origin, timeout)
                conn.request(method, target, body=body, headers=headers)
                resp = conn.getresponse()

            status = resp.status
            reason = resp.reason or ""
            resp_headers = resp.headers
            if 300 <= status < 400:
                err_body = resp.read(MAX_ERROR_BODY_BYTES)
                return status, reason, resp_headers, err_body, False

            limit = MAX_RESPONSE_BYTES if 200 <= status < 300 else MAX_ERROR_BODY_BYTES
            raw = resp.read(limit + 1)
            if len(raw) > limit:
                if 200 <= status < 300:
                    raise ValueError("HTTP response exceeded maximum allowed size")
                return status, reason, resp_headers, raw[:limit], False

            conn_hdr = (resp_headers.get("Connection") or "").lower()
            keep_conn = not resp.will_close and "close" not in conn_hdr and status < 500
            return status, reason, resp_headers, raw, keep_conn
        finally:
            if keep_conn:
                self._checkin(origin, conn)
            else:
                self._safe_close(conn)

    def request_json(
        self,
        method: str,
        url: str,
        token: str,
        payload: dict | None = None,
        timeout: float = DEFAULT_TIMEOUT_SECONDS,
    ) -> dict:
        origin, target = _parse_origin(url)
        data = None if payload is None else json.dumps(payload).encode("utf-8")
        headers = {
            "Accept": "application/json",
            "Authorization": f"Bearer {token}",
            "Connection": "keep-alive",
            "User-Agent": USER_AGENT,
        }
        if data is not None:
            headers["Content-Type"] = "application/json"

        status, reason, resp_headers, raw, _ = self._send_once(
            origin, target, method, url, headers, data, timeout
        )
        if 300 <= status < 400:
            raise HTTPError(url, status, f"Redirect blocked ({status})", resp_headers, io.BytesIO(raw))
        if status >= 400:
            raise HTTPError(url, status, reason, resp_headers, io.BytesIO(raw))
        if not raw:
            return {}
        return json.loads(raw.decode("utf-8"))
