#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
from __future__ import annotations

import base64
import importlib
import json
import os
from pathlib import Path
import secrets
import shutil
import struct
import subprocess
import sys
import unittest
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
      const isCleanup = /\bremove\s*\(|removeChild/i.test(expr) && !/outerHTML/i.test(expr);
      const isInject =
        /password/i.test(expr) &&
        /createElement|appendChild|style|overlay|mask|fixed|background/i.test(expr) &&
        !/outerHTML/i.test(expr);
      if (isCleanup || isInject) {
        return { result: { value: true } };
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


if __name__ == "__main__":
    unittest.main()
