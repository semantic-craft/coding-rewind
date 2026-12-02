#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
from __future__ import annotations

import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import struct
import subprocess
import sys
import time
import traceback
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen
import zlib

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parents[2]
E2E_DIR = Path(__file__).resolve().parent
if str(E2E_DIR) not in sys.path:
    sys.path.insert(0, str(E2E_DIR))

import e2e_trace
MEMOS_SERVER_SCRIPT = REPO_ROOT / "verification" / "e2e" / "sqlite_memos_server.py"
BUILD_BUNDLE_SCRIPT = REPO_ROOT / "scripts" / "build-app-bundle.sh"
QA_KEYCHAIN_SERVICE = "com.codingrewind.memos.qa"
QA_USERDEFAULTS_SUITE = "dev.codingrewind.qa.autoe2e"
ORIGINAL_ENVELOPE_HEADER = b"coding-rewind-original-v1\n"

ROW_RE = re.compile(r"^\s*-\s*\[(\d+)\]\s+(\w+)(.*)$")
ID_RE = re.compile(r"\[id=([^\s\]]+)")


def make_solid_png(width: int, height: int, rgb: tuple[int, int, int]) -> bytes:
    def chunk(tag: bytes, data: bytes) -> bytes:
        crc = zlib.crc32(tag + data) & 0xFFFFFFFF
        return struct.pack("!I", len(data)) + tag + data + struct.pack("!I", crc)

    ihdr = struct.pack("!IIBBBBB", width, height, 8, 2, 0, 0, 0)
    row = b"\x00" + bytes(rgb) * width
    idat = zlib.compress(row * height, level=6)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", ihdr) + chunk(b"IDAT", idat) + chunk(b"IEND", b"")


def clip_original_attachment_id(clip_id: str) -> str:
    digest = hashlib.sha256(clip_id.encode("utf-8")).digest()
    return "a-" + digest[:17].hex()


def poll_until(label: str, fn, timeout_s: float = 15.0, interval_s: float = 0.2):
    deadline = time.monotonic() + timeout_s
    last_err: Exception | None = None
    while time.monotonic() < deadline:
        try:
            value = fn()
            if value:
                return value
        except Exception as exc:
            last_err = exc
        time.sleep(interval_s)
    suffix = f" (last error: {last_err})" if last_err is not None else ""
    raise RuntimeError(f"Timed out waiting for {label} after {timeout_s:.1f}s{suffix}")


def http_json(url: str, token: str, method: str = "GET", body: dict | None = None) -> tuple[int, dict | list | None]:
    raw_body = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Authorization": f"Bearer {token}", "Accept": "application/json"}
    if raw_body is not None:
        headers["Content-Type"] = "application/json"
    req = Request(url, data=raw_body, headers=headers, method=method)
    try:
        with urlopen(req, timeout=10) as resp:
            raw = resp.read()
            return resp.status, json.loads(raw.decode("utf-8")) if raw else None
    except HTTPError as err:
        raw = err.read()
        parsed = None
        if raw:
            try:
                parsed = json.loads(raw.decode("utf-8"))
            except Exception:
                parsed = None
        return err.code, parsed


def http_bytes(url: str, token: str) -> tuple[int, bytes]:
    req = Request(url, headers={"Authorization": f"Bearer {token}"}, method="GET")
    try:
        with urlopen(req, timeout=10) as resp:
            return resp.status, resp.read()
    except HTTPError as err:
        return err.code, err.read()


def press_pid_status_item(pid: int) -> bool:
    as_lib = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
    cf_lib = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    cf_lib.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
    cf_lib.CFStringCreateWithCString.restype = ctypes.c_void_p
    cf_lib.CFArrayGetCount.argtypes = [ctypes.c_void_p]
    cf_lib.CFArrayGetCount.restype = ctypes.c_long
    cf_lib.CFArrayGetValueAtIndex.argtypes = [ctypes.c_void_p, ctypes.c_long]
    cf_lib.CFArrayGetValueAtIndex.restype = ctypes.c_void_p
    cf_lib.CFRelease.argtypes = [ctypes.c_void_p]
    as_lib.AXUIElementCreateApplication.argtypes = [ctypes.c_int32]
    as_lib.AXUIElementCreateApplication.restype = ctypes.c_void_p
    as_lib.AXUIElementCopyAttributeValue.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_void_p),
    ]
    as_lib.AXUIElementCopyAttributeValue.restype = ctypes.c_int32
    as_lib.AXUIElementPerformAction.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    as_lib.AXUIElementPerformAction.restype = ctypes.c_int32

    k_utf8 = 0x08000100
    app_ref = as_lib.AXUIElementCreateApplication(pid)
    attr_bar = cf_lib.CFStringCreateWithCString(None, b"AXExtrasMenuBar", k_utf8)
    attr_children = cf_lib.CFStringCreateWithCString(None, b"AXChildren", k_utf8)
    action_press = cf_lib.CFStringCreateWithCString(None, b"AXPress", k_utf8)
    bar_ref = ctypes.c_void_p()
    children_ref = ctypes.c_void_p()
    try:
        if as_lib.AXUIElementCopyAttributeValue(app_ref, attr_bar, ctypes.byref(bar_ref)) != 0 or not bar_ref.value:
            return False
        if (
            as_lib.AXUIElementCopyAttributeValue(bar_ref.value, attr_children, ctypes.byref(children_ref)) != 0
            or not children_ref.value
        ):
            return False
        if cf_lib.CFArrayGetCount(children_ref.value) <= 0:
            return False
        item = cf_lib.CFArrayGetValueAtIndex(children_ref.value, 0)
        return as_lib.AXUIElementPerformAction(item, action_press) == 0
    finally:
        for ptr in (children_ref.value, bar_ref.value, action_press, attr_children, attr_bar, app_ref):
            if ptr:
                cf_lib.CFRelease(ptr)


class WindowSnapshot:
    def __init__(self, raw: dict) -> None:
        self.raw = raw
        self.snapshot_id = str(raw.get("snapshot_id") or "")
        self.tree_markdown = str(raw.get("tree_markdown") or "")
        self.elements = list(raw.get("elements") or [])
        self.by_index: dict[int, dict] = {}
        for item in self.elements:
            idx = item.get("element_index")
            if isinstance(idx, int):
                self.by_index[idx] = item
        self.by_id: dict[str, dict] = {}
        self.rows: list[dict] = []
        for line in self.tree_markdown.splitlines():
            m = ROW_RE.match(line)
            if not m:
                continue
            idx = int(m.group(1))
            role = m.group(2)
            rest = m.group(3)
            id_m = ID_RE.search(rest)
            ax_id = id_m.group(1) if id_m else None
            elem = self.by_index.get(idx, {})
            token = elem.get("element_token") or (f"{self.snapshot_id}:{idx}" if self.snapshot_id else "")
            entry = {
                "index": idx,
                "role": role,
                "subrole": elem.get("subrole") or "",
                "ax_id": ax_id,
                "token": token,
                "label": elem.get("label") or "",
                "description": elem.get("description") or "",
                "value": elem.get("value"),
                "enabled": elem.get("enabled"),
                "selected": elem.get("selected"),
                "line": line.strip(),
            }
            self.rows.append(entry)
            if ax_id:
                self.by_id[ax_id] = entry

    def find_id(self, ax_id: str) -> dict | None:
        return self.by_id.get(ax_id)

    def find_id_prefix(self, prefix: str) -> list[dict]:
        return [row for row in self.rows if (row["ax_id"] or "").startswith(prefix)]

    def find_by_labels(self, labels: tuple[str, ...], role: str | None = None) -> dict | None:
        for row in self.rows:
            if role and row["role"] != role:
                continue
            cand_texts = (row["label"], row["description"])
            for target in labels:
                if any(target == c or target in c for c in cand_texts if c):
                    return row
                if f"({target})" in row["line"] or f'"{target}"' in row["line"]:
                    return row
        return None

    def contains_any(self, needles: tuple[str, ...]) -> bool:
        haystack = self.tree_markdown
        return any(needle in haystack for needle in needles)


class CuaClient:
    def __init__(self, session: str) -> None:
        self.session = session

    def call(self, tool: str, args: dict) -> dict:
        payload = dict(args)
        payload["session"] = self.session
        res = subprocess.run(
            ["cua-driver", tool, json.dumps(payload, ensure_ascii=False)],
            capture_output=True,
            text=True,
            timeout=25,
        )
        out = res.stdout.strip()
        if not out:
            raise RuntimeError(f"cua-driver {tool} returned empty output (rc={res.returncode}, stderr={res.stderr.strip()})")
        try:
            parsed = json.loads(out)
        except json.JSONDecodeError as exc:
            raise RuntimeError(f"cua-driver {tool} non-JSON output: {out[:400]}") from exc
        return parsed

    def end(self) -> None:
        try:
            self.call("end_session", {})
        except Exception:
            pass

    def list_windows(self, pid: int) -> list[dict]:
        data = self.call("list_windows", {"pid": pid})
        return list(data.get("windows") or [])

    def snapshot(self, pid: int, window_id: int, max_elements: int = 500) -> WindowSnapshot:
        data = self.call(
            "get_window_state",
            {
                "pid": pid,
                "window_id": window_id,
                "include_screenshot": False,
                "tree_format": "both",
                "max_elements": max_elements,
            },
        )
        return WindowSnapshot(data)

    def find_onscreen_window(
        self,
        pid: int,
        title_candidates: tuple[str, ...] | None = None,
        layer: int | None = None,
        min_layer: int | None = None,
        min_width: float = 100.0,
    ) -> dict | None:
        for w in self.list_windows(pid):
            if not w.get("is_on_screen"):
                continue
            bounds = w.get("bounds") or {}
            if float(bounds.get("width") or 0) < min_width:
                continue
            w_layer = int(w.get("layer") or 0)
            if layer is not None and w_layer != layer:
                continue
            if min_layer is not None and w_layer < min_layer:
                continue
            title = str(w.get("title") or "")
            if title_candidates is not None and title not in title_candidates:
                continue
            return w
        return None

    def bring_to_front(self, pid: int, window_id: int | None = None) -> dict:
        args: dict = {"pid": pid}
        if window_id is not None:
            args["window_id"] = window_id
        return self.call("bring_to_front", args)

    def invoke_menu(self, pid: int, window_id: int, path: list[str]) -> dict:
        return self.call("invoke_menu", {"pid": pid, "window_id": window_id, "path": path})

    def click(self, pid: int, window_id: int, token: str) -> dict:
        return self.call(
            "click",
            {
                "target": {"kind": "window", "pid": pid, "window_id": window_id},
                "element_token": token,
            },
        )

    def set_value(self, pid: int, token: str, value: str) -> dict:
        return self.call("set_value", {"pid": pid, "element_token": token, "value": value})

    def type_text(self, pid: int, window_id: int, token: str, text: str) -> dict:
        return self.call(
            "type_text",
            {
                "target": {"kind": "window", "pid": pid, "window_id": window_id},
                "element_token": token,
                "text": text,
            },
        )

    def hotkey(
        self,
        pid: int,
        window_id: int,
        keys: list[str],
        delivery_mode: str = "background",
        element_token: str | None = None,
    ) -> dict:
        args: dict = {
            "target": {"kind": "window", "pid": pid, "window_id": window_id},
            "keys": keys,
            "delivery_mode": delivery_mode,
        }
        if element_token:
            args["element_token"] = element_token
        res = self.call("hotkey", args)
        if delivery_mode == "background" and res.get("code") == "window_not_key":
            fg_args = dict(args)
            fg_args["delivery_mode"] = "foreground"
            res = self.call("hotkey", fg_args)
        return res

    def press_key(
        self,
        pid: int,
        window_id: int,
        key: str,
        delivery_mode: str = "background",
        element_token: str | None = None,
    ) -> dict:
        args: dict = {
            "target": {"kind": "window", "pid": pid, "window_id": window_id},
            "key": key,
            "delivery_mode": delivery_mode,
        }
        if element_token:
            args["element_token"] = element_token
        res = self.call("press_key", args)
        if delivery_mode == "background" and res.get("code") == "window_not_key":
            fg_args = dict(args)
            fg_args["delivery_mode"] = "foreground"
            res = self.call("press_key", fg_args)
        return res

    def fill_field(self, pid: int, window_id: int, ax_id: str, value: str, clear_first: bool = False) -> None:
        snap = self.snapshot(pid, window_id, max_elements=800)
        entry = snap.find_id(ax_id)
        if not entry:
            raise RuntimeError(f"Field {ax_id} not found in window {window_id}")
        if clear_first:
            self.set_value(pid, entry["token"], "")
            snap2 = self.snapshot(pid, window_id, max_elements=800)
            entry2 = snap2.find_id(ax_id)
            if not entry2:
                raise RuntimeError(f"Field {ax_id} vanished after clear")
            if value:
                self.type_text(pid, window_id, entry2["token"], value)
                verify_snap = self.snapshot(pid, window_id, max_elements=800)
                verify_entry = verify_snap.find_id(ax_id)
                if verify_entry and verify_entry.get("value") != value:
                    self.hotkey(pid, window_id, ["cmd", "a"], delivery_mode="foreground", element_token=verify_entry["token"])
                    self.press_key(pid, window_id, "backspace", delivery_mode="foreground")
                    snap3 = self.snapshot(pid, window_id, max_elements=800)
                    entry3 = snap3.find_id(ax_id)
                    if entry3:
                        self.type_text(pid, window_id, entry3["token"], value)
            return
        if value:
            self.type_text(pid, window_id, entry["token"], value)


def delete_qa_keychain_item() -> None:
    for _ in range(5):
        res = subprocess.run(
            ["security", "delete-generic-password", "-s", QA_KEYCHAIN_SERVICE],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        if res.returncode != 0:
            break


def cleanup_qa_preferences(suite: str) -> None:
    subprocess.run(["defaults", "delete", suite], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    pref_dir = Path.home() / "Library" / "Preferences"
    plist = pref_dir / f"{suite}.plist"
    for _ in range(15):
        if plist.exists():
            try:
                plist.unlink()
            except OSError:
                pass
        else:
            break
        time.sleep(0.12)


def get_frontmost_pid() -> int | None:
    res = subprocess.run(
        [
            "osascript",
            "-e",
            'tell application "System Events" to get unix id of first application process whose frontmost is true',
        ],
        capture_output=True,
        text=True,
    )
    if res.returncode != 0:
        return None
    raw = res.stdout.strip()
    return int(raw) if raw.isdigit() else None


def read_clipboard_utf8() -> str | None:
    res = subprocess.run(["pbpaste"], capture_output=True)
    if res.returncode != 0:
        return None
    try:
        return res.stdout.decode("utf-8")
    except UnicodeDecodeError:
        return None


def write_clipboard_utf8(text: str) -> None:
    subprocess.run(["pbcopy"], input=text.encode("utf-8"), check=False)


def write_clipboard_png(png_path: Path) -> None:
    script = f'set the clipboard to (read (POSIX file "{png_path.as_posix()}") as «class PNGf»)'
    res = subprocess.run(["osascript", "-e", script], capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"Failed to set PNG clipboard: {res.stderr.strip()}")


def start_memos_server(run_root: Path, token: str) -> tuple[subprocess.Popen, str]:
    db_path = run_root / "memos.db"
    ready_file = run_root / "memos-ready.json"
    proc = subprocess.Popen(
        [
            sys.executable,
            "-B",
            str(MEMOS_SERVER_SCRIPT),
            "--db",
            str(db_path),
            "--token",
            token,
            "--port",
            "0",
            "--ready-file",
            str(ready_file),
        ],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )

    def check_ready() -> str | None:
        if proc.poll() is not None:
            raise RuntimeError(f"sqlite_memos_server exited early with rc={proc.returncode}")
        if not ready_file.is_file():
            return None
        payload = json.loads(ready_file.read_text(encoding="utf-8"))
        url = str(payload.get("url") or "")
        if not url:
            return None
        try:
            with urlopen(f"{url}/healthz", timeout=2) as resp:
                if resp.status == 200:
                    return url
        except (URLError, OSError):
            return None
        return None

    url = poll_until("sqlite_memos_server ready", check_ready, timeout_s=15.0, interval_s=0.1)
    return proc, url


def run_cli(cli_bin: Path, data_dir: Path, memos_url: str, token: str, args: list[str]) -> dict | list:
    env = os.environ.copy()
    env["CODING_REWIND_QA"] = "1"
    env["CODING_REWIND_DATA_DIR"] = str(data_dir)
    env["CODING_REWIND_MEMOS_URL"] = memos_url
    env["CODING_REWIND_MEMOS_TOKEN"] = token
    res = subprocess.run(
        [str(cli_bin), *args],
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
    )
    if res.returncode != 0:
        raise RuntimeError(f"CLI {' '.join(args)} failed (rc={res.returncode}): {res.stderr.strip()} {res.stdout.strip()}")
    return json.loads(res.stdout)


def stop_proc(proc: subprocess.Popen | None) -> None:
    if proc is None or proc.poll() is not None:
        return
    proc.terminate()
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            pass


def build_or_resolve_bundle(run_root: Path, provided_bundle: Path | None) -> Path:
    if provided_bundle is not None:
        resolved = provided_bundle.expanduser().resolve()
        app_bin = resolved / "Contents" / "MacOS" / "CodingRewindApp"
        cli_bin = resolved / "Contents" / "Helpers" / "coding-rewind"
        if not app_bin.is_file() or not cli_bin.is_file():
            raise RuntimeError(f"Invalid --app-bundle (missing CodingRewindApp or coding-rewind): {resolved}")
        return resolved

    dist_dir = run_root / "app-dist"
    env = os.environ.copy()
    env["SKIP_DEVELOPER_CREDENTIALS"] = "1"
    env["CODING_REWIND_QA"] = "1"
    res = subprocess.run(
        [str(BUILD_BUNDLE_SCRIPT), str(dist_dir)],
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=240,
    )
    if res.returncode != 0:
        raise RuntimeError(f"build-app-bundle.sh failed (rc={res.returncode}):\n{res.stdout}\n{res.stderr}")
    return dist_dir / "CodingRewind.app"


def capture_failure_artifacts(
    artifact_dir: Path,
    cua: CuaClient,
    qa_proc: subprocess.Popen | None,
    qa_pid: int | None,
    memos_url: str | None,
    run_token: str,
    checks: list[dict[str, str]],
    exc: Exception,
) -> None:
    artifact_dir.mkdir(parents=True, exist_ok=True)
    secrets_to_scrub = (run_token, "bad-qa-token")
    captured_files: list[str] = []
    capture_errors: list[str] = []

    if qa_pid is not None and qa_proc is not None and qa_proc.poll() is None:
        try:
            windows = cua.list_windows(qa_pid)
            snapshots: list[dict] = []
            for win in windows[:8]:
                wid = win.get("window_id")
                bounds = win.get("bounds") or {}
                if wid is None:
                    continue
                if not win.get("is_on_screen") and float(bounds.get("width") or 0) < 80.0:
                    continue
                try:
                    state = cua.call(
                        "get_window_state",
                        {
                            "pid": qa_pid,
                            "window_id": int(wid),
                            "include_screenshot": False,
                            "tree_format": "both",
                            "max_elements": 600,
                        },
                    )
                    snapshots.append({"window": win, "state": state})
                except Exception as snap_exc:
                    capture_errors.append(f"window_state({wid}): {snap_exc}")
            sanitized_ax = e2e_trace.redact_ax_tree(
                {"pid": qa_pid, "windows": windows, "snapshots": snapshots},
                extra_secrets=secrets_to_scrub,
            )
            (artifact_dir / "ax_snapshot.json").write_text(
                json.dumps(sanitized_ax, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            captured_files.append("ax_snapshot.json")
        except Exception as ax_exc:
            capture_errors.append(f"ax_snapshot: {ax_exc}")

    if memos_url:
        try:
            status, payload = http_json(f"{memos_url}/api/memos?pageSize=50", run_token)
            sanitized_memos = e2e_trace.redact_obj(
                {
                    "url": f"{memos_url}/api/memos?pageSize=50",
                    "status": status,
                    "payload": payload,
                },
                extra_secrets=secrets_to_scrub,
            )
            (artifact_dir / "memos_snapshot.json").write_text(
                json.dumps(sanitized_memos, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            captured_files.append("memos_snapshot.json")
        except Exception as memos_exc:
            capture_errors.append(f"memos_snapshot: {memos_exc}")

    trace_payload = e2e_trace.redact_obj(
        {
            "suite": "macos-gui",
            "ok": False,
            "error": str(exc),
            "traceback": traceback.format_exc(),
            "steps": checks,
            "artifacts": captured_files,
            "capture_errors": capture_errors,
        },
        extra_secrets=secrets_to_scrub,
    )
    (artifact_dir / "trace.json").write_text(
        json.dumps(trace_payload, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Live macOS GUI E2E verification for CodingRewind.app.")
    parser.add_argument("--app-bundle", type=Path, default=None, help="Existing QA CodingRewind.app bundle path.")
    parser.add_argument("--artifact-dir", type=Path, default=None, help="Optional directory for sanitized failure artifacts.")
    parser.add_argument("--json", action="store_true", help="Emit structured JSON report.")
    args = parser.parse_args(argv)

    raw_artifact_dir = args.artifact_dir
    if raw_artifact_dir is None:
        env_art = os.environ.get("CODING_REWIND_E2E_ARTIFACT_DIR", "").strip()
        if env_art:
            raw_artifact_dir = Path(env_art)
    artifact_dir = e2e_trace.guard_not_system_temp(raw_artifact_dir) if raw_artifact_dir is not None else None

    ts = int(time.time())
    run_root = REPO_ROOT / ".build" / f"verify-macos-gui-{ts}-{os.getpid()}"
    data_dir = run_root / "data"
    data_dir.mkdir(parents=True, exist_ok=True)
    run_token = f"qa-gui-{secrets.token_hex(12)}"
    secrets_to_scrub = (run_token, "bad-qa-token")
    cua = CuaClient(session=f"cr-gui-{os.getpid()}")

    checks: list[dict[str, str]] = []

    def record(name: str, detail: str) -> None:
        safe_detail = e2e_trace.redact_text(detail, extra_secrets=secrets_to_scrub)
        checks.append({"name": name, "status": "pass", "detail": safe_detail})
        if not args.json:
            print(f"PASS [{name}]: {safe_detail}", flush=True)

    memos_proc: subprocess.Popen | None = None
    memos_url: str | None = None
    qa_proc: subprocess.Popen | None = None
    qa_pid: int | None = None
    saved_clipboard_text: str | None = None
    clipboard_modified = False

    try:
        app_bundle = build_or_resolve_bundle(run_root, args.app_bundle)
        app_bin = app_bundle / "Contents" / "MacOS" / "CodingRewindApp"
        cli_bin = app_bundle / "Contents" / "Helpers" / "coding-rewind"

        delete_qa_keychain_item()
        cleanup_qa_preferences(QA_USERDEFAULTS_SUITE)

        memos_proc, memos_url = start_memos_server(run_root, run_token)

        env = os.environ.copy()
        env["CODING_REWIND_QA"] = "1"
        env["CODING_REWIND_DATA_DIR"] = str(data_dir)
        env["CODING_REWIND_SHORTCUTS_SUITE"] = QA_USERDEFAULTS_SUITE
        for key in ("CODING_REWIND_MEMOS_URL", "CODING_REWIND_MEMOS_TOKEN", "CODING_REWIND_AI_ACCESS"):
            env.pop(key, None)

        qa_proc = subprocess.Popen([str(app_bin)], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        qa_pid = qa_proc.pid

        hud_win = poll_until(
            "QA HUD window visible",
            lambda: cua.find_onscreen_window(qa_pid, layer=3, min_width=300),
            timeout_s=20.0,
        )
        hud_wid = int(hud_win["window_id"])

        hud_snap = poll_until(
            "HUD settings button present",
            lambda: (s := cua.snapshot(qa_pid, hud_wid)) if cua.snapshot(qa_pid, hud_wid).find_id("hud.settings") else None,
            timeout_s=10.0,
        )
        settings_btn = hud_snap.find_id("hud.settings")
        if not settings_btn:
            raise RuntimeError("hud.settings button not found")
        cua.click(qa_pid, hud_wid, settings_btn["token"])

        settings_win = poll_until(
            "Settings window visible",
            lambda: cua.find_onscreen_window(
                qa_pid,
                title_candidates=("Coding Rewind 设置", "Coding Rewind Settings"),
            ),
            timeout_s=10.0,
        )
        settings_wid = int(settings_win["window_id"])

        def open_connection_tab() -> WindowSnapshot | None:
            s = cua.snapshot(qa_pid, settings_wid)
            nav = s.find_id("settings.navigation.connection")
            if nav:
                cua.click(qa_pid, settings_wid, nav["token"])
                return s
            return None

        poll_until("settings.navigation.connection clicked", open_connection_tab, timeout_s=10.0)
        poll_until(
            "settings.memosURL visible",
            lambda: (s := cua.snapshot(qa_pid, settings_wid)) if cua.snapshot(qa_pid, settings_wid).find_id("settings.memosURL") else None,
            timeout_s=10.0,
        )

        def save_connection_and_expect(expected: tuple[str, ...], label: str) -> str:
            s = cua.snapshot(qa_pid, settings_wid)
            btn = s.find_id("settings.saveConnection")
            if not btn:
                raise RuntimeError("settings.saveConnection not found")
            cua.click(qa_pid, settings_wid, btn["token"])
            matched = poll_until(
                label,
                lambda: (cur := cua.snapshot(qa_pid, settings_wid)) if cua.snapshot(qa_pid, settings_wid).contains_any(expected) else None,
                timeout_s=12.0,
                interval_s=0.25,
            )
            for needle in expected:
                if needle in matched.tree_markdown:
                    return needle
            return expected[0]

        cua.fill_field(qa_pid, settings_wid, "settings.memosURL", "")
        msg_a = save_connection_and_expect(("仅保存在本机", "stay on this Mac"), "Case A local-only feedback")

        cua.fill_field(qa_pid, settings_wid, "settings.memosURL", memos_url)
        msg_b = save_connection_and_expect(("还没有访问令牌", "no access token"), "Case B missing-token feedback")

        cua.fill_field(qa_pid, settings_wid, "settings.memosToken", "bad-qa-token")
        msg_c = save_connection_and_expect(("访问令牌无效", "access token is invalid"), "Case C invalid-token feedback")

        cua.fill_field(qa_pid, settings_wid, "settings.memosToken", run_token)
        msg_d = save_connection_and_expect(("已连接到 Memos 服务", "Connected to the Memos server"), "Case D connected feedback")
        record(
            "cloud-sync-device-acceptance",
            f"A={msg_a} | B={msg_b} | C={msg_c} | D={msg_d}",
        )

        settings_close_snap = cua.snapshot(qa_pid, settings_wid)
        close_btn = next(
            (r for r in settings_close_snap.rows if r["subrole"] == "AXCloseButton"),
            None,
        )
        if close_btn:
            cua.click(qa_pid, settings_wid, close_btn["token"])
        else:
            cua.hotkey(qa_pid, settings_wid, ["cmd", "w"])
        poll_until(
            "Settings window closed",
            lambda: cua.find_onscreen_window(qa_pid, title_candidates=("Coding Rewind 设置", "Coding Rewind Settings")) is None,
            timeout_s=8.0,
        )

        run_cli(
            cli_bin,
            data_dir,
            memos_url,
            run_token,
            ["place", "add", "--kind", "project", "--slug", "paper-02", "--title", "论文02", "--json"],
        )
        clip_b_res = run_cli(
            cli_bin,
            data_dir,
            memos_url,
            run_token,
            [
                "create",
                "--text",
                "Bravo unplaced excerpt for Library batch place verification.",
                "--title",
                "Bravo Unplaced Clip",
                "--json",
            ],
        )
        time.sleep(1.1)
        clip_a_res = run_cli(
            cli_bin,
            data_dir,
            memos_url,
            run_token,
            [
                "create",
                "--text",
                "Alpha unplaced excerpt for HUD place picker verification.",
                "--title",
                "Alpha Unplaced Clip",
                "--json",
            ],
        )
        clip_a = str(clip_a_res["id"])
        clip_b = str(clip_b_res["id"])

        hud_refresh_snap = cua.snapshot(qa_pid, hud_wid)
        refresh_btn = hud_refresh_snap.find_id("hud.refresh")
        if not refresh_btn:
            raise RuntimeError("hud.refresh not found")
        cua.click(qa_pid, hud_wid, refresh_btn["token"])

        unplaced_btn_snap = poll_until(
            "Unplaced section shows seeded clips",
            lambda: (
                s
                if (s := cua.snapshot(qa_pid, hud_wid)).find_id("hud.section.unplaced")
                and any(ch in (s.find_id("hud.section.unplaced")["label"] or "") for ch in ("2", "3", "4"))
                else None
            ),
            timeout_s=12.0,
            interval_s=0.3,
        )
        cua.click(qa_pid, hud_wid, unplaced_btn_snap.find_id("hud.section.unplaced")["token"])

        def open_tray_and_click(button_id: str) -> None:
            if not press_pid_status_item(qa_pid):
                raise RuntimeError(f"Failed to AXPress QA NSStatusItem for pid={qa_pid}")
            tw = poll_until(
                "tray.panel visible for action",
                lambda: cua.find_onscreen_window(qa_pid, min_layer=50, min_width=200),
                timeout_s=8.0,
            )
            twid = int(tw["window_id"])
            tsnap = poll_until(
                f"{button_id} visible in tray.panel",
                lambda: s if (s := cua.snapshot(qa_pid, twid)).find_id(button_id) else None,
                timeout_s=8.0,
            )
            try:
                cua.click(qa_pid, twid, tsnap.find_id(button_id)["token"])
            except RuntimeError as exc:
                if "-25200" not in str(exc):
                    raise

        def find_hud_picker_option() -> WindowSnapshot | None:
            s = cua.snapshot(qa_pid, hud_wid)
            if s.find_id("hud.placePicker.option.project/paper-02"):
                return s
            return None

        unplaced_view_snap = poll_until(
            "Alpha Unplaced Clip visible in Unplaced",
            lambda: s if (s := cua.snapshot(qa_pid, hud_wid)).contains_any(("Alpha Unplaced Clip",)) else None,
            timeout_s=10.0,
        )
        search_field = unplaced_view_snap.find_id("hud.search")
        hk_res = cua.hotkey(
            qa_pid,
            hud_wid,
            ["cmd", "p"],
            element_token=search_field["token"] if search_field else None,
        )

        picker_snap = None
        try:
            picker_snap = poll_until("hud.placePicker option visible", find_hud_picker_option, timeout_s=2.5)
        except RuntimeError:
            prev_pid = get_frontmost_pid()
            try:
                close_hud_btn = cua.snapshot(qa_pid, hud_wid).find_id("hud.close")
                if close_hud_btn:
                    cua.click(qa_pid, hud_wid, close_hud_btn["token"])
                    poll_until(
                        "HUD hidden before focus reopen",
                        lambda: cua.find_onscreen_window(qa_pid, layer=3, min_width=300) is None,
                        timeout_s=5.0,
                    )
                open_tray_and_click("tray.toggleHUD")
                reopened_hud = poll_until(
                    "HUD reopened with key focus",
                    lambda: cua.find_onscreen_window(qa_pid, layer=3, min_width=300),
                    timeout_s=8.0,
                )
                hud_wid = int(reopened_hud["window_id"])
                re_snap = poll_until(
                    "Unplaced button visible after HUD reopen",
                    lambda: s if (s := cua.snapshot(qa_pid, hud_wid)).find_id("hud.section.unplaced") else None,
                    timeout_s=8.0,
                )
                cua.click(qa_pid, hud_wid, re_snap.find_id("hud.section.unplaced")["token"])
                poll_until(
                    "Alpha Unplaced Clip visible after reopen",
                    lambda: s if (s := cua.snapshot(qa_pid, hud_wid)).contains_any(("Alpha Unplaced Clip",)) else None,
                    timeout_s=8.0,
                )
                hk_res = cua.hotkey(qa_pid, hud_wid, ["cmd", "p"])
                picker_snap = poll_until("hud.placePicker option visible", find_hud_picker_option, timeout_s=8.0)
            except RuntimeError as exc:
                diag_snap = cua.snapshot(qa_pid, hud_wid)
                raise RuntimeError(
                    f"{exc}; hotkey={json.dumps(hk_res)}; hud_tree={diag_snap.tree_markdown[:1200]}"
                ) from exc
            finally:
                if prev_pid and prev_pid != qa_pid:
                    try:
                        cua.bring_to_front(prev_pid)
                    except Exception:
                        pass
        cua.click(qa_pid, hud_wid, picker_snap.find_id("hud.placePicker.option.project/paper-02")["token"])

        def clip_ids_in_paper02() -> list[str]:
            result = run_cli(cli_bin, data_dir, memos_url, run_token, ["list", "--place", "project/paper-02", "--json"])
            items = result.get("snippets") if isinstance(result, dict) else result
            return [str(item["id"]) for item in (items or [])]

        poll_until("clipA placed in project/paper-02", lambda: clip_a in clip_ids_in_paper02(), timeout_s=10.0)

        hud_hot_snap = cua.snapshot(qa_pid, hud_wid)
        cua.click(qa_pid, hud_wid, hud_hot_snap.find_id("hud.section.hot")["token"])
        remove_id = f"hud.card.place.remove.{clip_a}.project/paper-02"
        rem_snap = poll_until(
            f"{remove_id} visible",
            lambda: s if (s := cua.snapshot(qa_pid, hud_wid)).find_id(remove_id) else None,
            timeout_s=10.0,
        )
        cua.click(qa_pid, hud_wid, rem_snap.find_id(remove_id)["token"])
        poll_until("clipA removed from project/paper-02", lambda: clip_a not in clip_ids_in_paper02(), timeout_s=10.0)
        record("places-hud-interactive-acceptance", f"placed and removed {clip_a} via HUD picker and chip x")

        close_hud_after_step2 = cua.snapshot(qa_pid, hud_wid).find_id("hud.close")
        if close_hud_after_step2:
            cua.click(qa_pid, hud_wid, close_hud_after_step2["token"])
            poll_until(
                "HUD hidden before Library step",
                lambda: cua.find_onscreen_window(qa_pid, layer=3, min_width=300) is None,
                timeout_s=5.0,
            )

        open_tray_and_click("tray.openLibrary")
        lib_win = poll_until(
            "Library window visible",
            lambda: cua.find_onscreen_window(
                qa_pid,
                title_candidates=("Coding Rewind 资料库", "Coding Rewind Library"),
            ),
            timeout_s=12.0,
        )
        lib_wid = int(lib_win["window_id"])

        lib_snap = poll_until(
            "Library cards visible",
            lambda: (
                s
                if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).find_id(f"library.card.check.{clip_a}")
                and s.find_id(f"library.card.check.{clip_b}")
                else None
            ),
            timeout_s=15.0,
            interval_s=0.3,
        )
        cua.click(qa_pid, lib_wid, lib_snap.find_id(f"library.card.check.{clip_a}")["token"])
        lib_snap2 = poll_until(
            "Library card B checkable",
            lambda: s if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).find_id(f"library.card.check.{clip_b}") else None,
            timeout_s=8.0,
        )
        cua.click(qa_pid, lib_wid, lib_snap2.find_id(f"library.card.check.{clip_b}")["token"])

        dock_snap = poll_until(
            "Library handoff dock visible for 2 staged clips",
            lambda: (
                s
                if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).contains_any(
                    ("library.handoffDock", "已暂存 2 条片段", "2 clips staged")
                )
                else None
            ),
            timeout_s=8.0,
        )
        clear_row = dock_snap.find_by_labels(("清空", "Clear"), role="AXButton")
        dock_place_btn = None
        if clear_row:
            for row in dock_snap.rows:
                if row["index"] > clear_row["index"] and row["role"] == "AXButton":
                    if any(lbl in (row["label"] or row["description"] or row["line"]) for lbl in ("落位…", "Place…")):
                        dock_place_btn = row
                        break
        if dock_place_btn:
            cua.click(qa_pid, lib_wid, dock_place_btn["token"])
        else:
            cua.hotkey(qa_pid, lib_wid, ["cmd", "p"])

        lib_picker = poll_until(
            "Library placePicker option visible",
            lambda: s if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).find_id("hud.placePicker.option.project/paper-02") else None,
            timeout_s=8.0,
        )
        cua.click(qa_pid, lib_wid, lib_picker.find_id("hud.placePicker.option.project/paper-02")["token"])

        poll_until(
            "both clipA and clipB placed in project/paper-02",
            lambda: clip_a in (ids := clip_ids_in_paper02()) and clip_b in ids,
            timeout_s=12.0,
        )

        edit_snap = poll_until(
            "library.inspector.editMetadata visible",
            lambda: s if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).find_id("library.inspector.editMetadata") else None,
            timeout_s=10.0,
        )
        cua.click(qa_pid, lib_wid, edit_snap.find_id("library.inspector.editMetadata")["token"])

        poll_until(
            "library.inspector.metadata.title visible",
            lambda: s if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).find_id("library.inspector.metadata.title") else None,
            timeout_s=8.0,
        )
        edited_title = "Alpha Edited Via Library GUI"
        cua.fill_field(qa_pid, lib_wid, "library.inspector.metadata.title", edited_title, clear_first=True)
        color_snap = cua.snapshot(qa_pid, lib_wid, max_elements=800)
        blue_btn = color_snap.find_id("library.inspector.metadata.color.blue")
        if blue_btn:
            cua.click(qa_pid, lib_wid, blue_btn["token"])
        save_meta_snap = poll_until(
            "library.inspector.metadata.save enabled",
            lambda: (
                s
                if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).find_id("library.inspector.metadata.save")
                and s.find_id("library.inspector.metadata.save").get("enabled") is True
                else None
            ),
            timeout_s=8.0,
        )
        cua.click(qa_pid, lib_wid, save_meta_snap.find_id("library.inspector.metadata.save")["token"])

        def check_metadata_persisted() -> bool:
            detail = run_cli(cli_bin, data_dir, memos_url, run_token, ["get", clip_a, "--no-context", "--json"])
            return detail.get("title") == edited_title and detail.get("color") == "blue"

        poll_until("edited title and color persisted on Memos", check_metadata_persisted, timeout_s=12.0)
        record(
            "library-batch-place-and-inline-metadata",
            f"batch placed {clip_a}+{clip_b}; updated title='{edited_title}' color=blue",
        )

        saved_clipboard_text = read_clipboard_utf8()
        png_bytes = make_solid_png(64, 64, (24, 132, 224))
        expected_sha = hashlib.sha256(png_bytes).hexdigest()
        png_path = run_root / "qa-screenshot.png"
        png_path.write_bytes(png_bytes)
        write_clipboard_png(png_path)
        clipboard_modified = True

        prev_frontmost_pid = get_frontmost_pid()
        try:
            def open_quick_capture_window() -> dict:
                for attempt in range(3):
                    cua.bring_to_front(qa_pid, window_id=lib_wid)
                    time.sleep(0.25)
                    existing = [
                        w
                        for w in cua.list_windows(qa_pid)
                        if str(w.get("title") or "") in ("快速暂存", "Quick Capture")
                    ]
                    if existing and existing[0].get("is_on_screen"):
                        return existing[0]
                    if attempt == 0:
                        menu_res = cua.invoke_menu(qa_pid, lib_wid, ["Actions", "Quick Capture..."])
                        if menu_res.get("status") == "refused" or menu_res.get("effect") == "refused":
                            cua.invoke_menu(qa_pid, lib_wid, ["操作", "快速暂存..."])
                    elif attempt == 1:
                        cua.hotkey(qa_pid, lib_wid, ["cmd", "n"], delivery_mode="foreground")
                    else:
                        open_tray_and_click("tray.quickCapture")
                    time.sleep(0.25)
                    cua.bring_to_front(qa_pid)
                    try:
                        return poll_until(
                            "Quick Capture window visible",
                            lambda: cua.find_onscreen_window(qa_pid, title_candidates=("快速暂存", "Quick Capture")),
                            timeout_s=4.0,
                        )
                    except RuntimeError:
                        continue
                raise RuntimeError(f"Quick Capture window did not become visible; wins={json.dumps(cua.list_windows(qa_pid))}")

            qc_win = open_quick_capture_window()
            qc_wid = int(qc_win["window_id"])

            qc_snap = poll_until(
                "Paste Screenshot button visible",
                lambda: s if (s := cua.snapshot(qa_pid, qc_wid)).find_by_labels(("粘贴截图", "Paste Screenshot"), role="AXButton") else None,
                timeout_s=8.0,
            )
            paste_btn = qc_snap.find_by_labels(("粘贴截图", "Paste Screenshot"), role="AXButton")
            paste_res = cua.click(qa_pid, qc_wid, paste_btn["token"])

            try:
                save_clip_snap = poll_until(
                    "Save Clip button enabled after screenshot paste",
                    lambda: (
                        s
                        if (s := cua.snapshot(qa_pid, qc_wid)).find_by_labels(("保存片段", "Save Clip"), role="AXButton")
                        and s.find_by_labels(("保存片段", "Save Clip"), role="AXButton").get("enabled") is True
                        else None
                    ),
                    timeout_s=45.0,
                    interval_s=0.35,
                )
            except RuntimeError as exc:
                diag_qc = cua.snapshot(qa_pid, qc_wid)
                raise RuntimeError(
                    f"{exc}; paste_res={json.dumps(paste_res)}; qc_md={diag_qc.tree_markdown}"
                ) from exc
            save_clip_btn = save_clip_snap.find_by_labels(("保存片段", "Save Clip"), role="AXButton")
            cua.click(qa_pid, qc_wid, save_clip_btn["token"])
        finally:
            if prev_frontmost_pid and prev_frontmost_pid != qa_pid:
                try:
                    cua.bring_to_front(prev_frontmost_pid)
                except Exception:
                    pass

        def find_original_memo() -> dict | None:
            status, payload = http_json(f"{memos_url}/api/memos?pageSize=50", run_token)
            if status != 200 or not isinstance(payload, dict):
                return None
            for memo in payload.get("memos") or []:
                content = str(memo.get("content") or "")
                if "#rewind/original" in content:
                    return memo
            return None

        orig_memo = poll_until("#rewind/original memo uploaded", find_original_memo, timeout_s=15.0)
        orig_clip_id = str(orig_memo["name"]).removeprefix("memos/")
        att_id = clip_original_attachment_id(orig_clip_id)

        meta_status, meta_payload = http_json(f"{memos_url}/api/attachments/{att_id}", run_token)
        if meta_status != 200 or not isinstance(meta_payload, dict):
            raise RuntimeError(f"Expected attachment metadata 200, got {meta_status}: {meta_payload}")
        file_status, envelope_bytes = http_bytes(f"{memos_url}/file/attachments/{att_id}", run_token)
        if file_status != 200:
            raise RuntimeError(f"Expected attachment binary 200, got {file_status}")
        if not envelope_bytes.startswith(ORIGINAL_ENVELOPE_HEADER):
            raise RuntimeError("Stored original attachment missing envelope header")
        stored_png = envelope_bytes[len(ORIGINAL_ENVELOPE_HEADER) :]
        actual_sha = hashlib.sha256(stored_png).hexdigest()
        if actual_sha != expected_sha:
            raise RuntimeError(f"Original PNG SHA-256 mismatch: expected={expected_sha} actual={actual_sha}")

        ref_btn = cua.snapshot(qa_pid, lib_wid, max_elements=800).find_id("library.toolbar.refresh")
        if ref_btn:
            cua.click(qa_pid, lib_wid, ref_btn["token"])

        orig_card_snap = poll_until(
            f"library.card.check.{orig_clip_id} visible",
            lambda: s if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).find_id(f"library.card.check.{orig_clip_id}") else None,
            timeout_s=12.0,
            interval_s=0.3,
        )
        if not orig_card_snap.find_id("library.inspector.exportOriginal"):
            all_scope_btn = orig_card_snap.find_id("library.scope.all")
            if all_scope_btn:
                cua.click(qa_pid, lib_wid, all_scope_btn["token"])

        export_snap = poll_until(
            "library.inspector.exportOriginal enabled",
            lambda: (
                s
                if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).find_id("library.inspector.exportOriginal")
                and s.find_id("library.inspector.exportOriginal").get("enabled") is True
                else None
            ),
            timeout_s=10.0,
        )
        if not export_snap.find_id("library.inspector.exportOriginal"):
            raise RuntimeError("library.inspector.exportOriginal not enabled")
        record(
            "general-inspiration-original",
            f"clip={orig_clip_id} attachment={att_id} sha256={actual_sha[:16]} exportOriginal=enabled",
        )

        if not press_pid_status_item(qa_pid):
            raise RuntimeError(f"Failed to AXPress QA NSStatusItem for pid={qa_pid}")

        def read_live_tray() -> tuple[int, WindowSnapshot] | None:
            for w in cua.list_windows(qa_pid):
                if not w.get("is_on_screen") or int(w.get("layer") or 0) < 50:
                    continue
                if float((w.get("bounds") or {}).get("width") or 0) < 200:
                    continue
                wid = int(w["window_id"])
                snap = cua.snapshot(qa_pid, wid)
                if snap.find_id("tray.openLibrary") and snap.find_id("tray.quickCapture"):
                    return wid, snap
            return None

        try:
            tray_wid, tray_snap = poll_until("tray.panel controls and recent cards visible", read_live_tray, timeout_s=10.0)
        except RuntimeError as exc:
            wins_diag = cua.list_windows(qa_pid)
            layer_snaps = []
            for w in wins_diag:
                if w.get("is_on_screen") and int(w.get("layer") or 0) >= 50:
                    layer_snaps.append((w, cua.snapshot(qa_pid, int(w["window_id"])).tree_markdown[:600]))
            raise RuntimeError(f"{exc}; wins={json.dumps(wins_diag)}; snaps={json.dumps(layer_snaps)}") from exc
        tray_cards = tray_snap.find_id_prefix("tray.card.")
        if not tray_cards:
            raise RuntimeError(f"Expected at least one tray.card.<id> button in StatusTextTray; md={tray_snap.tree_markdown}")
        cua.press_key(qa_pid, tray_wid, "escape")
        try:
            poll_until(
                "tray.panel closed on Escape",
                lambda: cua.find_onscreen_window(qa_pid, min_layer=50, min_width=200) is None,
                timeout_s=3.0,
            )
        except RuntimeError:
            press_pid_status_item(qa_pid)
            poll_until(
                "tray.panel closed on second status item press",
                lambda: cua.find_onscreen_window(qa_pid, min_layer=50, min_width=200) is None,
                timeout_s=5.0,
            )
        record(
            "status-text-tray-gui",
            f"tray.panel opened cards={len(tray_cards)} openLibrary+quickCapture verified and closed",
        )

        safe_checks = e2e_trace.redact_obj(checks, extra_secrets=secrets_to_scrub)
        if args.json:
            print(json.dumps({"ok": True, "suite": "macos-app-gui-e2e", "checks": safe_checks}, ensure_ascii=False, indent=2))
        else:
            print(f"ALL PASS ({len(safe_checks)} checks): macos-app-gui-e2e")
        return 0
    except Exception as exc:
        if artifact_dir is not None:
            try:
                capture_failure_artifacts(
                    artifact_dir,
                    cua,
                    qa_proc,
                    qa_pid,
                    memos_url,
                    run_token,
                    checks,
                    exc,
                )
            except Exception:
                pass
        safe_error = e2e_trace.redact_text(str(exc), extra_secrets=secrets_to_scrub)
        safe_traceback = e2e_trace.redact_text(traceback.format_exc(), extra_secrets=secrets_to_scrub)
        safe_checks = e2e_trace.redact_obj(checks, extra_secrets=secrets_to_scrub)
        if args.json:
            print(
                json.dumps(
                    {
                        "ok": False,
                        "suite": "macos-app-gui-e2e",
                        "error": safe_error,
                        "traceback": safe_traceback,
                        "checks": safe_checks,
                    },
                    ensure_ascii=False,
                    indent=2,
                )
            )
        else:
            print(f"FAIL: {safe_error}", file=sys.stderr)
            print(safe_traceback, file=sys.stderr)
        return 1
    finally:
        cua.end()
        stop_proc(qa_proc)
        stop_proc(memos_proc)
        if clipboard_modified and saved_clipboard_text is not None:
            write_clipboard_utf8(saved_clipboard_text)
        delete_qa_keychain_item()
        cleanup_qa_preferences(QA_USERDEFAULTS_SUITE)
        shutil.rmtree(run_root, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
