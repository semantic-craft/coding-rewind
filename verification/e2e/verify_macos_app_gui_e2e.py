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
K_CF_STRING_ENCODING_UTF8 = 0x08000100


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


def parse_semantic_kv(raw: str | None) -> dict[str, str]:
    out: dict[str, str] = {}
    if not raw:
        return out
    for part in raw.split(";"):
        if "=" not in part:
            continue
        k, v = part.split("=", 1)
        out[k.strip()] = v.strip()
    return out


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


class MacAXInspector:
    def __init__(self) -> None:
        self.as_lib = ctypes.CDLL("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices")
        self.cf_lib = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
        self.cf_lib.CFStringCreateWithCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_uint32]
        self.cf_lib.CFStringCreateWithCString.restype = ctypes.c_void_p
        self.cf_lib.CFStringGetTypeID.restype = ctypes.c_ulong
        self.cf_lib.CFGetTypeID.argtypes = [ctypes.c_void_p]
        self.cf_lib.CFGetTypeID.restype = ctypes.c_ulong
        self.cf_lib.CFStringGetLength.argtypes = [ctypes.c_void_p]
        self.cf_lib.CFStringGetLength.restype = ctypes.c_long
        self.cf_lib.CFStringGetMaximumSizeForEncoding.argtypes = [ctypes.c_long, ctypes.c_uint32]
        self.cf_lib.CFStringGetMaximumSizeForEncoding.restype = ctypes.c_long
        self.cf_lib.CFStringGetCString.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long, ctypes.c_uint32]
        self.cf_lib.CFStringGetCString.restype = ctypes.c_bool
        self.cf_lib.CFArrayGetTypeID.restype = ctypes.c_ulong
        self.cf_lib.CFArrayGetCount.argtypes = [ctypes.c_void_p]
        self.cf_lib.CFArrayGetCount.restype = ctypes.c_long
        self.cf_lib.CFArrayGetValueAtIndex.argtypes = [ctypes.c_void_p, ctypes.c_long]
        self.cf_lib.CFArrayGetValueAtIndex.restype = ctypes.c_void_p
        self.cf_lib.CFRelease.argtypes = [ctypes.c_void_p]
        self.as_lib.AXUIElementCreateApplication.argtypes = [ctypes.c_int32]
        self.as_lib.AXUIElementCreateApplication.restype = ctypes.c_void_p
        self.as_lib.AXUIElementCopyAttributeValue.argtypes = [
            ctypes.c_void_p,
            ctypes.c_void_p,
            ctypes.POINTER(ctypes.c_void_p),
        ]
        self.as_lib.AXUIElementCopyAttributeValue.restype = ctypes.c_int32
        self.as_lib.AXUIElementPerformAction.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
        self.as_lib.AXUIElementPerformAction.restype = ctypes.c_int32

        self.cf_str_tid = self.cf_lib.CFStringGetTypeID()
        self.cf_arr_tid = self.cf_lib.CFArrayGetTypeID()
        self.attrs = {
            name: self.cf_lib.CFStringCreateWithCString(None, name.encode("utf-8"), K_CF_STRING_ENCODING_UTF8)
            for name in (
                "AXWindows",
                "AXExtrasMenuBar",
                "AXChildren",
                "AXIdentifier",
                "AXValue",
                "AXValueDescription",
                "AXRole",
                "AXTitle",
                "AXDescription",
                "AXPress",
            )
        }

    def _copy_attr(self, elem, key: str):
        out = ctypes.c_void_p()
        if self.as_lib.AXUIElementCopyAttributeValue(elem, self.attrs[key], ctypes.byref(out)) == 0 and out.value:
            return out.value
        return None

    def _read_cf_str(self, ptr) -> str | None:
        if not ptr or self.cf_lib.CFGetTypeID(ptr) != self.cf_str_tid:
            return None
        length = self.cf_lib.CFStringGetLength(ptr)
        buf_size = self.cf_lib.CFStringGetMaximumSizeForEncoding(length, K_CF_STRING_ENCODING_UTF8) + 1
        buf = ctypes.create_string_buffer(buf_size)
        if self.cf_lib.CFStringGetCString(ptr, buf, buf_size, K_CF_STRING_ENCODING_UTF8):
            return buf.value.decode("utf-8", errors="replace")
        return None

    def _read_str_attr(self, elem, key: str) -> str | None:
        ptr = self._copy_attr(elem, key)
        if not ptr:
            return None
        try:
            return self._read_cf_str(ptr)
        finally:
            self.cf_lib.CFRelease(ptr)

    def press_status_item(self, pid: int) -> bool:
        app_ref = self.as_lib.AXUIElementCreateApplication(pid)
        bar_ref = None
        children_ref = None
        try:
            bar_ref = self._copy_attr(app_ref, "AXExtrasMenuBar")
            if not bar_ref:
                return False
            children_ref = self._copy_attr(bar_ref, "AXChildren")
            if not children_ref or self.cf_lib.CFArrayGetCount(children_ref) <= 0:
                return False
            item = self.cf_lib.CFArrayGetValueAtIndex(children_ref, 0)
            return self.as_lib.AXUIElementPerformAction(item, self.attrs["AXPress"]) == 0
        finally:
            for ptr in (children_ref, bar_ref, app_ref):
                if ptr:
                    self.cf_lib.CFRelease(ptr)

    def collect_id_map(self, pid: int, max_depth: int = 40) -> dict[str, dict[str, str | None]]:
        found: dict[str, dict[str, str | None]] = {}
        app_ref = self.as_lib.AXUIElementCreateApplication(pid)
        try:
            def walk(elem, depth: int) -> None:
                if depth > max_depth:
                    return
                ax_id = self._read_str_attr(elem, "AXIdentifier")
                if ax_id:
                    val = self._read_str_attr(elem, "AXValue")
                    vdesc = self._read_str_attr(elem, "AXValueDescription")
                    found[ax_id] = {
                        "role": self._read_str_attr(elem, "AXRole"),
                        "value": val,
                        "value_description": vdesc,
                        "semantic_value": val if val else vdesc,
                        "title": self._read_str_attr(elem, "AXTitle"),
                        "description": self._read_str_attr(elem, "AXDescription"),
                    }
                ch_ptr = self._copy_attr(elem, "AXChildren")
                if ch_ptr:
                    try:
                        if self.cf_lib.CFGetTypeID(ch_ptr) == self.cf_arr_tid:
                            count = self.cf_lib.CFArrayGetCount(ch_ptr)
                            for i in range(count):
                                walk(self.cf_lib.CFArrayGetValueAtIndex(ch_ptr, i), depth + 1)
                    finally:
                        self.cf_lib.CFRelease(ch_ptr)

            wins_ptr = self._copy_attr(app_ref, "AXWindows")
            if wins_ptr:
                try:
                    if self.cf_lib.CFGetTypeID(wins_ptr) == self.cf_arr_tid:
                        for i in range(self.cf_lib.CFArrayGetCount(wins_ptr)):
                            walk(self.cf_lib.CFArrayGetValueAtIndex(wins_ptr, i), 0)
                finally:
                    self.cf_lib.CFRelease(wins_ptr)
        finally:
            self.cf_lib.CFRelease(app_ref)
        return found

    def semantic_value(self, pid: int, ax_id: str) -> str | None:
        entry = self.collect_id_map(pid).get(ax_id)
        return entry["semantic_value"] if entry else None


_AX_INSPECTOR: MacAXInspector | None = None


def ax_inspector() -> MacAXInspector:
    global _AX_INSPECTOR
    if _AX_INSPECTOR is None:
        _AX_INSPECTOR = MacAXInspector()
    return _AX_INSPECTOR


def press_pid_status_item(pid: int) -> bool:
    return ax_inspector().press_status_item(pid)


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

    def find_by_subrole(self, subrole: str, role: str | None = None) -> list[dict]:
        return [
            row
            for row in self.rows
            if row["subrole"] == subrole and (role is None or row["role"] == role)
        ]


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

    def capture_screenshot(self, pid: int, window_id: int, out_path: Path) -> None:
        out_path.parent.mkdir(parents=True, exist_ok=True)
        self.bring_to_front(pid, window_id=window_id)
        time.sleep(0.25)
        res = self.call(
            "get_window_state",
            {
                "pid": pid,
                "window_id": window_id,
                "include_accessibility_tree": False,
                "display_only": True,
                "screenshot_out_file": str(out_path),
                "max_image_dimension": 0,
            },
        )
        if not out_path.is_file() or out_path.stat().st_size < 1000:
            raise RuntimeError(f"Screenshot capture failed for {out_path}: {json.dumps(res)[:300]}")

    def find_window_with_ax_id(
        self,
        pid: int,
        ax_id: str,
        *,
        layer: int | None = None,
        min_layer: int | None = None,
        min_width: float = 100.0,
        max_elements: int = 400,
    ) -> tuple[dict, WindowSnapshot] | None:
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
            wid = int(w["window_id"])
            try:
                snap = self.snapshot(pid, wid, max_elements=max_elements)
            except Exception:
                continue
            if snap.find_id(ax_id) is not None:
                return w, snap
        return None

    def bring_to_front(self, pid: int, window_id: int | None = None) -> dict:
        args: dict = {"pid": pid}
        if window_id is not None:
            args["window_id"] = window_id
        return self.call("bring_to_front", args)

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


class PersistentMCPClient:
    def __init__(self, cli_bin: Path, data_dir: Path, memos_url: str, token: str) -> None:
        env = os.environ.copy()
        env.pop("CODING_REWIND_AI_ACCESS", None)
        env.pop("CODING_REWIND_KEYCHAIN_SERVICE", None)
        env["CODING_REWIND_QA"] = "1"
        env["CODING_REWIND_DISABLE_KEYCHAIN_FALLBACK"] = "1"
        env["CODING_REWIND_DATA_DIR"] = str(data_dir)
        env["CODING_REWIND_MEMOS_URL"] = memos_url
        env["CODING_REWIND_MEMOS_TOKEN"] = token
        self.proc = subprocess.Popen(
            [str(cli_bin), "mcp"],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        self._req_id = 0

    def rpc(self, method: str, params: dict) -> dict:
        self._req_id += 1
        assert self.proc.stdin is not None and self.proc.stdout is not None
        frame = json.dumps({"jsonrpc": "2.0", "id": self._req_id, "method": method, "params": params})
        self.proc.stdin.write(frame + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            err = self.proc.stderr.read() if self.proc.stderr else ""
            raise RuntimeError(f"coding-rewind mcp closed stdout before answering {method}: {err}")
        parsed = json.loads(line)
        if parsed.get("id") != self._req_id or "error" in parsed:
            raise RuntimeError(f"MCP RPC error for {method}: {parsed}")
        return parsed["result"]

    def call_tool(self, name: str, arguments: dict) -> dict:
        return self.rpc("tools/call", {"name": name, "arguments": arguments})

    def close(self) -> None:
        if self.proc.stdin is not None:
            try:
                self.proc.stdin.close()
            except OSError:
                pass
        try:
            self.proc.wait(timeout=8)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            try:
                self.proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                pass
        for stream in (self.proc.stdout, self.proc.stderr):
            if stream is not None:
                try:
                    stream.close()
                except OSError:
                    pass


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
    parser.add_argument(
        "--capture-screenshots-dir",
        type=Path,
        default=None,
        help="Optional directory to capture review PNG screenshots during the live run.",
    )
    parser.add_argument("--json", action="store_true", help="Emit structured JSON report.")
    args = parser.parse_args(argv)

    raw_artifact_dir = args.artifact_dir
    if raw_artifact_dir is None:
        env_art = os.environ.get("CODING_REWIND_E2E_ARTIFACT_DIR", "").strip()
        if env_art:
            raw_artifact_dir = Path(env_art)
    artifact_dir = e2e_trace.guard_not_system_temp(raw_artifact_dir) if raw_artifact_dir is not None else None
    screenshots_dir = (
        e2e_trace.guard_not_system_temp(args.capture_screenshots_dir)
        if args.capture_screenshots_dir is not None
        else None
    )

    ts = int(time.time())
    run_root = REPO_ROOT / ".build" / f"verify-macos-gui-{ts}-{os.getpid()}"
    data_dir = run_root / "data"
    data_dir.mkdir(parents=True, exist_ok=True)
    run_token = f"qa-gui-{secrets.token_hex(12)}"
    secrets_to_scrub = (run_token, "bad-qa-token")
    cua = CuaClient(session=f"cr-gui-{os.getpid()}")

    checks: list[dict[str, str]] = []
    captured_screenshots: list[str] = []

    def record(name: str, detail: str) -> None:
        safe_detail = e2e_trace.redact_text(detail, extra_secrets=secrets_to_scrub)
        checks.append({"name": name, "status": "pass", "detail": safe_detail})
        if not args.json:
            print(f"PASS [{name}]: {safe_detail}", flush=True)

    def maybe_screenshot(filename: str, window_id: int) -> None:
        if screenshots_dir is None or qa_pid is None:
            return
        out_path = screenshots_dir / filename
        cua.capture_screenshot(qa_pid, window_id, out_path)
        captured_screenshots.append(str(out_path))

    memos_proc: subprocess.Popen | None = None
    memos_url: str | None = None
    qa_proc: subprocess.Popen | None = None
    qa_pid: int | None = None
    mcp_client: PersistentMCPClient | None = None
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
        inspector = ax_inspector()

        def open_tray_and_click(button_id: str) -> str:
            if not press_pid_status_item(qa_pid):
                raise RuntimeError(f"Failed to AXPress QA NSStatusItem for pid={qa_pid}")
            found = poll_until(
                f"{button_id} visible in tray.panel",
                lambda: cua.find_window_with_ax_id(qa_pid, button_id, min_layer=50, min_width=200),
                timeout_s=8.0,
            )
            tw, tsnap = found
            twid = int(tw["window_id"])
            tray_val = inspector.semantic_value(qa_pid, "tray.panel") or ""
            try:
                cua.click(qa_pid, twid, tsnap.find_id(button_id)["token"])
            except RuntimeError as exc:
                if "-25200" not in str(exc):
                    raise
            return tray_val

        hud_win, hud_snap = poll_until(
            "QA HUD window with hud.settings visible",
            lambda: cua.find_window_with_ax_id(qa_pid, "hud.settings", layer=3, min_width=300),
            timeout_s=20.0,
        )
        hud_wid = int(hud_win["window_id"])
        initial_hud_val = poll_until(
            "hud.root semantic AXValue present",
            lambda: inspector.semantic_value(qa_pid, "hud.root"),
            timeout_s=8.0,
        )
        hud_kv = parse_semantic_kv(initial_hud_val)
        if hud_kv.get("section") != "hot" or hud_kv.get("filter") != "all" or hud_kv.get("selected") != "0":
            raise RuntimeError(f"Unexpected initial hud.root semantic value: {initial_hud_val!r}")

        cua.click(qa_pid, hud_wid, hud_snap.find_id("hud.settings")["token"])

        settings_win, settings_snap = poll_until(
            "Settings window with settings.navigation.connection visible",
            lambda: cua.find_window_with_ax_id(qa_pid, "settings.navigation.connection", layer=0, min_width=400),
            timeout_s=10.0,
        )
        settings_wid = int(settings_win["window_id"])
        cua.click(qa_pid, settings_wid, settings_snap.find_id("settings.navigation.connection")["token"])

        poll_until(
            "settings.memosURL visible",
            lambda: s if (s := cua.snapshot(qa_pid, settings_wid)).find_id("settings.memosURL") else None,
            timeout_s=10.0,
        )

        def save_connection_and_wait_message(previous_msg: str | None, label: str) -> str:
            s = cua.snapshot(qa_pid, settings_wid)
            btn = s.find_id("settings.saveConnection")
            if not btn:
                raise RuntimeError("settings.saveConnection not found")
            cua.click(qa_pid, settings_wid, btn["token"])

            def check_msg() -> str | None:
                val = inspector.semantic_value(qa_pid, "settings.connection.saveMessage")
                if not val or val == previous_msg:
                    return None
                return val

            return poll_until(label, check_msg, timeout_s=12.0, interval_s=0.25)

        cua.fill_field(qa_pid, settings_wid, "settings.memosURL", "")
        msg_a = save_connection_and_wait_message(None, "Case A local-only saveMessage")
        cfg_a = json.loads((data_dir / "config.json").read_text(encoding="utf-8")) if (data_dir / "config.json").is_file() else {}
        if cfg_a.get("memos_url"):
            raise RuntimeError(f"Case A expected cleared memos_url in config.json, got {cfg_a}")

        cua.fill_field(qa_pid, settings_wid, "settings.memosURL", memos_url)
        msg_b = save_connection_and_wait_message(msg_a, "Case B missing-token saveMessage")
        cfg_b = json.loads((data_dir / "config.json").read_text(encoding="utf-8"))
        if cfg_b.get("memos_url") != memos_url:
            raise RuntimeError(f"Case B expected memos_url={memos_url}, got {cfg_b}")

        cua.fill_field(qa_pid, settings_wid, "settings.memosToken", "bad-qa-token")
        msg_c = save_connection_and_wait_message(msg_b, "Case C invalid-token saveMessage")

        cua.fill_field(qa_pid, settings_wid, "settings.memosToken", run_token)
        msg_d = save_connection_and_wait_message(msg_c, "Case D connected saveMessage")
        if len({msg_a, msg_b, msg_c, msg_d}) != 4:
            raise RuntimeError(f"Expected 4 distinct connection save messages, got {(msg_a, msg_b, msg_c, msg_d)}")
        record(
            "cloud-sync-device-acceptance",
            f"settings.connection.saveMessage transitioned across 4 states (A/B/C/D) and persisted {memos_url}",
        )

        settings_close_snap = cua.snapshot(qa_pid, settings_wid)
        close_btn = next((r for r in settings_close_snap.rows if r["subrole"] == "AXCloseButton"), None)
        if close_btn:
            cua.click(qa_pid, settings_wid, close_btn["token"])
        else:
            cua.hotkey(qa_pid, settings_wid, ["cmd", "w"])
        poll_until(
            "Settings window closed",
            lambda: cua.find_window_with_ax_id(qa_pid, "settings.navigation.connection", layer=0, min_width=400) is None,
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
        cua.click(qa_pid, hud_wid, hud_refresh_snap.find_id("hud.refresh")["token"])

        hud_seeded_val = poll_until(
            "hud.root reflects >=2 seeded cards",
            lambda: (
                v
                if (v := inspector.semantic_value(qa_pid, "hud.root"))
                and int(parse_semantic_kv(v).get("cards", "0")) >= 2
                else None
            ),
            timeout_s=12.0,
            interval_s=0.3,
        )
        maybe_screenshot("pr4-review-hud.png", hud_wid)

        hud_snap_seeded = cua.snapshot(qa_pid, hud_wid)
        cua.click(qa_pid, hud_wid, hud_snap_seeded.find_id("hud.section.unplaced")["token"])
        poll_until(
            "hud.root switched to section=unplaced",
            lambda: parse_semantic_kv(inspector.semantic_value(qa_pid, "hud.root")).get("section") == "unplaced",
            timeout_s=8.0,
        )

        def find_hud_picker_option() -> WindowSnapshot | None:
            s = cua.snapshot(qa_pid, hud_wid)
            return s if s.find_id("hud.placePicker.option.project/paper-02") else None

        poll_until(
            f"hud.record.{clip_a} visible in Unplaced",
            lambda: f"hud.record.{clip_a}" in inspector.collect_id_map(qa_pid),
            timeout_s=10.0,
        )
        unplaced_view_snap = cua.snapshot(qa_pid, hud_wid)
        search_field = unplaced_view_snap.find_id("hud.search")
        hk_res = cua.hotkey(
            qa_pid,
            hud_wid,
            ["cmd", "p"],
            element_token=search_field["token"] if search_field else None,
        )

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
                        lambda: cua.find_window_with_ax_id(qa_pid, "hud.settings", layer=3, min_width=300) is None,
                        timeout_s=5.0,
                    )
                open_tray_and_click("tray.toggleHUD")
                reopened_hud, re_snap = poll_until(
                    "HUD reopened with key focus",
                    lambda: cua.find_window_with_ax_id(qa_pid, "hud.section.unplaced", layer=3, min_width=300),
                    timeout_s=8.0,
                )
                hud_wid = int(reopened_hud["window_id"])
                cua.click(qa_pid, hud_wid, re_snap.find_id("hud.section.unplaced")["token"])
                poll_until(
                    f"hud.record.{clip_a} visible after reopen",
                    lambda: f"hud.record.{clip_a}" in inspector.collect_id_map(qa_pid),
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
        record(
            "places-hud-interactive-acceptance",
            f"hud.root={hud_seeded_val}; placed and removed {clip_a} via pure AXID HUD picker and chip",
        )

        close_hud_btn = cua.snapshot(qa_pid, hud_wid).find_id("hud.close")
        if close_hud_btn:
            cua.click(qa_pid, hud_wid, close_hud_btn["token"])
            poll_until(
                "HUD hidden before Library step",
                lambda: cua.find_window_with_ax_id(qa_pid, "hud.settings", layer=3, min_width=300) is None,
                timeout_s=5.0,
            )

        open_tray_and_click("tray.openLibrary")
        lib_win, _ = poll_until(
            "Library window with library.toolbar.refresh visible",
            lambda: cua.find_window_with_ax_id(qa_pid, "library.toolbar.refresh", layer=0, min_width=500, max_elements=800),
            timeout_s=12.0,
        )
        lib_wid = int(lib_win["window_id"])

        lib_root_val = poll_until(
            "library.root semantic AXValue present",
            lambda: inspector.semantic_value(qa_pid, "library.root"),
            timeout_s=10.0,
        )
        lib_kv = parse_semantic_kv(lib_root_val)
        if lib_kv.get("scope") != "all" or lib_kv.get("layout") != "bentoCards":
            raise RuntimeError(f"Unexpected initial library.root semantic value: {lib_root_val!r}")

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

        dock_val = poll_until(
            "library.handoffDock semantic AXValue selected=2;compareEnabled=true",
            lambda: (
                v
                if (v := inspector.semantic_value(qa_pid, "library.handoffDock")) == "selected=2;compareEnabled=true"
                else None
            ),
            timeout_s=8.0,
        )
        dock_snap = poll_until(
            "library.handoffDock.place visible",
            lambda: s if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).find_id("library.handoffDock.place") else None,
            timeout_s=8.0,
        )
        cua.click(qa_pid, lib_wid, dock_snap.find_id("library.handoffDock.place")["token"])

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
        poll_until(
            "library.card.place and library.inspector.place AXIDs visible",
            lambda: (
                (ids := inspector.collect_id_map(qa_pid))
                and f"library.card.place.{clip_a}.project/paper-02" in ids
                and f"library.inspector.place.{clip_a}.project/paper-02" in ids
            ),
            timeout_s=10.0,
        )

        del_btn_snap = poll_until(
            "library.inspector.delete visible",
            lambda: s if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).find_id("library.inspector.delete") else None,
            timeout_s=8.0,
        )
        cua.click(qa_pid, lib_wid, del_btn_snap.find_id("library.inspector.delete")["token"])
        del_confirm_snap = poll_until(
            "library.deleteConfirm bar and cancel/confirm buttons visible",
            lambda: (
                s
                if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).find_id("library.deleteConfirm.cancel")
                and s.find_id("library.deleteConfirm.confirm")
                and "library.deleteConfirm" in inspector.collect_id_map(qa_pid)
                else None
            ),
            timeout_s=8.0,
        )
        cua.click(qa_pid, lib_wid, del_confirm_snap.find_id("library.deleteConfirm.cancel")["token"])
        poll_until(
            "library.deleteConfirm dismissed",
            lambda: "library.deleteConfirm" not in inspector.collect_id_map(qa_pid),
            timeout_s=8.0,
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
        clear_snap = cua.snapshot(qa_pid, lib_wid, max_elements=800)
        if clear_btn := clear_snap.find_id("library.handoffDock.clear"):
            cua.click(qa_pid, lib_wid, clear_btn["token"])
        record(
            "library-batch-place-and-inline-metadata",
            f"dock={dock_val}; batch placed {clip_a}+{clip_b} via pure AXID; verified deleteConfirm; updated title='{edited_title}' color=blue",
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
            open_tray_and_click("tray.quickCapture")
            qc_win, qc_snap = poll_until(
                "QuickCapture panel with quickCapture.pasteImage visible",
                lambda: cua.find_window_with_ax_id(qa_pid, "quickCapture.pasteImage", min_width=240),
                timeout_s=10.0,
            )
            qc_wid = int(qc_win["window_id"])
            qc_before_val = poll_until(
                "quickCapture.panel semantic AXValue before paste",
                lambda: inspector.semantic_value(qa_pid, "quickCapture.panel"),
                timeout_s=6.0,
            )
            if parse_semantic_kv(qc_before_val).get("hasOriginal") != "false":
                raise RuntimeError(f"Expected quickCapture.panel hasOriginal=false before paste, got {qc_before_val!r}")

            paste_res = cua.click(qa_pid, qc_wid, qc_snap.find_id("quickCapture.pasteImage")["token"])

            try:
                save_clip_snap = poll_until(
                    "quickCapture.save enabled and quickCapture.panel hasOriginal=true",
                    lambda: (
                        s
                        if parse_semantic_kv(inspector.semantic_value(qa_pid, "quickCapture.panel")).get("hasOriginal") == "true"
                        and (s := cua.snapshot(qa_pid, qc_wid)).find_id("quickCapture.save")
                        and s.find_id("quickCapture.save").get("enabled") is True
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
            qc_after_val = inspector.semantic_value(qa_pid, "quickCapture.panel")
            cua.click(qa_pid, qc_wid, save_clip_snap.find_id("quickCapture.save")["token"])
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

        if ref_btn := cua.snapshot(qa_pid, lib_wid, max_elements=800).find_id("library.toolbar.refresh"):
            cua.click(qa_pid, lib_wid, ref_btn["token"])

        orig_card_snap = poll_until(
            f"library.card.check.{orig_clip_id} visible",
            lambda: s if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).find_id(f"library.card.check.{orig_clip_id}") else None,
            timeout_s=12.0,
            interval_s=0.3,
        )
        if not orig_card_snap.find_id("library.inspector.exportOriginal"):
            if all_scope_btn := orig_card_snap.find_id("library.scope.all"):
                cua.click(qa_pid, lib_wid, all_scope_btn["token"])

        poll_until(
            "library.inspector.exportOriginal enabled",
            lambda: (
                s
                if (s := cua.snapshot(qa_pid, lib_wid, max_elements=800)).find_id("library.inspector.exportOriginal")
                and s.find_id("library.inspector.exportOriginal").get("enabled") is True
                else None
            ),
            timeout_s=10.0,
        )
        record(
            "general-inspiration-original",
            f"quickCapture.panel={qc_before_val}->{qc_after_val}; clip={orig_clip_id} sha256={actual_sha[:16]} exportOriginal=enabled",
        )

        if hud_close_after_qc := cua.find_window_with_ax_id(qa_pid, "hud.close", layer=3, min_width=300):
            cua.click(qa_pid, int(hud_close_after_qc[0]["window_id"]), hud_close_after_qc[1].find_id("hud.close")["token"])

        time.sleep(1.1)
        mcp_client = PersistentMCPClient(cli_bin, data_dir, memos_url, run_token)
        init_res = mcp_client.rpc(
            "initialize",
            {
                "protocolVersion": "2025-06-18",
                "capabilities": {},
                "clientInfo": {"name": "macos-gui-e2e", "version": "1.0"},
            },
        )
        if init_res.get("protocolVersion") != "2025-06-18":
            raise RuntimeError(f"Unexpected MCP protocolVersion: {init_res}")

        agent_note_text = "Live MCP follow-up note synced to Library"
        agent_create = mcp_client.call_tool(
            "create_snippet",
            {
                "text": "Agent-created claim clip for live macOS GUI sync and active reading verification.",
                "title": "Agent Live Sync Claim",
                "snippet_role": "claim",
                "links": [
                    {
                        "target_id": clip_a,
                        "kind": "contradicts",
                        "rationale": "Conflicts with Alpha claim for live tension view",
                    }
                ],
                "tags": ["project/paper-02"],
            },
        )
        if agent_create.get("isError") is not False:
            raise RuntimeError(f"MCP create_snippet failed: {agent_create}")
        agent_clip_id = str(agent_create["structuredContent"]["id"])

        graph_res = mcp_client.call_tool(
            "apply_knowledge_graph",
            {"set_roles": [{"clip_id": clip_a, "role": "claim"}]},
        )
        if graph_res.get("isError") is not False:
            raise RuntimeError(f"MCP apply_knowledge_graph failed: {graph_res}")

        note_res = mcp_client.call_tool(
            "append_snippet_note",
            {"id": agent_clip_id, "note": agent_note_text, "author": "e2e-agent"},
        )
        if note_res.get("isError") is not False:
            raise RuntimeError(f"MCP append_snippet_note failed: {note_res}")

        if ref_btn := cua.snapshot(qa_pid, lib_wid, max_elements=800).find_id("library.toolbar.refresh"):
            cua.click(qa_pid, lib_wid, ref_btn["token"])

        poll_until(
            f"Agent clip {agent_clip_id} and role badge appear in Library",
            lambda: (
                (ids := inspector.collect_id_map(qa_pid))
                and f"library.card.{agent_clip_id}" in ids
                and f"library.card.role.{agent_clip_id}" in ids
            ),
            timeout_s=15.0,
            interval_s=0.3,
        )
        all_scope_snap = cua.snapshot(qa_pid, lib_wid, max_elements=800)
        if all_btn := all_scope_snap.find_id("library.scope.all"):
            cua.click(qa_pid, lib_wid, all_btn["token"])

        inspector_sync_snap = poll_until(
            "Inspector shows agent clip role pill, knowledge links, and synced MCP note",
            lambda: (
                s
                if (ids := inspector.collect_id_map(qa_pid))
                and "library.inspector.rolePill" in ids
                and "library.inspector.knowledgeLinks" in ids
                and (s := cua.snapshot(qa_pid, lib_wid, max_elements=900)).find_id_prefix("library.inspector.link.focus.")
                and agent_note_text in s.tree_markdown
                else None
            ),
            timeout_s=12.0,
            interval_s=0.3,
        )
        link_buttons = inspector_sync_snap.find_id_prefix("library.inspector.link.focus.")
        maybe_screenshot("pr4-review-library-bento.png", lib_wid)
        record(
            "agent-to-app-sync",
            f"agentClip={agent_clip_id}; card+role+link({link_buttons[0]['ax_id']})+note verified in Library",
        )

        tensions_btn_snap = cua.snapshot(qa_pid, lib_wid, max_elements=900)
        cua.click(qa_pid, lib_wid, tensions_btn_snap.find_id("library.scope.tensions")["token"])
        tensions_root_val = poll_until(
            "library.root switched to scope=tensions with tensions>=1",
            lambda: (
                v
                if (v := inspector.semantic_value(qa_pid, "library.root"))
                and parse_semantic_kv(v).get("scope") == "tensions"
                and int(parse_semantic_kv(v).get("tensions", "0")) >= 1
                and "library.tensionsBanner" in inspector.collect_id_map(qa_pid)
                else None
            ),
            timeout_s=10.0,
        )

        strip_btn_snap = cua.snapshot(qa_pid, lib_wid, max_elements=900)
        cua.click(qa_pid, lib_wid, strip_btn_snap.find_id("library.layout.readingStrip")["token"])
        strip_root_val = poll_until(
            "library.root switched to layout=readingStrip",
            lambda: (
                v
                if (v := inspector.semantic_value(qa_pid, "library.root"))
                and parse_semantic_kv(v).get("layout") == "readingStrip"
                and "library.readingStrip" in inspector.collect_id_map(qa_pid)
                else None
            ),
            timeout_s=10.0,
        )

        expand_snap = poll_until(
            "library.readingStrip.expandAll visible",
            lambda: s if (s := cua.snapshot(qa_pid, lib_wid, max_elements=900)).find_id("library.readingStrip.expandAll") else None,
            timeout_s=8.0,
        )
        cua.click(qa_pid, lib_wid, expand_snap.find_id("library.readingStrip.expandAll")["token"])
        poll_until(
            "Reading Strip expanded rows visible",
            lambda: any(".expanded." in k for k in inspector.collect_id_map(qa_pid)),
            timeout_s=8.0,
        )
        maybe_screenshot("pr4-review-reading-strip.png", lib_wid)

        back_snap = cua.snapshot(qa_pid, lib_wid, max_elements=900)
        cua.click(qa_pid, lib_wid, back_snap.find_id("library.scope.all")["token"])
        bento_snap = poll_until(
            "library.layout.bentoCards visible",
            lambda: s if (s := cua.snapshot(qa_pid, lib_wid, max_elements=900)).find_id("library.layout.bentoCards") else None,
            timeout_s=8.0,
        )
        cua.click(qa_pid, lib_wid, bento_snap.find_id("library.layout.bentoCards")["token"])
        poll_until(
            "Library returned to scope=all;layout=bentoCards",
            lambda: (
                (kv := parse_semantic_kv(inspector.semantic_value(qa_pid, "library.root")))
                and kv.get("scope") == "all"
                and kv.get("layout") == "bentoCards"
            ),
            timeout_s=8.0,
        )

        cur_lib = cua.snapshot(qa_pid, lib_wid, max_elements=900)
        if clear_existing := cur_lib.find_id("library.handoffDock.clear"):
            cua.click(qa_pid, lib_wid, clear_existing["token"])
            poll_until(
                "Library selection cleared before compare bench",
                lambda: parse_semantic_kv(inspector.semantic_value(qa_pid, "library.root")).get("selected") == "0",
                timeout_s=6.0,
            )

        for target_clip in (agent_clip_id, clip_a):
            chk_snap = poll_until(
                f"library.card.check.{target_clip} clickable",
                lambda tc=target_clip: s if (s := cua.snapshot(qa_pid, lib_wid, max_elements=900)).find_id(f"library.card.check.{tc}") else None,
                timeout_s=8.0,
            )
            cua.click(qa_pid, lib_wid, chk_snap.find_id(f"library.card.check.{target_clip}")["token"])

        compare_btn_snap = poll_until(
            "library.handoffDock.compare enabled with selected=2",
            lambda: (
                s
                if inspector.semantic_value(qa_pid, "library.handoffDock") == "selected=2;compareEnabled=true"
                and (s := cua.snapshot(qa_pid, lib_wid, max_elements=900)).find_id("library.handoffDock.compare")
                else None
            ),
            timeout_s=8.0,
        )
        cua.click(qa_pid, lib_wid, compare_btn_snap.find_id("library.handoffDock.compare")["token"])

        bench_val = poll_until(
            "library.compareBench open with semantic AXValue and 2 columns",
            lambda: (
                v
                if (ids := inspector.collect_id_map(qa_pid))
                and (v := (ids.get("library.compareBench") or {}).get("semantic_value")) == "items=2;tab=synthesis"
                and parse_semantic_kv((ids.get("library.root") or {}).get("semantic_value")).get("compare") == "2"
                and f"library.compareBench.column.{agent_clip_id}" in ids
                and f"library.compareBench.column.{clip_a}" in ids
                else None
            ),
            timeout_s=10.0,
        )
        maybe_screenshot("pr4-review-compare-bench.png", lib_wid)

        bench_close_snap = poll_until(
            "library.compareBench.close visible",
            lambda: s if (s := cua.snapshot(qa_pid, lib_wid, max_elements=900)).find_id("library.compareBench.close") else None,
            timeout_s=8.0,
        )
        cua.click(qa_pid, lib_wid, bench_close_snap.find_id("library.compareBench.close")["token"])
        poll_until(
            "Compare Bench closed",
            lambda: parse_semantic_kv(inspector.semantic_value(qa_pid, "library.root")).get("compare") == "0",
            timeout_s=8.0,
        )
        if clear_after_cmp := cua.snapshot(qa_pid, lib_wid, max_elements=900).find_id("library.handoffDock.clear"):
            cua.click(qa_pid, lib_wid, clear_after_cmp["token"])
        record(
            "active-reading-views",
            f"tensions={tensions_root_val} | readingStrip={strip_root_val} | compareBench={bench_val}",
        )

        open_tray_and_click("tray.toggleHUD")
        re_hud_win, re_hud_snap = poll_until(
            "HUD reopened to open Settings",
            lambda: cua.find_window_with_ax_id(qa_pid, "hud.settings", layer=3, min_width=300),
            timeout_s=10.0,
        )
        cua.click(qa_pid, int(re_hud_win["window_id"]), re_hud_snap.find_id("hud.settings")["token"])

        ai_settings_win, ai_settings_snap = poll_until(
            "Settings window reopened with settings.navigation.agents",
            lambda: cua.find_window_with_ax_id(qa_pid, "settings.navigation.agents", layer=0, min_width=400),
            timeout_s=10.0,
        )
        ai_settings_wid = int(ai_settings_win["window_id"])
        cua.click(qa_pid, ai_settings_wid, ai_settings_snap.find_id("settings.navigation.agents")["token"])

        ai_init_status = poll_until(
            "Settings AI Access semantic values visible",
            lambda: (
                (ai_v, path_v)
                if (ids := inspector.collect_id_map(qa_pid))
                and (ai_v := (ids.get("settings.aiAccessStatus") or {}).get("semantic_value")) == "mode=read_write;envManaged=false"
                and (path_v := (ids.get("settings.cliPathStatus") or {}).get("semantic_value"))
                and "settings.aiAccessMode" in ids
                and "settings.cliPathInstall" in ids
                else None
            ),
            timeout_s=10.0,
        )
        ai_val_before, cli_path_val = ai_init_status
        if not re.fullmatch(r"installed=(?:true|false);onPath=(?:true|false);conflict=(?:true|false)", cli_path_val):
            raise RuntimeError(f"Unexpected settings.cliPathStatus semantic value: {cli_path_val!r}")
        maybe_screenshot("pr4-review-settings-ai-access.png", ai_settings_wid)

        def click_ai_access_segment(index: int) -> None:
            seg_snap = poll_until(
                "AI access segmented control buttons visible",
                lambda: (
                    segs
                    if len(segs := cua.snapshot(qa_pid, ai_settings_wid).find_by_subrole("AXSegment", role="AXRadioButton")) == 2
                    else None
                ),
                timeout_s=8.0,
            )
            cua.click(qa_pid, ai_settings_wid, seg_snap[index]["token"])

        click_ai_access_segment(0)
        ro_status_val = poll_until(
            "settings.aiAccessStatus transitioned to mode=read_only;envManaged=false",
            lambda: (
                v
                if (v := inspector.semantic_value(qa_pid, "settings.aiAccessStatus")) == "mode=read_only;envManaged=false"
                else None
            ),
            timeout_s=8.0,
        )

        ro_mcp_res = mcp_client.call_tool(
            "append_snippet_note",
            {"id": agent_clip_id, "note": "Blocked while GUI read_only", "author": "e2e-agent"},
        )
        if ro_mcp_res.get("isError") is not True:
            raise RuntimeError(f"Expected MCP read_only rejection without restart, got: {ro_mcp_res}")
        ro_mcp_err = json.loads(ro_mcp_res["content"][0]["text"])
        if (ro_mcp_err.get("error") or {}).get("code") != "read_only_denied":
            raise RuntimeError(f"Expected read_only_denied error code, got: {ro_mcp_err}")

        click_ai_access_segment(1)
        rw_status_val = poll_until(
            "settings.aiAccessStatus transitioned back to mode=read_write;envManaged=false",
            lambda: (
                v
                if (v := inspector.semantic_value(qa_pid, "settings.aiAccessStatus")) == "mode=read_write;envManaged=false"
                else None
            ),
            timeout_s=8.0,
        )

        rw_note_text = "Allowed after GUI switched back to read_write"
        rw_mcp_res = mcp_client.call_tool(
            "append_snippet_note",
            {"id": agent_clip_id, "note": rw_note_text, "author": "e2e-agent"},
        )
        if rw_mcp_res.get("isError") is not False:
            raise RuntimeError(f"Expected MCP write to succeed after read_write toggle, got: {rw_mcp_res}")
        if not any(rw_note_text in str(n.get("content", "")) for n in rw_mcp_res["structuredContent"].get("notes") or []):
            raise RuntimeError(f"Expected appended note after read_write toggle, got: {rw_mcp_res}")

        record(
            "live-gui-read-only-toggle-and-mcp-enforcement",
            f"aiAccess={ai_val_before}->{ro_status_val}(read_only_denied)->{rw_status_val}(write_ok); cliPath={cli_path_val}",
        )

        if not press_pid_status_item(qa_pid):
            raise RuntimeError(f"Failed to AXPress QA NSStatusItem for pid={qa_pid}")

        def read_live_tray() -> tuple[int, WindowSnapshot, str] | None:
            found = cua.find_window_with_ax_id(qa_pid, "tray.openLibrary", min_layer=50, min_width=200)
            if not found:
                return None
            tw, snap = found
            if not snap.find_id("tray.quickCapture"):
                return None
            tray_val = inspector.semantic_value(qa_pid, "tray.panel")
            if not tray_val:
                return None
            return int(tw["window_id"]), snap, tray_val

        tray_wid, tray_snap, tray_val = poll_until(
            "tray.panel controls, semantic AXValue, and recent cards visible",
            read_live_tray,
            timeout_s=10.0,
        )
        tray_kv = parse_semantic_kv(tray_val)
        if int(tray_kv.get("cards", "0")) < 1 or "pending" not in tray_kv:
            raise RuntimeError(f"Unexpected tray.panel semantic AXValue: {tray_val!r}")
        tray_cards = tray_snap.find_id_prefix("tray.card.")
        if not tray_cards:
            raise RuntimeError(f"Expected at least one tray.card.<id> button in StatusTextTray; md={tray_snap.tree_markdown}")
        cua.press_key(qa_pid, tray_wid, "escape")
        try:
            poll_until(
                "tray.panel closed on Escape",
                lambda: cua.find_window_with_ax_id(qa_pid, "tray.openLibrary", min_layer=50, min_width=200) is None,
                timeout_s=3.0,
            )
        except RuntimeError:
            press_pid_status_item(qa_pid)
            poll_until(
                "tray.panel closed on second status item press",
                lambda: cua.find_window_with_ax_id(qa_pid, "tray.openLibrary", min_layer=50, min_width=200) is None,
                timeout_s=5.0,
            )
        record(
            "status-text-tray-gui",
            f"tray.panel={tray_val} cards={len(tray_cards)} openLibrary+quickCapture verified and closed",
        )

        safe_checks = e2e_trace.redact_obj(checks, extra_secrets=secrets_to_scrub)
        if args.json:
            payload: dict = {"ok": True, "suite": "macos-app-gui-e2e", "checks": safe_checks}
            if captured_screenshots:
                payload["screenshots"] = captured_screenshots
            print(json.dumps(payload, ensure_ascii=False, indent=2))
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
        if mcp_client is not None:
            mcp_client.close()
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
