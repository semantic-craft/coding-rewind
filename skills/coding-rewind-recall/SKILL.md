---
name: coding-rewind-recall
description: Search, inspect, and cite saved Coding Rewind clips and projects across sessions via coding-rewind MCP or CLI on macOS while strictly preserving verbatim text and read/write gates.
---

# Coding Rewind Cross-Session Recall

Use this skill when the user asks to recall prior notes, quotes, AI conversation snippets, or project context saved in Coding Rewind.

## Preferred Access Order

1. **Prefer MCP tools** (`coding-rewind` stdio MCP server) when registered in the current agent:
   - Read tools include `list_snippets`, `search_snippets`, `get_snippet`, `list_places`, `list_knowledge_tensions`, and `triage_duplicates`.
   - Write tools include `create_snippet`, `update_snippet_metadata`, `append_snippet_note`, `archive_snippet`, `upsert_place`, and `apply_knowledge_graph`. The server blocks all six in `read_only` mode.
2. **Fallback to fixed CLI** (`~/Library/Application Support/CodingRewind/bin/coding-rewind` with `--json`) when MCP is not attached:
   - `coding-rewind list --limit 20 --json` shows the last 72 hours by default. Add `--place <kind>/<slug>` or `--conversation-id <id>` to list matches across the full history.
   - `coding-rewind search <query> --json` searches the full history by default. Quote multiword queries.
   - `coding-rewind get <clip-id> --json`
   - `coding-rewind place list --json`

## Hard Invariants

- **Verbatim body immutability**: Never alter a clip's `verbatimText`. Metadata updates only edit header tags/title/context/keywords; AI commentary belongs in `append_snippet_note`.
- **No AI delete**: Never attempt to delete clips autonomously; deletion is strictly manual.
- **Provenance first**: When citing a recalled clip in writing or engineering decisions, preserve its `id`, `sourceTitle`, `sourceURL` (if present), and `places` so the user can jump back to the original discussion.
