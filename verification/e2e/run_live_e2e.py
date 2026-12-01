#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import time

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parents[2]
E2E_DIR = REPO_ROOT / "verification" / "e2e"
BUILD_BUNDLE_SCRIPT = REPO_ROOT / "scripts" / "build-app-bundle.sh"


@dataclass(frozen=True)
class SuiteSpec:
    name: str
    script: Path
    runner: str
    needs_bundle: bool


SUITES: tuple[SuiteSpec, ...] = (
    SuiteSpec("chrome-extension", E2E_DIR / "verify_chrome_extension_e2e.mjs", "node", False),
    SuiteSpec("antigravity-pane", E2E_DIR / "verify_antigravity_pane_browser_e2e.mjs", "node", False),
    SuiteSpec("macos-gui", E2E_DIR / "verify_macos_app_gui_e2e.py", "python", True),
    SuiteSpec("dsh-bridge", E2E_DIR / "verify_dsh_bridge_e2e.mjs", "node", True),
)
SUITE_BY_NAME: dict[str, SuiteSpec] = {spec.name: spec for spec in SUITES}


def resolve_selected_suites(raw_filters: list[str] | None) -> list[SuiteSpec]:
    if not raw_filters:
        return list(SUITES)
    selected: list[SuiteSpec] = []
    seen: set[str] = set()
    for item in raw_filters:
        for part in item.split(","):
            name = part.strip()
            if not name:
                continue
            if name not in SUITE_BY_NAME:
                valid = ", ".join(s.name for s in SUITES)
                raise ValueError(f"Unknown suite '{name}'. Valid suites: {valid}")
            if name not in seen:
                seen.add(name)
                selected.append(SUITE_BY_NAME[name])
    if not selected:
        return list(SUITES)
    return selected


def build_shared_qa_bundle(qa_app_dir: Path) -> Path:
    env = os.environ.copy()
    env["SKIP_DEVELOPER_CREDENTIALS"] = "1"
    env["CODING_REWIND_QA"] = "1"
    res = subprocess.run(
        [str(BUILD_BUNDLE_SCRIPT), str(qa_app_dir)],
        cwd=str(REPO_ROOT),
        env=env,
        capture_output=True,
        text=True,
        timeout=300,
    )
    if res.returncode != 0:
        raise RuntimeError(f"build-app-bundle.sh failed (rc={res.returncode}):\n{res.stdout}\n{res.stderr}")
    bundle = qa_app_dir / "CodingRewind.app"
    if not (bundle / "Contents" / "MacOS" / "CodingRewindApp").is_file():
        raise RuntimeError(f"Expected built QA app bundle missing at {bundle}")
    return bundle


def parse_suite_json(stdout: str) -> dict | None:
    text = stdout.strip()
    if not text:
        return None
    try:
        parsed = json.loads(text)
        return parsed if isinstance(parsed, dict) else None
    except json.JSONDecodeError:
        brace = text.find("{")
        if brace >= 0:
            try:
                parsed = json.loads(text[brace:])
                return parsed if isinstance(parsed, dict) else None
            except json.JSONDecodeError:
                return None
        return None


def run_suite(spec: SuiteSpec, app_bundle: Path | None) -> dict:
    if not spec.script.is_file():
        return {
            "suite": spec.name,
            "ok": False,
            "returncode": 127,
            "elapsed_ms": 0,
            "error": f"Suite script not found: {spec.script}",
            "checks": [],
        }

    if spec.runner == "python":
        cmd = [sys.executable, "-B", str(spec.script)]
    else:
        cmd = ["node", str(spec.script)]
    if spec.needs_bundle and app_bundle is not None:
        cmd.extend(["--app-bundle", str(app_bundle)])
    cmd.append("--json")

    started = time.monotonic()
    res = subprocess.run(
        cmd,
        cwd=str(REPO_ROOT),
        capture_output=True,
        text=True,
        timeout=300,
    )
    elapsed_ms = int((time.monotonic() - started) * 1000)
    parsed = parse_suite_json(res.stdout)
    ok = res.returncode == 0 and (parsed is None or parsed.get("ok") is True)
    entry: dict = {
        "suite": spec.name,
        "script": spec.script.relative_to(REPO_ROOT).as_posix(),
        "ok": ok,
        "returncode": res.returncode,
        "elapsed_ms": elapsed_ms,
        "checks": list(parsed.get("checks") or []) if parsed else [],
    }
    if not ok:
        error_msg = (
            str(parsed.get("error"))
            if parsed and parsed.get("error")
            else (res.stderr.strip() or res.stdout.strip() or f"Exited with code {res.returncode}")
        )
        entry["error"] = error_msg
    return entry


def write_report_atomically(path: Path, report: dict) -> None:
    resolved = path.expanduser().resolve()
    resolved.parent.mkdir(parents=True, exist_ok=True)
    pending = resolved.parent / f".{resolved.name}.{os.getpid()}.pending"
    pending.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.replace(pending, resolved)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run Coding Rewind live automated E2E verification suites.")
    parser.add_argument(
        "--suite",
        action="append",
        default=None,
        help="Suite name to run (repeatable): chrome-extension, antigravity-pane, macos-gui, dsh-bridge.",
    )
    parser.add_argument("--app-bundle", type=Path, default=None, help="Optional prebuilt QA CodingRewind.app path.")
    parser.add_argument("--output", type=Path, default=None, help="Optional JSON report output file path.")
    parser.add_argument("--json", action="store_true", help="Emit structured JSON summary to stdout.")
    args = parser.parse_args(argv)

    try:
        selected = resolve_selected_suites(args.suite)
    except ValueError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 2

    ts = int(time.time())
    run_root = REPO_ROOT / ".build" / f"verify-live-{ts}-{os.getpid()}"
    started_all = time.monotonic()
    results: list[dict] = []
    build_ms = 0

    try:
        shared_bundle: Path | None = None
        if any(spec.needs_bundle for spec in selected):
            if args.app_bundle is not None:
                shared_bundle = args.app_bundle.expanduser().resolve()
                if not (shared_bundle / "Contents" / "MacOS" / "CodingRewindApp").is_file():
                    raise RuntimeError(f"Invalid --app-bundle: {shared_bundle}")
            else:
                qa_app_dir = run_root / "qa-app"
                qa_app_dir.mkdir(parents=True, exist_ok=True)
                if not args.json:
                    print("Building shared isolated QA CodingRewind.app bundle...", flush=True)
                t0 = time.monotonic()
                shared_bundle = build_shared_qa_bundle(qa_app_dir)
                build_ms = int((time.monotonic() - t0) * 1000)

        for spec in selected:
            if not args.json:
                print(f"==> Running suite: {spec.name}", flush=True)
            result = run_suite(spec, shared_bundle if spec.needs_bundle else None)
            results.append(result)
            if not args.json:
                status = "PASS" if result["ok"] else "FAIL"
                print(
                    f"{status} [{spec.name}] ({len(result['checks'])} checks, {result['elapsed_ms']}ms)",
                    flush=True,
                )
                if not result["ok"] and result.get("error"):
                    print(f"  error: {result['error']}", file=sys.stderr, flush=True)

        all_ok = all(r["ok"] for r in results) and len(results) == len(selected)
        report = {
            "ok": all_ok,
            "elapsed_ms": int((time.monotonic() - started_all) * 1000),
            "qa_bundle_build_ms": build_ms,
            "suites": results,
        }
        if args.output is not None:
            write_report_atomically(args.output, report)
        if args.json:
            print(json.dumps(report, ensure_ascii=False, indent=2))
        else:
            verdict = "PASS" if all_ok else "FAIL"
            passed = sum(1 for r in results if r["ok"])
            print(f"{verdict}: {passed}/{len(results)} live E2E suites succeeded ({report['elapsed_ms']}ms)")
        return 0 if all_ok else 1
    except Exception as exc:
        report = {
            "ok": False,
            "elapsed_ms": int((time.monotonic() - started_all) * 1000),
            "qa_bundle_build_ms": build_ms,
            "error": str(exc),
            "suites": results,
        }
        if args.output is not None:
            write_report_atomically(args.output, report)
        if args.json:
            print(json.dumps(report, ensure_ascii=False, indent=2))
        else:
            print(f"FAIL: {exc}", file=sys.stderr)
        return 1
    finally:
        shutil.rmtree(run_root, ignore_errors=True)


if __name__ == "__main__":
    sys.exit(main())
