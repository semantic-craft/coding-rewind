#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
from __future__ import annotations

import argparse
from dataclasses import dataclass
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import subprocess
import sys
import time
from typing import Iterable

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parents[2]
E2E_DIR = Path(__file__).resolve().parent
if str(E2E_DIR) not in sys.path:
    sys.path.insert(0, str(E2E_DIR))

import e2e_trace

BUILD_BUNDLE_SCRIPT = REPO_ROOT / "scripts" / "build-app-bundle.sh"
DEFAULT_FAILURE_ROOT = REPO_ROOT / ".build" / "verify-failures"
DEFAULT_SUITE_TIMEOUT_S = 300.0


@dataclass(frozen=True)
class SuiteSpec:
    name: str
    script: Path
    runner: str
    needs_bundle: bool


@dataclass(frozen=True)
class SubprocessResult:
    returncode: int
    stdout: str
    stderr: str
    timed_out: bool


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


def _decode_stream(data: str | bytes | None) -> str:
    if isinstance(data, bytes):
        return data.decode("utf-8", errors="replace")
    return data or ""


def _terminate_process_group(proc: subprocess.Popen[str], grace_s: float = 2.0) -> None:
    pgid = proc.pid
    try:
        os.killpg(pgid, signal.SIGTERM)
    except ProcessLookupError:
        return
    except PermissionError:
        if proc.poll() is None:
            try:
                proc.terminate()
            except OSError:
                pass
    deadline = time.monotonic() + grace_s
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            try:
                os.killpg(pgid, 0)
            except ProcessLookupError:
                return
            except PermissionError:
                break
            time.sleep(0.05)
        else:
            remaining = min(0.05, max(0.0, deadline - time.monotonic()))
            try:
                proc.wait(timeout=remaining)
            except subprocess.TimeoutExpired:
                pass
    try:
        os.killpg(pgid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        if proc.poll() is None:
            try:
                proc.kill()
            except OSError:
                pass
    try:
        proc.wait(timeout=2.0)
    except subprocess.TimeoutExpired:
        pass
    kill_deadline = time.monotonic() + 1.0
    while time.monotonic() < kill_deadline:
        try:
            os.killpg(pgid, 0)
        except (ProcessLookupError, PermissionError):
            break
        time.sleep(0.02)


def _close_proc_pipes(proc: subprocess.Popen[str]) -> None:
    for stream in (proc.stdout, proc.stderr):
        if stream is not None:
            try:
                stream.close()
            except OSError:
                pass


def _run_subprocess_group(
    cmd: list[str],
    cwd: Path | str,
    env: dict[str, str],
    timeout_s: float,
) -> SubprocessResult:
    proc = subprocess.Popen(
        cmd,
        cwd=str(cwd),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        start_new_session=True,
    )
    try:
        stdout_text, stderr_text = proc.communicate(timeout=timeout_s)
        return SubprocessResult(
            returncode=int(proc.returncode or 0),
            stdout=_decode_stream(stdout_text),
            stderr=_decode_stream(stderr_text),
            timed_out=False,
        )
    except subprocess.TimeoutExpired as exc:
        _terminate_process_group(proc, grace_s=2.0)
        try:
            out2, err2 = proc.communicate(timeout=2.0)
            stdout_text = _decode_stream(out2)
            stderr_text = _decode_stream(err2)
        except subprocess.TimeoutExpired as drain_exc:
            stdout_text = _decode_stream(drain_exc.stdout if drain_exc.stdout is not None else exc.stdout)
            stderr_text = _decode_stream(drain_exc.stderr if drain_exc.stderr is not None else exc.stderr)
        return SubprocessResult(
            returncode=124,
            stdout=stdout_text,
            stderr=stderr_text,
            timed_out=True,
        )
    except BaseException:
        _terminate_process_group(proc, grace_s=1.0)
        raise
    finally:
        _close_proc_pipes(proc)


def build_shared_qa_bundle(
    qa_app_dir: Path,
    repo_root: Path = REPO_ROOT,
    timeout_s: float = DEFAULT_SUITE_TIMEOUT_S,
) -> Path:
    env = os.environ.copy()
    env["SKIP_DEVELOPER_CREDENTIALS"] = "1"
    env["CODING_REWIND_QA"] = "1"
    res = _run_subprocess_group(
        [str(repo_root / "scripts" / "build-app-bundle.sh"), str(qa_app_dir)],
        cwd=repo_root,
        env=env,
        timeout_s=timeout_s,
    )
    if res.timed_out:
        raise RuntimeError(f"build-app-bundle.sh timed out after {timeout_s:g}s:\n{res.stdout}\n{res.stderr}")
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


def _relative_script_label(script: Path, repo_root: Path) -> str:
    resolved_script = script.expanduser().resolve()
    resolved_root = repo_root.expanduser().resolve()
    if resolved_script.is_relative_to(resolved_root):
        return resolved_script.relative_to(resolved_root).as_posix()
    return str(script)


def run_suite(
    spec: SuiteSpec,
    app_bundle: Path | None,
    artifact_dir: Path | None = None,
    repo_root: Path = REPO_ROOT,
    timeout_s: float = DEFAULT_SUITE_TIMEOUT_S,
) -> tuple[dict, dict]:
    script_label = _relative_script_label(spec.script, repo_root)
    if not spec.script.is_file():
        entry = {
            "suite": spec.name,
            "script": script_label,
            "ok": False,
            "returncode": 127,
            "elapsed_ms": 0,
            "error": f"Suite script not found: {spec.script}",
            "checks": [],
        }
        return entry, dict(entry)

    if spec.runner == "python":
        cmd = [sys.executable, "-B", str(spec.script)]
    else:
        cmd = ["node", str(spec.script)]
    if spec.needs_bundle and app_bundle is not None:
        cmd.extend(["--app-bundle", str(app_bundle)])
    env = os.environ.copy()
    if artifact_dir is not None:
        cmd.extend(["--artifact-dir", str(artifact_dir)])
        env["CODING_REWIND_E2E_ARTIFACT_DIR"] = str(artifact_dir)
    cmd.append("--json")

    started = time.monotonic()
    res = _run_subprocess_group(cmd, cwd=repo_root, env=env, timeout_s=timeout_s)
    elapsed_ms = int((time.monotonic() - started) * 1000)
    stdout_text = res.stdout
    stderr_text = res.stderr
    returncode = res.returncode

    if res.timed_out:
        timeout_label = f"{int(timeout_s)}s" if float(timeout_s).is_integer() else f"{timeout_s:g}s"
        error_msg = f"Suite {spec.name} timed out after {timeout_label}"
        entry = {
            "suite": spec.name,
            "script": script_label,
            "ok": False,
            "returncode": 124,
            "elapsed_ms": elapsed_ms,
            "checks": [],
            "error": error_msg,
        }
        artifact_info = dict(entry)
        artifact_info["stdout"] = stdout_text
        artifact_info["stderr"] = stderr_text
        return entry, artifact_info

    parsed = parse_suite_json(stdout_text)
    checks = parsed.get("checks") if isinstance(parsed, dict) else None
    ok = returncode == 0 and isinstance(parsed, dict) and parsed.get("ok") is True and isinstance(checks, list) and len(checks) > 0
    entry = {
        "suite": spec.name,
        "script": script_label,
        "ok": ok,
        "returncode": returncode,
        "elapsed_ms": elapsed_ms,
        "checks": checks if isinstance(checks, list) else [],
    }
    if returncode == 0 and parsed is None:
        entry["error"] = "Invalid or missing JSON report"
    elif returncode == 0 and not isinstance(checks, list):
        entry["error"] = "JSON report requires a checks list"
    elif returncode == 0 and not checks:
        entry["error"] = "JSON report has an empty checks list"
    elif not ok:
        error_msg = (
            str(parsed.get("error"))
            if parsed and parsed.get("error")
            else (stderr_text.strip() or stdout_text.strip() or f"Exited with code {returncode}")
        )
        entry["error"] = error_msg
    artifact_info = dict(entry)
    artifact_info["stdout"] = stdout_text
    artifact_info["stderr"] = stderr_text
    return entry, artifact_info


def _allocate_bundle_dir(failure_root: Path, ts: int) -> Path:
    base = failure_root.expanduser().resolve()
    candidate = base / f"run-{ts}-{os.getpid()}"
    if candidate.exists():
        candidate = base / f"run-{ts}-{os.getpid()}-{secrets.token_hex(3)}"
    return candidate


def _stage_to_bundle(staged_root: Path, bundle_dir: Path, suite_names: Iterable[str]) -> None:
    if not staged_root.is_dir():
        return
    resolved_bundle = bundle_dir.resolve()
    for name in suite_names:
        if not name or name in (".", "..") or not e2e_trace.SAFE_SUITE_NAME_RE.fullmatch(name):
            raise ValueError(f"Invalid suite name for staging: {name!r}")
        src = staged_root / name
        if src.is_symlink() or not src.is_dir():
            continue
        dst = bundle_dir / name
        if dst.is_symlink():
            raise ValueError(f"Refusing symlinked staging target: {dst}")
        if not dst.resolve().is_relative_to(resolved_bundle):
            raise ValueError(f"Staging target escapes bundle root: {dst}")
        if dst.exists():
            shutil.rmtree(dst, ignore_errors=True)
        shutil.move(str(src), str(dst))


def _finalize_failure_bundle(
    resolved_failure_root: Path,
    staged_artifacts_root: Path,
    ts: int,
    report: dict,
    suite_artifacts: dict[str, dict],
    all_secrets: tuple[str, ...],
) -> dict:
    redacted_report = e2e_trace.redact_obj(report, all_secrets)
    try:
        bundle_dir = _allocate_bundle_dir(resolved_failure_root, ts)
        bundle_dir.mkdir(parents=True, exist_ok=True)
        _stage_to_bundle(staged_artifacts_root, bundle_dir, suite_artifacts.keys())
        redacted_report["failure_bundle"] = str(bundle_dir)
        redacted_report["failure_report_html"] = str(bundle_dir / "report.html")
        e2e_trace.write_failure_bundle(
            bundle_dir,
            redacted_report,
            suite_artifacts,
            extra_secrets=all_secrets,
        )
    except (OSError, ValueError) as bundle_exc:
        redacted_report.pop("failure_bundle", None)
        redacted_report.pop("failure_report_html", None)
        redacted_report["failure_bundle_error"] = e2e_trace.redact_text(str(bundle_exc), all_secrets)
    return redacted_report


def execute_suites(
    selected: list[SuiteSpec],
    app_bundle: Path | None = None,
    failure_root: Path | None = None,
    json_mode: bool = False,
    extra_secrets: Iterable[str] = (),
    repo_root: Path = REPO_ROOT,
    timeout_s: float = DEFAULT_SUITE_TIMEOUT_S,
) -> dict:
    resolved_root = Path(repo_root).expanduser().resolve()
    resolved_failure_root = e2e_trace.guard_not_system_temp(
        Path(failure_root)
        if failure_root is not None
        else (resolved_root / ".build" / "verify-failures")
    )
    ts = int(time.time())
    run_root = resolved_root / ".build" / f"verify-live-{ts}-{os.getpid()}-{secrets.token_hex(3)}"
    staged_artifacts_root = run_root / "artifacts"
    started_all = time.monotonic()
    results: list[dict] = []
    suite_artifacts: dict[str, dict] = {}
    build_ms = 0
    all_secrets = (*tuple(extra_secrets), *e2e_trace.collect_env_secrets())

    try:
        shared_bundle: Path | None = None
        if any(spec.needs_bundle for spec in selected):
            if app_bundle is not None:
                shared_bundle = Path(app_bundle).expanduser().resolve()
                if not (shared_bundle / "Contents" / "MacOS" / "CodingRewindApp").is_file():
                    raise RuntimeError(f"Invalid --app-bundle: {shared_bundle}")
            else:
                qa_app_dir = run_root / "qa-app"
                qa_app_dir.mkdir(parents=True, exist_ok=True)
                if not json_mode:
                    print("Building shared isolated QA CodingRewind.app bundle...", flush=True)
                t0 = time.monotonic()
                shared_bundle = build_shared_qa_bundle(qa_app_dir, repo_root=resolved_root, timeout_s=timeout_s)
                build_ms = int((time.monotonic() - t0) * 1000)

        for spec in selected:
            if not json_mode:
                print(f"==> Running suite: {spec.name}", flush=True)
            staged_dir = staged_artifacts_root / spec.name
            result, artifact_info = run_suite(
                spec,
                shared_bundle if spec.needs_bundle else None,
                artifact_dir=staged_dir,
                repo_root=resolved_root,
                timeout_s=timeout_s,
            )
            results.append(result)
            suite_artifacts[spec.name] = artifact_info
            if not json_mode:
                status = "PASS" if result["ok"] else "FAIL"
                print(
                    f"{status} [{spec.name}] ({len(result['checks'])} checks, {result['elapsed_ms']}ms)",
                    flush=True,
                )
                if not result["ok"] and result.get("error"):
                    safe_err = e2e_trace.redact_text(str(result["error"]), all_secrets)
                    print(f"  error: {safe_err}", file=sys.stderr, flush=True)

        all_ok = all(r["ok"] for r in results) and len(results) == len(selected)
        report: dict = {
            "ok": all_ok,
            "elapsed_ms": int((time.monotonic() - started_all) * 1000),
            "qa_bundle_build_ms": build_ms,
            "suites": results,
        }
        if not all_ok:
            return _finalize_failure_bundle(
                resolved_failure_root,
                staged_artifacts_root,
                ts,
                report,
                suite_artifacts,
                all_secrets,
            )
        return report
    except Exception as exc:
        report = {
            "ok": False,
            "elapsed_ms": int((time.monotonic() - started_all) * 1000),
            "qa_bundle_build_ms": build_ms,
            "error": str(exc),
            "suites": results,
        }
        return _finalize_failure_bundle(
            resolved_failure_root,
            staged_artifacts_root,
            ts,
            report,
            suite_artifacts,
            all_secrets,
        )
    finally:
        shutil.rmtree(run_root, ignore_errors=True)


def write_report_atomically(path: Path, report: dict) -> None:
    resolved = path.expanduser().resolve()
    resolved.parent.mkdir(parents=True, exist_ok=True)
    pending = resolved.parent / f".{resolved.name}.{os.getpid()}.pending"
    pending.write_text(json.dumps(report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.replace(pending, resolved)


def _print_doctor_human(doctor_report: dict) -> None:
    for chk in doctor_report.get("checks") or []:
        status = str(chk.get("status") or "").upper()
        req = "required" if chk.get("required") else "optional"
        print(f"{status:4s} [{req:8s}] {chk.get('name')}: {chk.get('detail')}", flush=True)
    verdict = "PASS" if doctor_report.get("ok") else "FAIL"
    print(f"{verdict}: doctor preflight ({len(doctor_report.get('checks') or [])} checks)", flush=True)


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
    parser.add_argument("--doctor", action="store_true", help="Run environment preflight checks only and exit.")
    parser.add_argument(
        "--no-chrome-probe",
        action="store_true",
        help="Skip live headless Chrome Extensions.loadUnpacked probe during --doctor or --preflight.",
    )
    parser.add_argument(
        "--preflight",
        action="store_true",
        help="Run --doctor preflight before executing suites and fail fast if required checks fail.",
    )
    parser.add_argument(
        "--failure-dir",
        type=Path,
        default=DEFAULT_FAILURE_ROOT,
        help="Directory where sanitized failure trace bundles are written when any suite fails.",
    )
    args = parser.parse_args(argv)

    try:
        selected = resolve_selected_suites(args.suite)
    except ValueError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 2

    if args.doctor:
        doctor_report = e2e_trace.run_doctor(
            selected,
            REPO_ROOT,
            probe_chrome=not args.no_chrome_probe,
        )
        if args.output is not None:
            write_report_atomically(args.output, doctor_report)
        if args.json:
            print(json.dumps(doctor_report, ensure_ascii=False, indent=2))
        else:
            _print_doctor_human(doctor_report)
        return 0 if doctor_report["ok"] else 1

    try:
        validated_failure_dir = e2e_trace.guard_not_system_temp(args.failure_dir)
    except ValueError as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 2

    preflight_report: dict | None = None
    if args.preflight:
        preflight_report = e2e_trace.run_doctor(
            selected,
            REPO_ROOT,
            probe_chrome=not args.no_chrome_probe,
        )
        if not preflight_report["ok"]:
            report = {
                "ok": False,
                "error": "Preflight doctor check failed",
                "preflight": preflight_report,
                "suites": [],
            }
            if args.output is not None:
                write_report_atomically(args.output, report)
            if args.json:
                print(json.dumps(report, ensure_ascii=False, indent=2))
            else:
                _print_doctor_human(preflight_report)
                print("FAIL: preflight doctor check failed; aborting E2E execution.", file=sys.stderr)
            return 1

    report = execute_suites(
        selected,
        app_bundle=args.app_bundle,
        failure_root=validated_failure_dir,
        json_mode=args.json,
        repo_root=REPO_ROOT,
    )
    if preflight_report is not None:
        report["preflight"] = preflight_report

    if args.output is not None:
        write_report_atomically(args.output, report)
    if args.json:
        print(json.dumps(report, ensure_ascii=False, indent=2))
    else:
        results = report.get("suites") or []
        verdict = "PASS" if report["ok"] else "FAIL"
        passed = sum(1 for r in results if r.get("ok"))
        print(f"{verdict}: {passed}/{len(results)} live E2E suites succeeded ({report.get('elapsed_ms', 0)}ms)")
        if report.get("error"):
            print(f"FAIL: {report['error']}", file=sys.stderr)
        if report.get("failure_report_html"):
            print(f"Failure trace report: {report['failure_report_html']}", file=sys.stderr)
        elif report.get("failure_bundle_error"):
            print(f"Failure bundle error: {report['failure_bundle_error']}", file=sys.stderr)
    return 0 if report["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
