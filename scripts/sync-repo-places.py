#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Idempotently sync active engineering repos from REPOS.md into Coding Rewind Places."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True

MAX_SLUG_LENGTH = 28
SLUG_RE = re.compile(r"^[a-z0-9]+(-[a-z0-9]+)*$")
ROW_RE = re.compile(r"^\|\s*`~/Projects/((?:plugins/)?([A-Za-z0-9][A-Za-z0-9._-]*))`\s*\|\s*(.*?)\s*\|$")

# Keep existing rich Coding Rewind place untouched unless explicitly included,
# and add high-signal aliases for core engineering repos so LLM matching excels.
SKIP_DEFAULT_SLUGS = frozenset({"coding-rewind", "agent-plugins"})

CURATED_REPOS: dict[str, dict[str, object]] = {
    "coding-rewind": {
        "title": "Coding Rewind",
        "aliases": ["gw-rewind", "X 转存"],
    },
    "coding-rewind-mobile": {
        "title": "Coding Rewind Mobile",
        "aliases": [
            "coding-rewind-ios",
            "Rewind iOS",
            "Rewind Android",
            "iPhone 剪藏",
            "Share Extension",
            "X 收集 App",
        ],
    },
    "stage-browse": {
        "title": "Stage Browse",
        "aliases": ["Browser Use", "CDP", "Chrome 自动化", "Takeover"],
    },
    "kido-kantai": {
        "title": "Kidō Kantai",
        "aliases": ["機動艦隊", "Agents Anywhere", "agy acp", "多机派活"],
    },
    "kumiki": {
        "title": "Kumiki",
        "aliases": ["MCP 路由", "虚拟屏", "窗口排布", "Vibe Coding"],
    },
    "personal-os": {
        "title": "Personal OS",
        "aliases": ["Pulse", "LifeOS", "个人操作系统", "复盘"],
    },
    "responsay-macos": {
        "title": "Responsay",
        "aliases": ["语音输入", "ASR", "词库", "responsay-ios", "responsay-android", "responsay-cloud"],
    },
    "kanade-mobile": {
        "title": "Kanade",
        "aliases": ["奏", "Sony 耳机", "WH-1000X", "kanade-macos"],
    },
    "sonori": {
        "title": "Sonori",
        "aliases": ["sonori-ios", "Rust 语音"],
    },
    "glaux-book": {
        "title": "Glaux Book & Reader",
        "aliases": ["书籍排版", "glaux-reader", "阅读器"],
    },
    "research-infra": {
        "title": "Research Infra",
        "aliases": ["search-router", "Jina", "学术检索", "opencli"],
    },
    "zotero-bridge": {
        "title": "Zotero Bridge",
        "aliases": ["Zotero", "文献库", "全文索引"],
    },
    "kotone": {
        "title": "Kotone",
        "aliases": ["任务分流", "agent-task"],
    },
    "agy-skill-deck": {
        "title": "AGY Skill Deck",
        "aliases": ["Skill Deck", "插件裁剪", "MCP App"],
    },
    "vps-ops": {
        "title": "VPS Ops",
        "aliases": ["杭州 ECS", "Caddy", "Tailscale", "restic", "搬瓦工"],
    },
    "agent-home": {
        "title": "Agent Home",
        "aliases": ["全局规则", "SKILLS-OPS", "skills.toml"],
    },
    "owltype-macos": {
        "title": "OwlType",
        "aliases": ["输入面板", "候选词", "micro-input"],
    },
    "xw-stack": {
        "title": "XW Writing Stack",
        "aliases": ["writing-companion", "xw-weave", "xw-publish", "学术写作"],
    },
}

EXTRA_TOPICS: list[dict[str, object]] = [
    {
        "kind": "topic",
        "slug": "new-project-ideas",
        "title": "新立项灵感池",
        "aliases": ["新项目", "立项灵感", "side project", "idea", "产品灵感", "开源借鉴"],
        "ref": "~/Projects",
    }
]


def _normalize_slug(raw: str) -> str | None:
    slug = re.sub(r"[^a-z0-9]+", "-", raw.strip().lower()).strip("-")
    if not slug or len(slug) > MAX_SLUG_LENGTH or not SLUG_RE.fullmatch(slug):
        return None
    return slug


def _short_title(repo_name: str, desc: str) -> str:
    curated = CURATED_REPOS.get(_normalize_slug(repo_name) or repo_name)
    if curated and isinstance(curated.get("title"), str):
        return str(curated["title"])
    cleaned = re.split(r"[（(。；;]", desc.strip(), maxsplit=1)[0].strip()
    return f"{repo_name} — {cleaned[:36]}" if cleaned else repo_name


def _aliases_for(repo_name: str) -> list[str]:
    curated = CURATED_REPOS.get(_normalize_slug(repo_name) or repo_name)
    aliases: list[str] = [repo_name]
    if curated and isinstance(curated.get("aliases"), list):
        for item in curated["aliases"]:
            if isinstance(item, str) and item.strip() and item not in aliases:
                aliases.append(item.strip())
    return aliases


def build_place_specs(repos_markdown: str, *, include_coding_rewind: bool = False) -> list[dict[str, object]]:
    # Keep the original Place identity across moves, but never select one of
    # two repositories that would write the same Place based on table order.
    repos: dict[str, tuple[str, str, str]] = {}
    ambiguous: set[str] = set()
    places: list[dict[str, object]] = []

    # Collapse sibling mobile/platform repos into their primary project place to keep
    # the enricher vocabulary compact and high-signal.
    collapsed_siblings = {
        "responsay-ios",
        "responsay-android",
        "responsay-msime",
        "responsay-cloud",
        "sonori-ios",
        "glaux-reader",
        "koe",
        "micro-input",
        "box-services",
    }

    for line in repos_markdown.splitlines():
        m = ROW_RE.match(line.strip())
        if not m:
            continue
        rel, repo_name, desc = m.groups()
        if repo_name.lower() == "plugins":
            continue
        slug = _normalize_slug(repo_name)
        if not slug:
            continue
        if slug in repos and repos[slug][0] != rel:
            ambiguous.add(slug)
        repos[slug] = rel, repo_name, desc

    for slug, (rel, repo_name, desc) in repos.items():
        if slug in ambiguous:
            continue
        if not include_coding_rewind and slug in SKIP_DEFAULT_SLUGS:
            continue
        if slug in collapsed_siblings:
            continue
        places.append(
            {
                "kind": "project",
                "slug": slug,
                "title": _short_title(repo_name, desc),
                "aliases": _aliases_for(repo_name),
                "ref": f"~/Projects/{rel}",
            }
        )

    # Ensure key repos not yet listed in REPOS.md (like personal-os,
    # kanade-mobile, coding-rewind-mobile) are always available in the place vocabulary.
    for repo_name in ("personal-os", "kanade-mobile", "coding-rewind-mobile"):
        slug = _normalize_slug(repo_name)
        if slug and slug not in repos:
            places.append(
                {
                    "kind": "project",
                    "slug": slug,
                    "title": _short_title(repo_name, ""),
                    "aliases": _aliases_for(repo_name),
                    "ref": f"~/Projects/{repo_name}",
                }
            )

    for topic in EXTRA_TOPICS:
        places.append(dict(topic))

    return places


def place_add_command(cli_bin: str, spec: dict[str, object]) -> list[str]:
    argv = [
        cli_bin,
        "place",
        "add",
        "--kind",
        str(spec["kind"]),
        "--slug",
        str(spec["slug"]),
        "--title",
        str(spec["title"]),
    ]
    for alias in spec.get("aliases") or []:
        argv.extend(["--alias", str(alias)])
    if spec.get("ref"):
        argv.extend(["--ref", str(spec["ref"])])
    argv.append("--json")
    return argv


def resolve_cli_bin(explicit: str | None) -> str:
    if explicit:
        return explicit
    found = shutil.which("coding-rewind")
    if found:
        return found
    fallback = Path.home() / "Library/Application Support/CodingRewind/bin/coding-rewind"
    if fallback.is_file():
        return str(fallback)
    return "coding-rewind"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Sync active repos from REPOS.md into Coding Rewind Places")
    parser.add_argument(
        "--repos-md",
        type=Path,
        default=Path.home() / "Projects/agent-home/REPOS.md",
        help="Path to agent-home REPOS.md",
    )
    parser.add_argument("--cli", default=None, help="Path to coding-rewind binary")
    parser.add_argument("--apply", action="store_true", help="Actually execute coding-rewind place add")
    parser.add_argument("--include-coding-rewind", action="store_true", help="Also upsert project/coding-rewind")
    args = parser.parse_args(argv)

    text = args.repos_md.read_text(encoding="utf-8")
    specs = build_place_specs(text, include_coding_rewind=args.include_coding_rewind)
    cli_bin = resolve_cli_bin(args.cli)

    if not args.apply:
        print(json.dumps({"mode": "dry_run", "count": len(specs), "places": specs}, ensure_ascii=False, indent=2))
        return 0

    results = []
    for spec in specs:
        cmd = place_add_command(cli_bin, spec)
        proc = subprocess.run(cmd, capture_output=True, text=True)
        if proc.returncode != 0:
            print(f"FAIL {spec['kind']}/{spec['slug']}: {proc.stderr.strip() or proc.stdout.strip()}", file=sys.stderr)
            return proc.returncode
        results.append(f"{spec['kind']}/{spec['slug']}")
    print(json.dumps({"mode": "applied", "count": len(results), "places": results}, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
