#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
from __future__ import annotations

import base64
import contextlib
import hashlib
import importlib
import io
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import threading
import time
import unittest
from unittest import mock
import urllib.parse
import zlib

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parents[2]
E2E_DIR = REPO_ROOT / "verification" / "e2e"
if str(E2E_DIR) not in sys.path:
    sys.path.insert(0, str(E2E_DIR))


def _load_e2e_trace():
    return importlib.import_module("e2e_trace")


def _load_run_live_e2e():
    return importlib.import_module("run_live_e2e")


def _make_temp_dir(label: str) -> Path:
    path = REPO_ROOT / ".build" / f"test-e2e-harness-{label}-{os.getpid()}-{secrets.token_hex(4)}"
    path.mkdir(parents=True, exist_ok=True)
    return path


def _make_1x1_png_b64() -> str:
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", crc)

    ihdr = struct.pack("!IIBBBBB", 1, 1, 8, 2, 0, 0, 0)
    idat = zlib.compress(b"\x00\x10\x20\x30", level=6)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")
    return base64.b64encode(png).decode("ascii")


def _scan_dir_for_raw_secrets(root: Path, forbidden: tuple[str, ...]) -> list[str]:
    hits: list[str] = []
    for path in sorted(root.rglob("*")):
        if not path.is_file():
            continue
        raw = path.read_bytes()
        rel = path.relative_to(root).as_posix()
        for secret in forbidden:
            if secret.encode("utf-8") in raw:
                hits.append(f"{rel}: contains raw secret {secret!r}")
    return hits


class TestE2ETrace(unittest.TestCase):
    def test_redact_text_scrubs_dynamic_headers_query_env_json_and_token_prefixes(self) -> None:
        e2e_trace = _load_e2e_trace()
        run_tok = "run-tok-abc987"
        bearer_tok = "secret-bearer-123"
        query_tok = "abc123"
        env_memos = "env-memos-secret-401"
        env_ui = "env-ui-secret-402"
        json_memos = "json-memos-secret-403"
        json_access = "json-access-secret-404"
        json_pw = "json-pw-secret-405"
        sk_tok = "sk" + "-live123456789"
        whsec_tok = "whsec" + "_live987654321"

        sample = "\n".join(
            [
                f"dynamic={run_tok}",
                f"Authorization: Bearer {bearer_tok}",
                f"https://127.0.0.1:4190/pane?token={query_tok}&foo=bar",
                f"CODING_REWIND_MEMOS_TOKEN={env_memos}",
                f"ANTIGRAVITY_SIDECAR_UI_TOKEN={env_ui}",
                json.dumps(
                    {
                        "memosToken": json_memos,
                        "accessToken": json_access,
                        "password": json_pw,
                    }
                ),
                f"provider={sk_tok} hook={whsec_tok}",
                "plain-status=200 ok",
            ]
        )

        redacted = e2e_trace.redact_text(sample, extra_secrets=(run_tok,))

        for secret in (
            run_tok,
            bearer_tok,
            query_tok,
            env_memos,
            env_ui,
            json_memos,
            json_access,
            json_pw,
            sk_tok,
            whsec_tok,
        ):
            self.assertNotIn(secret, redacted)

        self.assertIn("Authorization: Bearer [REDACTED]", redacted)
        self.assertIn("?token=[REDACTED]&foo=bar", redacted)
        self.assertIn("CODING_REWIND_MEMOS_TOKEN=[REDACTED]", redacted)
        self.assertIn("ANTIGRAVITY_SIDECAR_UI_TOKEN=[REDACTED]", redacted)
        self.assertRegex(redacted, r'"memosToken"\s*:\s*"\[REDACTED\]"')
        self.assertRegex(redacted, r'"accessToken"\s*:\s*"\[REDACTED\]"')
        self.assertRegex(redacted, r'"password"\s*:\s*"\[REDACTED\]"')
        self.assertIn("plain-status=200 ok", redacted)

        default_out = e2e_trace.redact_text(f"Authorization: Bearer {bearer_tok}")
        self.assertEqual(default_out, "Authorization: Bearer [REDACTED]")

    def test_redact_ax_tree_masks_secure_fields_and_token_identifiers(self) -> None:
        e2e_trace = _load_e2e_trace()
        tree = {
            "role": "AXWindow",
            "title": "Settings",
            "children": [
                {
                    "role": "AXStaticText",
                    "label": "Cloud Sync",
                    "value": "Cloud Sync",
                },
                {
                    "role": "AXSecureTextField",
                    "label": "Secret Field",
                    "value": "secure-val-111",
                    "AXValue": "secure-ax-val-222",
                },
                {
                    "role": "AXTextField",
                    "identifier": "settings.memosToken",
                    "label": "Memos Token",
                    "value": "my-secret-pw",
                },
                {
                    "role": "AXStaticText",
                    "label": "Trace run-tok-abc987",
                    "value": "Authorization: Bearer secret-bearer-123",
                },
            ],
        }

        sanitized = e2e_trace.redact_ax_tree(tree, extra_secrets=("run-tok-abc987",))

        self.assertEqual(tree["children"][2]["value"], "my-secret-pw")
        children = sanitized["children"]
        self.assertEqual(children[0]["label"], "Cloud Sync")
        self.assertEqual(children[0]["value"], "Cloud Sync")
        self.assertEqual(children[1]["value"], "[REDACTED]")
        self.assertEqual(children[1]["AXValue"], "[REDACTED]")
        self.assertEqual(children[2]["identifier"], "settings.memosToken")
        self.assertEqual(children[2]["value"], "[REDACTED]")

        serialized = json.dumps(sanitized, ensure_ascii=False)
        for secret in (
            "secure-val-111",
            "secure-ax-val-222",
            "my-secret-pw",
            "run-tok-abc987",
            "secret-bearer-123",
        ):
            self.assertNotIn(secret, serialized)

    def test_write_failure_bundle_escapes_html_and_redacts_all_outputs(self) -> None:
        e2e_trace = _load_e2e_trace()
        work_dir = _make_temp_dir("bundle")
        self.addCleanup(lambda: shutil.rmtree(work_dir, ignore_errors=True))
        bundle_dir = work_dir / "failure-out"

        report = {
            "ok": False,
            "elapsed_ms": 842,
            "qa_bundle_build_ms": 0,
            "suites": [
                {
                    "suite": "chrome-extension",
                    "script": "verification/e2e/verify_chrome_extension_e2e.mjs",
                    "ok": False,
                    "returncode": 1,
                    "elapsed_ms": 842,
                    "checks": ["loaded_extension"],
                    "error": (
                        "<script>alert(1)</script> token=run-tok-abc987 "
                        "Authorization: Bearer secret-bearer-123 "
                        '{"password": "my-secret-pw"} '
                        "http://127.0.0.1:4190/?token=ui-tok-555&view=all"
                    ),
                }
            ],
        }
        suite_artifacts = {
            "chrome-extension": {
                "suite": "chrome-extension",
                "ok": False,
                "error": "Failed with <script>alert(1)</script> and run-tok-abc987",
                "stdout": "url=http://127.0.0.1:4190/?token=ui-tok-555&foo=bar",
                "stderr": 'Authorization: Bearer secret-bearer-123 {"password": "my-secret-pw"}',
                "steps": [
                    {
                        "name": "verify_pill",
                        "status": "fail",
                        "detail": "run-tok-abc987 ?token=ui-tok-555",
                    }
                ],
            }
        }

        e2e_trace.write_failure_bundle(
            bundle_dir,
            report,
            suite_artifacts,
            extra_secrets=("run-tok-abc987",),
        )

        summary_path = bundle_dir / "summary.json"
        html_path = bundle_dir / "report.html"
        trace_path = bundle_dir / "chrome-extension" / "trace.json"
        self.assertTrue(summary_path.is_file(), f"missing {summary_path}")
        self.assertTrue(html_path.is_file(), f"missing {html_path}")
        self.assertTrue(trace_path.is_file(), f"missing {trace_path}")

        summary_text = summary_path.read_text(encoding="utf-8")
        html_text = html_path.read_text(encoding="utf-8")
        trace_text = trace_path.read_text(encoding="utf-8")

        self.assertIsInstance(json.loads(summary_text), dict)
        self.assertIsInstance(json.loads(trace_text), dict)
        self.assertIn("&lt;script&gt;", html_text)
        self.assertNotIn("<script>", html_text.lower())
        self.assertIn("[REDACTED]", summary_text)
        self.assertIn("[REDACTED]", html_text)
        self.assertIn("[REDACTED]", trace_text)

        leaks = _scan_dir_for_raw_secrets(
            bundle_dir,
            (
                "run-tok-abc987",
                "my-secret-pw",
                "secret-bearer-123",
                "Bearer secret-bearer-123",
                "ui-tok-555",
                "?token=ui-tok-555",
            ),
        )
        self.assertEqual(leaks, [])

    def test_run_doctor_chrome_extension_schema_and_requirements(self) -> None:
        e2e_trace = _load_e2e_trace()
        result = e2e_trace.run_doctor(["chrome-extension"], REPO_ROOT, probe_chrome=False)

        self.assertIsInstance(result, dict)
        self.assertIsInstance(result.get("ok"), bool)
        checks = result.get("checks")
        self.assertIsInstance(checks, list)
        self.assertGreater(len(checks), 0)

        by_name: dict[str, dict] = {}
        for chk in checks:
            self.assertIsInstance(chk, dict)
            self.assertIsInstance(chk.get("name"), str)
            self.assertTrue(chk["name"])
            self.assertIn(chk.get("status"), {"pass", "warn", "fail"})
            self.assertIsInstance(chk.get("required"), bool)
            self.assertIsInstance(chk.get("detail"), str)
            by_name[chk["name"]] = chk

        for expected_name in ("node", "python3", "chrome_binary", "qa_isolation_clean"):
            self.assertIn(expected_name, by_name)

        self.assertEqual(by_name["node"]["status"], "pass")
        self.assertEqual(by_name["python3"]["status"], "pass")
        if "cua_driver_accessibility" in by_name:
            self.assertFalse(by_name["cua_driver_accessibility"]["required"])

        expected_ok = all(chk["status"] != "fail" for chk in checks if chk["required"])
        self.assertEqual(result["ok"], expected_ok)

    def test_redact_text_scrubs_ephemeral_tokens_percent_encoded_quoted_env_and_escaped_json(self) -> None:
        e2e_trace = _load_e2e_trace()
        ephemeral_tokens = (
            "cr-e2e-a1b2c3d4e5f6",
            "qa-dsh-0123456789ab",
            "qa-gui-fedcba987654",
            "verify-tok-abcd1234ef",
        )
        short_secret = "pfx/short"
        special_secret = "pfx/short+special=chars&more"
        quoted_special = urllib.parse.quote(special_secret, safe="")
        nested_escaped_json = json.dumps(
            json.dumps({"token": 'escaped"val\\slash\nline', "keep": "visible-field"})
        )
        sample = "\n".join(
            [
                " ".join(ephemeral_tokens),
                f"raw={special_secret} encoded={quoted_special} short={short_secret}",
                "https://host/cb?next=http%3A%2F%2F127.0.0.1%3A4190%2Fpane%3Ftoken%3Denc-tok-99%26foo%3Dbar",
                "https://host/cb?r=a%26password%3denc-pw-88%23frag",
                'CODING_REWIND_MEMOS_TOKEN="token with spaces and \\"quotes\\""',
                "CUSTOM_API_SECRET='single quoted secret with spaces'",
                nested_escaped_json,
                "plain-ok=true",
            ]
        )

        redacted = e2e_trace.redact_text(sample, extra_secrets=(short_secret, special_secret))

        for secret in (
            *ephemeral_tokens,
            short_secret,
            special_secret,
            quoted_special,
            "enc-tok-99",
            "enc-pw-88",
            "token with spaces",
            "single quoted secret with spaces",
            'escaped"val',
            "slash",
        ):
            self.assertNotIn(secret, redacted)

        self.assertIn("raw=[REDACTED] encoded=[REDACTED] short=[REDACTED]", redacted)
        self.assertIn("%3Ftoken%3D[REDACTED]%26foo%3Dbar", redacted)
        self.assertIn("%26password%3d[REDACTED]%23frag", redacted)
        self.assertIn('CODING_REWIND_MEMOS_TOKEN="[REDACTED]"', redacted)
        self.assertIn("CUSTOM_API_SECRET='[REDACTED]'", redacted)
        self.assertIn("visible-field", redacted)
        self.assertIn("plain-ok=true", redacted)
        self.assertEqual(e2e_trace.redact_text(redacted, extra_secrets=(short_secret, special_secret)), redacted)

    def test_redact_ax_tree_masks_subrole_labels_and_markdown_values(self) -> None:
        e2e_trace = _load_e2e_trace()
        tree = {
            "role": "AXWindow",
            "tree_markdown": "\n".join(
                [
                    '- [1] AXStaticText (Cloud Sync) value="Cloud Sync"',
                    '- [2] AXTextField [subrole=AXSecureTextField] value="sec \\"quoted\\" 123"',
                    "- [3] AXTextField (Memos Token) value='single-tok-456'",
                    '- [4] AXTextField (API Secret) val="double-sec-789"',
                ]
            ),
            "children": [
                {
                    "role": "AXTextField",
                    "subrole": "AXSecureTextField",
                    "value": "macos-subrole-pw-1",
                },
                {
                    "role": "AXTextField",
                    "AXSubrole": "AXSecureTextField",
                    "AXValue": "macos-axsubrole-pw-2",
                },
                {
                    "role": "AXTextField",
                    "label": "Memos Token",
                    "value": "label-secret-3",
                },
                {
                    "role": "AXTextField",
                    "description": "Personal Access Token",
                    "value": "desc-secret-4",
                },
                {
                    "role": "AXTextField",
                    "AXDescription": "Password Input",
                    "value": "axdesc-secret-5",
                },
                {
                    "role": "AXTextField",
                    "accessibility_id": "settings.apiSecret",
                    "value": "accid-secret-6",
                },
                {
                    "role": "AXTextField",
                    "accessibilityIdentifier": "settings.passwordField",
                    "value": "accident-secret-7",
                },
                {
                    "role": "AXStaticText",
                    "label": "Status",
                    "value": "Connected",
                },
            ],
        }

        sanitized = e2e_trace.redact_ax_tree(tree)
        children = sanitized["children"]
        self.assertEqual(children[0]["value"], "[REDACTED]")
        self.assertEqual(children[1]["AXValue"], "[REDACTED]")
        self.assertEqual(children[2]["value"], "[REDACTED]")
        self.assertEqual(children[3]["value"], "[REDACTED]")
        self.assertEqual(children[4]["value"], "[REDACTED]")
        self.assertEqual(children[5]["value"], "[REDACTED]")
        self.assertEqual(children[6]["value"], "[REDACTED]")
        self.assertEqual(children[7]["value"], "Connected")

        md = sanitized["tree_markdown"]
        self.assertIn('value="Cloud Sync"', md)
        self.assertIn('value="[REDACTED]"', md)
        self.assertIn("value='[REDACTED]'", md)
        serialized = json.dumps(sanitized, ensure_ascii=False)
        for secret in (
            "macos-subrole-pw-1",
            "macos-axsubrole-pw-2",
            "label-secret-3",
            "desc-secret-4",
            "axdesc-secret-5",
            "accid-secret-6",
            "accident-secret-7",
            "single-tok-456",
            "double-sec-789",
            "quoted",
        ):
            self.assertNotIn(secret, serialized)

    def test_write_failure_bundle_rejects_traversal_and_symlinks_and_safe_html_links(self) -> None:
        e2e_trace = _load_e2e_trace()
        work_dir = _make_temp_dir("bundle-sec")
        self.addCleanup(lambda: shutil.rmtree(work_dir, ignore_errors=True))

        outside_dir = work_dir / "outside_dir"
        outside_dir.mkdir(parents=True, exist_ok=True)
        outside_sentinel = outside_dir / "keep.txt"
        outside_sentinel.write_text("Bearer untouched-outside-secret", encoding="utf-8")

        traversal_bundle = work_dir / "traversal-bundle"
        for bad_name in ("../outside_dir", "..", ".", "a/b", "javascript:alert(1)"):
            with self.assertRaises(ValueError):
                e2e_trace.write_failure_bundle(
                    traversal_bundle,
                    {"ok": False, "suites": []},
                    {bad_name: {"ok": False}},
                )
        self.assertFalse(traversal_bundle.exists())

        symlink_bundle = work_dir / "symlink-bundle"
        symlink_bundle.mkdir(parents=True, exist_ok=True)
        os.symlink(outside_dir, symlink_bundle / "linked-suite")
        with self.assertRaises(ValueError):
            e2e_trace.write_failure_bundle(
                symlink_bundle,
                {"ok": False, "suites": []},
                {"linked-suite": {"ok": False}},
            )
        self.assertEqual(outside_sentinel.read_text(encoding="utf-8"), "Bearer untouched-outside-secret")

        valid_bundle = work_dir / "valid-bundle"
        suite_dir = valid_bundle / "chrome-extension"
        suite_dir.mkdir(parents=True, exist_ok=True)
        png_bytes = base64.b64decode(_make_1x1_png_b64())
        (suite_dir / "failure_screen.png").write_bytes(png_bytes)
        colon_shot = suite_dir / "javascript:alert(1).png"
        try:
            colon_shot.write_bytes(png_bytes)
        except OSError:
            colon_shot = None
        os.symlink(outside_sentinel, suite_dir / "escaped.txt")

        e2e_trace.write_failure_bundle(
            valid_bundle,
            {"ok": False, "suites": [{"suite": "chrome-extension", "ok": False, "checks": []}]},
            {
                "chrome-extension": {
                    "ok": False,
                    "steps": [
                        {"name": "loaded_extension", "ok": True, "detail": "loaded"},
                        {"name": "clip_submit", "ok": False, "detail": "failed"},
                    ],
                }
            },
        )
        self.assertEqual(outside_sentinel.read_text(encoding="utf-8"), "Bearer untouched-outside-secret")
        html_text = (valid_bundle / "report.html").read_text(encoding="utf-8")
        self.assertIn('href="./chrome-extension/failure_screen.png"', html_text)
        self.assertIn('src="./chrome-extension/failure_screen.png"', html_text)
        self.assertNotIn('href="javascript:', html_text.lower())
        self.assertNotIn('src="javascript:', html_text.lower())
        if colon_shot is not None:
            self.assertIn("./chrome-extension/javascript%3Aalert%281%29.png", html_text)
        self.assertIn('<span class="badge badge-pass">pass</span>', html_text)
        self.assertIn('<span class="badge badge-fail">fail</span>', html_text)

    def test_ws_cdp_call_enforces_strict_deadline_despite_unsolicited_events(self) -> None:
        e2e_trace = _load_e2e_trace()
        server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        server.bind(("127.0.0.1", 0))
        server.listen(1)
        port = server.getsockname()[1]
        stop_event = threading.Event()
        self.addCleanup(stop_event.set)
        self.addCleanup(server.close)

        def send_server_text(conn: socket.socket, text: str) -> None:
            payload = text.encode("utf-8")
            header = bytearray([0x81])
            if len(payload) < 126:
                header.append(len(payload))
            else:
                header.append(126)
                header.extend(struct.pack("!H", len(payload)))
            conn.sendall(bytes(header) + payload)

        def serve_once() -> None:
            server.settimeout(5.0)
            try:
                conn, _ = server.accept()
            except OSError:
                return
            with conn:
                conn.settimeout(5.0)
                buf = b""
                while b"\r\n\r\n" not in buf:
                    chunk = conn.recv(4096)
                    if not chunk:
                        return
                    buf += chunk
                key = ""
                for line in buf.decode("ascii", errors="replace").split("\r\n"):
                    if line.lower().startswith("sec-websocket-key:"):
                        key = line.split(":", 1)[1].strip()
                        break
                accept = base64.b64encode(
                    hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode("ascii")).digest()
                ).decode("ascii")
                conn.sendall(
                    (
                        "HTTP/1.1 101 Switching Protocols\r\n"
                        "Upgrade: websocket\r\n"
                        "Connection: Upgrade\r\n"
                        f"Sec-WebSocket-Accept: {accept}\r\n"
                        "\r\n"
                    ).encode("ascii")
                )
                try:
                    conn.recv(4096)
                    time.sleep(0.35)
                    send_server_text(conn, json.dumps({"method": "Target.targetCreated", "params": {}}))
                    stop_event.wait(3.0)
                except OSError:
                    pass

        thread = threading.Thread(target=serve_once, daemon=True)
        thread.start()

        started = time.monotonic()
        with self.assertRaises(TimeoutError):
            e2e_trace._ws_cdp_call(port, "/devtools/browser/test", "Extensions.loadUnpacked", {}, timeout_s=0.6)
        elapsed = time.monotonic() - started
        stop_event.set()
        thread.join(timeout=2.0)
        self.assertLess(elapsed, 0.85, f"_ws_cdp_call exceeded clamped timeout: {elapsed:.3f}s")

    def test_run_doctor_antigravity_pane_requires_cli_and_preload(self) -> None:
        e2e_trace = _load_e2e_trace()
        work_dir = _make_temp_dir("doctor-pane")
        self.addCleanup(lambda: shutil.rmtree(work_dir, ignore_errors=True))
        fake_repo = work_dir / "repo"
        fake_home = work_dir / "home"
        (fake_repo / "Sources").mkdir(parents=True, exist_ok=True)
        fake_home.mkdir(parents=True, exist_ok=True)
        fake_chrome = work_dir / "fake-chrome"
        fake_chrome.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        fake_chrome.chmod(0o755)

        base_env = {
            "HOME": str(fake_home),
            "CODING_REWIND_CHROME_BIN": str(fake_chrome),
            "CODING_REWIND_E2E_CLI_BIN": "",
            "ANTIGRAVITY_SIDECAR_PRELOAD_JS": "",
            "ANTIGRAVITY_APP_DATA_DIR": "",
        }
        with mock.patch.dict(os.environ, base_env, clear=False):
            missing_res = e2e_trace.run_doctor(["antigravity-pane"], fake_repo, probe_chrome=False)
        missing_by_name = {c["name"]: c for c in missing_res["checks"]}
        self.assertFalse(missing_res["ok"])
        self.assertTrue(missing_by_name["cli_binary_freshness"]["required"])
        self.assertEqual(missing_by_name["cli_binary_freshness"]["status"], "fail")
        self.assertTrue(missing_by_name["antigravity_preload_js"]["required"])
        self.assertEqual(missing_by_name["antigravity_preload_js"]["status"], "fail")

        cli_bin = fake_repo / ".build" / "debug" / "coding-rewind"
        cli_bin.parent.mkdir(parents=True, exist_ok=True)
        cli_bin.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        cli_bin.chmod(0o755)
        swift_src = fake_repo / "Sources" / "Dummy.swift"
        swift_src.write_text("struct Dummy {}\n", encoding="utf-8")
        now = time.time()
        os.utime(cli_bin, (now - 60, now - 60))
        os.utime(swift_src, (now, now))

        preload_js = work_dir / "preload.js"
        preload_js.write_text("module.exports = {};\n", encoding="utf-8")

        with mock.patch.dict(
            os.environ,
            {**base_env, "ANTIGRAVITY_SIDECAR_PRELOAD_JS": str(preload_js)},
            clear=False,
        ):
            stale_res = e2e_trace.run_doctor(["antigravity-pane"], fake_repo, probe_chrome=False)
        stale_by_name = {c["name"]: c for c in stale_res["checks"]}
        self.assertTrue(stale_by_name["cli_binary_freshness"]["required"])
        self.assertEqual(stale_by_name["cli_binary_freshness"]["status"], "warn")
        self.assertTrue(stale_by_name["antigravity_preload_js"]["required"])
        self.assertEqual(stale_by_name["antigravity_preload_js"]["status"], "pass")

        os.utime(cli_bin, (now + 60, now + 60))
        with mock.patch.dict(
            os.environ,
            {**base_env, "ANTIGRAVITY_SIDECAR_PRELOAD_JS": str(preload_js)},
            clear=False,
        ):
            fresh_res = e2e_trace.run_doctor(["antigravity-pane"], fake_repo, probe_chrome=False)
        fresh_by_name = {c["name"]: c for c in fresh_res["checks"]}
        self.assertEqual(fresh_by_name["cli_binary_freshness"]["status"], "pass")
        self.assertEqual(fresh_by_name["antigravity_preload_js"]["status"], "pass")
        if fresh_by_name["node"]["status"] == "pass" and fresh_by_name["openssl"]["status"] == "pass":
            self.assertTrue(fresh_res["ok"])

    def test_verify_macos_app_gui_redacts_error_before_output(self) -> None:
        gui_mod = importlib.import_module("verify_macos_app_gui_e2e")
        leaked_hex = "a1b2c3d4e5f60718293a4b5c"
        expected_tok = f"qa-gui-{leaked_hex}"
        stdout_buf = io.StringIO()
        stderr_buf = io.StringIO()
        with (
            mock.patch.object(gui_mod.secrets, "token_hex", return_value=leaked_hex),
            mock.patch.object(
                gui_mod,
                "build_or_resolve_bundle",
                side_effect=RuntimeError(f"boom with {expected_tok} and Authorization: Bearer bearer-gui-99"),
            ),
            mock.patch.object(gui_mod, "delete_qa_keychain_item"),
            mock.patch.object(gui_mod, "cleanup_qa_preferences"),
            mock.patch.object(gui_mod.CuaClient, "end"),
            contextlib.redirect_stdout(stdout_buf),
            contextlib.redirect_stderr(stderr_buf),
        ):
            rc = gui_mod.main(["--json"])
        self.assertEqual(rc, 1)
        out_text = stdout_buf.getvalue()
        err_text = stderr_buf.getvalue()
        self.assertNotIn(expected_tok, out_text)
        self.assertNotIn("bearer-gui-99", out_text)
        self.assertNotIn(expected_tok, err_text)
        parsed = json.loads(out_text)
        self.assertFalse(parsed["ok"])
        self.assertIn("[REDACTED]", parsed["error"])

        stderr_buf_plain = io.StringIO()
        stdout_buf_plain = io.StringIO()
        with (
            mock.patch.object(gui_mod.secrets, "token_hex", return_value=leaked_hex),
            mock.patch.object(
                gui_mod,
                "build_or_resolve_bundle",
                side_effect=RuntimeError(f"stderr boom {expected_tok}"),
            ),
            mock.patch.object(gui_mod, "delete_qa_keychain_item"),
            mock.patch.object(gui_mod, "cleanup_qa_preferences"),
            mock.patch.object(gui_mod.CuaClient, "end"),
            contextlib.redirect_stdout(stdout_buf_plain),
            contextlib.redirect_stderr(stderr_buf_plain),
        ):
            rc_plain = gui_mod.main([])
        self.assertEqual(rc_plain, 1)
        self.assertNotIn(expected_tok, stderr_buf_plain.getvalue())
        self.assertIn("[REDACTED]", stderr_buf_plain.getvalue())


class TestCuaKeyboard(unittest.TestCase):
    def setUp(self) -> None:
        gui = importlib.import_module("verify_macos_app_gui_e2e")
        self.cua = gui.CuaClient("cr-gui-test")
        patcher = mock.patch.object(gui.subprocess, "run")
        self.run_cli = patcher.start()
        self.addCleanup(patcher.stop)

    def test_shortcut_keeps_window_token_and_session_on_window_not_key(self) -> None:
        self.run_cli.side_effect = [
            subprocess.CompletedProcess([], 1, stdout='{"code":"window_not_key"}'),
            subprocess.CompletedProcess([], 0, stdout='{"ok":true}'),
        ]
        result = self.cua.press_key(10, 22, "p", modifiers=["cmd"], element_token="s0000002a:4")
        self.assertEqual(result, {"ok": True})
        self.assertEqual(self.run_cli.call_count, 2)
        for call, mode in zip(self.run_cli.call_args_list, ("background", "foreground")):
            argv = call.args[0]
            self.assertEqual(argv[:2], ["cua-driver", "press_key"])
            self.assertEqual(json.loads(argv[2]), {
                "session": "cr-gui-test",
                "target": {"kind": "window", "pid": 10, "window_id": 22},
                "key": "p",
                "modifiers": ["cmd"],
                "element_token": "s0000002a:4",
                "delivery_mode": mode,
            })

    def test_other_refusals_never_retry(self) -> None:
        for code in ("target_focus_unconfirmed", "screen_locked", "background_unavailable"):
            with self.subTest(code=code):
                self.run_cli.reset_mock()
                refusal = {"code": code, "hint": "stop"}
                self.run_cli.return_value = subprocess.CompletedProcess([], 1, stdout=json.dumps(refusal))
                self.assertEqual(self.cua.press_key(10, 22, "w", modifiers=["cmd"]), refusal)
                self.run_cli.assert_called_once()

    def test_plain_foreground_key_omits_modifiers_and_never_retries(self) -> None:
        self.run_cli.return_value = subprocess.CompletedProcess([], 1, stdout='{"code":"window_not_key"}')
        self.assertEqual(self.cua.press_key(10, 22, "escape", delivery_mode="foreground"), {"code": "window_not_key"})
        self.run_cli.assert_called_once()
        self.assertNotIn("modifiers", json.loads(self.run_cli.call_args.args[0][2]))


class TestNodeFailureCapture(unittest.TestCase):
    def _run_node_esm(self, script: str, extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess:
        env = os.environ.copy()
        env["MODULE_PATH"] = str(E2E_DIR / "e2e_failure_capture.mjs")
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            ["node", "--input-type=module", "-e", script],
            cwd=str(REPO_ROOT),
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def test_node_redact_helpers_scrub_secrets(self) -> None:
        script = r"""
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";

const mod = await import(pathToFileURL(process.env.MODULE_PATH).href);
assert.equal(typeof mod.redactText, "function");
assert.equal(typeof mod.redactUrl, "function");
assert.equal(typeof mod.redactObj, "function");

const skTok = "sk" + "-nodeSecret123456";
const whsecTok = "whsec" + "_nodeSecret987654";
const sample = [
  "explicit=run-tok-xyz",
  "Authorization: Bearer secret-bearer-123",
  "http://127.0.0.1:4190/pane?token=query-tok-777&foo=bar",
  "CODING_REWIND_MEMOS_TOKEN=env-memos-888",
  "ANTIGRAVITY_SIDECAR_UI_TOKEN=env-ui-889",
  JSON.stringify({ memosToken: "js-memos-901", accessToken: "js-access-902", password: "js-pw-903" }),
  `keys ${skTok} ${whsecTok}`,
  "plain-ok-line"
].join("\n");

const textOut = mod.redactText(sample, ["run-tok-xyz"]);
for (const secret of [
  "run-tok-xyz",
  "secret-bearer-123",
  "query-tok-777",
  "env-memos-888",
  "env-ui-889",
  "js-memos-901",
  "js-access-902",
  "js-pw-903",
  skTok,
  whsecTok
]) {
  assert.ok(!textOut.includes(secret), `redactText leaked ${secret}`);
}
assert.ok(textOut.includes("Authorization: Bearer [REDACTED]"));
assert.ok(textOut.includes("?token=[REDACTED]&foo=bar"));
assert.ok(textOut.includes("plain-ok-line"));

const urlOut = mod.redactUrl(
  "http://127.0.0.1:4190/pane?token=ui-tok-555&foo=bar&ref=run-tok-xyz",
  ["run-tok-xyz"]
);
assert.ok(!urlOut.includes("ui-tok-555"), "redactUrl leaked query token");
assert.ok(!urlOut.includes("run-tok-xyz"), "redactUrl leaked explicit secret");
assert.ok(urlOut.includes("foo=bar"), "redactUrl dropped non-secret query param");
assert.ok(decodeURIComponent(urlOut).includes("token=[REDACTED]"));

const objOut = mod.redactObj(
  {
    memosToken: "obj-memos-111",
    password: "obj-pw-222",
    nested: {
      header: "Authorization: Bearer obj-bearer-333",
      url: "http://127.0.0.1:4190/?token=obj-query-444&keep=yes",
      list: ["plain", "run-tok-xyz", skTok, whsecTok]
    },
    safe: "Cloud Sync"
  },
  ["run-tok-xyz"]
);
assert.equal(objOut.safe, "Cloud Sync");
assert.equal(objOut.memosToken, "[REDACTED]");
assert.equal(objOut.password, "[REDACTED]");
const serialized = JSON.stringify(objOut);
for (const secret of [
  "obj-memos-111",
  "obj-pw-222",
  "obj-bearer-333",
  "obj-query-444",
  "run-tok-xyz",
  skTok,
  whsecTok
]) {
  assert.ok(!serialized.includes(secret), `redactObj leaked ${secret}`);
}
assert.ok(serialized.includes("keep=yes"));
"""
        res = self._run_node_esm(script)
        self.assertEqual(res.returncode, 0, f"node failed:\nstdout={res.stdout}\nstderr={res.stderr}")

    def test_node_capture_sanitized_cdp_failure_masks_passwords_and_writes_artifacts(self) -> None:
        work_dir = _make_temp_dir("cdp")
        self.addCleanup(lambda: shutil.rmtree(work_dir, ignore_errors=True))
        out_dir = work_dir / "suite-artifacts"
        fake_png_b64 = _make_1x1_png_b64()

        script = r"""
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";

const mod = await import(pathToFileURL(process.env.MODULE_PATH).href);
assert.equal(typeof mod.captureSanitizedCdpFailure, "function");

const calls = [];
const domPayload = {
  url: "http://127.0.0.1:4190/settings?token=run-tok-xyz&tab=sync",
  title: "Settings run-tok-xyz",
  html: '<html><body><form><input type="password" value="top-secret-pw"><p>Visible status</p></form></body></html>',
  text: "Visible status"
};

const pageCdp = {
  async send(method, params = {}) {
    const expr = typeof params?.expression === "string" ? params.expression : "";
    calls.push({ method, expression: expr });
    if (method === "Page.captureScreenshot") {
      return { data: process.env.FAKE_PNG_B64 };
    }
    if (method === "DOM.getDocument") {
      return { root: { nodeId: 1 } };
    }
    if (method === "DOM.getOuterHTML") {
      return { outerHTML: domPayload.html };
    }
    if (method === "Runtime.evaluate") {
      const isCleanup = /\bremove\s*\(|removeChild/i.test(expr) && !/visibleStatuses|bodyTextPreview|outerHTML/i.test(expr);
      const isInject =
        /password/i.test(expr) &&
        /createElement|appendChild|style|overlay|mask|fixed|background/i.test(expr) &&
        !/visibleStatuses|bodyTextPreview|outerHTML/i.test(expr);
      if (isInject) {
        return { result: { value: { ok: true, targets: 1, covered: 1 } } };
      }
      if (isCleanup) {
        return { result: { value: 1 } };
      }
      if (!/outerHTML/i.test(expr) && /location\.href/i.test(expr) && !/\{/.test(expr)) {
        return { result: { value: domPayload.url } };
      }
      if (!/outerHTML/i.test(expr) && /document\.title/i.test(expr) && !/\{/.test(expr)) {
        return { result: { value: domPayload.title } };
      }
      if (/outerHTML/i.test(expr) && !/location\.href/i.test(expr) && !/\{/.test(expr)) {
        return { result: { value: domPayload.html } };
      }
      if (/outerHTML|location\.href|document\.title|innerText|bodyText/i.test(expr)) {
        return { result: { value: domPayload } };
      }
      return { result: { value: true } };
    }
    return {};
  },
  async evalValue(expression) {
    const res = await this.send("Runtime.evaluate", {
      expression,
      returnByValue: true,
      awaitPromise: true
    });
    return res?.result?.value;
  }
};

await mod.captureSanitizedCdpFailure({
  pageCdp,
  outDir: process.env.OUT_DIR,
  suite: "chrome-extension",
  error: new Error("Clip failed with run-tok-xyz and Authorization: Bearer secret-bearer-123"),
  extraSecrets: ["run-tok-xyz"],
  steps: [
    {
      name: "submit_settings",
      status: "fail",
      detail: "url=http://127.0.0.1:4190/settings?token=run-tok-xyz&foo=bar"
    }
  ],
  consoleLogs: ["Authorization: Bearer secret-bearer-123"],
  networkFailures: [{ url: "http://127.0.0.1:4190/api?token=run-tok-xyz", status: 500 }]
});

const shotIdx = calls.findIndex((c) => c.method === "Page.captureScreenshot");
assert.ok(shotIdx > 0, `expected overlay injection before Page.captureScreenshot, got calls=${JSON.stringify(calls)}`);
const before = calls.slice(0, shotIdx);
const after = calls.slice(shotIdx + 1);
const hasOverlayInject = before.some(
  (c) =>
    c.method === "Runtime.evaluate" &&
    /password/i.test(c.expression) &&
    /createElement|appendChild|style|overlay|mask|fixed|background/i.test(c.expression)
);
const hasOverlayCleanup = after.some(
  (c) => c.method === "Runtime.evaluate" && /\bremove\s*\(|removeChild/i.test(c.expression)
);
assert.ok(hasOverlayInject, "expected password overlay injection before Page.captureScreenshot");
assert.ok(hasOverlayCleanup, "expected password overlay cleanup after Page.captureScreenshot");
"""
        res = self._run_node_esm(
            script,
            extra_env={"OUT_DIR": str(out_dir), "FAKE_PNG_B64": fake_png_b64},
        )
        self.assertEqual(res.returncode, 0, f"node failed:\nstdout={res.stdout}\nstderr={res.stderr}")

        dom_path = out_dir / "dom_snapshot.json"
        png_path = out_dir / "failure_screen.png"
        trace_path = out_dir / "trace.json"
        self.assertTrue(dom_path.is_file(), f"missing {dom_path}")
        self.assertTrue(png_path.is_file(), f"missing {png_path}")
        self.assertTrue(trace_path.is_file(), f"missing {trace_path}")

        dom_text = dom_path.read_text(encoding="utf-8")
        trace_text = trace_path.read_text(encoding="utf-8")
        self.assertIsInstance(json.loads(dom_text), dict)
        self.assertIsInstance(json.loads(trace_text), dict)
        self.assertIn("Visible status", dom_text)
        self.assertIn("[REDACTED]", dom_text)
        self.assertIn("[REDACTED]", trace_text)
        self.assertTrue(png_path.read_bytes().startswith(b"\x89PNG\r\n\x1a\n"))

        leaks = _scan_dir_for_raw_secrets(out_dir, ("top-secret-pw", "run-tok-xyz", "secret-bearer-123"))
        self.assertEqual(leaks, [])

    def test_node_capture_sanitized_cdp_failure_skips_screenshot_when_overlay_unverified(self) -> None:
        work_dir = _make_temp_dir("cdp-failclosed")
        self.addCleanup(lambda: shutil.rmtree(work_dir, ignore_errors=True))
        out_dir = work_dir / "suite-artifacts"
        fake_png_b64 = _make_1x1_png_b64()

        script = r"""
import assert from "node:assert/strict";
import { pathToFileURL } from "node:url";

const mod = await import(pathToFileURL(process.env.MODULE_PATH).href);
const calls = [];
const pageCdp = {
  async send(method, params = {}) {
    const expr = typeof params?.expression === "string" ? params.expression : "";
    calls.push({ method, expression: expr });
    if (method === "Page.captureScreenshot") {
      return { data: process.env.FAKE_PNG_B64 };
    }
    if (method === "Runtime.evaluate") {
      const isInject =
        /password/i.test(expr) &&
        /createElement|appendChild|style|overlay|mask|fixed|background/i.test(expr) &&
        !/visibleStatuses|bodyTextPreview|outerHTML/i.test(expr);
      if (isInject) {
        return { result: { value: undefined } };
      }
      return {
        result: {
          value: {
            url: "http://127.0.0.1:4190/settings",
            title: "Settings",
            inputs: [],
            visibleStatuses: [],
            bodyTextPreview: "Ready"
          }
        }
      };
    }
    return {};
  }
};

const result = await mod.captureSanitizedCdpFailure({
  pageCdp,
  outDir: process.env.OUT_DIR,
  suite: "chrome-extension",
  error: new Error("Overlay failed to verify"),
  extraSecrets: []
});

assert.equal(result.ok, true);
assert.ok(!calls.some((c) => c.method === "Page.captureScreenshot"), "must not capture screenshot when overlay returns undefined");
"""
        res = self._run_node_esm(
            script,
            extra_env={"OUT_DIR": str(out_dir), "FAKE_PNG_B64": fake_png_b64},
        )
        self.assertEqual(res.returncode, 0, f"node failed:\nstdout={res.stdout}\nstderr={res.stderr}")
        self.assertFalse((out_dir / "failure_screen.png").exists())
        self.assertTrue((out_dir / "trace.json").is_file())
        trace_data = json.loads((out_dir / "trace.json").read_text(encoding="utf-8"))
        self.assertNotIn("failure_screen.png", trace_data.get("artifacts") or [])
        self.assertTrue(
            any("skipped" in str(note).lower() for note in (trace_data.get("captureNotes") or [])),
            f"expected skipped note in {trace_data}",
        )

    def test_node_artifact_dir_rejects_system_temp_and_symlinks_and_accepts_safe_dirs(self) -> None:
        work_dir = _make_temp_dir("node-guard")
        self.addCleanup(lambda: shutil.rmtree(work_dir, ignore_errors=True))

        outside_dir = work_dir / "outside-target"
        outside_dir.mkdir(parents=True, exist_ok=True)
        outside_sentinel = outside_dir / "keep.txt"
        outside_sentinel.write_text("untouched", encoding="utf-8")

        symlink_dir = work_dir / "linked-artifact-dir"
        os.symlink(outside_dir, symlink_dir)

        symlink_parent = work_dir / "linked-parent"
        os.symlink(outside_dir, symlink_parent)
        nested_under_symlink = symlink_parent / "nested" / "suite-artifacts"

        dangling_link = work_dir / "dangling-link"
        os.symlink(work_dir / "nonexistent-target", dangling_link)

        safe_dir = work_dir / "safe-nested" / "suite-artifacts"
        tmp_dir = Path("/") / "tmp" / f"cr-node-guard-forbidden-{os.getpid()}"
        private_tmp_dir = Path("/") / "private" / "tmp" / f"cr-node-guard-forbidden-{os.getpid()}"

        script = r"""
import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

const mod = await import(pathToFileURL(process.env.MODULE_PATH).href);
assert.equal(typeof mod.resolveArtifactDir, "function");
assert.equal(typeof mod.captureSanitizedCdpFailure, "function");

const tmpDir = process.env.TMP_DIR;
const privateTmpDir = process.env.PRIVATE_TMP_DIR;
const symlinkDir = process.env.SYMLINK_DIR;
const nestedUnderSymlink = process.env.NESTED_UNDER_SYMLINK;
const danglingLink = process.env.DANGLING_LINK;
const safeDir = process.env.SAFE_DIR;

let cdpCalls = 0;
const fakeCdp = {
  async send() {
    cdpCalls += 1;
    return {};
  }
};

// (a) System temp paths (/tmp/... and /private/tmp/...) must be rejected by resolveArtifactDir and captureSanitizedCdpFailure.
for (const badPath of [
  path.join(path.sep, "tmp"),
  tmpDir,
  path.join(path.sep, "private", "tmp"),
  privateTmpDir
]) {
  assert.throws(
    () => mod.resolveArtifactDir(["--artifact-dir", badPath], {}),
    /temp/i,
    `resolveArtifactDir(--artifact-dir) must reject ${badPath}`
  );
  assert.throws(
    () => mod.resolveArtifactDir([`--artifact-dir=${badPath}`], {}),
    /temp/i,
    `resolveArtifactDir(--artifact-dir=) must reject ${badPath}`
  );
  assert.throws(
    () => mod.resolveArtifactDir([], { CODING_REWIND_E2E_ARTIFACT_DIR: badPath }),
    /temp/i,
    `resolveArtifactDir(env) must reject ${badPath}`
  );

  const res = await mod.captureSanitizedCdpFailure({
    pageCdp: fakeCdp,
    outDir: badPath,
    suite: "guard-test",
    error: new Error("boom")
  });
  assert.equal(res.ok, false, `captureSanitizedCdpFailure must reject ${badPath}`);
  assert.equal(res.artifacts.length, 0);
  assert.ok(
    res.captureNotes.some((n) => /temp/i.test(String(n))),
    `expected system temp refusal note for ${badPath}, got ${JSON.stringify(res)}`
  );
}

// (b) Symlinked target dirs, symlinked existing parent prefixes, and dangling symlinks must be rejected.
for (const badLink of [symlinkDir, nestedUnderSymlink, danglingLink]) {
  assert.throws(
    () => mod.resolveArtifactDir(["--artifact-dir", badLink], {}),
    /symlink/i,
    `resolveArtifactDir must reject symlink path ${badLink}`
  );
  assert.throws(
    () => mod.resolveArtifactDir([], { CODING_REWIND_E2E_ARTIFACT_DIR: badLink }),
    /symlink/i,
    `resolveArtifactDir(env) must reject symlink path ${badLink}`
  );

  const res = await mod.captureSanitizedCdpFailure({
    pageCdp: fakeCdp,
    outDir: badLink,
    suite: "guard-test",
    error: new Error("boom")
  });
  assert.equal(res.ok, false, `captureSanitizedCdpFailure must reject symlink path ${badLink}`);
  assert.equal(res.artifacts.length, 0);
  assert.ok(
    res.captureNotes.some((n) => /symlink/i.test(String(n))),
    `expected symlink refusal note for ${badLink}, got ${JSON.stringify(res)}`
  );
}
assert.equal(cdpCalls, 0, "rejected artifact dirs must not touch CDP before failing");

// (c) Normal non-temp, non-symlink paths still resolve and capture artifacts normally.
assert.equal(mod.resolveArtifactDir([], {}), null);
const resolvedSafe = mod.resolveArtifactDir(["--artifact-dir", safeDir], {});
assert.equal(resolvedSafe, path.resolve(safeDir));
assert.equal(
  mod.resolveArtifactDir([], { CODING_REWIND_E2E_ARTIFACT_DIR: safeDir }),
  path.resolve(safeDir)
);

const okRes = await mod.captureSanitizedCdpFailure({
  pageCdp: null,
  outDir: resolvedSafe,
  suite: "guard-test",
  error: new Error("safe capture works")
});
assert.equal(okRes.ok, true, `expected safe capture to succeed, got ${JSON.stringify(okRes)}`);
assert.ok(okRes.artifacts.includes("trace.json"));
assert.ok(fs.existsSync(path.join(resolvedSafe, "trace.json")));
"""
        res = self._run_node_esm(
            script,
            extra_env={
                "TMP_DIR": str(tmp_dir),
                "PRIVATE_TMP_DIR": str(private_tmp_dir),
                "SYMLINK_DIR": str(symlink_dir),
                "NESTED_UNDER_SYMLINK": str(nested_under_symlink),
                "DANGLING_LINK": str(dangling_link),
                "SAFE_DIR": str(safe_dir),
            },
        )
        self.assertEqual(res.returncode, 0, f"node failed:\nstdout={res.stdout}\nstderr={res.stderr}")
        self.assertFalse(tmp_dir.exists(), f"forbidden temp dir should not be created: {tmp_dir}")
        self.assertFalse(private_tmp_dir.exists(), f"forbidden private temp dir should not be created: {private_tmp_dir}")
        self.assertFalse((outside_dir / "trace.json").exists(), "symlink target must not receive trace.json")
        self.assertFalse((outside_dir / "nested").exists(), "symlink parent target must not be written")
        self.assertEqual(outside_sentinel.read_text(encoding="utf-8"), "untouched")
        self.assertTrue((safe_dir / "trace.json").is_file())


class TestRunLiveE2E(unittest.TestCase):
    def test_cli_doctor_json_mode(self) -> None:
        res = subprocess.run(
            [
                sys.executable,
                "-B",
                str(E2E_DIR / "run_live_e2e.py"),
                "--doctor",
                "--json",
                "--no-chrome-probe",
                "--suite",
                "chrome-extension",
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertIn(
            res.returncode,
            (0, 1),
            f"unexpected exit code {res.returncode}\nstdout={res.stdout}\nstderr={res.stderr}",
        )
        data = json.loads(res.stdout)
        self.assertIs(data.get("doctor"), True)
        self.assertIsInstance(data.get("ok"), bool)
        self.assertEqual(res.returncode, 0 if data["ok"] else 1)

        checks = data.get("checks")
        self.assertIsInstance(checks, list)
        self.assertGreater(len(checks), 0)
        by_name: dict[str, dict] = {}
        for chk in checks:
            self.assertIsInstance(chk, dict)
            self.assertIn(chk.get("status"), {"pass", "warn", "fail"})
            self.assertIsInstance(chk.get("required"), bool)
            self.assertIsInstance(chk.get("detail"), str)
            by_name[str(chk.get("name") or "")] = chk

        for expected_name in ("node", "python3", "chrome_binary", "qa_isolation_clean"):
            self.assertIn(expected_name, by_name)
        if "cua_driver_accessibility" in by_name:
            self.assertFalse(by_name["cua_driver_accessibility"]["required"])

    def test_exit_zero_requires_a_json_report_with_checks(self) -> None:
        run_live_e2e = _load_run_live_e2e()
        work_dir = _make_temp_dir("invalid-report")
        self.addCleanup(lambda: shutil.rmtree(work_dir, ignore_errors=True))
        script = work_dir / "suite.py"
        spec = run_live_e2e.SuiteSpec("invalid-report", script, "python", False)
        for stdout, diagnostic in (
            ("", "JSON report"),
            ("garbage", "JSON report"),
            ('{"ok": true, "checks": []}', "empty checks"),
            ('{"ok": true, "checks": "pass"}', "checks list"),
        ):
            with self.subTest(stdout=stdout):
                script.write_text(f"print({stdout!r}, end='')\n", encoding="utf-8")
                result, _ = run_live_e2e.run_suite(spec, app_bundle=None)
                self.assertEqual(result["returncode"], 0)
                self.assertFalse(result["ok"])
                self.assertIn(diagnostic, result["error"])

    def test_passing_suite_creates_zero_failure_bundles(self) -> None:
        run_live_e2e = _load_run_live_e2e()
        work_dir = _make_temp_dir("pass-suite")
        self.addCleanup(lambda: shutil.rmtree(work_dir, ignore_errors=True))

        failure_root = work_dir / "failures"
        failure_root.mkdir(parents=True, exist_ok=True)
        dummy_pass = work_dir / "dummy_pass.py"
        dummy_pass.write_text(
            "\n".join(
                [
                    "import json",
                    'print(json.dumps({"ok": True, "checks": ["dummy_ok"]}))',
                ]
            )
            + "\n",
            encoding="utf-8",
        )

        spec = run_live_e2e.SuiteSpec("dummy-pass", dummy_pass, "python", False)
        report = run_live_e2e.execute_suites(
            [spec],
            app_bundle=None,
            failure_root=failure_root,
            json_mode=True,
        )

        self.assertTrue(report["ok"])
        self.assertIsNone(report.get("failure_bundle"))
        self.assertEqual(list(failure_root.iterdir()), [])

    def test_failing_suite_writes_redacted_failure_bundle(self) -> None:
        run_live_e2e = _load_run_live_e2e()
        work_dir = _make_temp_dir("fail-suite")
        self.addCleanup(lambda: shutil.rmtree(work_dir, ignore_errors=True))

        failure_root = work_dir / "failures"
        failure_root.mkdir(parents=True, exist_ok=True)
        run_secret = "run-tok-fail-778899"
        bearer_secret = "secret-bearer-fail-9900"
        query_secret = "ui-tok-fail-4455"
        pw_secret = "my-fail-pw-3322"

        dummy_fail = work_dir / "dummy_fail.py"
        dummy_fail.write_text(
            "\n".join(
                [
                    "import json",
                    "import os",
                    "from pathlib import Path",
                    "import sys",
                    "",
                    'artifact_dir = os.environ.get("CODING_REWIND_E2E_ARTIFACT_DIR", "")',
                    "for idx, arg in enumerate(sys.argv[1:]):",
                    '    if arg == "--artifact-dir" and idx + 2 < len(sys.argv):',
                    "        artifact_dir = sys.argv[idx + 2]",
                    '    elif arg.startswith("--artifact-dir="):',
                    '        artifact_dir = arg.split("=", 1)[1]',
                    "if artifact_dir:",
                    "    out_dir = Path(artifact_dir)",
                    "    out_dir.mkdir(parents=True, exist_ok=True)",
                    "    trace_payload = {",
                    '        "suite": "dummy-fail",',
                    '        "ok": False,',
                    '        "steps": [',
                    "            {",
                    '                "name": "failing_step",',
                    '                "status": "fail",',
                    f'                "detail": "leaked {run_secret} Authorization: Bearer {bearer_secret} http://127.0.0.1:4190/?token={query_secret}&tab=1",',
                    "            }",
                    "        ],",
                    f'        "meta": {{"password": "{pw_secret}"}},',
                    "    }",
                    '    (out_dir / "trace.json").write_text(json.dumps(trace_payload), encoding="utf-8")',
                    f'print(json.dumps({{"ok": False, "checks": ["step_one"], "error": "Boom {run_secret} Authorization: Bearer {bearer_secret}"}}))',
                    f'print(\'stderr http://127.0.0.1:4190/?token={query_secret}&x=1 {{"password": "{pw_secret}"}}\', file=sys.stderr)',
                    "sys.exit(1)",
                ]
            )
            + "\n",
            encoding="utf-8",
        )

        spec = run_live_e2e.SuiteSpec("dummy-fail", dummy_fail, "python", False)
        report = run_live_e2e.execute_suites(
            [spec],
            app_bundle=None,
            failure_root=failure_root,
            json_mode=True,
            extra_secrets=(run_secret,),
        )

        self.assertFalse(report["ok"])
        bundle_raw = report.get("failure_bundle")
        self.assertTrue(bundle_raw, f"expected failure_bundle path in report: {report}")
        bundle_dir = Path(bundle_raw)
        self.assertTrue(bundle_dir.is_dir(), f"missing failure bundle dir: {bundle_dir}")
        self.assertTrue(bundle_dir.resolve().is_relative_to(failure_root.resolve()))

        summary_path = bundle_dir / "summary.json"
        html_path = bundle_dir / "report.html"
        trace_path = bundle_dir / "dummy-fail" / "trace.json"
        self.assertTrue(summary_path.is_file(), f"missing {summary_path}")
        self.assertTrue(html_path.is_file(), f"missing {html_path}")
        self.assertTrue(trace_path.is_file(), f"missing {trace_path}")

        summary_text = summary_path.read_text(encoding="utf-8")
        html_text = html_path.read_text(encoding="utf-8")
        trace_text = trace_path.read_text(encoding="utf-8")
        self.assertIsInstance(json.loads(summary_text), dict)
        self.assertIsInstance(json.loads(trace_text), dict)
        self.assertIn("failing_step", trace_text)
        self.assertIn("[REDACTED]", summary_text)
        self.assertIn("[REDACTED]", html_text)
        self.assertIn("[REDACTED]", trace_text)

        leaks = _scan_dir_for_raw_secrets(
            bundle_dir,
            (run_secret, bearer_secret, query_secret, pw_secret),
        )
        self.assertEqual(leaks, [])

    def test_execute_suites_kills_process_group_on_timeout(self) -> None:
        run_live_e2e = _load_run_live_e2e()
        work_dir = _make_temp_dir("timeout-pg")
        self.addCleanup(lambda: shutil.rmtree(work_dir, ignore_errors=True))

        failure_root = work_dir / "failures"
        failure_root.mkdir(parents=True, exist_ok=True)
        pid_file = work_dir / "grandchild.pid"
        hanging_suite = work_dir / "hanging_suite.py"
        hanging_suite.write_text(
            "\n".join(
                [
                    "from pathlib import Path",
                    "import subprocess",
                    "import sys",
                    "import time",
                    "",
                    "child = subprocess.Popen([sys.executable, '-c', 'import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(60)'])",
                    f"Path({str(pid_file)!r}).write_text(str(child.pid), encoding='utf-8')",
                    "print('started grandchild', flush=True)",
                    "time.sleep(60)",
                ]
            )
            + "\n",
            encoding="utf-8",
        )

        def cleanup_grandchild() -> None:
            if pid_file.is_file():
                raw = pid_file.read_text(encoding="utf-8").strip()
                if raw.isdigit():
                    try:
                        os.kill(int(raw), 9)
                    except ProcessLookupError:
                        pass

        self.addCleanup(cleanup_grandchild)

        spec = run_live_e2e.SuiteSpec("hanging-suite", hanging_suite, "python", False)
        report = run_live_e2e.execute_suites(
            [spec],
            app_bundle=None,
            failure_root=failure_root,
            json_mode=True,
            timeout_s=0.6,
        )

        self.assertFalse(report["ok"])
        self.assertEqual(len(report["suites"]), 1, msg=repr(report))
        self.assertEqual(report["suites"][0]["returncode"], 124)
        self.assertTrue(pid_file.is_file(), "expected hanging suite to spawn grandchild before timeout")
        grandchild_pid = int(pid_file.read_text(encoding="utf-8").strip())
        deadline = time.monotonic() + 2.0
        while True:
            try:
                os.kill(grandchild_pid, 0)
            except ProcessLookupError:
                break
            except PermissionError:
                if time.monotonic() >= deadline:
                    raise
            else:
                if time.monotonic() >= deadline:
                    self.fail(f"grandchild {grandchild_pid} still alive after process-group kill")
            time.sleep(0.02)

    def test_terminate_process_group_tolerates_macos_killpg_eperm(self) -> None:
        run_live_e2e = _load_run_live_e2e()

        with self.subTest("post_sigkill_probe_eperm"):
            proc = mock.Mock(spec=subprocess.Popen)
            proc.pid = 42424
            proc.poll.return_value = -signal.SIGTERM

            def killpg_side_effect(pgid: int, sig: int) -> None:
                if sig == 0:
                    raise PermissionError(1, "Operation not permitted")

            with mock.patch.object(run_live_e2e.os, "killpg", side_effect=killpg_side_effect) as killpg_mock:
                run_live_e2e._terminate_process_group(proc, grace_s=0.0)

            self.assertEqual(
                killpg_mock.call_args_list,
                [
                    mock.call(42424, signal.SIGTERM),
                    mock.call(42424, signal.SIGKILL),
                    mock.call(42424, 0),
                ],
            )
            proc.wait.assert_called_once_with(timeout=2.0)

        with self.subTest("sigterm_grace_and_sigkill_eperm_fallbacks"):
            proc = mock.Mock(spec=subprocess.Popen)
            proc.pid = 52525
            proc.poll.side_effect = [None, -signal.SIGTERM, None]

            def killpg_eperm(_pgid: int, _sig: int) -> None:
                raise PermissionError(1, "Operation not permitted")

            with mock.patch.object(run_live_e2e.os, "killpg", side_effect=killpg_eperm) as killpg_mock:
                run_live_e2e._terminate_process_group(proc, grace_s=0.5)

            self.assertEqual(
                killpg_mock.call_args_list,
                [
                    mock.call(52525, signal.SIGTERM),
                    mock.call(52525, 0),
                    mock.call(52525, signal.SIGKILL),
                    mock.call(52525, 0),
                ],
            )
            proc.terminate.assert_called_once_with()
            proc.kill.assert_called_once_with()
            proc.wait.assert_called_once_with(timeout=2.0)

    def test_execute_suites_handles_unwritable_failure_root_gracefully(self) -> None:
        run_live_e2e = _load_run_live_e2e()
        work_dir = _make_temp_dir("unwritable-root")
        failure_root = work_dir / "readonly-failures"
        failure_root.mkdir(parents=True, exist_ok=True)

        def restore_and_cleanup() -> None:
            if failure_root.exists():
                try:
                    os.chmod(failure_root, stat.S_IRWXU | stat.S_IRGRP | stat.S_IXGRP | stat.S_IROTH | stat.S_IXOTH)
                except OSError:
                    pass
            shutil.rmtree(work_dir, ignore_errors=True)

        self.addCleanup(restore_and_cleanup)

        failing_suite = work_dir / "fail_unwritable.py"
        failing_suite.write_text(
            'import json, sys\nprint(json.dumps({"ok": False, "error": "boom"}))\nsys.exit(1)\n',
            encoding="utf-8",
        )
        spec = run_live_e2e.SuiteSpec("fail-unwritable", failing_suite, "python", False)

        if hasattr(os, "geteuid") and os.geteuid() == 0:
            blocked_target = work_dir / "not-a-dir"
            blocked_target.write_text("file", encoding="utf-8")
            report = run_live_e2e.execute_suites(
                [spec],
                app_bundle=None,
                failure_root=blocked_target,
                json_mode=True,
            )
        else:
            os.chmod(failure_root, 0o555)
            try:
                report = run_live_e2e.execute_suites(
                    [spec],
                    app_bundle=None,
                    failure_root=failure_root,
                    json_mode=True,
                )
            finally:
                os.chmod(failure_root, 0o755)

        self.assertFalse(report["ok"])
        self.assertIsNone(report.get("failure_bundle"))
        self.assertTrue(report.get("failure_bundle_error"))

    def test_rejects_system_temp_failure_dir_upfront(self) -> None:
        run_live_e2e = _load_run_live_e2e()
        work_dir = _make_temp_dir("sys-temp-guard")
        self.addCleanup(lambda: shutil.rmtree(work_dir, ignore_errors=True))

        marker = work_dir / "should-not-run.txt"
        probe_suite = work_dir / "probe_suite.py"
        probe_suite.write_text(
            f"from pathlib import Path\nPath({str(marker)!r}).write_text('ran', encoding='utf-8')\n",
            encoding="utf-8",
        )
        spec = run_live_e2e.SuiteSpec("probe-suite", probe_suite, "python", False)
        forbidden_dir = Path("/") / "tmp" / "cr-forbidden-failure-dir"

        with self.assertRaises(ValueError):
            run_live_e2e.execute_suites([spec], app_bundle=None, failure_root=forbidden_dir, json_mode=True)
        self.assertFalse(marker.exists())

        stderr_buf = io.StringIO()
        with contextlib.redirect_stderr(stderr_buf):
            rc = run_live_e2e.main(["--suite", "chrome-extension", "--failure-dir", str(forbidden_dir)])
        self.assertEqual(rc, 2)
        self.assertIn("FAIL:", stderr_buf.getvalue())


if __name__ == "__main__":
    unittest.main()
