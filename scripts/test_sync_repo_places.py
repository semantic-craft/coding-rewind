# SPDX-License-Identifier: MIT
from __future__ import annotations

import importlib.util
from pathlib import Path
import unittest


def load_module():
    path = Path(__file__).resolve().parent / "sync-repo-places.py"
    spec = importlib.util.spec_from_file_location("sync_repo_places", path)
    if spec is None or spec.loader is None:
        raise RuntimeError(f"Unable to load {path}")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class SyncRepoPlacesTests(unittest.TestCase):
    def test_parses_repos_markdown_and_appends_new_project_ideas_topic(self) -> None:
        mod = load_module()
        sample = """
# 项目路由

## 控制面与代理底座

| 仓库路径 | 职责、耦合关系与非显然边界 |
| --- | --- |
| `~/Projects/agent-home` | 全局指令、技能清单与分发、仓库路由表 |
| `~/Projects/coding-rewind` | 跨宿主近期编程回溯与 Memos 聚合 |
| `~/Projects/stage-browse` | 自研优化版 Browser Use（纯 Rust 单 Chrome Direct CDP） |
| `~/agent-tasks/nanokvm-ops` | 桌面硬件级优化版 Computer Use |
"""
        places = mod.build_place_specs(sample)
        by_ref = {f"{p['kind']}/{p['slug']}": p for p in places}
        self.assertNotIn("project/gemini-fleet", by_ref)
        self.assertIn("project/stage-browse", by_ref)
        self.assertIn("topic/new-project-ideas", by_ref)
        self.assertNotIn("project/coding-rewind", by_ref)
        self.assertNotIn("project/nanokvm-ops", by_ref)
        for p in places:
            self.assertLessEqual(len(p["slug"]), 28)
            self.assertRegex(p["slug"], r"^[a-z0-9]+(-[a-z0-9]+)*$")

        with_cr = mod.build_place_specs(sample, include_coding_rewind=True)
        by_ref_cr = {f"{p['kind']}/{p['slug']}": p for p in with_cr}
        self.assertIn("project/coding-rewind", by_ref_cr)
        self.assertIn("gw-rewind", by_ref_cr["project/coding-rewind"]["aliases"])
        self.assertIn("X 转存", by_ref_cr["project/coding-rewind"]["aliases"])

    def test_plugin_layout_keeps_place_identity_and_exact_reference(self) -> None:
        mod = load_module()
        sample = """
| `~/Projects/plugins/AGY-Demo` | Reading |
| `~/Projects/plugins/agy-skill-deck` | Skills |
| `~/Projects/standalone` | Legacy |
| `~/Projects/plugins` | Container |
| `~/Projects/plugins/nested/extra` | Nested |
| `~/Projects/plugins/../escape` | Invalid |
| `~/Projects/plugins/.hidden` | Hidden |
| `~/Projects/plugins/note-demo` | Writing |
| `~/Projects/note-demo` | Ambiguous |
"""
        specs = {p["slug"]: p for p in mod.build_place_specs(sample)}
        self.assertEqual(specs["agy-demo"]["ref"], "~/Projects/plugins/AGY-Demo")
        self.assertIn("插件裁剪", specs["agy-skill-deck"]["aliases"])
        self.assertEqual(specs["standalone"]["ref"], "~/Projects/standalone")
        for name in ("plugins", "extra", "escape", "hidden", "note-demo"):
            self.assertNotIn(name, specs)

    def test_plugin_layout_preserves_protected_normalized_slugs(self) -> None:
        mod = load_module()
        sample = """
| `~/Projects/plugins/Coding_Rewind` | Rewind |
| `~/Projects/plugins/Responsay-iOS` | Secondary |
| `~/Projects/plugins/AGY-Skill-Deck` | Skills |
"""
        specs = {p["slug"]: p for p in mod.build_place_specs(sample)}
        self.assertNotIn("coding-rewind", specs)
        self.assertNotIn("responsay-ios", specs)
        self.assertIn("插件裁剪", specs["agy-skill-deck"]["aliases"])

    def test_builds_idempotent_cli_arguments(self) -> None:
        mod = load_module()
        spec = {
            "kind": "topic",
            "slug": "new-project-ideas",
            "title": "新立项灵感池",
            "aliases": ["新项目", "side project"],
            "ref": "~/Projects",
        }
        argv = mod.place_add_command("coding-rewind", spec)
        self.assertEqual(
            argv,
            [
                "coding-rewind",
                "place",
                "add",
                "--kind",
                "topic",
                "--slug",
                "new-project-ideas",
                "--title",
                "新立项灵感池",
                "--alias",
                "新项目",
                "--alias",
                "side project",
                "--ref",
                "~/Projects",
                "--json",
            ],
        )


if __name__ == "__main__":
    unittest.main()
