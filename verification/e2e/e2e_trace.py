#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
from __future__ import annotations

import base64
from datetime import datetime, timezone
import html
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import socket
import struct
import subprocess
import sys
import time
from typing import Any, Iterable
import urllib.parse

sys.dont_write_bytecode = True

REDACTED = "[REDACTED]"
DEFAULT_CHROME_BIN = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
QA_KEYCHAIN_SERVICE = "com.codingrewind.memos.qa"
MIN_NODE_VERSION = (22, 13)
NODE_SUITES = frozenset({"chrome-extension", "antigravity-pane", "dsh-bridge"})
BROWSER_SUITES = frozenset({"chrome-extension", "antigravity-pane", "dsh-bridge"})
SAFE_SUITE_NAME_RE = re.compile(r"^[A-Za-z0-9._-]+$")

SENSITIVE_KEYS = frozenset(
    {
        "memostoken",
        "accesstoken",
        "refreshtoken",
        "password",
        "passwd",
        "secret",
        "token",
        "authorization",
        "x-sidecar-token",
        "apikey",
        "api_key",
        "access_token",
        "memos_token",
        "refresh_token",
    }
)

SENSITIVE_ENV_NAMES = (
    "CODING_REWIND_MEMOS_TOKEN",
    "ANTIGRAVITY_SIDECAR_UI_TOKEN",
    "SIDECAR_TOKEN",
    "MEMOS_E2E_TOKEN",
)

BEARER_RE = re.compile(r"(?i)(\bBearer[ \t]+)(?!\[REDACTED\])([^\s\"',;<>}\]]+)")
BASIC_AUTH_RE = re.compile(r"(?i)(\bAuthorization\s*:\s*Basic[ \t]+)(?!\[REDACTED\])([^\s\"',;<>}\]]+)")
HEADER_SECRET_RE = re.compile(r"(?i)(\b(?:X-Sidecar-Token|X-Api-Key)\s*:\s*)(?!\[REDACTED\])([^\s\"',;<>}\]]+)")
QUERY_PARAM_RE = re.compile(
    r"(?i)([?&;\s]|^)(token|access_token|refresh_token|api_key|apikey|password|passwd|secret)=(?!\[REDACTED\])([^&\s\"'<>#}\]\\]+)"
)
ENCODED_QUERY_PARAM_RE = re.compile(
    r"""(?i)((?:%3F|%26)(?:token|access_token|refresh_token|api_key|apikey|password|passwd|secret)%3D)(?:\[REDACTED\]|(?!%26|%23)[^\s"'<>)}\]])+"""
)
ENV_ASSIGN_RE = re.compile(
    r"""\b(CODING_REWIND_MEMOS_TOKEN|ANTIGRAVITY_SIDECAR_UI_TOKEN|SIDECAR_TOKEN|MEMOS_E2E_TOKEN|[A-Z][A-Z0-9_]*(?:_TOKEN|_SECRET|_PASSWORD|_API_KEY))=(?:(")(?:\\.|[^"\\])*"|(')[^']*'|(?:\[REDACTED\]|[^\s"'<>}\]\\]+))"""
)
JSON_KV_RE = re.compile(
    r'(?i)("(?:memosToken|accessToken|refreshToken|token|password|passwd|secret|authorization|x-sidecar-token|apiKey|api_key|access_token|memos_token|refresh_token)"\s*:\s*")(?!\[REDACTED\]")((?:\\.|[^"\\])+)(")'
)
ESCAPED_JSON_KV_RE = re.compile(
    r'(?i)(\\"(?:memosToken|accessToken|refreshToken|token|password|passwd|secret|authorization|x-sidecar-token|apiKey|api_key|access_token|memos_token|refresh_token)\\"\s*:\s*\\")(?!\[REDACTED\]\\")((?:[^"\\]|\\\\\\\\|\\\\\\"|\\\\[^"\\]|\\[^"\\])+)(\\")'
)
TOKEN_PREFIX_RE = re.compile(
    r"\b(?:"
    r"sk-[A-Za-z0-9_-]{8,}(?![A-Za-z0-9_-])"
    r"|whsec_[A-Za-z0-9+/=_-]{8,}(?![A-Za-z0-9+/=_-])"
    r"|ghp_[A-Za-z0-9_]{8,}(?![A-Za-z0-9_])"
    r"|gho_[A-Za-z0-9_]{8,}(?![A-Za-z0-9_])"
    r"|(?:cr-e2e|qa-dsh|qa-gui|verify-tok)-[A-Za-z0-9_-]{8,}(?![A-Za-z0-9_-])"
    r")"
)
SENSITIVE_AX_HINT_RE = re.compile(r"(?:token|password|passwd|secret)", re.IGNORECASE)
AX_MD_SENSITIVE_LINE_RE = re.compile(
    r"(?:\bAXSecureTextField\b|token|password|passwd|secret)",
    re.IGNORECASE,
)
AX_MD_VALUE_RE = re.compile(
    r"""(?i)(\b(?:AXValue|value|val)\s*=\s*)(?:("(?:\\.|[^"\\])*")|('(?:\\.|[^'\\])*'))"""
)
TEXT_ARTIFACT_SUFFIXES = frozenset({".txt", ".log", ".md", ".jsonl", ".html", ".xml", ".csv"})
IMAGE_ARTIFACT_SUFFIXES = frozenset({".png", ".jpg", ".jpeg", ".webp"})
HTML_PREVIEW_LIMIT = 65536


def collect_env_secrets() -> tuple[str, ...]:
    found: list[str] = []
    for name in SENSITIVE_ENV_NAMES:
        val = os.environ.get(name, "")
        if val and len(val) >= 4:
            found.append(val)
    return tuple(found)


def _normalize_secrets(extra_secrets: Iterable[str]) -> list[str]:
    unique: set[str] = set()
    for s in extra_secrets:
        if isinstance(s, str) and s:
            unique.add(s)
            quoted = urllib.parse.quote(s, safe="")
            if quoted:
                unique.add(quoted)
    return sorted(unique, key=len, reverse=True)


def _redact_env_assign(match: re.Match[str]) -> str:
    quote = match.group(2) or match.group(3) or ""
    return f"{match.group(1)}={quote}{REDACTED}{quote}"


def _redact_ax_md_value(match: re.Match[str]) -> str:
    quote = '"' if match.group(2) is not None else "'"
    return f"{match.group(1)}{quote}{REDACTED}{quote}"


def _redact_text_normalized(text: str, normalized_secrets: list[str]) -> str:
    if not isinstance(text, str):
        text = str(text)
    if not text:
        return ""
    out = text
    for secret in normalized_secrets:
        if secret in out:
            out = out.replace(secret, REDACTED)
    out = BEARER_RE.sub(r"\1" + REDACTED, out)
    out = BASIC_AUTH_RE.sub(r"\1" + REDACTED, out)
    out = HEADER_SECRET_RE.sub(r"\1" + REDACTED, out)
    out = QUERY_PARAM_RE.sub(r"\1\2=" + REDACTED, out)
    out = ENCODED_QUERY_PARAM_RE.sub(r"\1" + REDACTED, out)
    out = ENV_ASSIGN_RE.sub(_redact_env_assign, out)
    out = JSON_KV_RE.sub(r"\1" + REDACTED + r"\3", out)
    out = ESCAPED_JSON_KV_RE.sub(r"\1" + REDACTED + r"\3", out)
    out = TOKEN_PREFIX_RE.sub(REDACTED, out)
    return out


def redact_text(text: str, extra_secrets: Iterable[str] = ()) -> str:
    return _redact_text_normalized(text, _normalize_secrets(extra_secrets))


def redact_obj(value: Any, extra_secrets: Iterable[str] = ()) -> Any:
    secrets_list = _normalize_secrets(extra_secrets)
    return _redact_obj_inner(value, secrets_list)


def _redact_obj_inner(value: Any, secrets_list: list[str]) -> Any:
    if isinstance(value, str):
        return _redact_text_normalized(value, secrets_list)
    if isinstance(value, dict):
        result: dict[Any, Any] = {}
        for k, v in value.items():
            clean_k = _redact_text_normalized(k, secrets_list) if isinstance(k, str) else k
            if isinstance(k, str) and k.strip().lower() in SENSITIVE_KEYS:
                if isinstance(v, str):
                    result[clean_k] = REDACTED
                else:
                    result[clean_k] = _redact_obj_inner(v, secrets_list)
            else:
                result[clean_k] = _redact_obj_inner(v, secrets_list)
        return result
    if isinstance(value, list):
        return [_redact_obj_inner(item, secrets_list) for item in value]
    if isinstance(value, tuple):
        return tuple(_redact_obj_inner(item, secrets_list) for item in value)
    return value


def _is_sensitive_ax_node(node: dict[str, Any]) -> bool:
    for role_field in ("role", "AXRole", "subrole", "AXSubrole"):
        if str(node.get(role_field) or "") == "AXSecureTextField":
            return True
    for field in (
        "identifier",
        "AXIdentifier",
        "ax_id",
        "accessibility_id",
        "accessibilityIdentifier",
        "title",
        "AXTitle",
        "label",
        "description",
        "AXDescription",
    ):
        raw = node.get(field)
        if isinstance(raw, str) and SENSITIVE_AX_HINT_RE.search(raw):
            return True
    return False


def _redact_ax_markdown(markdown: str, secrets_list: list[str]) -> str:
    redacted_lines: list[str] = []
    for line in markdown.splitlines():
        clean_line = _redact_text_normalized(line, secrets_list)
        if AX_MD_SENSITIVE_LINE_RE.search(clean_line):
            clean_line = AX_MD_VALUE_RE.sub(_redact_ax_md_value, clean_line)
        redacted_lines.append(clean_line)
    return "\n".join(redacted_lines)


def redact_ax_tree(node: Any, extra_secrets: Iterable[str] = ()) -> Any:
    secrets_list = _normalize_secrets(extra_secrets)
    return _redact_ax_tree_inner(node, secrets_list)


def _redact_ax_tree_inner(node: Any, secrets_list: list[str]) -> Any:
    if isinstance(node, str):
        return _redact_text_normalized(node, secrets_list)
    if isinstance(node, list):
        return [_redact_ax_tree_inner(item, secrets_list) for item in node]
    if isinstance(node, tuple):
        return tuple(_redact_ax_tree_inner(item, secrets_list) for item in node)
    if isinstance(node, dict):
        sensitive_node = _is_sensitive_ax_node(node)
        out: dict[Any, Any] = {}
        for k, v in node.items():
            clean_k = _redact_text_normalized(k, secrets_list) if isinstance(k, str) else k
            if sensitive_node and k in ("value", "AXValue") and v is not None:
                out[clean_k] = REDACTED
            elif k == "tree_markdown" and isinstance(v, str):
                out[clean_k] = _redact_ax_markdown(v, secrets_list)
            elif isinstance(k, str) and k.strip().lower() in SENSITIVE_KEYS and isinstance(v, str):
                out[clean_k] = REDACTED
            else:
                out[clean_k] = _redact_ax_tree_inner(v, secrets_list)
        return out
    return node


def guard_not_system_temp(path: Path) -> Path:
    resolved = Path(path).expanduser().resolve()
    forbidden_roots = {
        (Path("/") / "tmp").resolve(),
        (Path("/") / "private" / "tmp").resolve(),
    }
    for forbidden in forbidden_roots:
        if resolved == forbidden or resolved.is_relative_to(forbidden):
            raise ValueError(f"Refusing to write failure bundle under system temp directory: {resolved}")
    return resolved


def _validate_suite_name(name: str) -> str:
    if not isinstance(name, str) or not name or name in (".", "..") or not SAFE_SUITE_NAME_RE.fullmatch(name):
        raise ValueError(f"Invalid suite name for failure bundle: {name!r}")
    return name


def _safe_rel_href(bundle_path: Path, asset_path: Path) -> str:
    rel = asset_path.relative_to(bundle_path)
    encoded = "/".join(urllib.parse.quote(part, safe="") for part in rel.parts)
    return f"./{encoded}"


def _merge_trace_dicts(existing: dict[str, Any], incoming: dict[str, Any]) -> dict[str, Any]:
    merged: dict[str, Any] = dict(existing)
    for k, v in incoming.items():
        if k not in merged or merged[k] in (None, "", []):
            merged[k] = v
        elif k == "steps" and isinstance(merged[k], list) and not merged[k] and isinstance(v, list):
            merged[k] = v
        elif k in ("stdout", "stderr") and not merged.get(k) and v:
            merged[k] = v
    return merged


def _redact_existing_suite_files(
    suite_dir: Path,
    bundle_path: Path,
    secrets_list: list[str],
) -> tuple[list[Path], list[Path]]:
    resolved_bundle = bundle_path.resolve()
    screenshots: list[Path] = []
    extra_text_files: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(suite_dir, followlinks=False):
        dp = Path(dirpath)
        kept_dirs: list[str] = []
        for dirname in sorted(dirnames):
            sub = dp / dirname
            if sub.is_symlink():
                continue
            if not sub.resolve().is_relative_to(resolved_bundle):
                continue
            kept_dirs.append(dirname)
        dirnames[:] = kept_dirs

        for filename in sorted(filenames):
            path = dp / filename
            if path.is_symlink() or not path.is_file():
                continue
            if not path.resolve().is_relative_to(resolved_bundle):
                continue
            suffix = path.suffix.lower()
            if suffix in IMAGE_ARTIFACT_SUFFIXES:
                screenshots.append(path)
                continue
            if path.name == "trace.json" and path.parent == suite_dir:
                continue
            if suffix == ".json":
                raw = path.read_text(encoding="utf-8", errors="replace")
                try:
                    parsed = json.loads(raw)
                except json.JSONDecodeError:
                    path.write_text(_redact_text_normalized(raw, secrets_list), encoding="utf-8")
                else:
                    if "ax" in path.name.lower() or "window" in path.name.lower():
                        sanitized = _redact_ax_tree_inner(parsed, secrets_list)
                    else:
                        sanitized = _redact_obj_inner(parsed, secrets_list)
                    path.write_text(json.dumps(sanitized, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
                extra_text_files.append(path)
            elif suffix in TEXT_ARTIFACT_SUFFIXES:
                raw = path.read_text(encoding="utf-8", errors="replace")
                path.write_text(_redact_text_normalized(raw, secrets_list), encoding="utf-8")
                extra_text_files.append(path)
    return screenshots, extra_text_files


def _render_report_html(
    bundle_path: Path,
    redacted_report: dict[str, Any],
    suite_traces: dict[str, dict[str, Any]],
    suite_screenshots: dict[str, list[Path]],
    suite_extra_files: dict[str, list[Path]],
) -> str:
    esc = lambda val: html.escape(str(val), quote=True)
    ok = bool(redacted_report.get("ok"))
    verdict = "PASS" if ok else "FAIL"
    verdict_cls = "badge-pass" if ok else "badge-fail"
    generated_at = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S UTC")
    elapsed_ms = redacted_report.get("elapsed_ms", 0)
    build_ms = redacted_report.get("qa_bundle_build_ms", 0)
    top_error = redacted_report.get("error")

    summary_rows: list[str] = []
    suites_list = redacted_report.get("suites") if isinstance(redacted_report.get("suites"), list) else []
    for item in suites_list:
        if not isinstance(item, dict):
            continue
        s_name = str(item.get("suite") or "unknown")
        s_ok = bool(item.get("ok"))
        s_badge = "badge-pass" if s_ok else "badge-fail"
        s_status = "PASS" if s_ok else "FAIL"
        s_rc = item.get("returncode", "")
        s_checks = item.get("checks")
        s_check_count = len(s_checks) if isinstance(s_checks, list) else 0
        s_elapsed = item.get("elapsed_ms", 0)
        s_err = item.get("error") or ""
        summary_rows.append(
            "<tr>"
            f"<td><a href=\"#suite-{esc(s_name)}\">{esc(s_name)}</a></td>"
            f"<td><span class=\"badge {s_badge}\">{esc(s_status)}</span></td>"
            f"<td>{esc(s_rc)}</td>"
            f"<td>{esc(s_check_count)}</td>"
            f"<td>{esc(s_elapsed)} ms</td>"
            f"<td class=\"mono\">{esc(s_err)}</td>"
            "</tr>"
        )

    suite_sections: list[str] = []
    ordered_names: list[str] = []
    for item in suites_list:
        if isinstance(item, dict) and item.get("suite"):
            name = str(item["suite"])
            if name not in ordered_names:
                ordered_names.append(name)
    for name in suite_traces:
        if name not in ordered_names:
            ordered_names.append(name)

    for s_name in ordered_names:
        trace = suite_traces.get(s_name, {})
        s_ok = bool(trace.get("ok"))
        s_badge = "badge-pass" if s_ok else "badge-fail"
        s_status = "PASS" if s_ok else "FAIL"
        parts: list[str] = [
            f"<section class=\"suite-card\" id=\"suite-{esc(s_name)}\">",
            f"<h2>{esc(s_name)} <span class=\"badge {s_badge}\">{esc(s_status)}</span></h2>",
        ]
        if trace.get("error"):
            parts.append(f"<div class=\"error-box\"><pre>{esc(trace['error'])}</pre></div>")

        steps = trace.get("steps")
        if isinstance(steps, list) and steps:
            step_rows: list[str] = []
            for idx, st in enumerate(steps, start=1):
                if isinstance(st, dict):
                    st_name = st.get("name") or f"step-{idx}"
                    raw_status = str(st.get("status") or "").strip().lower()
                    if not raw_status:
                        if st.get("ok") is True:
                            raw_status = "pass"
                        elif st.get("ok") is False:
                            raw_status = "fail"
                    st_status = raw_status
                    st_cls = "badge-pass" if st_status == "pass" else ("badge-fail" if st_status == "fail" else "badge-warn")
                    st_detail = st.get("detail") or ""
                    step_rows.append(
                        "<tr>"
                        f"<td>{idx}</td>"
                        f"<td class=\"mono\">{esc(st_name)}</td>"
                        f"<td><span class=\"badge {st_cls}\">{esc(st_status or 'info')}</span></td>"
                        f"<td class=\"mono\">{esc(st_detail)}</td>"
                        "</tr>"
                    )
                else:
                    step_rows.append(f"<tr><td>{idx}</td><td colspan=\"3\" class=\"mono\">{esc(st)}</td></tr>")
            parts.append(
                "<h3>Step Timeline</h3>"
                "<table><thead><tr><th>#</th><th>Step</th><th>Status</th><th>Detail</th></tr></thead>"
                f"<tbody>{''.join(step_rows)}</tbody></table>"
            )

        shots = suite_screenshots.get(s_name, [])
        if shots:
            shot_html: list[str] = ["<h3>Screenshots</h3><div class=\"gallery\">"]
            for shot_path in shots:
                rel_display = shot_path.relative_to(bundle_path).as_posix()
                rel_url = _safe_rel_href(bundle_path, shot_path)
                shot_html.append(
                    "<figure>"
                    f"<a href=\"{esc(rel_url)}\"><img src=\"{esc(rel_url)}\" alt=\"{esc(rel_display)}\" /></a>"
                    f"<figcaption class=\"mono\">{esc(rel_display)}</figcaption>"
                    "</figure>"
                )
            shot_html.append("</div>")
            parts.append("".join(shot_html))

        trace_json_preview = json.dumps(trace, ensure_ascii=False, indent=2)
        if len(trace_json_preview) > HTML_PREVIEW_LIMIT:
            trace_json_preview = trace_json_preview[:HTML_PREVIEW_LIMIT] + "\n... [truncated in HTML; see full trace.json]"
        parts.append(
            "<details open>"
            f"<summary>trace.json ({esc(s_name)})</summary>"
            f"<pre>{esc(trace_json_preview)}</pre>"
            "</details>"
        )

        for extra_file in suite_extra_files.get(s_name, []):
            rel = extra_file.relative_to(bundle_path).as_posix()
            raw_preview = extra_file.read_text(encoding="utf-8", errors="replace")
            if len(raw_preview) > HTML_PREVIEW_LIMIT:
                raw_preview = raw_preview[:HTML_PREVIEW_LIMIT] + f"\n... [truncated in HTML; see full {rel}]"
            parts.append(
                "<details>"
                f"<summary>{esc(rel)}</summary>"
                f"<pre>{esc(raw_preview)}</pre>"
                "</details>"
            )

        parts.append("</section>")
        suite_sections.append("\n".join(parts))

    top_error_html = f"<div class=\"error-box\"><pre>{esc(top_error)}</pre></div>" if top_error else ""
    summary_json_preview = json.dumps(redacted_report, ensure_ascii=False, indent=2)
    return "\n".join(
        [
            "<!doctype html>",
            "<html lang=\"en\">",
            "<head>",
            "<meta charset=\"utf-8\" />",
            "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\" />",
            f"<title>Coding Rewind E2E Trace Report ({esc(verdict)})</title>",
            "<style>",
            ":root { color-scheme: light dark; --bg: #0f1115; --card: #171a21; --fg: #e8ecf2; --muted: #98a2b3; --border: #2a303c; --pass: #16a34a; --fail: #dc2626; --warn: #d97706; }",
            "@media (prefers-color-scheme: light) { :root { --bg: #f6f8fa; --card: #ffffff; --fg: #111827; --muted: #4b5563; --border: #d1d5db; } }",
            "body { font-family: -apple-system, BlinkMacSystemFont, 'SF Pro Text', 'Segoe UI', sans-serif; background: var(--bg); color: var(--fg); margin: 0; padding: 24px; line-height: 1.5; }",
            "main { max-width: 1120px; margin: 0 auto; }",
            "header { display: flex; flex-wrap: wrap; align-items: baseline; justify-content: space-between; gap: 12px; border-bottom: 1px solid var(--border); padding-bottom: 16px; margin-bottom: 20px; }",
            "h1 { margin: 0; font-size: 22px; }",
            "h2 { margin: 0 0 12px; font-size: 18px; }",
            "h3 { margin: 16px 0 8px; font-size: 14px; color: var(--muted); text-transform: uppercase; letter-spacing: 0.04em; }",
            ".meta { color: var(--muted); font-size: 13px; }",
            ".badge { display: inline-block; padding: 2px 8px; border-radius: 999px; font-size: 12px; font-weight: 600; color: #fff; }",
            ".badge-pass { background: var(--pass); }",
            ".badge-fail { background: var(--fail); }",
            ".badge-warn { background: var(--warn); }",
            ".suite-card { background: var(--card); border: 1px solid var(--border); border-radius: 10px; padding: 18px; margin-bottom: 18px; }",
            ".error-box { background: rgba(220, 38, 38, 0.12); border: 1px solid rgba(220, 38, 38, 0.45); border-radius: 8px; padding: 12px; margin: 12px 0; overflow-x: auto; }",
            "table { width: 100%; border-collapse: collapse; margin: 12px 0; font-size: 13px; }",
            "th, td { text-align: left; padding: 8px 10px; border-bottom: 1px solid var(--border); vertical-align: top; }",
            "th { color: var(--muted); font-weight: 600; }",
            "pre { margin: 0; white-space: pre-wrap; word-break: break-word; font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; line-height: 1.45; }",
            ".mono { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; word-break: break-word; }",
            "details { border: 1px solid var(--border); border-radius: 8px; padding: 10px 12px; margin-top: 10px; }",
            "summary { cursor: pointer; font-weight: 600; font-size: 13px; }",
            "details pre { margin-top: 10px; max-height: 460px; overflow: auto; }",
            ".gallery { display: grid; grid-template-columns: repeat(auto-fit, minmax(280px, 1fr)); gap: 12px; }",
            "figure { margin: 0; border: 1px solid var(--border); border-radius: 8px; padding: 8px; }",
            "figure img { max-width: 100%; height: auto; display: block; border-radius: 4px; }",
            "figcaption { margin-top: 6px; color: var(--muted); }",
            "a { color: inherit; }",
            "</style>",
            "</head>",
            "<body>",
            "<main>",
            "<header>",
            f"<h1>Coding Rewind E2E Failure Trace <span class=\"badge {verdict_cls}\">{esc(verdict)}</span></h1>",
            f"<div class=\"meta\">Generated: {esc(generated_at)} &middot; Elapsed: {esc(elapsed_ms)} ms &middot; QA Build: {esc(build_ms)} ms</div>",
            "</header>",
            top_error_html,
            "<section class=\"suite-card\">",
            "<h2>Suites Summary</h2>",
            "<table><thead><tr><th>Suite</th><th>Status</th><th>Exit</th><th>Checks</th><th>Elapsed</th><th>Error</th></tr></thead>",
            f"<tbody>{''.join(summary_rows)}</tbody></table>",
            "<details><summary>summary.json</summary>",
            f"<pre>{esc(summary_json_preview)}</pre>",
            "</details>",
            "</section>",
            "\n".join(suite_sections),
            "</main>",
            "</body>",
            "</html>",
            "",
        ]
    )


def write_failure_bundle(
    bundle_dir: Path,
    report: dict[str, Any],
    suite_artifacts: dict[str, dict[str, Any]],
    extra_secrets: Iterable[str] = (),
) -> Path:
    bundle_path = guard_not_system_temp(Path(bundle_dir))
    suite_names: list[str] = [_validate_suite_name(name) for name in suite_artifacts.keys()]

    if bundle_path.exists():
        for name in suite_names:
            candidate_dir = bundle_path / name
            if candidate_dir.is_symlink():
                raise ValueError(f"Refusing symlinked suite directory: {candidate_dir}")
            if not candidate_dir.resolve().is_relative_to(bundle_path):
                raise ValueError(f"Suite directory escapes bundle root: {candidate_dir}")
        for child in sorted(bundle_path.iterdir()):
            if child.is_symlink():
                if child.is_dir() or child.name in suite_names or child.name in ("summary.json", "report.html"):
                    raise ValueError(f"Refusing symlink inside failure bundle: {child}")
                continue
            if child.is_dir() and child.name not in suite_names:
                _validate_suite_name(child.name)
                if not child.resolve().is_relative_to(bundle_path):
                    raise ValueError(f"Suite directory escapes bundle root: {child}")
                suite_names.append(child.name)
    else:
        for name in suite_names:
            candidate_dir = bundle_path / name
            if not candidate_dir.resolve().is_relative_to(bundle_path):
                raise ValueError(f"Suite directory escapes bundle root: {candidate_dir}")

    bundle_path.mkdir(parents=True, exist_ok=True)
    secrets_list = _normalize_secrets((*extra_secrets, *collect_env_secrets()))

    redacted_report = _redact_obj_inner(report, secrets_list)
    summary_path = bundle_path / "summary.json"
    if summary_path.is_symlink():
        raise ValueError(f"Refusing symlinked summary file: {summary_path}")
    summary_path.write_text(
        json.dumps(redacted_report, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )

    suite_traces: dict[str, dict[str, Any]] = {}
    suite_screenshots: dict[str, list[Path]] = {}
    suite_extra_files: dict[str, list[Path]] = {}

    for suite_name in suite_names:
        _validate_suite_name(suite_name)
        suite_dir = bundle_path / suite_name
        if suite_dir.is_symlink():
            raise ValueError(f"Refusing symlinked suite directory: {suite_dir}")
        if not suite_dir.resolve().is_relative_to(bundle_path):
            raise ValueError(f"Suite directory escapes bundle root: {suite_dir}")
        suite_dir.mkdir(parents=True, exist_ok=True)

        existing_trace: dict[str, Any] = {}
        trace_path = suite_dir / "trace.json"
        if trace_path.is_symlink():
            raise ValueError(f"Refusing symlinked trace file: {trace_path}")
        if trace_path.is_file():
            try:
                parsed = json.loads(trace_path.read_text(encoding="utf-8", errors="replace"))
                if isinstance(parsed, dict):
                    existing_trace = parsed
            except json.JSONDecodeError:
                existing_trace = {"raw_trace": trace_path.read_text(encoding="utf-8", errors="replace")}

        incoming = suite_artifacts.get(suite_name)
        merged = _merge_trace_dicts(existing_trace, incoming if isinstance(incoming, dict) else {})
        if "suite" not in merged:
            merged["suite"] = suite_name
        redacted_trace = _redact_obj_inner(merged, secrets_list)
        trace_path.write_text(
            json.dumps(redacted_trace, ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        suite_traces[suite_name] = redacted_trace

        screenshots, extra_files = _redact_existing_suite_files(suite_dir, bundle_path, secrets_list)
        suite_screenshots[suite_name] = screenshots
        suite_extra_files[suite_name] = extra_files

    report_html = _render_report_html(
        bundle_path,
        redacted_report,
        suite_traces,
        suite_screenshots,
        suite_extra_files,
    )
    html_path = bundle_path / "report.html"
    if html_path.is_symlink():
        raise ValueError(f"Refusing symlinked report file: {html_path}")
    html_path.write_text(report_html, encoding="utf-8")
    return bundle_path


def _apply_remaining_timeout(sock: socket.socket, deadline: float, label: str) -> None:
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        raise TimeoutError(f"Timed out {label}")
    sock.settimeout(remaining)


def _ws_recv_exact(sock: socket.socket, buf: bytearray, count: int, deadline: float) -> bytes:
    while len(buf) < count:
        _apply_remaining_timeout(sock, deadline, "reading CDP WebSocket frame")
        chunk = sock.recv(max(4096, count - len(buf)))
        if not chunk:
            raise EOFError("WebSocket connection closed while reading frame")
        buf.extend(chunk)
    data = bytes(buf[:count])
    del buf[:count]
    return data


def _ws_send_frame(sock: socket.socket, opcode: int, payload: bytes) -> None:
    mask = secrets.token_bytes(4)
    length = len(payload)
    header = bytearray([0x80 | (opcode & 0x0F)])
    if length < 126:
        header.append(0x80 | length)
    elif length < 65536:
        header.append(0x80 | 126)
        header.extend(struct.pack("!H", length))
    else:
        header.append(0x80 | 127)
        header.extend(struct.pack("!Q", length))
    header.extend(mask)
    masked = bytes(b ^ mask[i & 3] for i, b in enumerate(payload))
    sock.sendall(bytes(header) + masked)


def _ws_cdp_call(port: int, ws_path: str, method: str, params: dict[str, Any], timeout_s: float = 10.0) -> dict[str, Any]:
    deadline = time.monotonic() + timeout_s
    initial_remaining = deadline - time.monotonic()
    if initial_remaining <= 0:
        raise TimeoutError(f"Timed out before connecting for CDP method {method}")
    sock = socket.create_connection(("127.0.0.1", port), timeout=initial_remaining)
    try:
        ws_key = base64.b64encode(secrets.token_bytes(16)).decode("ascii")
        req = (
            f"GET {ws_path} HTTP/1.1\r\n"
            f"Host: 127.0.0.1:{port}\r\n"
            "Upgrade: websocket\r\n"
            "Connection: Upgrade\r\n"
            f"Sec-WebSocket-Key: {ws_key}\r\n"
            "Sec-WebSocket-Version: 13\r\n"
            "\r\n"
        ).encode("ascii")
        _apply_remaining_timeout(sock, deadline, "sending CDP WebSocket handshake")
        sock.sendall(req)

        buf = bytearray()
        while b"\r\n\r\n" not in buf:
            _apply_remaining_timeout(sock, deadline, "waiting for CDP WebSocket handshake")
            chunk = sock.recv(4096)
            if not chunk:
                raise EOFError("CDP socket closed during WebSocket handshake")
            buf.extend(chunk)
        sep = buf.index(b"\r\n\r\n")
        status_line = bytes(buf[:sep]).split(b"\r\n", 1)[0].decode("ascii", errors="replace")
        del buf[: sep + 4]
        if " 101 " not in status_line:
            raise RuntimeError(f"Unexpected CDP WebSocket handshake status: {status_line}")

        payload = json.dumps({"id": 1, "method": method, "params": params}).encode("utf-8")
        _apply_remaining_timeout(sock, deadline, f"sending CDP request {method}")
        _ws_send_frame(sock, 0x1, payload)

        fragments: list[bytes] = []
        while True:
            if time.monotonic() >= deadline:
                raise TimeoutError(f"Timed out waiting for CDP response to {method}")
            b0, b1 = _ws_recv_exact(sock, buf, 2, deadline)
            fin = bool(b0 & 0x80)
            opcode = b0 & 0x0F
            masked = bool(b1 & 0x80)
            length = b1 & 0x7F
            if length == 126:
                length = struct.unpack("!H", _ws_recv_exact(sock, buf, 2, deadline))[0]
            elif length == 127:
                length = struct.unpack("!Q", _ws_recv_exact(sock, buf, 8, deadline))[0]
            mask_key = _ws_recv_exact(sock, buf, 4, deadline) if masked else b""
            frame_data = _ws_recv_exact(sock, buf, length, deadline) if length else b""
            if masked:
                frame_data = bytes(b ^ mask_key[i & 3] for i, b in enumerate(frame_data))

            if opcode == 0x8:
                raise RuntimeError("CDP WebSocket closed before response")
            if opcode == 0x9:
                _apply_remaining_timeout(sock, deadline, "sending CDP WebSocket pong")
                _ws_send_frame(sock, 0xA, frame_data)
                continue
            if opcode == 0xA:
                continue
            if opcode in (0x0, 0x1):
                fragments.append(frame_data)
                if fin:
                    text = b"".join(fragments).decode("utf-8", errors="replace")
                    fragments.clear()
                    msg = json.loads(text)
                    if isinstance(msg, dict) and msg.get("id") == 1:
                        return msg
    finally:
        try:
            sock.close()
        except OSError:
            pass


def _probe_chrome_unpacked_extension(chrome_bin: Path, repo_root: Path) -> dict[str, Any]:
    ext_dir = (repo_root / "extensions" / "web-clipper").resolve()
    if not (ext_dir / "manifest.json").is_file():
        return {
            "name": "chrome_unpacked_extension_probe",
            "status": "fail",
            "required": True,
            "detail": f"Web Clipper manifest missing at {ext_dir}",
        }

    probe_dir = repo_root / ".build" / f"verify-doctor-{int(time.time())}-{os.getpid()}-{secrets.token_hex(3)}"
    probe_dir.mkdir(parents=True, exist_ok=True)
    active_port_file = probe_dir / "DevToolsActivePort"
    proc: subprocess.Popen[str] | None = None
    try:
        proc = subprocess.Popen(
            [
                str(chrome_bin),
                "--headless=new",
                "--no-first-run",
                "--no-default-browser-check",
                "--enable-unsafe-extension-debugging",
                f"--user-data-dir={probe_dir}",
                "--remote-debugging-port=0",
                "about:blank",
            ],
            cwd=str(repo_root),
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            text=True,
        )
        deadline = time.monotonic() + 12.0
        port = 0
        ws_path = ""
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                err_tail = (proc.stderr.read() if proc.stderr else "").strip()[:300]
                return {
                    "name": "chrome_unpacked_extension_probe",
                    "status": "fail",
                    "required": True,
                    "detail": f"Headless Chrome exited early (rc={proc.returncode}): {err_tail}",
                }
            if active_port_file.is_file():
                lines = [ln.strip() for ln in active_port_file.read_text(encoding="utf-8", errors="replace").splitlines() if ln.strip()]
                if len(lines) >= 2 and lines[0].isdigit():
                    port = int(lines[0])
                    ws_path = lines[1]
                    break
            time.sleep(0.1)

        if port <= 0 or not ws_path:
            return {
                "name": "chrome_unpacked_extension_probe",
                "status": "fail",
                "required": True,
                "detail": "Timed out waiting for Chrome DevToolsActivePort",
            }

        resp = _ws_cdp_call(port, ws_path, "Extensions.loadUnpacked", {"path": str(ext_dir)}, timeout_s=10.0)
        if resp.get("error"):
            return {
                "name": "chrome_unpacked_extension_probe",
                "status": "fail",
                "required": True,
                "detail": f"CDP Extensions.loadUnpacked failed: {resp['error']}",
            }
        ext_id = (resp.get("result") or {}).get("id")
        if not ext_id:
            return {
                "name": "chrome_unpacked_extension_probe",
                "status": "fail",
                "required": True,
                "detail": f"CDP Extensions.loadUnpacked returned no id: {resp}",
            }
        return {
            "name": "chrome_unpacked_extension_probe",
            "status": "pass",
            "required": True,
            "detail": f"Loaded unpacked extension id={ext_id} via headless Chrome CDP",
        }
    except Exception as exc:
        return {
            "name": "chrome_unpacked_extension_probe",
            "status": "fail",
            "required": True,
            "detail": f"Chrome CDP probe error: {exc}",
        }
    finally:
        if proc is not None and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=4)
            except subprocess.TimeoutExpired:
                proc.kill()
                try:
                    proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    pass
        if proc is not None and proc.stderr is not None:
            try:
                proc.stderr.close()
            except OSError:
                pass
        for _ in range(10):
            shutil.rmtree(probe_dir, ignore_errors=True)
            if not probe_dir.exists():
                break
            time.sleep(0.05)


def _check_node(required: bool) -> dict[str, Any]:
    node_bin = shutil.which("node")
    if not node_bin:
        return {
            "name": "node",
            "status": "fail" if required else "warn",
            "required": required,
            "detail": "node executable not found on PATH",
        }
    try:
        res = subprocess.run([node_bin, "--version"], capture_output=True, text=True, timeout=5)
        raw = res.stdout.strip()
        m = re.match(r"^v?(\d+)\.(\d+)(?:\.(\d+))?", raw)
        if res.returncode != 0 or not m:
            return {
                "name": "node",
                "status": "fail" if required else "warn",
                "required": required,
                "detail": f"Unable to parse node version from {node_bin}: {raw or res.stderr.strip()}",
            }
        ver = (int(m.group(1)), int(m.group(2)))
        if ver >= MIN_NODE_VERSION:
            return {
                "name": "node",
                "status": "pass",
                "required": required,
                "detail": f"{node_bin} ({raw})",
            }
        return {
            "name": "node",
            "status": "fail" if required else "warn",
            "required": required,
            "detail": f"{node_bin} ({raw}) is older than required v{MIN_NODE_VERSION[0]}.{MIN_NODE_VERSION[1]}",
        }
    except Exception as exc:
        return {
            "name": "node",
            "status": "fail" if required else "warn",
            "required": required,
            "detail": f"Failed running node --version: {exc}",
        }


def _check_openssl(required: bool) -> dict[str, Any]:
    bin_path = shutil.which("openssl")
    if not bin_path:
        return {
            "name": "openssl",
            "status": "fail" if required else "warn",
            "required": required,
            "detail": "openssl executable not found on PATH",
        }
    try:
        res = subprocess.run([bin_path, "version"], capture_output=True, text=True, timeout=5)
        if res.returncode == 0:
            return {
                "name": "openssl",
                "status": "pass",
                "required": required,
                "detail": f"{bin_path} ({res.stdout.strip()})",
            }
        return {
            "name": "openssl",
            "status": "fail" if required else "warn",
            "required": required,
            "detail": f"openssl version failed (rc={res.returncode})",
        }
    except Exception as exc:
        return {
            "name": "openssl",
            "status": "fail" if required else "warn",
            "required": required,
            "detail": f"Failed running openssl: {exc}",
        }


def _resolve_chrome_binary() -> tuple[Path | None, list[str]]:
    for env_key in ("CODING_REWIND_CHROME_BIN", "CODING_REWIND_E2E_CHROME_BIN"):
        raw = os.environ.get(env_key, "").strip()
        if raw:
            p = Path(raw).expanduser()
            if p.is_file() and os.access(p, os.X_OK):
                return p, [raw]
            return None, [f"{env_key}={raw}"]

    candidates: list[str] = [DEFAULT_CHROME_BIN]
    for exe in ("google-chrome", "chromium", "chromium-browser"):
        found = shutil.which(exe)
        if found:
            candidates.append(found)

    for candidate in candidates:
        p = Path(candidate)
        if p.is_file() and os.access(p, os.X_OK):
            return p, candidates
    return None, candidates


def _check_cua_driver(required: bool) -> dict[str, Any]:
    cua_bin = shutil.which("cua-driver")
    if not cua_bin:
        return {
            "name": "cua_driver_accessibility",
            "status": "fail" if required else "warn",
            "required": required,
            "detail": "cua-driver executable not found on PATH",
        }
    try:
        res = subprocess.run([cua_bin, "list_windows", "{}"], capture_output=True, text=True, timeout=15)
        if res.returncode != 0:
            return {
                "name": "cua_driver_accessibility",
                "status": "fail" if required else "warn",
                "required": required,
                "detail": f"cua-driver list_windows exited {res.returncode}: {(res.stderr or res.stdout).strip()[:200]}",
            }
        parsed = json.loads(res.stdout) if res.stdout.strip() else {}
        if isinstance(parsed, dict) and parsed.get("error"):
            return {
                "name": "cua_driver_accessibility",
                "status": "fail" if required else "warn",
                "required": required,
                "detail": f"cua-driver list_windows returned error: {parsed.get('error')}",
            }
        win_count = len(parsed.get("windows") or []) if isinstance(parsed, dict) else 0
        return {
            "name": "cua_driver_accessibility",
            "status": "pass",
            "required": required,
            "detail": f"{cua_bin} accessible ({win_count} windows visible)",
        }
    except Exception as exc:
        return {
            "name": "cua_driver_accessibility",
            "status": "fail" if required else "warn",
            "required": required,
            "detail": f"cua-driver list_windows failed: {exc}",
        }


def _check_cli_binary_freshness(repo_root: Path, required: bool = False) -> dict[str, Any]:
    candidates: list[Path] = []
    env_bin = os.environ.get("CODING_REWIND_E2E_CLI_BIN", "").strip()
    if env_bin:
        candidates.append(Path(env_bin).expanduser())
    candidates.extend(
        [
            repo_root / ".build" / "out" / "Products" / "Debug" / "coding-rewind",
            repo_root / ".build" / "debug" / "coding-rewind",
            repo_root / ".build" / "arm64-apple-macosx" / "debug" / "coding-rewind",
        ]
    )
    cli_path: Path | None = None
    for cand in candidates:
        if cand.is_file() and os.access(cand, os.X_OK):
            cli_path = cand
            break
    if cli_path is None:
        return {
            "name": "cli_binary_freshness",
            "status": "fail" if required else "warn",
            "required": required,
            "detail": "coding-rewind CLI binary not found (build with swift build --product coding-rewind)",
        }

    bin_mtime = cli_path.stat().st_mtime
    newest_mtime = 0.0
    newest_rel = ""
    sources_dir = repo_root / "Sources"
    if sources_dir.is_dir():
        for src in sources_dir.rglob("*.swift"):
            if not src.is_file():
                continue
            mt = src.stat().st_mtime
            if mt > newest_mtime:
                newest_mtime = mt
                newest_rel = src.relative_to(repo_root).as_posix()

    if newest_mtime > bin_mtime:
        return {
            "name": "cli_binary_freshness",
            "status": "warn",
            "required": required,
            "detail": f"{cli_path} is older than {newest_rel}; rebuild with swift build --product coding-rewind",
        }
    return {
        "name": "cli_binary_freshness",
        "status": "pass",
        "required": required,
        "detail": f"fresh: {cli_path}",
    }


def _check_antigravity_preload(required: bool = False) -> dict[str, Any]:
    candidates: list[Path] = []
    env_preload = os.environ.get("ANTIGRAVITY_SIDECAR_PRELOAD_JS", "").strip()
    if env_preload:
        candidates.append(Path(env_preload).expanduser())
    env_app_data = os.environ.get("ANTIGRAVITY_APP_DATA_DIR", "").strip()
    if env_app_data:
        candidates.append(Path(env_app_data).expanduser() / "lib" / "node_modules" / "sidecar_sdk" / "preload.js")
    candidates.append(Path.home() / ".gemini" / "antigravity" / "lib" / "node_modules" / "sidecar_sdk" / "preload.js")

    for cand in candidates:
        if cand.is_file():
            return {
                "name": "antigravity_preload_js",
                "status": "pass",
                "required": required,
                "detail": str(cand),
            }
    return {
        "name": "antigravity_preload_js",
        "status": "fail" if required else "warn",
        "required": required,
        "detail": "sidecar_sdk/preload.js not found; set ANTIGRAVITY_SIDECAR_PRELOAD_JS if needed",
    }


def _check_qa_isolation_clean(repo_root: Path) -> dict[str, Any]:
    issues: list[str] = []

    pref_dir = Path.home() / "Library" / "Preferences"
    if pref_dir.is_dir():
        leaked_plists = sorted(p.name for p in pref_dir.glob("dev.codingrewind.qa.*.plist"))
        if leaked_plists:
            issues.append(f"QA plists: {', '.join(leaked_plists)}")

    build_dir = repo_root / ".build"
    if build_dir.is_dir():
        stale_dirs = sorted(
            p.name
            for p in build_dir.glob("verify-*")
            if p.name != "verify-failures" and not p.name.startswith("verify-doctor-")
        )
        if stale_dirs:
            issues.append(f"stale .build dirs: {', '.join(stale_dirs)}")

    if sys.platform == "darwin" and shutil.which("security"):
        res = subprocess.run(
            ["security", "find-generic-password", "-s", QA_KEYCHAIN_SERVICE],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            timeout=5,
        )
        if res.returncode == 0:
            issues.append(f"keychain item present: {QA_KEYCHAIN_SERVICE}")

    if issues:
        return {
            "name": "qa_isolation_clean",
            "status": "warn",
            "required": False,
            "detail": "; ".join(issues),
        }
    return {
        "name": "qa_isolation_clean",
        "status": "pass",
        "required": False,
        "detail": "no leaked QA plists, stale .build/verify-* dirs, or QA keychain items",
    }


def run_doctor(
    selected_suites: Iterable[Any],
    repo_root: Path,
    probe_chrome: bool = True,
) -> dict[str, Any]:
    suite_names = [
        item if isinstance(item, str) else str(getattr(item, "name", item))
        for item in selected_suites
    ]
    suite_set = set(suite_names)
    resolved_root = Path(repo_root).expanduser().resolve()
    checks: list[dict[str, Any]] = []

    py_ver = f"{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}"
    py_ok = sys.version_info >= (3, 10)
    checks.append(
        {
            "name": "python3",
            "status": "pass" if py_ok else "fail",
            "required": True,
            "detail": f"{sys.executable} (Python {py_ver})",
        }
    )

    checks.append(_check_node(required=bool(suite_set & NODE_SUITES)))

    if "antigravity-pane" in suite_set:
        checks.append(_check_openssl(required=True))

    chrome_required = bool(suite_set & BROWSER_SUITES)
    chrome_bin, chrome_checked = _resolve_chrome_binary()
    if chrome_bin is not None:
        checks.append(
            {
                "name": "chrome_binary",
                "status": "pass",
                "required": chrome_required,
                "detail": str(chrome_bin),
            }
        )
    else:
        checks.append(
            {
                "name": "chrome_binary",
                "status": "fail" if chrome_required else "warn",
                "required": chrome_required,
                "detail": f"Chrome binary not found (checked: {', '.join(chrome_checked)})",
            }
        )

    if "chrome-extension" in suite_set and probe_chrome and chrome_bin is not None:
        checks.append(_probe_chrome_unpacked_extension(chrome_bin, resolved_root))

    if "macos-gui" in suite_set:
        checks.append(_check_cua_driver(required=True))

    pane_selected = "antigravity-pane" in suite_set
    checks.append(_check_cli_binary_freshness(resolved_root, required=pane_selected))

    if pane_selected:
        checks.append(_check_antigravity_preload(required=True))

    checks.append(_check_qa_isolation_clean(resolved_root))

    ok = all(chk["status"] != "fail" for chk in checks if chk["required"])
    return {
        "doctor": True,
        "ok": ok,
        "suites": suite_names,
        "checks": checks,
    }
