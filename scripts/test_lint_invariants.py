#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
from __future__ import annotations

import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True

REPO_ROOT = Path(__file__).resolve().parent.parent
LINT_SCRIPT = REPO_ROOT / "scripts" / "lint_invariants.py"
AX_ID_PROBES = (
    'field.configure("Search", id: "raw.id", label: "Search")',
    'toggle.configure("Launch", id: "raw.id", value: true, change: change)',
    'RewindUI.icon("play", label("Go", "Play"), "raw.id", help: "Play") {}',
    'RewindPicker(["A", "B"], selected: "A", id: "raw.id", label: "Pick", title: { $0 }) { _ in }',
    'RewindToggle("Enabled", true, id: "raw.id") { _ in }',
    'PopupButton("Save", id: "raw.id") {}',
    'RewindUI.deleteBar("Delete?", coordinator: c, bar: "raw.id", cancel: cancel, confirm: confirm)',
    'RewindUI.deleteBar("Delete?", coordinator: c, bar: bar, cancel: "raw.id", confirm: confirm)',
    'RewindUI.deleteBar("Delete?", coordinator: c, bar: bar, cancel: cancel, confirm: "raw.id")',
    'accessibilityIdentifier = "raw.id"',
    'accessibilityIdentifier = ("raw.id")',
    'view.accessibilityIdentifier = flag ? "raw.id" : AXID.HUD.launch',
    'view.accessibilityIdentifier = flag ? AXID.HUD.launch : "raw.id"',
    'accessibilityIdentifier = flag\n    ? AXID.HUD.launch\n    : "raw.id"',
)
COPY_ITEMS = (
    "Sources",
    "Tests",
    "deploy",
    "extensions",
    "dsh-plugin",
    "antigravity-pane",
    "scripts",
    "contracts",
)
IGNORE_NAMES = shutil.ignore_patterns(
    ".git",
    ".build",
    "Vendor",
    "node_modules",
    "__pycache__",
    "*.pyc",
    "dist",
    ".test-data",
)


def run_linter(root: Path) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, "-B", str(LINT_SCRIPT), "--root", str(root)],
        capture_output=True,
        text=True,
        check=False,
    )


def copy_repo_subset(dest: Path) -> None:
    for item in COPY_ITEMS:
        src = REPO_ROOT / item
        dst = dest / item
        if src.is_dir():
            shutil.copytree(src, dst, symlinks=False, ignore=IGNORE_NAMES)
        elif src.is_file():
            shutil.copy2(src, dst)


class LintInvariantsTest(unittest.TestCase):
    def _make_temp_repo(self) -> tempfile.TemporaryDirectory[str]:
        build_dir = REPO_ROOT / ".build"
        build_dir.mkdir(parents=True, exist_ok=True)
        temp_dir = tempfile.TemporaryDirectory(dir=build_dir, prefix="lint-invariants-test-")
        copy_repo_subset(Path(temp_dir.name))
        return temp_dir

    def test_clean_repo_passes(self) -> None:
        proc = run_linter(REPO_ROOT)
        self.assertEqual(proc.returncode, 0, msg=f"unexpected stderr:\n{proc.stderr}")
        self.assertEqual(proc.stderr.strip(), "")

    def test_b_rejects_tooltip_assignment_in_app(self) -> None:
        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            target = root / "Sources/CodingRewindApp/SystemURLOpener.swift"
            target.write_text(
                target.read_text(encoding="utf-8")
                + '\nfunc badTooltip(_ button: NSStatusBarButton) {\n    button.toolTip = "Coding Rewind"\n}\n',
                encoding="utf-8",
            )

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("FAIL: Sources/CodingRewindApp/SystemURLOpener.swift:", proc.stderr)
            self.assertIn("setAccessibilityLabel(_:)", proc.stderr)
            self.assertIn("Fix:", proc.stderr)

    def test_c_rejects_url_schemes_and_custom_scheme(self) -> None:
        with self._make_temp_repo() as tmp:
            root = Path(tmp)

            core_file = root / "Sources/CodingRewindCore/MemosWireFormat.swift"
            core_file.write_text(
                core_file.read_text(encoding="utf-8") + '\nlet legacyLink = "coding-rewind://stash"\n',
                encoding="utf-8",
            )

            bundle_script = root / "scripts/build-app-bundle.sh"
            bundle_script.write_text(
                bundle_script.read_text(encoding="utf-8") + "\nprintf '<key>CFBundleURLSchemes</key>\\n'\n",
                encoding="utf-8",
            )

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("coding-rewind://", proc.stderr)
            self.assertIn("CFBundleURLSchemes", proc.stderr)
            self.assertIn("Fix:", proc.stderr)

    def test_d_rejects_direct_nsworkspace_shared_open(self) -> None:
        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            target = root / "Sources/CodingRewindApp/SettingsViews.swift"
            target.write_text(
                target.read_text(encoding="utf-8")
                + '\nfunc badOpen(_ url: URL) {\n    NSWorkspace.shared.open(url)\n}\n',
                encoding="utf-8",
            )

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("FAIL: Sources/CodingRewindApp/SettingsViews.swift:", proc.stderr)
            self.assertIn("SystemURLOpener.open(_:)", proc.stderr)
            self.assertIn("Fix:", proc.stderr)

    def test_e_rejects_direct_array_methods_on_dom_collections(self) -> None:
        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            target = root / "extensions/web-clipper/extractors.mjs"
            target.write_text(
                target.read_text(encoding="utf-8")
                + "\nexport function badDom(node, range) {\n"
                + "  const a = node.childNodes.some((x) => Boolean(x));\n"
                + "  const b = node.children.map((x) => x);\n"
                + "  const c = range.getClientRects().filter((r) => r.width > 0);\n"
                + "  return [a, b, c];\n"
                + "}\n",
                encoding="utf-8",
            )

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("FAIL: extensions/web-clipper/extractors.mjs:", proc.stderr)
            self.assertIn(".childNodes.some(", proc.stderr)
            self.assertIn(".children.map(", proc.stderr)
            self.assertIn("getClientRects().filter(", proc.stderr)
            self.assertIn("Array.from(...)", proc.stderr)
            self.assertIn("Fix:", proc.stderr)

    def test_h_rejects_cross_tier_wire_contract_drift(self) -> None:
        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            contract = json.loads((root / "contracts/wire-contract.json").read_text(encoding="utf-8"))

            swift_places = root / "Sources/CodingRewindCore/Places.swift"
            swift_places.write_text(
                swift_places.read_text(encoding="utf-8").replace(
                    "public static let maxLength = 28",
                    "public static let maxLength = 32",
                    1,
                ),
                encoding="utf-8",
            )

            py_enricher = root / "deploy/vps/enricher/enricher.py"
            py_enricher.write_text(
                py_enricher.read_text(encoding="utf-8").replace(
                    f'CONTEXT_MARKER = "{contract["contextMarker"]}"',
                    'CONTEXT_MARKER = "<!-- rewind-context-v2 -->"',
                    1,
                ),
                encoding="utf-8",
            )

            js_payload = root / "extensions/web-clipper/memos_payload.mjs"
            js_payload.write_text(
                js_payload.read_text(encoding="utf-8").replace(
                    f'{contract["apiPath"]}?memoId=',
                    f'{contract["forbiddenLegacyApiPath"]}?memoId=',
                    1,
                ),
                encoding="utf-8",
            )

            gw_bridge = root / "deploy/gw-rewind/src/x-rewind/memos-bridge.ts"
            gw_bridge.write_text(
                gw_bridge.read_text(encoding="utf-8").replace(
                    f'const NOTE_MARKER = "{contract["noteMarker"]}";',
                    'const NOTE_MARKER = "<!-- rewind-note-v2 -->";',
                    1,
                ),
                encoding="utf-8",
            )

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("FAIL: Sources/CodingRewindCore/Places.swift:", proc.stderr)
            self.assertIn("FAIL: deploy/vps/enricher/enricher.py:", proc.stderr)
            self.assertIn("FAIL: extensions/web-clipper/memos_payload.mjs:", proc.stderr)
            self.assertIn("FAIL: deploy/gw-rewind/src/x-rewind/memos-bridge.ts:", proc.stderr)
            self.assertIn("contracts/wire-contract.json", proc.stderr)
            self.assertIn("Fix:", proc.stderr)

    def test_j_rejects_dom_collection_array_methods_in_antigravity_pane(self) -> None:
        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            target = root / "antigravity-pane/lib/inject/core.js"
            target.write_text(
                target.read_text(encoding="utf-8")
                + "\nfunction badPaneDom(node) {\n  return node.childNodes.some(function (x) { return Boolean(x); });\n}\n",
                encoding="utf-8",
            )

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("FAIL: antigravity-pane/lib/inject/core.js:", proc.stderr)
            self.assertIn(".childNodes.some(", proc.stderr)
            self.assertIn("Array.from(...)", proc.stderr)
            self.assertIn("Fix:", proc.stderr)

    def test_k_rejects_unsafe_html_sink_in_antigravity_pane(self) -> None:
        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            target = root / "antigravity-pane/lib/pane-assets/pane-client.js"
            target.write_text(
                target.read_text(encoding="utf-8")
                + "\nfunction badSink(el) {\n"
                + "  el.innerHTML = 'x';\n"
                + "  el.outerHTML = 'y';\n"
                + "  el.insertAdjacentHTML('beforeend', 'z');\n"
                + "  document.write('w');\n"
                + "}\n",
                encoding="utf-8",
            )

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("FAIL: antigravity-pane/lib/pane-assets/pane-client.js:", proc.stderr)
            self.assertIn(".innerHTML =", proc.stderr)
            self.assertIn(".outerHTML =", proc.stderr)
            self.assertIn(".insertAdjacentHTML(", proc.stderr)
            self.assertIn("document.write(", proc.stderr)
            self.assertIn("Fix:", proc.stderr)

    def test_l_rejects_credential_token_in_antigravity_pane(self) -> None:
        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            target = root / "antigravity-pane/lib/cli-bridge.mjs"
            target.write_text(
                target.read_text(encoding="utf-8") + "\nexport const leakedToken = process.env.CODING_REWIND_MEMOS_TOKEN;\n",
                encoding="utf-8",
            )

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("FAIL: antigravity-pane/lib/cli-bridge.mjs:", proc.stderr)
            self.assertIn("CODING_REWIND_MEMOS_TOKEN", proc.stderr)
            self.assertIn("Fix:", proc.stderr)

    def test_m_rejects_credential_token_in_dsh_plugin(self) -> None:
        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            target = root / "dsh-plugin/coding-rewind-dsh/lib/index.js"
            with target.open("a", encoding="utf-8") as script:
                script.write("\nconst leakedToken = process.env.CODING_REWIND_MEMOS_TOKEN;\n")

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("FAIL: dsh-plugin/coding-rewind-dsh/lib/index.js:", proc.stderr)
            self.assertIn("CODING_REWIND_MEMOS_TOKEN", proc.stderr)
            self.assertNotIn("coding-rewind CLI", proc.stderr)

    def test_n_rejects_color_and_anchor_wire_contract_drift(self) -> None:
        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            contract_path = root / "contracts/wire-contract.json"
            contract = json.loads(contract_path.read_text(encoding="utf-8"))
            contract["colors"] = ["amber", "blue", "green", "purple", "rose", "cyan"]
            contract["anchorCommentPrefix"] = "<!-- rewind-anchor-v2:"
            contract_path.write_text(json.dumps(contract, indent=2) + "\n", encoding="utf-8")

            enricher_path = root / "deploy/vps/enricher/enricher.py"
            enricher_path.write_text(
                enricher_path.read_text(encoding="utf-8").replace("Step Index:[^\\n]*|", "", 1),
                encoding="utf-8",
            )

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("FAIL: Sources/CodingRewindCore/DomainModels.swift:", proc.stderr)
            self.assertIn("FAIL: Sources/CodingRewindCore/MemosWireFormat.swift:", proc.stderr)
            self.assertIn("FAIL: antigravity-pane/lib/cli-bridge.mjs:", proc.stderr)
            self.assertIn("FAIL: antigravity-pane/lib/pane-assets/pane-helpers.js:", proc.stderr)
            self.assertIn("FAIL: antigravity-pane/lib/inject/core.js:", proc.stderr)
            self.assertIn("FAIL: deploy/vps/enricher/enricher.py:", proc.stderr)
            self.assertIn("contracts/wire-contract.json", proc.stderr)
            self.assertIn("Fix:", proc.stderr)

    def test_o_rejects_raw_ax_identifier_literals_outside_registry(self) -> None:
        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            target = root / "Sources/CodingRewindApp/AXProbe.swift"
            calls = [
                'view.identified("raw.id")',
                'view.setAccessibilityIdentifier("raw.id")',
                'view.accessibilityIdentifier = "raw.id"',
                'RewindButton("OK", id: "raw.id") {}',
                'RewindField("Search", id: "raw.id")',
                'button.configureAction(id: "raw.id", title: "OK", label: "OK", help: "", enabled: true) {}',
                'RewindUI.disclosure(title(for: item), id: "raw.id", expanded: true, changed: { _ in }) { [] }',
                'identified(flag ? "raw.id(" : AXID.HUD.launch, role: .group)',
                'RewindButton("OK", id: /* inline */ #"raw.id"#) {}',
                *AX_ID_PROBES,
            ]
            target.write_text("\n".join(calls), encoding="utf-8")

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            line = 1
            for call in calls:
                self.assertIn(f"FAIL: Sources/CodingRewindApp/AXProbe.swift:{line}:", proc.stderr, call)
                line += call.count("\n") + 1
            self.assertIn("AccessibilityID.swift", proc.stderr)
            self.assertIn("Fix:", proc.stderr)

    def test_p_rejects_duplicate_static_ax_identifiers_in_registry_and_ignores_comments(self) -> None:
        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            comment_target = root / "Sources/CodingRewindApp/SystemURLOpener.swift"
            comment_target.write_text(
                comment_target.read_text(encoding="utf-8")
                + '\n// view.identified("comment.only.ignored")\n'
                + '/* setAccessibilityIdentifier("block.comment.ignored") */\n'
                + 'private let axHintString = "view.identified(\\"string.only.ignored\\")"\n'
                + 'private func allowedAX(_ view: NSView, id: String) {\n'
                + '    view.identified(AccessibilityID.root, label: "OK")\n'
                + '    view.accessibilityIdentifier = AccessibilityID.root\n'
                + '    if view.accessibilityIdentifier == "comparison" { return }\n'
                + '    view.setAccessibilityIdentifier(AXID.HUD.launch)\n'
                + '    RewindButton(title(id: "title.key"), id: AXID.HUD.launch, symbol: "play") {}\n'
                + '    RewindField("Search", id: id, label: "Search")\n'
                + '    view.accessibilityIdentifier = AXID.HUD.card("key"); view.title = "Title"\n'
                + '    model.configure(title(id: "title.key"), label: "Name")\n'
                + "".join(
                    probe.replace('"raw.id"', identifier) + "\n"
                    for identifier in ("AccessibilityID.root", "AXID.HUD.launch")
                    for probe in AX_ID_PROBES
                )
                + '}\n',
                encoding="utf-8",
            )
            clean_proc = run_linter(root)
            self.assertEqual(clean_proc.returncode, 0, msg=f"unexpected stderr:\n{clean_proc.stderr}")

            registry = root / "Sources/CodingRewindApp/AccessibilityID.swift"
            registry.write_text(
                registry.read_text(encoding="utf-8")
                + '\nextension AXID {\n'
                + '    enum DuplicateProbe {\n'
                + '        static let duplicateLaunch = "hud.launch"\n'
                + '    }\n'
                + '}\n',
                encoding="utf-8",
            )

            dup_proc = run_linter(root)
            self.assertNotEqual(dup_proc.returncode, 0)
            self.assertIn("FAIL: Sources/CodingRewindApp/AccessibilityID.swift:", dup_proc.stderr)
            self.assertIn("duplicate static AX identifier literal 'hud.launch'", dup_proc.stderr)
            self.assertIn("Fix:", dup_proc.stderr)

    def test_q_rejects_roles_links_and_web_clipper_color_role_drift(self) -> None:
        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            contract_path = root / "contracts/wire-contract.json"
            contract = json.loads(contract_path.read_text(encoding="utf-8"))
            self.assertIn("roles", contract)
            self.assertIn("roleTagPrefix", contract)
            self.assertIn("linkLinePrefix", contract)
            self.assertIn("linkKinds", contract)

            # Induce drift across Swift KnowledgeGraph, MemosWireFormat, enricher, cli-bridge, and web-clipper
            contract["roles"] = ["question", "claim", "evidence", "decision", "hypothesis"]
            contract["linkKinds"] = ["supports", "contradicts", "answers", "supersedes", "derives-from", "refutes"]
            contract["linkLinePrefix"] = "> **LinkV2:**"
            contract["colors"] = ["amber", "blue", "green", "purple", "rose", "teal"]
            contract_path.write_text(json.dumps(contract, indent=2) + "\n", encoding="utf-8")

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("FAIL: Sources/CodingRewindCore/KnowledgeGraph.swift:", proc.stderr)
            self.assertIn("FAIL: Sources/CodingRewindCore/MemosWireFormat.swift:", proc.stderr)
            self.assertIn("FAIL: deploy/vps/enricher/enricher.py:", proc.stderr)
            self.assertIn("FAIL: deploy/gw-rewind/src/x-rewind/memos-bridge.ts:", proc.stderr)
            self.assertIn("FAIL: antigravity-pane/lib/cli-bridge.mjs:", proc.stderr)
            self.assertIn("FAIL: extensions/web-clipper/memos_payload.mjs:", proc.stderr)
            self.assertIn("contracts/wire-contract.json", proc.stderr)

        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            js_payload = root / "extensions/web-clipper/memos_payload.mjs"
            js_payload.write_text(
                js_payload.read_text(encoding="utf-8").replace(
                    "person|color|role",
                    "person",
                    1,
                ),
                encoding="utf-8",
            )

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("FAIL: extensions/web-clipper/memos_payload.mjs:", proc.stderr)
            self.assertIn("RESERVED_CAPTURE_TAG", proc.stderr)

        with self._make_temp_repo() as tmp:
            root = Path(tmp)
            gw_bridge = root / "deploy/gw-rewind/src/x-rewind/memos-bridge.ts"
            gw_bridge.write_text(
                gw_bridge.read_text(encoding="utf-8").replace(
                    'lower.startsWith("#rewind/") || lower.startsWith(`#${ROLE_TAG_PREFIX}`)',
                    'lower.startsWith("#rewind/")',
                    1,
                ),
                encoding="utf-8",
            )

            proc = run_linter(root)
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("FAIL: deploy/gw-rewind/src/x-rewind/memos-bridge.ts:", proc.stderr)
            self.assertIn("parseClipMemoContent does not filter ROLE_TAG_PREFIX", proc.stderr)

    def test_r_cross_host_agent_plugins_and_cws_docs_stay_synced(self) -> None:
        clipper_manifest = json.loads((REPO_ROOT / "extensions/web-clipper/manifest.json").read_text(encoding="utf-8"))
        expected_version = clipper_manifest["version_name"]
        self.assertNotIn("host_permissions", clipper_manifest)
        self.assertEqual(clipper_manifest["optional_host_permissions"], ["https://*/*", "http://*/*"])

        claude_plugin = json.loads((REPO_ROOT / ".claude-plugin/plugin.json").read_text(encoding="utf-8"))
        claude_market = json.loads((REPO_ROOT / ".claude-plugin/marketplace.json").read_text(encoding="utf-8"))
        codex_plugin = json.loads((REPO_ROOT / ".codex-plugin/plugin.json").read_text(encoding="utf-8"))

        self.assertEqual(claude_plugin["name"], "coding-rewind")
        self.assertEqual(claude_plugin["version"], expected_version)
        self.assertEqual(claude_market["plugins"][0]["name"], "coding-rewind")
        self.assertEqual(codex_plugin["name"], "coding-rewind")
        self.assertEqual(codex_plugin["version"], expected_version)
        self.assertEqual(codex_plugin["skills"], "./skills/")

        operations = (REPO_ROOT / "Sources/CodingRewindCLI/SnippetOperation.swift").read_text(encoding="utf-8")
        enum = operations.split("enum SnippetOperation:", 1)[1].split("var access:", 1)[0]
        tools = re.findall(r'^\s*case\s+\w+\s*=\s*"([^"]+)"', enum, re.MULTILINE)
        recall = (REPO_ROOT / "skills/coding-rewind-recall/SKILL.md").read_text(encoding="utf-8")
        mcp = recall.split("1. **Prefer MCP tools**", 1)[1].split("2. **Fallback", 1)[0]
        listed = re.findall(r"`([^`]+)`", mcp)
        self.assertCountEqual([name for name in listed if name not in ("coding-rewind", "read_only")], tools)
        self.assertNotIn("--query", recall)
        self.assertIn("coding-rewind search <query> --json", recall)

        for rel in (
            "skills/coding-rewind-selfhost/SKILL.md",
            "skills/coding-rewind-recall/SKILL.md",
            "docs/chrome-web-store-privacy.md",
            "docs/chrome-web-store/listing.md",
        ):
            path = REPO_ROOT / rel
            self.assertTrue(path.is_file(), f"missing required public distribution file: {rel}")
            body = path.read_text(encoding="utf-8")
            self.assertNotIn("100.99.", body)
            self.assertNotIn("sk-", body)


if __name__ == "__main__":
    unittest.main()
