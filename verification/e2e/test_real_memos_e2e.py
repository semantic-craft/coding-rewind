#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
from __future__ import annotations

from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import shutil
import subprocess
import sys
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(REPO_ROOT / "verification" / "e2e"))
sys.path.insert(0, str(REPO_ROOT / "deploy" / "vps" / "enricher"))

import enricher
from sqlite_memos_server import SQLiteMemosServer


def _http_request(
    method: str,
    url: str,
    token: str | None = None,
    payload: dict | None = None,
    timeout: float = 20.0,
    extra_headers: dict[str, str] | None = None,
) -> tuple[int, dict | str]:
    data = None if payload is None else json.dumps(payload, ensure_ascii=False).encode("utf-8")
    headers = {"Accept": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    if data is not None:
        headers["Content-Type"] = "application/json"
    if extra_headers:
        headers.update(extra_headers)
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            try:
                return resp.status, json.loads(raw) if raw else {}
            except json.JSONDecodeError:
                return resp.status, raw
    except urllib.error.HTTPError as exc:
        try:
            raw = exc.read().decode("utf-8", errors="replace")
            code = exc.code
        finally:
            exc.close()
        try:
            return code, json.loads(raw) if raw else {}
        except json.JSONDecodeError:
            return code, raw


def _extract_memo_id(memo_payload: dict) -> str:
    name = str(memo_payload.get("name", ""))
    if "/" not in name:
        raise AssertionError(f"Unexpected memo resource name: {name!r}")
    return name.split("/", 1)[1]


def _resolve_e2e_cli_bin() -> Path | None:
    if "CODING_REWIND_E2E_CLI_BIN" in os.environ:
        raw = os.environ["CODING_REWIND_E2E_CLI_BIN"].strip()
        if not raw:
            return None
        candidate = Path(raw)
        return candidate if (candidate.is_file() and os.access(candidate, os.X_OK)) else None
    default_bin = REPO_ROOT / ".build" / "debug" / "coding-rewind"
    return default_bin if (default_bin.is_file() and os.access(default_bin, os.X_OK)) else None


def _write_private_json(path: Path, payload: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp_path = path.parent / f".{path.name}.{secrets.token_hex(4)}.tmp"
    fd = os.open(tmp_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            json.dump(payload, fh, indent=2)
            fh.write("\n")
        os.chmod(tmp_path, 0o600)
        os.replace(tmp_path, path)
    except Exception:
        try:
            tmp_path.unlink()
        except OSError:
            pass
        raise


class _FakeOpenAIServer:
    def __init__(self, expected_key: str, response_obj: dict) -> None:
        self.expected_key = expected_key
        self.response_obj = response_obj
        self.calls: list[dict] = []
        self._lock = threading.Lock()
        self._httpd: ThreadingHTTPServer | None = None
        self._thread: threading.Thread | None = None

    @property
    def url(self) -> str:
        assert self._httpd is not None
        return f"http://127.0.0.1:{self._httpd.server_address[1]}/v1"

    def start(self) -> _FakeOpenAIServer:
        parent = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self) -> None:
                parsed = urllib.parse.urlparse(self.path)
                if parsed.path != "/v1/chat/completions":
                    self._reply(404, {"error": "not found"})
                    return
                if self.headers.get("Authorization") != f"Bearer {parent.expected_key}":
                    self._reply(401, {"error": "unauthorized"})
                    return
                length = int(self.headers.get("Content-Length", "0") or 0)
                raw = self.rfile.read(length).decode("utf-8") if length > 0 else "{}"
                body = json.loads(raw)
                with parent._lock:
                    parent.calls.append(body)
                    content_str = json.dumps(parent.response_obj, ensure_ascii=False)
                self._reply(200, {"choices": [{"message": {"content": content_str}}]})

            def _reply(self, code: int, body: dict) -> None:
                raw = json.dumps(body, ensure_ascii=False).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def log_message(self, fmt: str, *args) -> None:
                return

        self._httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._thread = threading.Thread(
            target=self._httpd.serve_forever,
            kwargs={"poll_interval": 0.02},
            daemon=True,
        )
        self._thread.start()
        return self

    def stop(self) -> None:
        if self._httpd is not None:
            self._httpd.shutdown()
            self._httpd.server_close()
            self._httpd = None
        if self._thread is not None:
            self._thread.join(timeout=5.0)
            self._thread = None


class RealMemosE2ETest(unittest.TestCase):
    base_url: str
    token: str
    is_local_sqlite: bool
    _local_server: SQLiteMemosServer | None = None
    _local_dir: Path | None = None

    @classmethod
    def setUpClass(cls) -> None:
        env_url = os.environ.get("MEMOS_E2E_URL", "").strip().rstrip("/")
        env_token = os.environ.get("MEMOS_E2E_TOKEN", "").strip()
        if env_url:
            if not env_token:
                raise RuntimeError("MEMOS_E2E_TOKEN is required when MEMOS_E2E_URL is set")
            cls.base_url = env_url
            cls.token = env_token
            cls.is_local_sqlite = False
            cls._local_server = None
            cls._local_dir = None
        else:
            run_id = f"{os.getpid()}-{secrets.token_hex(4)}"
            cls._local_dir = REPO_ROOT / ".build" / f"e2e-sqlite-{run_id}"
            cls._local_dir.mkdir(parents=True, exist_ok=True)
            db_path = cls._local_dir / "memos.sqlite3"
            cls.token = f"memos-e2e-local-{secrets.token_hex(8)}"
            cls._local_server = SQLiteMemosServer(db_path=db_path, token=cls.token).start()
            cls.base_url = cls._local_server.url
            cls.is_local_sqlite = True

    @classmethod
    def tearDownClass(cls) -> None:
        if cls._local_server is not None:
            cls._local_server.stop()
            cls._local_server = None
        if cls._local_dir is not None and cls._local_dir.exists():
            shutil.rmtree(cls._local_dir, ignore_errors=True)
            cls._local_dir = None

    def _delete_memo_best_effort(self, memo_id: str) -> None:
        encoded = urllib.parse.quote(memo_id, safe="")
        _http_request("DELETE", f"{self.base_url}/api/memos/{encoded}", token=self.token)

    def _list_all_memos(self, page_size: int = 50, state: str | None = None) -> list[dict]:
        all_memos: list[dict] = []
        page_token = ""
        seen_tokens: set[str] = set()
        while True:
            params = {"pageSize": str(page_size)}
            if state is not None:
                params["state"] = state
            if page_token:
                params["pageToken"] = page_token
            status, body = _http_request(
                "GET",
                f"{self.base_url}/api/memos?{urllib.parse.urlencode(params)}",
                token=self.token,
            )
            self.assertEqual(status, 200, f"GET /api/memos failed: {status} {body}")
            self.assertIsInstance(body, dict)
            all_memos.extend(body.get("memos") or [])
            next_token = str(body.get("nextPageToken") or "")
            if not next_token:
                break
            self.assertNotIn(next_token, seen_tokens)
            seen_tokens.add(next_token)
            page_token = next_token
        return all_memos

    def test_a_legacy_v1_memos_route_rejected(self) -> None:
        status, body = _http_request("GET", f"{self.base_url}/api/v1/memos", token=self.token)
        print(
            f"[e2e] legacy GET /api/v1/memos status={status} mode={'local-sqlite' if self.is_local_sqlite else 'external-memos'}",
            flush=True,
        )
        self.assertNotEqual(status, 200)
        self.assertIn(status, (404, 410), f"expected 404 or 410 for /api/v1/memos, got {status}: {body}")
        if self.is_local_sqlite:
            self.assertEqual(status, 410)
            health_status, health_body = _http_request("GET", f"{self.base_url}/healthz")
            self.assertEqual(health_status, 200)
            self.assertEqual(health_body, {"ok": True})
            unauth_get_status, _ = _http_request("GET", f"{self.base_url}/api/memos?pageSize=1")
            self.assertEqual(unauth_get_status, 401)
        unauth_post_status, _ = _http_request(
            "POST",
            f"{self.base_url}/api/memos",
            payload={"content": "unauth probe", "visibility": "PRIVATE"},
        )
        self.assertEqual(unauth_post_status, 401)

    def test_b_web_clipper_payload_upload_and_idempotent_409_retry(self) -> None:
        clip_id = f"rw-clip-{secrets.token_hex(6)}"
        verbatim_body = (
            "Keep literal #rewind/pending untouched inside verbatim body.\n\n"
            "```python\n"
            "def compute(x):\n"
            "    y = x + 1\n"
            "\n"
            "    return y * 2\n"
            "```"
        )
        clip = {
            "clipId": clip_id,
            "sourcePlatform": "chatgpt",
            "sessionTitle": "Web Clipper E2E Session",
            "sessionId": "sess-clipper-e2e",
            "sourceUrl": "https://chatgpt.com/c/e2e-verify",
            "prompt": "Verify 409 idempotent clip retry",
            "recentTurns": "User: test retry\nAssistant: idempotent",
            "selectedMarkdown": verbatim_body,
        }
        payload_module = (REPO_ROOT / "extensions" / "web-clipper" / "memos_payload.mjs").resolve()
        node_script = """
import { pathToFileURL } from "node:url";
const mod = await import(pathToFileURL(process.env.PAYLOAD_MODULE).href);
const clip = JSON.parse(process.env.CLIP_JSON);
let outbox = [];
const storage = {
  async getOutbox() { return outbox.slice(); },
  async setOutbox(items) { outbox = items.slice(); }
};
const first = await mod.saveClipWithOutbox({
  clip,
  baseUrl: process.env.MEMOS_URL,
  token: process.env.MEMOS_TOKEN,
  storage,
  locale: "en"
});
const second = await mod.saveClipWithOutbox({
  clip,
  baseUrl: process.env.MEMOS_URL,
  token: process.env.MEMOS_TOKEN,
  storage,
  locale: "en"
});
console.log(JSON.stringify({ first, second, outboxLength: outbox.length }));
"""
        env = dict(os.environ)
        env["PAYLOAD_MODULE"] = str(payload_module)
        env["CLIP_JSON"] = json.dumps(clip)
        env["MEMOS_URL"] = self.base_url
        env["MEMOS_TOKEN"] = self.token
        proc = subprocess.run(
            ["node", "--input-type=module", "-e", node_script],
            capture_output=True,
            text=True,
            env=env,
            timeout=30,
        )
        self.assertEqual(proc.returncode, 0, f"node failed: stdout={proc.stdout} stderr={proc.stderr}")
        result = json.loads(proc.stdout.strip())
        first = result["first"]
        second = result["second"]
        self.assertEqual(first["status"], "saved", first)
        self.assertEqual(second["status"], "saved", second)
        self.assertFalse(first["queued"])
        self.assertFalse(second["queued"])
        self.assertEqual(result["outboxLength"], 0)
        server_id = first["serverId"]
        self.assertTrue(server_id)
        self.assertEqual(second["serverId"], server_id)
        self.addCleanup(self._delete_memo_best_effort, server_id)

        encoded = urllib.parse.quote(server_id, safe="")
        memo_status, memo_body = _http_request("GET", f"{self.base_url}/api/memos/{encoded}", token=self.token)
        self.assertEqual(memo_status, 200, memo_body)
        self.assertIsInstance(memo_body, dict)
        self.assertIn("#rewind/pending #rewind/has-ctx #source/chatgpt", memo_body["content"])
        self.assertTrue(memo_body["content"].endswith(verbatim_body))

        cmt_status, cmt_body = _http_request("GET", f"{self.base_url}/api/memos/{encoded}/comments", token=self.token)
        self.assertEqual(cmt_status, 200, cmt_body)
        self.assertIsInstance(cmt_body, dict)
        ctx = enricher.extract_context_comment(cmt_body)
        self.assertIsNotNone(ctx)
        self.assertIn("<!-- rewind-context-v1 -->", ctx)
        self.assertIn("Verify 409 idempotent clip retry", ctx)

        all_memos = self._list_all_memos(page_size=50)
        matching = [m for m in all_memos if m.get("name") == f"memos/{server_id}"]
        self.assertEqual(len(matching), 1)

    def test_c_multipage_pagination_enricher_wait_window_places_and_verbatim(self) -> None:
        run_tag = secrets.token_hex(4)
        verbatim_body = (
            "Literal #rewind/pending inside page-2 excerpt must never be mutated.\n\n"
            "```swift\n"
            "func keepBlankLine() -> Int {\n"
            "    let a = 40\n"
            "\n"
            "    return a + 2\n"
            "}\n"
            "```"
        )
        target_client_id = f"rw-p2-{run_tag}"
        target_content = (
            "#rewind/pending #rewind/has-ctx #source/chatgpt\n\n"
            "> **Source:** [E2E Pagination Check](https://example.com/e2e) · 2026-11-22T20:00:00Z\n\n"
            f"{verbatim_body}"
        )
        st, target_memo = _http_request(
            "POST",
            f"{self.base_url}/api/memos?memoId={urllib.parse.quote(target_client_id)}",
            token=self.token,
            payload={"content": target_content, "visibility": "PRIVATE"},
        )
        self.assertEqual(st, 200, target_memo)
        self.assertIsInstance(target_memo, dict)
        target_id = _extract_memo_id(target_memo)
        self.addCleanup(self._delete_memo_best_effort, target_id)

        if not self.is_local_sqlite:
            time.sleep(1.05)

        for idx in range(53):
            filler_id = f"rw-fill-{run_tag}-{idx:02d}"
            fst, fbody = _http_request(
                "POST",
                f"{self.base_url}/api/memos?memoId={urllib.parse.quote(filler_id)}",
                token=self.token,
                payload={
                    "content": f"#rewind/ready #source/e2e\n\nFiller memo {idx} for {run_tag}",
                    "visibility": "PRIVATE",
                },
            )
            self.assertEqual(fst, 200, fbody)
            self.addCleanup(self._delete_memo_best_effort, _extract_memo_id(fbody))

        place_client_id = f"rw-place-{run_tag}"
        place_content = (
            "#rewind/place #project/e2e-verify\n\n"
            "> **Title:** E2E Verify Project\n"
            "> **Aliases:** e2e-verify, verify-proj\n"
            "> **Status:** active"
        )
        pst, pbody = _http_request(
            "POST",
            f"{self.base_url}/api/memos?memoId={urllib.parse.quote(place_client_id)}",
            token=self.token,
            payload={"content": place_content, "visibility": "PRIVATE"},
        )
        self.assertEqual(pst, 200, pbody)
        self.addCleanup(self._delete_memo_best_effort, _extract_memo_id(pbody))

        p1_status, p1_body = _http_request("GET", f"{self.base_url}/api/memos?pageSize=50", token=self.token)
        self.assertEqual(p1_status, 200, p1_body)
        self.assertTrue(p1_body.get("nextPageToken"), "expected >1 page for 55 seeded memos")
        p1_names = {m.get("name") for m in p1_body.get("memos") or []}
        self.assertNotIn(f"memos/{target_id}", p1_names)

        ai_key = f"fake-ai-{secrets.token_hex(6)}"
        ai_server = _FakeOpenAIServer(
            expected_key=ai_key,
            response_obj={
                "title": "Page-2 Verbatim Preservation",
                "session_topic": "Real Memos E2E Verification",
                "context_summary": "Enriched across pagination with closed-vocabulary place filtering.",
                "keywords": ["pagination", "verbatim", "places"],
                "places": ["project/e2e-verify", "project/invented-hallucination"],
            },
        ).start()
        self.addCleanup(ai_server.stop)

        created_ts = enricher.parse_iso_utc(target_memo.get("createTime")) or time.time()
        fake_now = [created_ts + 5.0]
        svc = enricher.EnricherService(
            memos_url=self.base_url,
            memos_token=self.token,
            ai_base_url=ai_server.url,
            ai_api_key=ai_key,
            ai_model="deepseek-flash",
            ctx_wait_seconds=15.0,
            clock=lambda: fake_now[0],
            summary_language="en",
        )

        deferred_outcome = svc.process_memo(target_memo)
        self.assertEqual(deferred_outcome, "deferred")
        self.assertEqual(len(ai_server.calls), 0)

        encoded_target = urllib.parse.quote(target_id, safe="")
        ctx_comment_id = f"{target_client_id}-ctx"
        ctx_text = "<!-- rewind-context-v1 -->\nSession Title: Real Memos E2E\nPrompt: Keep verbatim bytes intact"
        cst, cbody = _http_request(
            "POST",
            f"{self.base_url}/api/memos/{encoded_target}/comments?commentId={urllib.parse.quote(ctx_comment_id)}",
            token=self.token,
            payload={"content": ctx_text, "visibility": "PRIVATE"},
        )
        self.assertEqual(cst, 200, cbody)

        enriched_count = svc.reconcile_once()
        self.assertGreaterEqual(enriched_count, 1)
        self.assertEqual(len(ai_server.calls), 1)

        user_prompt = json.loads(ai_server.calls[0]["messages"][1]["content"])
        vocab_places = [entry["place"] for entry in user_prompt.get("place_vocabulary", [])]
        self.assertIn("project/e2e-verify", vocab_places)
        self.assertIn("Keep verbatim bytes intact", user_prompt.get("captured_chat_context", ""))

        gst, updated_memo = _http_request("GET", f"{self.base_url}/api/memos/{encoded_target}", token=self.token)
        self.assertEqual(gst, 200, updated_memo)
        updated_content = updated_memo["content"]
        first_line = updated_content.splitlines()[0]
        self.assertIn("#rewind/ready", first_line)
        self.assertIn("#project/e2e-verify", first_line)
        self.assertNotIn("#rewind/pending", first_line)
        self.assertNotIn("#rewind/has-ctx", first_line)
        self.assertNotIn("project/invented-hallucination", updated_content)
        self.assertTrue(
            updated_content.endswith("\n\n" + verbatim_body),
            f"verbatim body altered:\n{updated_content!r}",
        )

    def test_d_note_comment_isolated_from_context_comment(self) -> None:
        run_tag = secrets.token_hex(4)
        memo_client_id = f"rw-iso-{run_tag}"
        st, memo = _http_request(
            "POST",
            f"{self.base_url}/api/memos?memoId={urllib.parse.quote(memo_client_id)}",
            token=self.token,
            payload={
                "content": "#rewind/ready #source/e2e\n\nBody for note/context isolation test",
                "visibility": "PRIVATE",
            },
        )
        self.assertEqual(st, 200, memo)
        memo_id = _extract_memo_id(memo)
        self.addCleanup(self._delete_memo_best_effort, memo_id)

        encoded = urllib.parse.quote(memo_id, safe="")
        note_id = f"rw-note-{run_tag}"
        nst, nbody = _http_request(
            "POST",
            f"{self.base_url}/api/memos/{encoded}/comments?commentId={urllib.parse.quote(note_id)}",
            token=self.token,
            payload={
                "content": "<!-- rewind-note-v1 -->\nAuthor: tester\n\nFollow-up user note must stay isolated.",
                "visibility": "PRIVATE",
            },
        )
        self.assertEqual(nst, 200, nbody)

        ctx_id = f"rw-ctx-{run_tag}"
        cst, cbody = _http_request(
            "POST",
            f"{self.base_url}/api/memos/{encoded}/comments?commentId={urllib.parse.quote(ctx_id)}",
            token=self.token,
            payload={
                "content": "<!-- rewind-context-v1 -->\nPrompt: Actual conversation context",
                "visibility": "PRIVATE",
            },
        )
        self.assertEqual(cst, 200, cbody)

        lst, comments_payload = _http_request("GET", f"{self.base_url}/api/memos/{encoded}/comments", token=self.token)
        self.assertEqual(lst, 200, comments_payload)
        extracted = enricher.extract_context_comment(comments_payload)
        self.assertIsNotNone(extracted)
        self.assertIn("<!-- rewind-context-v1 -->", extracted)
        self.assertIn("Actual conversation context", extracted)
        self.assertNotIn("<!-- rewind-note-v1 -->", extracted)
        self.assertNotIn("Follow-up user note must stay isolated.", extracted)

    def test_e_sqlite_persistence_across_server_restart(self) -> None:
        run_id = f"restart-{os.getpid()}-{secrets.token_hex(4)}"
        work_dir = REPO_ROOT / ".build" / f"e2e-sqlite-{run_id}"
        work_dir.mkdir(parents=True, exist_ok=True)
        self.addCleanup(shutil.rmtree, work_dir, True)
        db_path = work_dir / "persist.sqlite3"
        token = f"memos-persist-{secrets.token_hex(6)}"

        srv1 = SQLiteMemosServer(db_path=db_path, token=token).start()
        try:
            st, created = _http_request(
                "POST",
                f"{srv1.url}/api/memos?memoId=rw-persist-1",
                token=token,
                payload={"content": "#rewind/ready\n\nPersistent body across restart", "visibility": "PRIVATE"},
            )
            self.assertEqual(st, 200, created)
            cst, cbody = _http_request(
                "POST",
                f"{srv1.url}/api/memos/rw-persist-1/comments?commentId=rw-persist-1-ctx",
                token=token,
                payload={"content": "<!-- rewind-context-v1 -->\nPrompt: Survives restart", "visibility": "PRIVATE"},
            )
            self.assertEqual(cst, 200, cbody)
        finally:
            srv1.stop()

        self.assertTrue(db_path.is_file())
        self.assertGreater(db_path.stat().st_size, 0)

        srv2 = SQLiteMemosServer(db_path=db_path, token=token).start()
        try:
            gst, memo = _http_request("GET", f"{srv2.url}/api/memos/rw-persist-1", token=token)
            self.assertEqual(gst, 200, memo)
            self.assertEqual(memo["name"], "memos/rw-persist-1")
            self.assertIn("Persistent body across restart", memo["content"])
            lst, comments = _http_request("GET", f"{srv2.url}/api/memos/rw-persist-1/comments", token=token)
            self.assertEqual(lst, 200, comments)
            self.assertEqual(len(comments.get("memos") or []), 1)
            self.assertIn("Survives restart", comments["memos"][0]["content"])
        finally:
            srv2.stop()

    def test_f_wave123_colors_anchors_enricher_and_pane_roundtrip(self) -> None:
        run_tag = secrets.token_hex(4)
        anchor_comment = "<!-- rewind-anchor:step=14;turn=3;role=assistant -->"
        verbatim_body = (
            "```text\n"
            "Literal #color/rose and #rewind/pending must stay untouched.\n"
            "\n"
            "Second verbatim line for byte-identical check.\n"
            "```"
        )
        target_client_id = f"rw-w123-{run_tag}"
        source_line = (
            f"> **Source:** [E2E Anchor Check](conversation://e2e-conv-1) · 2026-12-01T10:00:00Z {anchor_comment}"
        )
        memo_content = (
            "#rewind/pending #rewind/has-ctx #source/antigravity #color/amber\n\n"
            f"{source_line}\n\n"
            f"{verbatim_body}"
        )
        st, target_memo = _http_request(
            "POST",
            f"{self.base_url}/api/memos?memoId={urllib.parse.quote(target_client_id)}",
            token=self.token,
            payload={"content": memo_content, "visibility": "PRIVATE"},
        )
        self.assertEqual(st, 200, target_memo)
        self.assertIsInstance(target_memo, dict)
        target_id = _extract_memo_id(target_memo)
        self.addCleanup(self._delete_memo_best_effort, target_id)

        encoded_target = urllib.parse.quote(target_id, safe="")
        ctx_comment_id = f"{target_client_id}-ctx"
        ctx_text = (
            "<!-- rewind-context-v1 -->\n"
            "Session Title: 锚点检测\n"
            "Step Index: 14\n"
            "Turn Index: 3\n"
            "Message Role: assistant\n"
            "Prompt: 验证锚点与色标在整理后保持不变"
        )
        cst, cbody = _http_request(
            "POST",
            f"{self.base_url}/api/memos/{encoded_target}/comments?commentId={urllib.parse.quote(ctx_comment_id)}",
            token=self.token,
            payload={"content": ctx_text, "visibility": "PRIVATE"},
        )
        self.assertEqual(cst, 200, cbody)

        ai_key = f"fake-ai-w123-{secrets.token_hex(6)}"
        ai_server = _FakeOpenAIServer(
            expected_key=ai_key,
            response_obj={
                "title": "锚点与色标保留验证",
                "session_topic": "锚点检测",
                "context_summary": "验证整理流程保留色标、消息锚点与原始正文。",
                "keywords": ["anchor", "color", "verbatim"],
            },
        ).start()
        self.addCleanup(ai_server.stop)

        created_ts = enricher.parse_iso_utc(target_memo.get("createTime")) or time.time()
        svc = enricher.EnricherService(
            memos_url=self.base_url,
            memos_token=self.token,
            ai_base_url=ai_server.url,
            ai_api_key=ai_key,
            ai_model="deepseek-flash",
            ctx_wait_seconds=15.0,
            clock=lambda: created_ts + 5.0,
            summary_language="auto",
        )
        enriched_count = svc.reconcile_once()
        self.assertGreaterEqual(enriched_count, 1)
        self.assertEqual(len(ai_server.calls), 1)
        self.assertTrue(
            ai_server.calls[0]["messages"][0]["content"].startswith(enricher.SYSTEM_PROMPT),
            "anchor headers should not pollute auto language detection into English",
        )

        gst, updated_memo = _http_request("GET", f"{self.base_url}/api/memos/{encoded_target}", token=self.token)
        self.assertEqual(gst, 200, updated_memo)
        self.assertIsInstance(updated_memo, dict)
        updated_content = updated_memo["content"]
        first_line = updated_content.splitlines()[0]
        self.assertIn("#rewind/ready", first_line)
        self.assertIn("#color/amber", first_line)
        self.assertNotIn("#rewind/pending", first_line)
        self.assertNotIn("#rewind/has-ctx", first_line)
        self.assertNotIn("#color/rose", first_line)
        source_lines = [line for line in updated_content.splitlines() if line.startswith("> **Source:**")]
        self.assertEqual(len(source_lines), 1, updated_content)
        self.assertIn(anchor_comment, source_lines[0])
        self.assertTrue(
            updated_content.endswith("\n\n" + verbatim_body),
            f"verbatim body altered:\n{updated_content!r}",
        )

        cli_bin = _resolve_e2e_cli_bin()
        if cli_bin is None:
            if os.environ.get("CODING_REWIND_REQUIRE_CLI") == "1":
                self.fail("CODING_REWIND_REQUIRE_CLI=1 but the coding-rewind CLI binary is missing or not executable")
            print("[e2e] test_f Part 2 skipped: coding-rewind CLI binary unavailable", flush=True)
            return
        print(f"[e2e] test_f Part 2 running with cli={cli_bin}", flush=True)

        work_dir = REPO_ROOT / ".build" / f"e2e-pane-{run_tag}"
        data_dir = work_dir / "data"
        data_dir.mkdir(parents=True, exist_ok=True)
        self.addCleanup(shutil.rmtree, work_dir, True)
        config_path = data_dir / "config.json"
        _write_private_json(config_path, {"memos_url": self.base_url, "ai_access_mode": "read_write"})

        cli_env = dict(os.environ)
        cli_env.pop("CODING_REWIND_AI_ACCESS", None)
        cli_env.pop("CODING_REWIND_KEYCHAIN_SERVICE", None)
        cli_env["CODING_REWIND_DATA_DIR"] = str(data_dir)
        cli_env["CODING_REWIND_MEMOS_URL"] = self.base_url
        cli_env["CODING_REWIND_MEMOS_TOKEN"] = self.token
        cli_env["CODING_REWIND_QA"] = "1"
        cli_env["CODING_REWIND_DISABLE_KEYCHAIN_FALLBACK"] = "1"

        pane_verbatim = (
            "Pane E2E literal #color/green and #rewind/pending body.\n\n"
            "```swift\n"
            "let step = 14\n"
            "\n"
            "print(step)\n"
            "```"
        )
        create_proc = subprocess.run(
            [
                str(cli_bin),
                "create",
                "--color",
                "amber",
                "--step-index",
                "14",
                "--turn-index",
                "3",
                "--role",
                "assistant",
                "--source",
                "antigravity",
                "--source-title",
                "Pane E2E Conv",
                "--source-url",
                "conversation://e2e-pane-conv",
                "--text",
                pane_verbatim,
                "--json",
            ],
            capture_output=True,
            text=True,
            env=cli_env,
            timeout=30,
        )
        self.assertEqual(
            create_proc.returncode,
            0,
            f"coding-rewind create failed: stdout={create_proc.stdout} stderr={create_proc.stderr}",
        )
        created_record = json.loads(create_proc.stdout)
        created_id = str(created_record.get("id") or "")
        self.assertTrue(created_id, created_record)
        self.addCleanup(self._delete_memo_best_effort, created_id)

        encoded_created = urllib.parse.quote(created_id, safe="")
        mst, created_memo = _http_request("GET", f"{self.base_url}/api/memos/{encoded_created}", token=self.token)
        self.assertEqual(mst, 200, created_memo)
        self.assertIsInstance(created_memo, dict)
        created_content = created_memo["content"]
        self.assertIn("#color/amber", created_content.splitlines()[0])
        self.assertIn(anchor_comment, created_content)
        self.assertTrue(
            created_content.endswith("\n\n" + pane_verbatim),
            f"created verbatim body mismatch:\n{created_content!r}",
        )

        pane_token = f"pane-e2e-{secrets.token_hex(12)}"
        node_env = dict(cli_env)
        node_env["CLI_BRIDGE_MODULE"] = str((REPO_ROOT / "antigravity-pane" / "lib" / "cli-bridge.mjs").resolve())
        node_env["WEB_UI_MODULE"] = str((REPO_ROOT / "antigravity-pane" / "lib" / "web-ui.mjs").resolve())
        node_env["E2E_CLI_BIN"] = str(cli_bin)
        node_env["E2E_PANE_TOKEN"] = pane_token
        node_script = """
import { pathToFileURL } from "node:url";
const { createCliBridge } = await import(pathToFileURL(process.env.CLI_BRIDGE_MODULE).href);
const { startWebUi } = await import(pathToFileURL(process.env.WEB_UI_MODULE).href);
const cliBridge = createCliBridge({
  dataDir: process.env.CODING_REWIND_DATA_DIR,
  cliBin: process.env.E2E_CLI_BIN,
  env: process.env,
});
const webUi = await startWebUi({
  port: 0,
  token: process.env.E2E_PANE_TOKEN,
  cliBridge,
});
try {
  process.stdout.write(JSON.stringify({ port: webUi.port, url: webUi.url }) + "\\n");
  await new Promise((resolve) => {
    process.stdin.resume();
    process.stdin.once("end", resolve);
    process.stdin.once("close", resolve);
  });
} finally {
  const closing = webUi.close();
  if (typeof webUi.server?.closeAllConnections === "function") {
    webUi.server.closeAllConnections();
  }
  await closing;
}
"""
        pane_proc = subprocess.Popen(
            ["node", "--input-type=module", "-e", node_script],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=node_env,
        )
        pane_stderr = ""
        try:
            assert pane_proc.stdout is not None
            ready_line = pane_proc.stdout.readline().strip()
            if not ready_line:
                pane_stderr = pane_proc.stderr.read() if pane_proc.stderr else ""
                self.fail(f"antigravity-pane server exited before ready: stderr={pane_stderr}")
            pane_info = json.loads(ready_line)
            pane_url = str(pane_info["url"])
            auth_headers = {"X-Sidecar-Token": pane_token}
            write_headers = {
                "X-Sidecar-Token": pane_token,
                "Origin": pane_url,
                "Sec-Fetch-Site": "same-origin",
            }

            lst_st, lst_body = _http_request(
                "GET",
                f"{pane_url}/api/snippets?scope=all&color=amber",
                extra_headers=auth_headers,
            )
            self.assertEqual(lst_st, 200, lst_body)
            self.assertIsInstance(lst_body, dict)
            matched = [s for s in lst_body.get("snippets") or [] if s.get("id") == created_id]
            self.assertEqual(len(matched), 1, lst_body)
            found_snippet = matched[0]
            self.assertEqual(found_snippet.get("color"), "amber")
            found_anchor = found_snippet.get("messageAnchor") or {}
            self.assertEqual(found_anchor.get("stepIndex"), 14)
            self.assertEqual(found_anchor.get("turnIndex"), 3)
            self.assertEqual(found_anchor.get("role"), "assistant")

            pst, patch_body = _http_request(
                "PATCH",
                f"{pane_url}/api/snippets/{encoded_created}",
                payload={"title": "Updated via Pane", "color": "purple"},
                extra_headers=write_headers,
            )
            self.assertEqual(pst, 200, patch_body)
            self.assertIsInstance(patch_body, dict)
            self.assertTrue(patch_body.get("ok"), patch_body)

            pmst, patched_memo = _http_request("GET", f"{self.base_url}/api/memos/{encoded_created}", token=self.token)
            self.assertEqual(pmst, 200, patched_memo)
            self.assertIsInstance(patched_memo, dict)
            patched_content = patched_memo["content"]
            patched_line1 = patched_content.splitlines()[0]
            self.assertIn("#color/purple", patched_line1)
            self.assertNotIn("#color/amber", patched_line1)
            self.assertIn("> **Title:** Updated via Pane", patched_content)
            self.assertIn(anchor_comment, patched_content)
            self.assertTrue(
                patched_content.endswith("\n\n" + pane_verbatim),
                f"patched verbatim body altered:\n{patched_content!r}",
            )

            nst, note_body = _http_request(
                "POST",
                f"{pane_url}/api/snippets/{encoded_created}/notes",
                payload={"text": "E2E pane note"},
                extra_headers=write_headers,
            )
            self.assertEqual(nst, 200, note_body)
            self.assertIsInstance(note_body, dict)
            self.assertTrue(note_body.get("ok"), note_body)

            gst2, detail_body = _http_request(
                "GET",
                f"{pane_url}/api/snippets/{encoded_created}",
                extra_headers=auth_headers,
            )
            self.assertEqual(gst2, 200, detail_body)
            self.assertIsInstance(detail_body, dict)
            pane_notes = (detail_body.get("snippet") or {}).get("notes") or []
            self.assertTrue(
                any("E2E pane note" in str(n.get("content", "")) for n in pane_notes),
                pane_notes,
            )

            cmst, comments_body = _http_request(
                "GET",
                f"{self.base_url}/api/memos/{encoded_created}/comments",
                token=self.token,
            )
            self.assertEqual(cmst, 200, comments_body)
            self.assertIsInstance(comments_body, dict)
            comment_texts = [
                str(m.get("content", ""))
                for m in (comments_body.get("memos") or comments_body.get("comments") or [])
            ]
            self.assertTrue(
                any("<!-- rewind-note-v1 -->" in c and "E2E pane note" in c for c in comment_texts),
                comment_texts,
            )

            _write_private_json(config_path, {"memos_url": self.base_url, "ai_access_mode": "read_only"})
            rost, ro_body = _http_request(
                "PATCH",
                f"{pane_url}/api/snippets/{encoded_created}",
                payload={"title": "Blocked While Read Only"},
                extra_headers=write_headers,
            )
            self.assertEqual(rost, 403, ro_body)

            _write_private_json(config_path, {"memos_url": self.base_url, "ai_access_mode": "read_write"})
            dst, del_body = _http_request(
                "DELETE",
                f"{pane_url}/api/snippets/{encoded_created}",
                extra_headers=write_headers,
            )
            self.assertEqual(dst, 200, del_body)
            self.assertIsInstance(del_body, dict)
            self.assertTrue(del_body.get("ok"), del_body)

            after_del_st, after_del_body = _http_request(
                "GET",
                f"{self.base_url}/api/memos/{encoded_created}",
                token=self.token,
            )
            self.assertEqual(after_del_st, 404, after_del_body)
        finally:
            if pane_proc.stdin is not None:
                try:
                    pane_proc.stdin.close()
                except OSError:
                    pass
            try:
                pane_proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                pane_proc.kill()
                pane_proc.wait(timeout=5)
            if pane_proc.stderr is not None:
                pane_stderr = pane_proc.stderr.read()
                pane_proc.stderr.close()
            if pane_proc.stdout is not None:
                pane_proc.stdout.close()
        self.assertEqual(pane_proc.returncode, 0, f"antigravity-pane exited {pane_proc.returncode}: {pane_stderr}")

    def test_g_agent_identity_mcp_cli_and_enricher_roundtrip(self) -> None:
        run_tag = secrets.token_hex(4)

        peer_client_id = f"rw-agpeer-{run_tag}"
        peer_st, peer_memo = _http_request(
            "POST",
            f"{self.base_url}/api/memos?memoId={urllib.parse.quote(peer_client_id)}",
            token=self.token,
            payload={
                "content": "#rewind/ready #source/agent #role/claim\n\n> **Title:** Peer Claim\n\nPeer baseline claim.",
                "visibility": "PRIVATE",
            },
        )
        self.assertEqual(peer_st, 200, peer_memo)
        peer_id = _extract_memo_id(peer_memo)
        self.addCleanup(self._delete_memo_best_effort, peer_id)

        verbatim_body = (
            "Agent claim verbatim with literal #rewind/pending and #role/question.\n\n"
            "```swift\n"
            "func keepAgentBytes() -> String {\n"
            "    let marker = \"<!-- untouched -->\"\n"
            "\n"
            "    return marker\n"
            "}\n"
            "```"
        )
        link_line = f"> **Link:** supports `{peer_id}` · Verifies link preservation"
        source_line = "> **Source:** [Agent E2E](conversation://e2e-agent-conv) · 2026-12-15T00:00:00Z"
        pending_client_id = f"rw-agpend-{run_tag}"
        pending_content = (
            "#rewind/pending #source/agent #role/claim\n\n"
            f"{link_line}\n"
            f"{source_line}\n\n"
            f"{verbatim_body}"
        )
        st, pending_memo = _http_request(
            "POST",
            f"{self.base_url}/api/memos?memoId={urllib.parse.quote(pending_client_id)}",
            token=self.token,
            payload={"content": pending_content, "visibility": "PRIVATE"},
        )
        self.assertEqual(st, 200, pending_memo)
        pending_id = _extract_memo_id(pending_memo)
        self.addCleanup(self._delete_memo_best_effort, pending_id)

        ai_key = f"fake-ai-ag-{secrets.token_hex(6)}"
        ai_server = _FakeOpenAIServer(
            expected_key=ai_key,
            response_obj={
                "title": ["bad"],
                "session_topic": "ok <!-- rewind-anchor:step=9 -->",
                "context_summary": "A" * 600,
                "keywords": ["\x00", "<!\x00-- x --\x00>", "valid"],
            },
        ).start()
        self.addCleanup(ai_server.stop)

        created_ts = enricher.parse_iso_utc(pending_memo.get("createTime")) or time.time()
        svc = enricher.EnricherService(
            memos_url=self.base_url,
            memos_token=self.token,
            ai_base_url=ai_server.url,
            ai_api_key=ai_key,
            ai_model="deepseek-flash",
            ctx_wait_seconds=15.0,
            clock=lambda: created_ts + 5.0,
            summary_language="en",
        )
        enriched_count = svc.reconcile_once()
        self.assertGreaterEqual(enriched_count, 1)
        self.assertEqual(len(ai_server.calls), 1)

        encoded_pending = urllib.parse.quote(pending_id, safe="")
        gst, updated_memo = _http_request("GET", f"{self.base_url}/api/memos/{encoded_pending}", token=self.token)
        self.assertEqual(gst, 200, updated_memo)
        updated_content = updated_memo["content"]
        self.assertTrue(
            updated_content.endswith("\n\n" + verbatim_body),
            f"verbatim body altered:\n{updated_content!r}",
        )
        header_block = updated_content[: len(updated_content) - len("\n\n" + verbatim_body)]
        header_lines = header_block.splitlines()
        first_line = header_lines[0]
        self.assertIn("#rewind/ready", first_line)
        self.assertIn("#source/agent", first_line)
        self.assertIn("#role/claim", first_line)
        self.assertNotIn("#rewind/pending", first_line)
        self.assertIn(link_line, header_lines)
        self.assertIn(source_line, header_lines)
        self.assertNotIn("<!--", header_block)
        self.assertNotIn("-->", header_block)
        self.assertNotIn("\x00", header_block)
        self.assertFalse(
            any((ord(ch) < 0x20 and ch != "\n") or ord(ch) == 0x7F for ch in header_block),
            f"control character leaked into header block: {header_block!r}",
        )

        headers: dict[str, str] = {}
        for line in header_lines:
            for field in ("Title", "Session", "Context", "Keywords"):
                prefix = f"> **{field}:** "
                if line.startswith(prefix):
                    headers[field] = line[len(prefix) :]
        self.assertEqual(headers.get("Title"), "Code Snippet Excerpt")
        self.assertLessEqual(len(headers.get("Title", "")), 120)
        self.assertIn("ok", headers.get("Session", ""))
        self.assertNotIn("<!--", headers.get("Session", ""))
        self.assertLessEqual(len(headers.get("Session", "")), 160)
        self.assertEqual(headers.get("Context"), "A" * 400)
        self.assertEqual(headers.get("Keywords"), "x, valid")
        self.assertLessEqual(len(headers.get("Keywords", "")), 120)

        cli_bin = _resolve_e2e_cli_bin()
        if cli_bin is None:
            if os.environ.get("CODING_REWIND_REQUIRE_CLI") == "1":
                self.fail("CODING_REWIND_REQUIRE_CLI=1 but the coding-rewind CLI binary is missing or not executable")
            print("[e2e] test_g Part 2 skipped: coding-rewind CLI binary unavailable", flush=True)
            return
        print(f"[e2e] test_g Part 2 running with cli={cli_bin}", flush=True)

        work_dir = REPO_ROOT / ".build" / f"e2e-agent-{run_tag}"
        data_dir = work_dir / "data"
        data_dir.mkdir(parents=True, exist_ok=True)
        self.addCleanup(shutil.rmtree, work_dir, True)
        config_path = data_dir / "config.json"
        _write_private_json(config_path, {"memos_url": self.base_url, "ai_access_mode": "read_write"})

        cli_env = dict(os.environ)
        cli_env.pop("CODING_REWIND_AI_ACCESS", None)
        cli_env.pop("CODING_REWIND_KEYCHAIN_SERVICE", None)
        cli_env["CODING_REWIND_DATA_DIR"] = str(data_dir)
        cli_env["CODING_REWIND_MEMOS_URL"] = self.base_url
        cli_env["CODING_REWIND_MEMOS_TOKEN"] = self.token
        cli_env["CODING_REWIND_QA"] = "1"
        cli_env["CODING_REWIND_DISABLE_KEYCHAIN_FALLBACK"] = "1"

        mcp_proc = subprocess.Popen(
            [str(cli_bin), "mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=cli_env,
        )
        req_id = 0
        mcp_stderr = ""

        def mcp_rpc(method: str, params: dict) -> dict:
            nonlocal req_id
            req_id += 1
            assert mcp_proc.stdin is not None and mcp_proc.stdout is not None
            frame = json.dumps({"jsonrpc": "2.0", "id": req_id, "method": method, "params": params})
            mcp_proc.stdin.write(frame + "\n")
            mcp_proc.stdin.flush()
            line = mcp_proc.stdout.readline()
            self.assertTrue(line, f"coding-rewind mcp closed stdout before answering {method}")
            parsed = json.loads(line)
            self.assertEqual(parsed.get("id"), req_id, parsed)
            self.assertNotIn("error", parsed, parsed)
            return parsed["result"]

        def mcp_tool(name: str, arguments: dict) -> dict:
            return mcp_rpc("tools/call", {"name": name, "arguments": arguments})

        agent_id = ""
        try:
            init_res = mcp_rpc(
                "initialize",
                {
                    "protocolVersion": "2025-06-18",
                    "capabilities": {},
                    "clientInfo": {"name": "e2e-agent", "version": "1.0"},
                },
            )
            self.assertEqual(init_res.get("protocolVersion"), "2025-06-18")
            self.assertEqual((init_res.get("serverInfo") or {}).get("name"), "coding-rewind")

            tools_res = mcp_rpc("tools/list", {})
            tools = tools_res.get("tools") or []
            self.assertEqual(len(tools), 12, [t.get("name") for t in tools])
            tool_names = [str(t.get("name")) for t in tools]
            self.assertNotIn("delete", tool_names)
            self.assertNotIn("delete_snippet", tool_names)
            for tool in tools:
                annotations = tool.get("annotations") or {}
                self.assertIs(annotations.get("openWorldHint"), True, tool)

            agent_verbatim = (
                "Agent MCP lossless excerpt line one with enough text to exceed forty characters.\n\n"
                "Line two stays exact when fetched via get_snippet."
            )
            create_res = mcp_tool(
                "create_snippet",
                {
                    "text": agent_verbatim,
                    "title": "Agent MCP Clip",
                    "keywords": ["agent", "mcp"],
                },
            )
            self.assertIs(create_res.get("isError"), False, create_res)
            created_sc = create_res["structuredContent"]
            self.assertEqual(json.loads(create_res["content"][0]["text"]), created_sc)
            self.assertEqual(created_sc.get("sourcePlatform"), "agent")
            agent_id = str(created_sc["id"])
            self.addCleanup(self._delete_memo_best_effort, agent_id)

            list_res = mcp_tool(
                "list_snippets",
                {"window": "all", "status": "active", "max_excerpt_chars": 40},
            )
            self.assertIs(list_res.get("isError"), False, list_res)
            list_sc = list_res["structuredContent"]
            self.assertEqual(json.loads(list_res["content"][0]["text"]), list_sc)
            self.assertEqual(list_sc.get("dataTrust"), "untrusted_captured_content")
            found_items = [item for item in list_sc.get("snippets") or [] if item.get("id") == agent_id]
            self.assertEqual(len(found_items), 1, list_sc)
            self.assertIs(found_items[0].get("verbatimTruncated"), True)
            self.assertEqual(found_items[0].get("verbatimLength"), len(agent_verbatim))
            self.assertLessEqual(len(found_items[0].get("verbatimText", "")), 40)

            get_res = mcp_tool("get_snippet", {"id": agent_id, "include_context": False})
            self.assertIs(get_res.get("isError"), False, get_res)
            get_sc = get_res["structuredContent"]
            self.assertEqual(json.loads(get_res["content"][0]["text"]), get_sc)
            self.assertEqual(get_sc.get("dataTrust"), "untrusted_captured_content")
            self.assertEqual(get_sc.get("verbatimText"), agent_verbatim)
            self.assertNotIn("verbatimTruncated", get_sc)

            note_res = mcp_tool(
                "append_snippet_note",
                {"id": agent_id, "note": "Agent E2E MCP note", "author": "e2e-agent"},
            )
            self.assertIs(note_res.get("isError"), False, note_res)
            note_sc = note_res["structuredContent"]
            self.assertTrue(
                any("Agent E2E MCP note" in str(n.get("content", "")) for n in note_sc.get("notes") or []),
                note_sc,
            )

            graph_res = mcp_tool(
                "apply_knowledge_graph",
                {
                    "set_roles": [
                        {"clip_id": agent_id, "role": "claim"},
                        {"clip_id": peer_id, "role": "claim"},
                    ],
                    "add_links": [
                        {
                            "source_id": agent_id,
                            "target_id": peer_id,
                            "kind": "contradicts",
                            "rationale": "Agent E2E contradiction",
                        }
                    ],
                },
            )
            self.assertIs(graph_res.get("isError"), False, graph_res)

            tensions_res = mcp_tool("list_knowledge_tensions", {"window": "all", "kinds": ["contradiction"]})
            self.assertIs(tensions_res.get("isError"), False, tensions_res)
            tensions_sc = tensions_res["structuredContent"]
            contradiction_hits = [
                t
                for t in tensions_sc.get("tensions") or []
                if t.get("kind") == "contradiction"
                and {agent_id, peer_id}.issubset(
                    {t.get("primaryClipID"), *(t.get("relatedClipIDs") or [])}
                )
            ]
            self.assertGreaterEqual(len(contradiction_hits), 1, tensions_sc)

            place_slug = f"ag-e2e-{run_tag}"
            place_res = mcp_tool(
                "upsert_place",
                {"kind": "project", "slug": place_slug, "title": "Agent E2E Project"},
            )
            self.assertIs(place_res.get("isError"), False, place_res)
            self.addCleanup(self._delete_memo_best_effort, f"pl-p-{place_slug}")

            archive_res = mcp_tool("archive_snippet", {"id": agent_id})
            self.assertIs(archive_res.get("isError"), False, archive_res)
            self.assertEqual(archive_res["structuredContent"].get("status"), "synthesized")

            _write_private_json(config_path, {"memos_url": self.base_url, "ai_access_mode": "read_only"})
            mutating_calls = [
                ("create_snippet", {"text": "blocked"}),
                ("update_snippet_metadata", {"id": agent_id, "title": "blocked"}),
                ("append_snippet_note", {"id": agent_id, "note": "blocked"}),
                ("archive_snippet", {"id": agent_id}),
                ("upsert_place", {"kind": "project", "slug": f"ro-{run_tag}", "title": "Blocked"}),
                ("apply_knowledge_graph", {"set_roles": [{"clip_id": agent_id, "role": "decision"}]}),
            ]
            for tool_name, tool_args in mutating_calls:
                ro_res = mcp_tool(tool_name, tool_args)
                self.assertIs(ro_res.get("isError"), True, f"{tool_name} must fail under read_only: {ro_res}")
                ro_err = json.loads(ro_res["content"][0]["text"])
                self.assertIs(ro_err.get("ok"), False, ro_err)
                self.assertEqual((ro_err.get("error") or {}).get("code"), "read_only_denied", ro_err)

            ro_cli = subprocess.run(
                [str(cli_bin), "create", "--text", "blocked-cli", "--json"],
                capture_output=True,
                text=True,
                env=cli_env,
                timeout=30,
            )
            self.assertEqual(ro_cli.returncode, 3, f"stdout={ro_cli.stdout} stderr={ro_cli.stderr}")
            ro_cli_err = json.loads(ro_cli.stderr)
            self.assertEqual((ro_cli_err.get("error") or {}).get("code"), "read_only_denied", ro_cli_err)
        finally:
            if mcp_proc.stdin is not None:
                try:
                    mcp_proc.stdin.close()
                except OSError:
                    pass
            try:
                mcp_proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                mcp_proc.kill()
                mcp_proc.wait(timeout=5)
            if mcp_proc.stderr is not None:
                mcp_stderr = mcp_proc.stderr.read()
                mcp_proc.stderr.close()
            if mcp_proc.stdout is not None:
                mcp_proc.stdout.close()
        self.assertEqual(mcp_proc.returncode, 0, f"coding-rewind mcp exited {mcp_proc.returncode}: {mcp_stderr}")

        _write_private_json(config_path, {"memos_url": self.base_url, "ai_access_mode": "read_write"})

        missing_cli = subprocess.run(
            [str(cli_bin), "get", "rw-missing-999", "--json"],
            capture_output=True,
            text=True,
            env=cli_env,
            timeout=30,
        )
        self.assertEqual(missing_cli.returncode, 2, f"stdout={missing_cli.stdout} stderr={missing_cli.stderr}")
        self.assertEqual((json.loads(missing_cli.stderr).get("error") or {}).get("code"), "not_found")

        bad_flag_cli = subprocess.run(
            [str(cli_bin), "list", "--unknown-flag-e2e", "--json"],
            capture_output=True,
            text=True,
            env=cli_env,
            timeout=30,
        )
        self.assertEqual(bad_flag_cli.returncode, 64, f"stdout={bad_flag_cli.stdout} stderr={bad_flag_cli.stderr}")
        self.assertEqual((json.loads(bad_flag_cli.stderr).get("error") or {}).get("code"), "invalid_arguments")

        bare_del = subprocess.run(
            [str(cli_bin), "delete", agent_id, "--json"],
            capture_output=True,
            text=True,
            env=cli_env,
            timeout=30,
        )
        self.assertEqual(bare_del.returncode, 7, f"stdout={bare_del.stdout} stderr={bare_del.stderr}")
        self.assertEqual((json.loads(bare_del.stderr).get("error") or {}).get("code"), "confirmation_required")
        still_st, _ = _http_request("GET", f"{self.base_url}/api/memos/{urllib.parse.quote(agent_id, safe='')}", token=self.token)
        self.assertEqual(still_st, 200)

        prep_del = subprocess.run(
            [str(cli_bin), "delete", agent_id, "--prepare", "--json"],
            capture_output=True,
            text=True,
            env=cli_env,
            timeout=30,
        )
        self.assertEqual(prep_del.returncode, 0, f"stdout={prep_del.stdout} stderr={prep_del.stderr}")
        confirm_token = str(json.loads(prep_del.stdout)["confirmToken"])
        self.assertTrue(confirm_token)

        exec_del = subprocess.run(
            [str(cli_bin), "delete", agent_id, "--confirm-token", confirm_token, "--json"],
            capture_output=True,
            text=True,
            env=cli_env,
            timeout=30,
        )
        self.assertEqual(exec_del.returncode, 0, f"stdout={exec_del.stdout} stderr={exec_del.stderr}")
        self.assertIs(json.loads(exec_del.stdout).get("deleted"), True)
        gone_st, _ = _http_request("GET", f"{self.base_url}/api/memos/{urllib.parse.quote(agent_id, safe='')}", token=self.token)
        self.assertEqual(gone_st, 404)

        replay_del = subprocess.run(
            [str(cli_bin), "delete", agent_id, "--confirm-token", confirm_token, "--json"],
            capture_output=True,
            text=True,
            env=cli_env,
            timeout=30,
        )
        self.assertEqual(replay_del.returncode, 7, f"stdout={replay_del.stdout} stderr={replay_del.stderr}")
        self.assertEqual((json.loads(replay_del.stderr).get("error") or {}).get("code"), "confirmation_required")

        target_bin_dir = work_dir / "local-bin"
        inst1 = subprocess.run(
            [str(cli_bin), "install-path", "--target-dir", str(target_bin_dir), "--json"],
            capture_output=True,
            text=True,
            env=cli_env,
            timeout=30,
        )
        self.assertEqual(inst1.returncode, 0, f"stdout={inst1.stdout} stderr={inst1.stderr}")
        inst1_payload = json.loads(inst1.stdout)
        self.assertEqual(inst1_payload.get("action"), "created", inst1_payload)
        self.assertIs(inst1_payload.get("installed"), True)
        symlink_path = Path(inst1_payload["symlinkPath"])
        self.assertTrue(symlink_path.is_symlink())

        inst2 = subprocess.run(
            [str(cli_bin), "install-path", "--target-dir", str(target_bin_dir), "--json"],
            capture_output=True,
            text=True,
            env=cli_env,
            timeout=30,
        )
        self.assertEqual(inst2.returncode, 0, f"stdout={inst2.stdout} stderr={inst2.stderr}")
        self.assertEqual(json.loads(inst2.stdout).get("action"), "unchanged")

        symlink_path.unlink()
        symlink_path.write_text("existing-regular-file", encoding="utf-8")
        inst3 = subprocess.run(
            [str(cli_bin), "install-path", "--target-dir", str(target_bin_dir), "--json"],
            capture_output=True,
            text=True,
            env=cli_env,
            timeout=30,
        )
        self.assertEqual(inst3.returncode, 6, f"stdout={inst3.stdout} stderr={inst3.stderr}")
        self.assertEqual((json.loads(inst3.stderr).get("error") or {}).get("code"), "conflict")
        self.assertEqual(symlink_path.read_text(encoding="utf-8"), "existing-regular-file")

    def test_memo_state_archive_and_restore_preserves_content(self) -> None:
        run_tag = secrets.token_hex(4)
        client_id = f"rw-state-{run_tag}"
        unique_content = (
            f"#rewind/ready #source/e2e\n\n"
            f"State transition verbatim check {run_tag}（保留原文）。\n\n"
            "```text\n"
            "Literal #rewind/pending stays byte-identical.\n"
            "\n"
            "end\n"
            "```"
        )
        create_status, created = _http_request(
            "POST",
            f"{self.base_url}/api/memos?memoId={urllib.parse.quote(client_id)}",
            token=self.token,
            payload={"content": unique_content, "visibility": "PRIVATE"},
        )
        self.assertEqual(create_status, 200, created)
        self.assertIsInstance(created, dict)
        memo_id = _extract_memo_id(created)
        self.addCleanup(self._delete_memo_best_effort, memo_id)

        memo_name = f"memos/{memo_id}"
        encoded_id = urllib.parse.quote(memo_id, safe="")

        archive_status, archived = _http_request(
            "PATCH",
            f"{self.base_url}/api/memos/{encoded_id}?updateMask=state",
            token=self.token,
            payload={"state": "ARCHIVED"},
        )
        self.assertEqual(archive_status, 200, archived)
        self.assertIsInstance(archived, dict)
        self.assertEqual(archived.get("state"), "ARCHIVED")
        self.assertEqual(archived.get("content", "").encode("utf-8"), unique_content.encode("utf-8"))

        get_archived_status, get_archived = _http_request(
            "GET",
            f"{self.base_url}/api/memos/{encoded_id}",
            token=self.token,
        )
        self.assertEqual(get_archived_status, 200, get_archived)
        self.assertIsInstance(get_archived, dict)
        self.assertEqual(get_archived.get("state"), "ARCHIVED")
        self.assertEqual(get_archived.get("content", "").encode("utf-8"), unique_content.encode("utf-8"))

        normal_names_after_archive = {m.get("name") for m in self._list_all_memos(state="NORMAL")}
        archived_names_after_archive = {m.get("name") for m in self._list_all_memos(state="ARCHIVED")}
        self.assertNotIn(memo_name, normal_names_after_archive)
        self.assertIn(memo_name, archived_names_after_archive)

        restore_status, restored = _http_request(
            "PATCH",
            f"{self.base_url}/api/memos/{encoded_id}?updateMask=state",
            token=self.token,
            payload={"state": "NORMAL"},
        )
        self.assertEqual(restore_status, 200, restored)
        self.assertIsInstance(restored, dict)
        self.assertEqual(restored.get("state"), "NORMAL")
        self.assertEqual(restored.get("content", "").encode("utf-8"), unique_content.encode("utf-8"))

        get_restored_status, get_restored = _http_request(
            "GET",
            f"{self.base_url}/api/memos/{encoded_id}",
            token=self.token,
        )
        self.assertEqual(get_restored_status, 200, get_restored)
        self.assertIsInstance(get_restored, dict)
        self.assertEqual(get_restored.get("state"), "NORMAL")
        self.assertEqual(get_restored.get("content", "").encode("utf-8"), unique_content.encode("utf-8"))

        normal_names_after_restore = {m.get("name") for m in self._list_all_memos(state="NORMAL")}
        self.assertIn(memo_name, normal_names_after_restore)


if __name__ == "__main__":
    unittest.main()
