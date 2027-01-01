#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
from __future__ import annotations

import argparse
import bisect
import json
import os
from collections.abc import Iterator
from pathlib import Path
import re
import sys

sys.dont_write_bytecode = True

SKIP_DIRS = frozenset({
    ".git",
    ".build",
    "Vendor",
    "vendor",
    "node_modules",
    "__pycache__",
    "dist",
    "build",
    ".test-data",
    ".venv",
    "venv",
})

C_LIKE_COMMENT_OR_STRING_RE = re.compile(
    r'"""[\s\S]*?"""'
    r'|"(?:\\.|[^"\\\n])*"'
    r"|'(?:\\.|[^'\\\n])*'"
    r"|//[^\n]*"
    r"|/\*[\s\S]*?\*/"
)

TOOLTIP_RE = re.compile(r"\.\s*toolTip\s*=(?!=)")
NSWORKSPACE_OPEN_RE = re.compile(r"\bNSWorkspace\s*\.\s*shared\s*\.\s*open\s*\(")
DOM_COLLECTION_ARRAY_METHOD_RE = re.compile(
    r"(?:\.childNodes|\.children|\bgetClientRects\s*\(\s*\))\s*\??\.\s*(?:some|map|filter|forEach|reduce|find)\s*\("
)
AX_IDENTIFIER_CALL_RE = re.compile(
    r"(?P<assignment>\baccessibilityIdentifier\s*=(?!=)\s*)"
    r"|\b(?:setAccessibilityIdentifier|identified)\s*\("
    r"|\bRewindUI\s*\.\s*(?P<ui>icon|deleteBar|disclosure)\s*\("
    r"|(?P<helper>\.\s*configure|\b(?:configureAction|PopupButton|Rewind(?:Button|Field|Picker|Toggle)))\s*\("
)
AX_ARGUMENT_TOKEN_RE = re.compile(r'\b\w+\(|[\[\](){},";\n]')
AXID_STATIC_LITERAL_DEF_RE = re.compile(
    r'\b(?:static\s+let|case)\s+([A-Za-z_][A-Za-z0-9_]*)(?:\s*:\s*String)?\s*=\s*"([^"\\\n]*)"'
)
UNSAFE_HTML_SINK_RE = re.compile(
    r"(?:\.\s*(?:innerHTML|outerHTML)\s*=(?!=)|\.\s*insertAdjacentHTML\s*\(|\bdocument\s*\.\s*write\s*\()"
)
FORBIDDEN_PANE_CREDENTIAL_TOKENS = (
    "DeveloperCredentials",
    "CODING_REWIND_MEMOS_TOKEN",
    "find-generic-password",
    "com.codingrewind.memos",
)


class LineIndex:
    def __init__(self, text: str) -> None:
        starts = [0]
        for idx, ch in enumerate(text):
            if ch == "\n":
                starts.append(idx + 1)
        self.starts = starts

    def line_of(self, offset: int) -> int:
        return bisect.bisect_right(self.starts, offset)


SWIFTUI_RE = re.compile(
    r"\bimport\s+(?:[A-Za-z_]\w*\s+)*(?:SwiftUI\b|`SwiftUI`)(?:\.[A-Za-z_]\w*)?"
    r"|\bcanImport\s*\(\s*(?:SwiftUI\b|`SwiftUI`)\s*\)"
    r"|NSHostingView|NSHostingController|UIHostingController"
)
SWIFT_TOKEN = re.compile(r'//[^\r\n]*|/\*|#*(?:"""|")|[()]')
BLOCK_DELIMITER = re.compile(r"/\*|\*/")


def mask_swift_comments(text: str, *, mask_strings: bool = False) -> str:
    """Blank comments and optionally reduce each string to a quote, preserving offsets."""
    parts: list[str] = []
    last = 0

    def skip_string(start: int, delimiter: str) -> int:
        hashes = delimiter.rstrip('"')
        closing = delimiter[len(hashes):] + hashes
        escape = "\\" + hashes
        special = re.compile(re.escape(closing) + "|" + re.escape(escape) + r"[\s\S]")
        while match := special.search(text, start):
            if match.group() == closing:
                return match.end()
            start = match.end()
            if match.group() == escape + "(":
                start = scan_code(start, interpolation=True)
        return len(text)

    def scan_code(start: int, interpolation: bool = False) -> int:
        nonlocal last
        depth = 1
        while match := SWIFT_TOKEN.search(text, start):
            token = match.group()
            start = match.end()
            if token in ("(", ")"):
                depth += 1 if token == "(" else -1
                if interpolation and not depth:
                    return start
                continue
            if token.endswith('"'):
                start = skip_string(start, token)
                if not mask_strings:
                    continue
            elif token == "/*":
                nesting = 1
                for delimiter in BLOCK_DELIMITER.finditer(text, start):
                    nesting += 1 if delimiter.group() == "/*" else -1
                    if nesting == 0:
                        start = delimiter.end()
                        break
                else:
                    start = len(text)
            if mask_strings and interpolation:
                continue  # The enclosing string will be masked as a whole.
            parts.append(text[last:match.start()])
            marker = '"' if token.endswith('"') else ""
            parts.append(marker + re.sub(r"[^\r\n]", " ", text[match.start() + len(marker):start]))
            last = start
        return len(text)

    scan_code(0)
    parts.append(text[last:])
    return "".join(parts)


def appkit_violations(text: str, *, swift: bool = True) -> Iterator[tuple[int, str]]:
    source = mask_swift_comments(text) if swift else text
    # Bound the variable-length import prefix so adjacent imports report their own lines.
    line = 1
    for chunk in re.split(r"(?=\bimport\b)", source):
        for match in SWIFTUI_RE.finditer(chunk):
            yield line + chunk.count("\n", 0, match.start()), " ".join(match.group().split())
        line += chunk.count("\n")


def mask_c_like(text: str) -> str:
    return C_LIKE_COMMENT_OR_STRING_RE.sub(
        lambda m: "".join("\n" if ch == "\n" else " " for ch in m.group(0)),
        text,
    )


def mask_c_like_comments(text: str) -> str:
    def _replace(m: re.Match[str]) -> str:
        token = m.group(0)
        if token.startswith("//") or token.startswith("/*"):
            return "".join("\n" if ch == "\n" else " " for ch in token)
        return token

    return C_LIKE_COMMENT_OR_STRING_RE.sub(_replace, text)


def walk_tree_files(root: Path, subdirs: tuple[str, ...]) -> list[Path]:
    found: list[Path] = []
    for sub in subdirs:
        base = root / sub
        if not base.exists() or base.is_symlink():
            continue
        for dirpath, dirnames, filenames in os.walk(base, followlinks=False):
            dp = Path(dirpath)
            dirnames[:] = sorted(
                d for d in dirnames if d not in SKIP_DIRS and not (dp / d).is_symlink()
            )
            for fn in sorted(filenames):
                full = dp / fn
                if full.is_symlink() or not full.is_file():
                    continue
                found.append(full.relative_to(root))
    return sorted(found, key=lambda p: p.as_posix())


def read_utf8(path: Path) -> str | None:
    try:
        raw = path.read_bytes()
    except OSError:
        return None
    if b"\x00" in raw[:8192]:
        return None
    return raw.decode("utf-8", errors="replace")


def fmt_fail(rel: str, lineno: int, message: str, fix: str) -> str:
    return f"FAIL: {rel}:{lineno}: {message}. Fix: {fix}"


def check_no_tooltip_in_app(root: Path) -> list[str]:
    errors: list[str] = []
    for rel in walk_tree_files(root, ("Sources/CodingRewindApp",)):
        if rel.suffix != ".swift":
            continue
        text = read_utf8(root / rel)
        if text is None:
            continue
        masked = mask_c_like(text)
        idx = LineIndex(masked)
        for m in TOOLTIP_RE.finditer(masked):
            errors.append(
                fmt_fail(
                    rel.as_posix(),
                    idx.line_of(m.start()),
                    "native .toolTip assignment is forbidden in CodingRewindApp",
                    "use setAccessibilityLabel(_:) instead of native toolTip",
                )
            )
    return errors


def check_forbidden_app_surface_tokens(root: Path) -> list[str]:
    errors: list[str] = []
    targets: list[Path] = [rel for rel in walk_tree_files(root, ("Sources",)) if rel.suffix == ".swift"]
    bundle_script = Path("scripts/build-app-bundle.sh")
    if (root / bundle_script).is_file():
        targets.append(bundle_script)

    for rel in targets:
        text = read_utf8(root / rel)
        if text is None:
            continue
        rel_posix = rel.as_posix()
        for lineno, line in enumerate(text.splitlines(), start=1):
            if "CFBundleURLSchemes" in line:
                errors.append(
                    fmt_fail(
                        rel_posix,
                        lineno,
                        "forbidden CFBundleURLSchemes detected",
                        "remove custom URL scheme registration and use HTTP /api/memos",
                    )
                )
            if "coding-rewind://" in line:
                errors.append(
                    fmt_fail(
                        rel_posix,
                        lineno,
                        "forbidden coding-rewind:// custom scheme detected",
                        "use HTTP /api/memos instead of coding-rewind://",
                    )
                )
    return errors


def check_no_direct_nsworkspace_open(root: Path) -> list[str]:
    errors: list[str] = []
    allowed_rel = "Sources/CodingRewindApp/SystemURLOpener.swift"
    if not (root / allowed_rel).is_file():
        errors.append(
            fmt_fail(
                allowed_rel,
                1,
                "SystemURLOpener.swift is missing",
                "create Sources/CodingRewindApp/SystemURLOpener.swift with a non-discardable Bool open(_:) wrapper",
            )
        )
    for rel in walk_tree_files(root, ("Sources",)):
        if rel.suffix != ".swift":
            continue
        rel_posix = rel.as_posix()
        if rel_posix == allowed_rel:
            continue
        text = read_utf8(root / rel)
        if text is None:
            continue
        masked = mask_c_like(text)
        idx = LineIndex(masked)
        for m in NSWORKSPACE_OPEN_RE.finditer(masked):
            errors.append(
                fmt_fail(
                    rel_posix,
                    idx.line_of(m.start()),
                    "direct NSWorkspace.shared.open( call bypasses return check",
                    "call SystemURLOpener.open(_:) and handle its Bool result",
                )
            )
    return errors


def _is_js_test_path(rel: Path) -> bool:
    name = rel.name
    return (
        "test" in rel.parts
        or "tests" in rel.parts
        or name.startswith("test_")
        or ".test." in name
    )


def check_no_dom_collection_array_methods(root: Path) -> list[str]:
    errors: list[str] = []
    for rel in walk_tree_files(root, ("extensions", "antigravity-pane")):
        if rel.suffix not in (".js", ".mjs"):
            continue
        if _is_js_test_path(rel):
            continue
        text = read_utf8(root / rel)
        if text is None:
            continue
        masked = mask_c_like(text)
        idx = LineIndex(masked)
        for m in DOM_COLLECTION_ARRAY_METHOD_RE.finditer(masked):
            errors.append(
                fmt_fail(
                    rel.as_posix(),
                    idx.line_of(m.start()),
                    f"direct Array.prototype call on DOM collection ({m.group(0).strip()})",
                    "wrap the collection with Array.from(...) before calling Array methods",
                )
            )
    return errors


def check_antigravity_pane_boundaries(root: Path) -> list[str]:
    errors: list[str] = []
    for rel in walk_tree_files(root, ("antigravity-pane", "dsh-plugin")):
        component = rel.parts[0]
        if rel.suffix not in (".js", ".mjs", ".css") and not (
            component == "dsh-plugin" and rel.suffix in (".json", ".yml", ".yaml")
        ):
            continue
        if _is_js_test_path(rel):
            continue
        text = read_utf8(root / rel)
        if text is None:
            continue
        rel_posix = rel.as_posix()
        lines = text.splitlines()

        if component == "antigravity-pane" and rel.suffix in (".js", ".mjs"):
            masked = mask_c_like(text)
            idx = LineIndex(masked)
            for m in UNSAFE_HTML_SINK_RE.finditer(masked):
                errors.append(
                    fmt_fail(
                        rel_posix,
                        idx.line_of(m.start()),
                        f"unsafe HTML sink is forbidden in antigravity-pane ({m.group(0).strip()})",
                        "build DOM elements with document.createElement and textContent instead of raw HTML sinks",
                    )
                )

        for lineno, line in enumerate(lines, start=1):
            for token in FORBIDDEN_PANE_CREDENTIAL_TOKENS:
                if token in line:
                    errors.append(
                        fmt_fail(
                            rel_posix,
                            lineno,
                            f"forbidden credential/keychain access token '{token}' in {component}",
                            f"remove direct access to Memos credentials and Keychain from {component}",
                        )
                    )

    return errors


def _extract_balanced_parens(text: str, open_paren_pos: int) -> tuple[str, int] | None:
    if open_paren_pos >= len(text) or text[open_paren_pos] != "(":
        return None
    depth = 1
    i = open_paren_pos + 1
    while i < len(text) and depth > 0:
        if text[i] == "(":
            depth += 1
        elif text[i] == ")":
            depth -= 1
        i += 1
    if depth != 0:
        return None
    return text[open_paren_pos + 1 : i - 1], i


def _extract_balanced_braces(text: str, open_brace_pos: int) -> tuple[str, int] | None:
    if open_brace_pos >= len(text) or text[open_brace_pos] != "{":
        return None
    depth = 1
    i = open_brace_pos + 1
    while i < len(text) and depth > 0:
        if text[i] == "{":
            depth += 1
        elif text[i] == "}":
            depth -= 1
        i += 1
    if depth != 0:
        return None
    return text[open_brace_pos + 1 : i - 1], i


def _line_of_substr(text: str, needle: str) -> int:
    pos = text.find(needle)
    if pos == -1:
        return 1
    return text.count("\n", 0, pos) + 1


def _extract_js_string_array(text: str, ident: str) -> list[str] | None:
    m = re.search(rf"\b{re.escape(ident)}\s*=\s*(?:Object\.freeze\s*\(\s*)?\[([^\]]*)\]", text)
    if m is None:
        return None
    return re.findall(r"""['"]([^'"]+)['"]""", m.group(1))


def check_wire_contract_parity(root: Path) -> list[str]:
    errors: list[str] = []
    contract_rel = "contracts/wire-contract.json"
    contract_path = root / contract_rel
    if not contract_path.is_file():
        return [
            fmt_fail(
                contract_rel,
                1,
                "missing cross-tier wire contract file",
                "create contracts/wire-contract.json as the single source of truth",
            )
        ]
    try:
        contract = json.loads(contract_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        return [
            fmt_fail(
                contract_rel,
                1,
                f"invalid JSON in wire contract ({exc})",
                "fix JSON syntax in contracts/wire-contract.json",
            )
        ]

    required_keys = (
        "apiPath",
        "forbiddenLegacyApiPath",
        "contextMarker",
        "noteMarker",
        "placeTag",
        "maxPlaceSlugLength",
        "maxPlacesPerClip",
        "memoIdPattern",
        "statusTags",
        "hasContextTag",
        "placeKinds",
        "colorTagPrefix",
        "colors",
        "roleTagPrefix",
        "roles",
        "linkLinePrefix",
        "linkKinds",
        "anchorCommentPrefix",
    )
    for key in required_keys:
        if key not in contract:
            errors.append(
                fmt_fail(
                    contract_rel,
                    1,
                    f"missing required contract key '{key}'",
                    f"define '{key}' in contracts/wire-contract.json",
                )
            )
    if errors:
        return errors

    api_path: str = contract["apiPath"]
    legacy_path: str = contract["forbiddenLegacyApiPath"]
    context_marker: str = contract["contextMarker"]
    note_marker: str = contract["noteMarker"]
    place_tag: str = contract["placeTag"]
    max_slug_len: int = contract["maxPlaceSlugLength"]
    max_places_per_clip: int = contract["maxPlacesPerClip"]
    memo_id_pattern: str = contract["memoIdPattern"]
    status_tags: list[str] = contract["statusTags"]
    has_ctx_tag: str = contract["hasContextTag"]
    place_kinds: list[str] = contract["placeKinds"]
    color_tag_prefix: str = contract["colorTagPrefix"]
    colors: list[str] = contract["colors"]
    role_tag_prefix: str = contract["roleTagPrefix"]
    roles: list[str] = contract["roles"]
    link_line_prefix: str = contract["linkLinePrefix"]
    link_kinds: list[str] = contract["linkKinds"]
    anchor_comment_prefix: str = contract["anchorCommentPrefix"]

    tier_files = {
        "swift_client": "Sources/CodingRewindCore/MemosClient.swift",
        "swift_domain": "Sources/CodingRewindCore/DomainModels.swift",
        "swift_knowledge": "Sources/CodingRewindCore/KnowledgeGraph.swift",
        "swift_wire": "Sources/CodingRewindCore/MemosWireFormat.swift",
        "swift_places": "Sources/CodingRewindCore/Places.swift",
        "swift_ctx": "Sources/CodingRewindCore/ContextCommentWireFormat.swift",
        "python": "deploy/vps/enricher/enricher.py",
        "gw_rewind": "deploy/gw-rewind/src/x-rewind/memos-bridge.ts",
        "js": "extensions/web-clipper/memos_payload.mjs",
        "pane_cli_bridge": "antigravity-pane/lib/cli-bridge.mjs",
        "pane_helpers": "antigravity-pane/lib/pane-assets/pane-helpers.js",
        "pane_core": "antigravity-pane/lib/inject/core.js",
    }
    texts: dict[str, str] = {}
    for key, rel in tier_files.items():
        fpath = root / rel
        if not fpath.is_file():
            errors.append(
                fmt_fail(
                    rel,
                    1,
                    "tier file referenced by wire contract check is missing",
                    f"restore {rel} to match contracts/wire-contract.json",
                )
            )
        else:
            texts[key] = fpath.read_text(encoding="utf-8", errors="replace")
    if errors:
        return errors

    for key, rel in tier_files.items():
        if legacy_path in texts[key]:
            errors.append(
                fmt_fail(
                    rel,
                    _line_of_substr(texts[key], legacy_path),
                    f"forbidden legacy API path '{legacy_path}' found",
                    f"replace '{legacy_path}' with '{api_path}' to match contracts/wire-contract.json",
                )
            )

    if f'path: "{api_path}"' not in texts["swift_client"]:
        errors.append(
            fmt_fail(
                tier_files["swift_client"],
                1,
                f"Swift MemosClient does not use contract apiPath '{api_path}'",
                f"update {tier_files['swift_client']} to use '{api_path}' per contracts/wire-contract.json",
            )
        )
    if f"{api_path}?" not in texts["python"] or f"{api_path}/" not in texts["python"]:
        errors.append(
            fmt_fail(
                tier_files["python"],
                1,
                f"Python enricher does not use contract apiPath '{api_path}'",
                f"update {tier_files['python']} to use '{api_path}' per contracts/wire-contract.json",
            )
        )
    if f"{api_path}?" not in texts["js"] or f"{api_path}/" not in texts["js"]:
        errors.append(
            fmt_fail(
                tier_files["js"],
                1,
                f"JS web clipper does not use contract apiPath '{api_path}'",
                f"update {tier_files['js']} to use '{api_path}' per contracts/wire-contract.json",
            )
        )
    if f"{api_path}?" not in texts["gw_rewind"] or f"{api_path}/" not in texts["gw_rewind"]:
        errors.append(
            fmt_fail(
                tier_files["gw_rewind"],
                1,
                f"gw-rewind memos-bridge does not use contract apiPath '{api_path}'",
                f"update {tier_files['gw_rewind']} to use '{api_path}' per contracts/wire-contract.json",
            )
        )

    swift_ctx_m = re.search(r'public static let contextCommentMarker\s*=\s*"([^"]+)"', texts["swift_wire"])
    if swift_ctx_m is None or swift_ctx_m.group(1) != context_marker:
        found = swift_ctx_m.group(1) if swift_ctx_m else "missing"
        line = _line_of_substr(texts["swift_wire"], "contextCommentMarker")
        errors.append(
            fmt_fail(
                tier_files["swift_wire"],
                line,
                f"wire contract drift for contextMarker (expected '{context_marker}', found '{found}')",
                f"update contextCommentMarker in {tier_files['swift_wire']} to '{context_marker}' per contracts/wire-contract.json",
            )
        )
    if "contextCommentMarker" not in texts["swift_ctx"]:
        errors.append(
            fmt_fail(
                tier_files["swift_ctx"],
                1,
                "ContextCommentWireFormat must reference MemosWireFormat.contextCommentMarker",
                f"use contextCommentMarker in {tier_files['swift_ctx']} per contracts/wire-contract.json",
            )
        )
    py_ctx_m = re.search(r'^CONTEXT_MARKER\s*=\s*"([^"]+)"', texts["python"], flags=re.MULTILINE)
    if py_ctx_m is None or py_ctx_m.group(1) != context_marker:
        found = py_ctx_m.group(1) if py_ctx_m else "missing"
        line = _line_of_substr(texts["python"], "CONTEXT_MARKER")
        errors.append(
            fmt_fail(
                tier_files["python"],
                line,
                f"wire contract drift for contextMarker (expected '{context_marker}', found '{found}')",
                f"update CONTEXT_MARKER in {tier_files['python']} to '{context_marker}' per contracts/wire-contract.json",
            )
        )
    if f'"{context_marker}"' not in texts["js"]:
        errors.append(
            fmt_fail(
                tier_files["js"],
                _line_of_substr(texts["js"], "headerLines"),
                f"wire contract drift for contextMarker (expected '{context_marker}')",
                f"update context marker in {tier_files['js']} to '{context_marker}' per contracts/wire-contract.json",
            )
        )
    gw_ctx_m = re.search(r'^const\s+CONTEXT_MARKER\s*=\s*"([^"]+)"', texts["gw_rewind"], flags=re.MULTILINE)
    if gw_ctx_m is None or gw_ctx_m.group(1) != context_marker:
        found = gw_ctx_m.group(1) if gw_ctx_m else "missing"
        errors.append(
            fmt_fail(
                tier_files["gw_rewind"],
                _line_of_substr(texts["gw_rewind"], "CONTEXT_MARKER"),
                f"wire contract drift for contextMarker (expected '{context_marker}', found '{found}')",
                f"update CONTEXT_MARKER in {tier_files['gw_rewind']} to '{context_marker}' per contracts/wire-contract.json",
            )
        )

    swift_note_m = re.search(r'public static let noteCommentMarker\s*=\s*"([^"]+)"', texts["swift_wire"])
    if swift_note_m is None or swift_note_m.group(1) != note_marker:
        found = swift_note_m.group(1) if swift_note_m else "missing"
        line = _line_of_substr(texts["swift_wire"], "noteCommentMarker")
        errors.append(
            fmt_fail(
                tier_files["swift_wire"],
                line,
                f"wire contract drift for noteMarker (expected '{note_marker}', found '{found}')",
                f"update noteCommentMarker in {tier_files['swift_wire']} to '{note_marker}' per contracts/wire-contract.json",
            )
        )
    gw_note_m = re.search(r'^const\s+NOTE_MARKER\s*=\s*"([^"]+)"', texts["gw_rewind"], flags=re.MULTILINE)
    if gw_note_m is None or gw_note_m.group(1) != note_marker:
        found = gw_note_m.group(1) if gw_note_m else "missing"
        errors.append(
            fmt_fail(
                tier_files["gw_rewind"],
                _line_of_substr(texts["gw_rewind"], "NOTE_MARKER"),
                f"wire contract drift for noteMarker (expected '{note_marker}', found '{found}')",
                f"update NOTE_MARKER in {tier_files['gw_rewind']} to '{note_marker}' per contracts/wire-contract.json",
            )
        )

    swift_place_tag_m = re.search(r'public static let placeMarkerTag\s*=\s*"([^"]+)"', texts["swift_places"])
    if swift_place_tag_m is None or swift_place_tag_m.group(1) != place_tag:
        found = swift_place_tag_m.group(1) if swift_place_tag_m else "missing"
        line = _line_of_substr(texts["swift_places"], "placeMarkerTag")
        errors.append(
            fmt_fail(
                tier_files["swift_places"],
                line,
                f"wire contract drift for placeTag (expected '{place_tag}', found '{found}')",
                f"update placeMarkerTag in {tier_files['swift_places']} to '{place_tag}' per contracts/wire-contract.json",
            )
        )
    py_place_tag_m = re.search(r'^PLACE_TAG\s*=\s*"([^"]+)"', texts["python"], flags=re.MULTILINE)
    if py_place_tag_m is None or py_place_tag_m.group(1) != place_tag:
        found = py_place_tag_m.group(1) if py_place_tag_m else "missing"
        line = _line_of_substr(texts["python"], "PLACE_TAG")
        errors.append(
            fmt_fail(
                tier_files["python"],
                line,
                f"wire contract drift for placeTag (expected '{place_tag}', found '{found}')",
                f"update PLACE_TAG in {tier_files['python']} to '{place_tag}' per contracts/wire-contract.json",
            )
        )
    gw_place_tag_m = re.search(r'^const\s+PLACE_TAG\s*=\s*"([^"]+)"', texts["gw_rewind"], flags=re.MULTILINE)
    if gw_place_tag_m is None or gw_place_tag_m.group(1) != place_tag:
        found = gw_place_tag_m.group(1) if gw_place_tag_m else "missing"
        errors.append(
            fmt_fail(
                tier_files["gw_rewind"],
                _line_of_substr(texts["gw_rewind"], "PLACE_TAG"),
                f"wire contract drift for placeTag (expected '{place_tag}', found '{found}')",
                f"update PLACE_TAG in {tier_files['gw_rewind']} to '{place_tag}' per contracts/wire-contract.json",
            )
        )

    swift_slug_m = re.search(r"public static let maxLength\s*=\s*(\d+)", texts["swift_places"])
    if swift_slug_m is None or int(swift_slug_m.group(1)) != max_slug_len:
        found = swift_slug_m.group(1) if swift_slug_m else "missing"
        line = _line_of_substr(texts["swift_places"], "maxLength")
        errors.append(
            fmt_fail(
                tier_files["swift_places"],
                line,
                f"wire contract drift for maxPlaceSlugLength (expected {max_slug_len}, found {found})",
                f"update PlaceSlug.maxLength in {tier_files['swift_places']} to {max_slug_len} per contracts/wire-contract.json",
            )
        )
    py_slug_m = re.search(r"^MAX_PLACE_SLUG_LENGTH\s*=\s*(\d+)", texts["python"], flags=re.MULTILINE)
    if py_slug_m is None or int(py_slug_m.group(1)) != max_slug_len:
        found = py_slug_m.group(1) if py_slug_m else "missing"
        line = _line_of_substr(texts["python"], "MAX_PLACE_SLUG_LENGTH")
        errors.append(
            fmt_fail(
                tier_files["python"],
                line,
                f"wire contract drift for maxPlaceSlugLength (expected {max_slug_len}, found {found})",
                f"update MAX_PLACE_SLUG_LENGTH in {tier_files['python']} to {max_slug_len} per contracts/wire-contract.json",
            )
        )
    gw_slug_m = re.search(r"^const\s+MAX_PLACE_SLUG_LENGTH\s*=\s*(\d+)", texts["gw_rewind"], flags=re.MULTILINE)
    if gw_slug_m is None or int(gw_slug_m.group(1)) != max_slug_len:
        found = gw_slug_m.group(1) if gw_slug_m else "missing"
        errors.append(
            fmt_fail(
                tier_files["gw_rewind"],
                _line_of_substr(texts["gw_rewind"], "MAX_PLACE_SLUG_LENGTH"),
                f"wire contract drift for maxPlaceSlugLength (expected {max_slug_len}, found {found})",
                f"update MAX_PLACE_SLUG_LENGTH in {tier_files['gw_rewind']} to {max_slug_len} per contracts/wire-contract.json",
            )
        )

    py_max_places_m = re.search(r"^MAX_PLACES_PER_CLIP\s*=\s*(\d+)", texts["python"], flags=re.MULTILINE)
    if py_max_places_m is None or int(py_max_places_m.group(1)) != max_places_per_clip:
        found = py_max_places_m.group(1) if py_max_places_m else "missing"
        line = _line_of_substr(texts["python"], "MAX_PLACES_PER_CLIP")
        errors.append(
            fmt_fail(
                tier_files["python"],
                line,
                f"wire contract drift for maxPlacesPerClip (expected {max_places_per_clip}, found {found})",
                f"update MAX_PLACES_PER_CLIP in {tier_files['python']} to {max_places_per_clip} per contracts/wire-contract.json",
            )
        )

    js_pattern_m = re.search(r"export const CLIP_ID_PATTERN\s*=\s*/([^/]+)/;", texts["js"])
    if js_pattern_m is None or js_pattern_m.group(1) != memo_id_pattern:
        found = js_pattern_m.group(1) if js_pattern_m else "missing"
        line = _line_of_substr(texts["js"], "CLIP_ID_PATTERN")
        errors.append(
            fmt_fail(
                tier_files["js"],
                line,
                f"wire contract drift for memoIdPattern (expected '{memo_id_pattern}', found '{found}')",
                f"update CLIP_ID_PATTERN in {tier_files['js']} to /{memo_id_pattern}/ per contracts/wire-contract.json",
            )
        )
    gw_pattern_m = re.search(r"export const MEMO_ID_PATTERN\s*=\s*/([^/]+)/;", texts["gw_rewind"])
    if gw_pattern_m is None or gw_pattern_m.group(1) != memo_id_pattern:
        found = gw_pattern_m.group(1) if gw_pattern_m else "missing"
        errors.append(
            fmt_fail(
                tier_files["gw_rewind"],
                _line_of_substr(texts["gw_rewind"], "MEMO_ID_PATTERN"),
                f"wire contract drift for memoIdPattern (expected '{memo_id_pattern}', found '{found}')",
                f"update MEMO_ID_PATTERN in {tier_files['gw_rewind']} to /{memo_id_pattern}/ per contracts/wire-contract.json",
            )
        )
    mid_len_m = re.search(r"\{0,(\d+)\}", memo_id_pattern)
    expected_memo_id_max = int(mid_len_m.group(1)) + 2 if mid_len_m else 36
    swift_id_m = re.search(r"func isValidMemoID\([^)]*\)\s*->\s*Bool\s*\{[^}]*bytes\.count\s*<=\s*(\d+)", texts["swift_wire"])
    if swift_id_m is None or int(swift_id_m.group(1)) != expected_memo_id_max:
        found = swift_id_m.group(1) if swift_id_m else "missing"
        line = _line_of_substr(texts["swift_wire"], "isValidMemoID")
        errors.append(
            fmt_fail(
                tier_files["swift_wire"],
                line,
                f"wire contract drift for memoIdPattern max length (expected {expected_memo_id_max}, found {found})",
                f"update isValidMemoID in {tier_files['swift_wire']} to match contracts/wire-contract.json",
            )
        )

    for tag in status_tags:
        if f'"{tag}"' not in texts["swift_wire"] and f"{tag} " not in texts["swift_wire"]:
            errors.append(
                fmt_fail(
                    tier_files["swift_wire"],
                    1,
                    f"wire contract drift for statusTags (missing '{tag}')",
                    f"ensure {tier_files['swift_wire']} handles '{tag}' per contracts/wire-contract.json",
                )
            )
        if f'"{tag}"' not in texts["python"]:
            errors.append(
                fmt_fail(
                    tier_files["python"],
                    1,
                    f"wire contract drift for statusTags (missing '{tag}')",
                    f"ensure {tier_files['python']} handles '{tag}' per contracts/wire-contract.json",
                )
            )
        if f'"{tag}"' not in texts["gw_rewind"]:
            errors.append(
                fmt_fail(
                    tier_files["gw_rewind"],
                    1,
                    f"wire contract drift for statusTags (missing '{tag}')",
                    f"ensure {tier_files['gw_rewind']} handles '{tag}' per contracts/wire-contract.json",
                )
            )
    if status_tags and status_tags[0] not in texts["js"]:
        errors.append(
            fmt_fail(
                tier_files["js"],
                1,
                f"wire contract drift for statusTags (missing '{status_tags[0]}')",
                f"ensure {tier_files['js']} emits '{status_tags[0]}' per contracts/wire-contract.json",
            )
        )

    for tier_key in ("swift_wire", "python", "js", "gw_rewind"):
        if has_ctx_tag not in texts[tier_key]:
            errors.append(
                fmt_fail(
                    tier_files[tier_key],
                    1,
                    f"wire contract drift for hasContextTag (missing '{has_ctx_tag}')",
                    f"ensure {tier_files[tier_key]} uses '{has_ctx_tag}' per contracts/wire-contract.json",
                )
            )

    swift_kind_enum = re.search(r"public enum PlaceKind\b[^{]*\{([^}]*)\}", texts["swift_places"])
    swift_kinds = re.findall(r"\bcase\s+([a-z]+)\b", swift_kind_enum.group(1)) if swift_kind_enum else []
    if swift_kinds != place_kinds:
        errors.append(
            fmt_fail(
                tier_files["swift_places"],
                _line_of_substr(texts["swift_places"], "enum PlaceKind"),
                f"wire contract drift for placeKinds (expected {place_kinds}, found {swift_kinds})",
                f"update PlaceKind cases in {tier_files['swift_places']} to match contracts/wire-contract.json",
            )
        )
    py_kinds_m = re.search(r'_PLACE_REF_RE\s*=\s*re\.compile\(r"\(\?:([a-z|]+)\)/', texts["python"])
    py_kinds = py_kinds_m.group(1).split("|") if py_kinds_m else []
    if py_kinds != place_kinds:
        errors.append(
            fmt_fail(
                tier_files["python"],
                _line_of_substr(texts["python"], "_PLACE_REF_RE"),
                f"wire contract drift for placeKinds (expected {place_kinds}, found {py_kinds})",
                f"update _PLACE_REF_RE in {tier_files['python']} to match contracts/wire-contract.json",
            )
        )
    gw_kinds_m = re.search(r"const\s+PLACE_REF_RE\s*=\s*/\^\(\?:([a-z|]+)\)\\/", texts["gw_rewind"])
    gw_kinds = gw_kinds_m.group(1).split("|") if gw_kinds_m else []
    if gw_kinds != place_kinds:
        errors.append(
            fmt_fail(
                tier_files["gw_rewind"],
                _line_of_substr(texts["gw_rewind"], "PLACE_REF_RE"),
                f"wire contract drift for placeKinds (expected {place_kinds}, found {gw_kinds})",
                f"update PLACE_REF_RE in {tier_files['gw_rewind']} to match contracts/wire-contract.json",
            )
        )

    swift_color_enum_m = re.search(r"public enum SnippetColor\b[^{]*\{", texts["swift_domain"])
    swift_color_body = ""
    if swift_color_enum_m is not None:
        extracted_color_enum = _extract_balanced_braces(texts["swift_domain"], swift_color_enum_m.end() - 1)
        if extracted_color_enum is not None:
            swift_color_body = extracted_color_enum[0]
    swift_colors = re.findall(r"^\s*case\s+([a-z]+)\s*$", swift_color_body, flags=re.MULTILINE)
    if swift_colors != colors:
        errors.append(
            fmt_fail(
                tier_files["swift_domain"],
                _line_of_substr(texts["swift_domain"], "enum SnippetColor"),
                f"wire contract drift for colors (expected {colors}, found {swift_colors})",
                f"update SnippetColor cases in {tier_files['swift_domain']} to match contracts/wire-contract.json",
            )
        )
    if f'"{color_tag_prefix}"' not in texts["swift_domain"] and f'"{color_tag_prefix}"' not in texts["swift_wire"]:
        errors.append(
            fmt_fail(
                tier_files["swift_domain"],
                _line_of_substr(texts["swift_domain"], "enum SnippetColor"),
                f"wire contract drift for colorTagPrefix (missing '{color_tag_prefix}')",
                f"use '{color_tag_prefix}' in {tier_files['swift_domain']} per contracts/wire-contract.json",
            )
        )

    swift_anchor_m = re.search(r'public static let anchorMarkerPrefix\s*=\s*"([^"]+)"', texts["swift_wire"])
    if swift_anchor_m is None or swift_anchor_m.group(1) != anchor_comment_prefix:
        found = swift_anchor_m.group(1) if swift_anchor_m else "missing"
        line = _line_of_substr(texts["swift_wire"], "anchorMarkerPrefix")
        errors.append(
            fmt_fail(
                tier_files["swift_wire"],
                line,
                f"wire contract drift for anchorCommentPrefix (expected '{anchor_comment_prefix}', found '{found}')",
                f"update anchorMarkerPrefix in {tier_files['swift_wire']} to '{anchor_comment_prefix}' per contracts/wire-contract.json",
            )
        )

    ctx_label_m = re.search(r"_CONTEXT_LABEL_RE\s*=\s*re\.compile\s*\(", texts["python"])
    ctx_label_expr = ""
    if ctx_label_m is not None:
        extracted_ctx_re = _extract_balanced_parens(texts["python"], ctx_label_m.end() - 1)
        if extracted_ctx_re is not None:
            ctx_label_expr = extracted_ctx_re[0]
    for anchor_label in ("Step Index:", "Turn Index:", "Message Role:"):
        if anchor_label not in ctx_label_expr:
            errors.append(
                fmt_fail(
                    tier_files["python"],
                    _line_of_substr(texts["python"], "_CONTEXT_LABEL_RE"),
                    f"enricher _CONTEXT_LABEL_RE does not skip '{anchor_label}' anchor header",
                    f"include '{anchor_label}[^\\n]*' in _CONTEXT_LABEL_RE in {tier_files['python']}",
                )
            )

    pane_color_checks = (
        ("pane_cli_bridge", "VALID_COLORS"),
        ("pane_helpers", "COLOR_ORDER"),
        ("pane_core", "COLOR_ORDER"),
        ("js", "VALID_COLORS"),
        ("gw_rewind", "VALID_COLORS"),
    )
    for tier_key, ident in pane_color_checks:
        found_colors = _extract_js_string_array(texts[tier_key], ident)
        if found_colors != colors:
            errors.append(
                fmt_fail(
                    tier_files[tier_key],
                    _line_of_substr(texts[tier_key], ident),
                    f"wire contract drift for colors in {ident} (expected {colors}, found {found_colors})",
                    f"update {ident} in {tier_files[tier_key]} to match contracts/wire-contract.json",
                )
            )
    if f'"{color_tag_prefix}"' not in texts["js"] and f"'{color_tag_prefix}'" not in texts["js"]:
        errors.append(
            fmt_fail(
                tier_files["js"],
                _line_of_substr(texts["js"], "VALID_COLORS"),
                f"wire contract drift for colorTagPrefix (missing '{color_tag_prefix}')",
                f"use '{color_tag_prefix}' in {tier_files['js']} per contracts/wire-contract.json",
            )
        )
    if f'"{color_tag_prefix}"' not in texts["gw_rewind"]:
        errors.append(
            fmt_fail(
                tier_files["gw_rewind"],
                _line_of_substr(texts["gw_rewind"], "COLOR_TAG_PREFIX"),
                f"wire contract drift for colorTagPrefix (missing '{color_tag_prefix}')",
                f"use '{color_tag_prefix}' in {tier_files['gw_rewind']} per contracts/wire-contract.json",
            )
        )
    if f'"{role_tag_prefix}"' not in texts["gw_rewind"]:
        errors.append(
            fmt_fail(
                tier_files["gw_rewind"],
                _line_of_substr(texts["gw_rewind"], "ROLE_TAG_PREFIX"),
                f"wire contract drift for roleTagPrefix (missing '{role_tag_prefix}')",
                f"use '{role_tag_prefix}' in {tier_files['gw_rewind']} per contracts/wire-contract.json",
            )
        )
    gw_parse_m = re.search(r"export function parseClipMemoContent\b[^{]*\{", texts["gw_rewind"])
    gw_parse_body = ""
    if gw_parse_m is not None:
        extracted_gw_parse = _extract_balanced_braces(texts["gw_rewind"], gw_parse_m.end() - 1)
        if extracted_gw_parse is not None:
            gw_parse_body = extracted_gw_parse[0]
    if "ROLE_TAG_PREFIX" not in gw_parse_body:
        errors.append(
            fmt_fail(
                tier_files["gw_rewind"],
                _line_of_substr(texts["gw_rewind"], "export function parseClipMemoContent"),
                "wire contract drift: parseClipMemoContent does not filter ROLE_TAG_PREFIX out of customTags",
                f"skip #{role_tag_prefix}* in parseClipMemoContent in {tier_files['gw_rewind']} to prevent duplicate role tags on rewrite",
            )
        )

    swift_role_enum_m = re.search(r"public enum SnippetRole\b[^{]*\{", texts["swift_knowledge"])
    swift_role_body = ""
    if swift_role_enum_m is not None:
        extracted_role_enum = _extract_balanced_braces(texts["swift_knowledge"], swift_role_enum_m.end() - 1)
        if extracted_role_enum is not None:
            swift_role_body = extracted_role_enum[0]
    swift_roles = re.findall(r"^\s*case\s+([a-z]+)\s*$", swift_role_body, flags=re.MULTILINE)
    if swift_roles != roles:
        errors.append(
            fmt_fail(
                tier_files["swift_knowledge"],
                _line_of_substr(texts["swift_knowledge"], "enum SnippetRole"),
                f"wire contract drift for roles (expected {roles}, found {swift_roles})",
                f"update SnippetRole cases in {tier_files['swift_knowledge']} to match contracts/wire-contract.json",
            )
        )
    if f'"{role_tag_prefix}"' not in texts["swift_knowledge"]:
        errors.append(
            fmt_fail(
                tier_files["swift_knowledge"],
                _line_of_substr(texts["swift_knowledge"], "enum SnippetRole"),
                f"wire contract drift for roleTagPrefix (missing '{role_tag_prefix}')",
                f"use '{role_tag_prefix}' in {tier_files['swift_knowledge']} per contracts/wire-contract.json",
            )
        )

    js_role_checks = (
        ("pane_cli_bridge", "VALID_ROLES"),
        ("js", "VALID_ROLES"),
    )
    for tier_key, ident in js_role_checks:
        found_roles = _extract_js_string_array(texts[tier_key], ident)
        if found_roles != roles:
            errors.append(
                fmt_fail(
                    tier_files[tier_key],
                    _line_of_substr(texts[tier_key], ident),
                    f"wire contract drift for roles in {ident} (expected {roles}, found {found_roles})",
                    f"update {ident} in {tier_files[tier_key]} to match contracts/wire-contract.json",
                )
            )
        if f'"{role_tag_prefix}"' not in texts[tier_key] and f"'{role_tag_prefix}'" not in texts[tier_key]:
            errors.append(
                fmt_fail(
                    tier_files[tier_key],
                    _line_of_substr(texts[tier_key], ident),
                    f"wire contract drift for roleTagPrefix (missing '{role_tag_prefix}')",
                    f"use '{role_tag_prefix}' in {tier_files[tier_key]} per contracts/wire-contract.json",
                )
            )
    if f"'{role_tag_prefix}'" not in texts["pane_helpers"] and f'"{role_tag_prefix}"' not in texts["pane_helpers"]:
        errors.append(
            fmt_fail(
                tier_files["pane_helpers"],
                1,
                f"wire contract drift for roleTagPrefix (missing '{role_tag_prefix}')",
                f"use '{role_tag_prefix}' in {tier_files['pane_helpers']} per contracts/wire-contract.json",
            )
        )

    reserved_tag_m = re.search(
        r"const\s+RESERVED_CAPTURE_TAG\s*=\s*/\^\(\?:([a-z|]+)\)\(\?:\\\/\|\$\)/i;",
        texts["js"],
    )
    reserved_namespaces = set(reserved_tag_m.group(1).split("|")) if reserved_tag_m else set()
    color_ns = color_tag_prefix.rstrip("/")
    role_ns = role_tag_prefix.rstrip("/")
    required_reserved = {"rewind", "source", *place_kinds, color_ns, role_ns}
    missing_reserved = sorted(required_reserved - reserved_namespaces)
    if missing_reserved:
        errors.append(
            fmt_fail(
                tier_files["js"],
                _line_of_substr(texts["js"], "RESERVED_CAPTURE_TAG"),
                f"RESERVED_CAPTURE_TAG is missing reserved namespaces {missing_reserved}",
                f"include {', '.join(missing_reserved)} in RESERVED_CAPTURE_TAG in {tier_files['js']} per contracts/wire-contract.json",
            )
        )

    swift_link_prefix_m = re.search(r'public static let linkLinePrefix\s*=\s*"([^"]+)"', texts["swift_wire"])
    if swift_link_prefix_m is None or swift_link_prefix_m.group(1) != link_line_prefix:
        found = swift_link_prefix_m.group(1) if swift_link_prefix_m else "missing"
        errors.append(
            fmt_fail(
                tier_files["swift_wire"],
                _line_of_substr(texts["swift_wire"], "linkLinePrefix"),
                f"wire contract drift for linkLinePrefix (expected '{link_line_prefix}', found '{found}')",
                f"update linkLinePrefix in {tier_files['swift_wire']} to '{link_line_prefix}' per contracts/wire-contract.json",
            )
        )

    swift_link_enum_m = re.search(r"public enum SnippetLinkKind\b[^{]*\{", texts["swift_knowledge"])
    swift_link_body = ""
    if swift_link_enum_m is not None:
        extracted_link_enum = _extract_balanced_braces(texts["swift_knowledge"], swift_link_enum_m.end() - 1)
        if extracted_link_enum is not None:
            swift_link_body = extracted_link_enum[0]
    swift_link_kinds = re.findall(r'^\s*case\s+[A-Za-z0-9_]+\s*=\s*"([^"]+)"\s*$', swift_link_body, flags=re.MULTILINE)
    if swift_link_kinds != link_kinds:
        errors.append(
            fmt_fail(
                tier_files["swift_knowledge"],
                _line_of_substr(texts["swift_knowledge"], "enum SnippetLinkKind"),
                f"wire contract drift for linkKinds (expected {link_kinds}, found {swift_link_kinds})",
                f"update SnippetLinkKind cases in {tier_files['swift_knowledge']} to match contracts/wire-contract.json",
            )
        )

    py_link_re_m = re.search(r"_LINK_LINE_RE\s*=\s*re\.compile\s*\(", texts["python"])
    py_link_expr = ""
    if py_link_re_m is not None:
        extracted_link_re = _extract_balanced_parens(texts["python"], py_link_re_m.end() - 1)
        if extracted_link_re is not None:
            py_link_expr = extracted_link_re[0]
    escaped_link_prefix = link_line_prefix.replace("*", r"\*")
    if f"^{escaped_link_prefix}" not in py_link_expr:
        errors.append(
            fmt_fail(
                tier_files["python"],
                _line_of_substr(texts["python"], "_LINK_LINE_RE"),
                f"wire contract drift for linkLinePrefix in _LINK_LINE_RE (expected '^{escaped_link_prefix}')",
                f"update _LINK_LINE_RE prefix in {tier_files['python']} to match contracts/wire-contract.json",
            )
        )
    py_link_kinds_m = re.search(r"\(\?:([a-z-]+(?:\|[a-z-]+)*)\)", py_link_expr)
    py_link_kinds = py_link_kinds_m.group(1).split("|") if py_link_kinds_m else []
    if py_link_kinds != link_kinds:
        errors.append(
            fmt_fail(
                tier_files["python"],
                _line_of_substr(texts["python"], "_LINK_LINE_RE"),
                f"wire contract drift for linkKinds (expected {link_kinds}, found {py_link_kinds})",
                f"update _LINK_LINE_RE link kinds in {tier_files['python']} to match contracts/wire-contract.json",
            )
        )

    gw_link_re_m = re.search(r"^const\s+LINK_LINE_RE\s*=\s*/(.+)/;", texts["gw_rewind"], flags=re.MULTILINE)
    gw_link_expr = gw_link_re_m.group(1) if gw_link_re_m else ""
    if f"^{escaped_link_prefix}" not in gw_link_expr:
        errors.append(
            fmt_fail(
                tier_files["gw_rewind"],
                _line_of_substr(texts["gw_rewind"], "LINK_LINE_RE"),
                f"wire contract drift for linkLinePrefix in LINK_LINE_RE (expected '^{escaped_link_prefix}')",
                f"update LINK_LINE_RE prefix in {tier_files['gw_rewind']} to match contracts/wire-contract.json",
            )
        )
    gw_link_kinds_m = re.search(r"\(\?:([a-z-]+(?:\|[a-z-]+)*)\)", gw_link_expr)
    gw_link_kinds = gw_link_kinds_m.group(1).split("|") if gw_link_kinds_m else []
    if gw_link_kinds != link_kinds:
        errors.append(
            fmt_fail(
                tier_files["gw_rewind"],
                _line_of_substr(texts["gw_rewind"], "LINK_LINE_RE"),
                f"wire contract drift for linkKinds (expected {link_kinds}, found {gw_link_kinds})",
                f"update LINK_LINE_RE link kinds in {tier_files['gw_rewind']} to match contracts/wire-contract.json",
            )
        )

    return errors


def _has_raw_ax_id(source: str, call: re.Match[str]) -> bool:
    """Inspect only the identifier arguments or the assigned expression."""
    label_pattern = None
    if call["helper"] or call["ui"] == "disclosure":
        label_pattern = r"\s*id\s*:"
    elif call["ui"] == "deleteBar":
        label_pattern = r"\s*(?:bar|cancel|confirm)\s*:"

    start = call.end()
    id_position = 2 if call["ui"] == "icon" else 0
    position = 0
    stack = []
    for token in AX_ARGUMENT_TOKEN_RE.finditer(source, start):
        part = token.group()
        if part.endswith(("(", "[", "{")):
            stack.append(part)
        elif part in ")]}":
            if not stack:
                break
            stack.pop()
        elif not stack and call["assignment"] and part in ";\n":
            if part == "\n" and (
                source[start:token.start()].rstrip().endswith(("?", ":"))
                or source[token.end():].lstrip().startswith(("?", ":"))
            ):
                continue
            break
        elif not stack and part == ",":
            if not label_pattern and position == id_position:
                break
            position += 1
            start = token.end()
        elif part == '"' and all(opener == "(" for opener in stack):
            # Allow grouping parentheses but ignore arguments inside calls such as AXID.HUD.card("key").
            if label_pattern:
                if re.match(label_pattern, source[start:token.start()]):
                    return True
            elif position == id_position:
                return True
    return False


def check_centralized_ax_identifiers(root: Path) -> list[str]:
    errors: list[str] = []
    registry_rel = "Sources/CodingRewindApp/AccessibilityID.swift"
    registry_path = root / registry_rel
    if not registry_path.is_file():
        errors.append(
            fmt_fail(
                registry_rel,
                1,
                "AccessibilityID.swift registry is missing",
                "create Sources/CodingRewindApp/AccessibilityID.swift defining package enum AXID",
            )
        )
    else:
        registry_text = read_utf8(registry_path)
        if registry_text is not None:
            uncommented = mask_c_like_comments(registry_text)
            idx = LineIndex(uncommented)
            seen_literals: dict[str, tuple[int, str]] = {}
            for m in AXID_STATIC_LITERAL_DEF_RE.finditer(uncommented):
                ident = m.group(1)
                value = m.group(2)
                lineno = idx.line_of(m.start())
                if value in seen_literals:
                    first_line, first_ident = seen_literals[value]
                    errors.append(
                        fmt_fail(
                            registry_rel,
                            lineno,
                            f"duplicate static AX identifier literal '{value}' on '{ident}' (already defined on '{first_ident}' at line {first_line})",
                            "reuse the existing AXID constant or assign a unique identifier string",
                        )
                    )
                else:
                    seen_literals[value] = (lineno, ident)

    for rel in walk_tree_files(root, ("Sources/CodingRewindApp",)):
        if rel.suffix != ".swift":
            continue
        rel_posix = rel.as_posix()
        if rel_posix == registry_rel:
            continue
        text = read_utf8(root / rel)
        if text is None:
            continue
        masked = mask_swift_comments(text, mask_strings=True)
        idx = LineIndex(masked)
        for m in AX_IDENTIFIER_CALL_RE.finditer(masked):
            if _has_raw_ax_id(masked, m):
                errors.append(
                    fmt_fail(
                        rel_posix,
                        idx.line_of(m.start()),
                        "raw string literal for accessibility identifier is forbidden outside AccessibilityID.swift",
                        "define the identifier in Sources/CodingRewindApp/AccessibilityID.swift and reference AXID.*",
                    )
                )

    return errors


def run_all_checks(root: Path) -> list[str]:
    violations: list[str] = []
    violations.extend(check_no_tooltip_in_app(root))
    violations.extend(check_forbidden_app_surface_tokens(root))
    violations.extend(check_no_direct_nsworkspace_open(root))
    violations.extend(check_no_dom_collection_array_methods(root))
    violations.extend(check_antigravity_pane_boundaries(root))
    violations.extend(check_wire_contract_parity(root))
    violations.extend(check_centralized_ax_identifiers(root))
    return violations


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Structural invariant and wire-contract linter.")
    parser.add_argument(
        "--root",
        type=Path,
        default=Path(__file__).resolve().parent.parent,
        help="Repository root to lint.",
    )
    args = parser.parse_args(argv)
    root = args.root.expanduser().resolve()
    violations = run_all_checks(root)
    if violations:
        for line in violations:
            print(line, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
