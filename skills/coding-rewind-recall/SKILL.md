---
name: coding-rewind-recall
description: Search, inspect, and cite saved Coding Rewind clips and projects across sessions via coding-rewind MCP or CLI on macOS while strictly preserving verbatim text and read/write gates.
---

# Coding Rewind Cross-Session Recall

Use this skill when the user asks to recall prior notes, quotes, AI conversation snippets, or project context saved in Coding Rewind.

## Preferred Access Order

1. **Prefer MCP tools** (`coding-rewind` stdio MCP server) when registered in the current agent:
   - `list_snippets`, `search_snippets`, `get_snippet`, `list_places`, `list_tensions` (read tools)
   - `create_snippet`, `update_snippet_metadata`, `append_snippet_note`, `archive_snippet`, `add_place`, `add_link`, `remove_link` (write tools — blocked automatically if user enables `read_only` mode)
2. **Fallback to fixed CLI** (`~/Library/Application Support/CodingRewind/bin/coding-rewind` with `--json`) when MCP is not attached:
   - `coding-rewind list --limit 20 --json` (72h hot stream when unfiltered; defaults to full history `all` whenever `--place`, `--query`, or `--conversation-id` is passed)
   - `coding-rewind search "<query>" --json`
   - `coding-rewind get <clip-id> --json`
   - `coding-rewind place list --json`

## Hard Invariants

- **Verbatim body immutability**: Never alter a clip's `verbatimText`. Metadata updates only edit header tags/title/context/keywords; AI commentary belongs in `append_snippet_note`.
- **No AI delete**: Never attempt to delete clips autonomously; deletion is strictly manual.
- **Provenance first**: When citing a recalled clip in writing or engineering decisions, preserve its `id`, `sourceTitle`, `sourceURL` (if present), and `places` so the user can jump back to the original discussion.
