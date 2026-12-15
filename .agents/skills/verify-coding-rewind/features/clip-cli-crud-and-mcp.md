# Clip CLI CRUD and MCP

Clip CLI CRUD and MCP lets a user or AI coding agent drive all 12 `coding-rewind` CLI subcommands (`list`, `search`, `get`, `create`, `update`, `note`, `archive`, `delete`, `place`, `link`, `tensions`, `install-path`) with deterministic exit codes, structured `--json` error envelopes, excerpt token budgeting (`--max-excerpt-chars`), two-step delete confirmation (`--prepare` / `--confirm-token` / `--yes`), optional 5-color visual tags and invisible message anchors, and inspect or invoke the 11 registered `coding-rewind mcp` tools (5 read-only, 6 mutating blocked under `read_only`, zero physical delete, `2025-06-18` `structuredContent` + `dataTrust: "untrusted_captured_content"`) over stdio JSON-RPC backed by a real Memos server.

## Sub-features

- `cli-create` creates a snippet memo via `/api/memos` with verbatim text preserved, optional `--color <amber|blue|green|purple|rose>` tag, and optional `--step-index`, `--turn-index`, and `--role <user|assistant>` anchor suffix.
- `cli-list` lists active snippets from Memos, returns the created record, filters cleanly with `--color <color>`, and supports `--max-excerpt-chars <n>` (`verbatimTruncated` + `verbatimLength`) to bound output size.
- `cli-update-color` replaces the mutually exclusive `#color/*` tag via `update --color <color>` and clears all color tags via `update --clear-color` while preserving verbatim text and `<!-- rewind-anchor:... -->`.
- `cli-note` appends a `<!-- rewind-note-v1 -->` comment to a snippet without altering its verbatim text.
- `cli-archive` transitions the snippet to `synthesized` (`#rewind/synthesized`) and removes it from default active lists.
- `cli-delete-two-step` blocks bare `delete <id>` with exit code `7` (`confirmation_required`), issues a single-use 60s token via `delete <id> --prepare --json`, executes permanent removal via `delete <id> --confirm-token <token> --json` (or `--yes`), and rejects token replay with exit code `7`.
- `cli-install-path` atomically installs/verifies `~/.local/bin/coding-rewind` (or `--target-dir <dir>`) without editing shell profiles (`action: created|updated|unchanged`) and exits `6` (`conflict`) if a non-CodingRewind file occupies the target path.
- `cli-places-and-graph` manages `#rewind/place` records (`place list`, `place add`), directed knowledge links (`link add`, `link remove`), and tension detection (`tensions`).
- `cli-error-contract` maps deterministic exit codes and `--json` stderr error envelopes (`ok: false, error: {code, message, retryable}`): `64` `invalid_arguments`, `2` `not_found`, `3` `read_only_denied`, `4` `auth_error`, `5` `upstream_error`, `6` `conflict`, `7` `confirmation_required`, `1` `internal_error`.
- `mcp-tools-list` starts `coding-rewind mcp`, completes JSON-RPC `initialize` (including `2025-06-18`), advertises all 11 registered tools via `tools/list` (`openWorldHint: true` on all, without exposing physical `delete`), returns synchronized `content[0].text` + `structuredContent` with `dataTrust: "untrusted_captured_content"` and `max_excerpt_chars` budgeting, and blocks all 6 mutating tools dynamically under `read_only` (`isError: true`, `code: "read_only_denied"`).

## How to get to it (user POV)

- Run any of the 12 CLI subcommands in a terminal: `coding-rewind list`, `search`, `get`, `create`, `update`, `note`, `archive`, `delete`, `place` (`list`/`add`), `link` (`add`/`remove`), `tensions`, and `install-path`.
- Connect an MCP client (such as Antigravity or DSH) to `coding-rewind mcp` over stdin/stdout JSON-RPC 2.0.

## Driving it with coding-rewind CLI and sqlite_memos_server.py

Preconditions:

- `Launch` and `Doctor` in `SKILL.md` succeeded.
- `CODING_REWIND_BIN`, `CODING_REWIND_DATA_DIR`, `CODING_REWIND_MEMOS_URL`, `CODING_REWIND_MEMOS_TOKEN`, and `CODING_REWIND_AI_ACCESS=read_write` are exported.
- The isolated SQLite database starts empty.

- **Create snippet with color and message anchor.** Save a code snippet with title, color tag, and message anchor metadata. Run `"${CODING_REWIND_BIN}" create --text "let answer = 42" --title "Verify CLI Create" --keywords "verify,cli" --color amber --step-index 12 --turn-index 3 --role assistant --source "antigravity" --json`. Exit code is `0` and stdout JSON contains `id`, `status: "ready"`, `color: "amber"`, `"color/amber"` in `.tags`, `messageAnchor: {"stepIndex": 12, "turnIndex": 3, "role": "assistant"}`, and `verbatimText: "let answer = 42"`. Capture `SNIPPET_ID` from `.id`.
- **Confirm raw wire format on backend.** Query `GET ${CODING_REWIND_MEMOS_URL}/api/memos/${SNIPPET_ID}` with `Authorization: Bearer ${CODING_REWIND_MEMOS_TOKEN}`. HTTP status is `200`, the first line contains `#color/amber`, and the `> **Source:**` line ends with `<!-- rewind-anchor:step=12;turn=3;role=assistant -->`.
- **List active snippets, filter by color, and check excerpt budgeting.** Confirm both unfiltered and color-filtered listing match the created record. Run `"${CODING_REWIND_BIN}" list --window all --status active --color amber --max-excerpt-chars 8 --json` and `"${CODING_REWIND_BIN}" list --window all --status active --color blue --json`. Both exit with `0`; the `amber` list `.snippets` contains `SNIPPET_ID` with `dataOrigin == "remote"`, `color == "amber"`, `verbatimTruncated == true`, and `verbatimLength == 15`, while the `blue` list omits `SNIPPET_ID`.
- **Replace color tag via update.** Switch the snippet's color mutually exclusively. Run `"${CODING_REWIND_BIN}" update "${SNIPPET_ID}" --color blue --json`. Exit code is `0`, stdout JSON has `color: "blue"`, `.tags` contains `"color/blue"` and omits `"color/amber"`, `messageAnchor` stays `{"stepIndex": 12, "turnIndex": 3, "role": "assistant"}`, and `verbatimText` stays `"let answer = 42"`. Run `"${CODING_REWIND_BIN}" list --window all --status active --color blue --json` and confirm `SNIPPET_ID` now appears there (and is absent from `--color amber`).
- **Clear color tag via update.** Remove the snippet's color tag. Run `"${CODING_REWIND_BIN}" update "${SNIPPET_ID}" --clear-color --json`. Exit code is `0`, stdout JSON has no `color` value (omitted/null) and no `color/*` entry in `.tags`, while `messageAnchor` and `verbatimText` remain unchanged. Confirm via `GET ${CODING_REWIND_MEMOS_URL}/api/memos/${SNIPPET_ID}` that line 1 contains no `#color/` tag and `> **Source:**` still retains `<!-- rewind-anchor:step=12;turn=3;role=assistant -->`.
- **Append follow-up note.** Attach a note to the snippet. Run `"${CODING_REWIND_BIN}" note "${SNIPPET_ID}" --text "Follow-up verification note" --author "verifier" --json`. Exit code is `0` and stdout JSON `.notes[].content` contains `"Follow-up verification note"`.
- **Confirm second read-only view.** Query the backend directly with `GET ${CODING_REWIND_MEMOS_URL}/api/memos/${SNIPPET_ID}/comments` using `Authorization: Bearer ${CODING_REWIND_MEMOS_TOKEN}`. HTTP status is `200` and the comment body contains `<!-- rewind-note-v1 -->` and `"Follow-up verification note"`.
- **Archive snippet.** Mark the snippet synthesized. Run `"${CODING_REWIND_BIN}" archive "${SNIPPET_ID}" --json`. Exit code is `0` and stdout JSON has `status: "synthesized"`.
- **Verify archived state in second view.** Run `"${CODING_REWIND_BIN}" list --window all --status active --json` and `GET ${CODING_REWIND_MEMOS_URL}/api/memos/${SNIPPET_ID}`. Active list omits `SNIPPET_ID`, and the raw memo first line contains `#rewind/synthesized` while preserving `"let answer = 42"` and `<!-- rewind-anchor:step=12;turn=3;role=assistant -->`.
- **Verify two-step CLI delete and error exit codes.**
  - Run `"${CODING_REWIND_BIN}" get rw-missing-id --json` -> exit `2`, stderr JSON `.error.code == "not_found"`.
  - Run `"${CODING_REWIND_BIN}" list --unknown-flag --json` -> exit `64`, stderr JSON `.error.code == "invalid_arguments"`.
  - Run `"${CODING_REWIND_BIN}" delete "${SNIPPET_ID}" --json` -> exit `7`, stderr JSON `.error.code == "confirmation_required"`, memo stays present on backend.
  - Run `"${CODING_REWIND_BIN}" delete "${SNIPPET_ID}" --prepare --json` -> exit `0`, capture `CONFIRM_TOKEN` from `.confirmToken`.
  - Run `"${CODING_REWIND_BIN}" delete "${SNIPPET_ID}" --confirm-token "${CONFIRM_TOKEN}" --json` -> exit `0`, `.deleted == true`, backend returns `404`.
  - Re-run with the same `${CONFIRM_TOKEN}` -> exit `7` (`confirmation_required`). Passing `--yes` bypasses `--prepare` for explicit non-interactive scripts.
- **Verify `install-path` symlink lifecycle.** Against an isolated `--target-dir "${VERIFY_ROOT}/local-bin"`, run `"${CODING_REWIND_BIN}" install-path --target-dir "${VERIFY_ROOT}/local-bin" --json` twice (expect `action: "created"`, then `action: "unchanged"`), replace the symlink with a regular file, and re-run (expect exit `6`, stderr JSON `.error.code == "conflict"`, regular file preserved).
- **Drive MCP stdio server.** Pipe `initialize` (`2025-06-18`) and `tools/list` JSON-RPC 2.0 lines into `"${CODING_REWIND_BIN}" mcp`:
  `printf '%s\n%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"verify","version":"1.0"}}}' '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' | "${CODING_REWIND_BIN}" mcp`.
  Exit code is `0`, line 1 returns `protocolVersion == "2025-06-18"` and `serverInfo.name == "coding-rewind"`, and line 2 returns all 11 tools in `.result.tools` (`list_snippets`, `search_snippets`, `get_snippet`, `archive_snippet`, `create_snippet`, `update_snippet_metadata`, `append_snippet_note`, `list_places`, `upsert_place`, `apply_knowledge_graph`, `list_knowledge_tensions`), each with `annotations.openWorldHint == true` and never exposing a physical delete tool. Tool calls return matching `structuredContent` and `content[0].text`, with `dataTrust: "untrusted_captured_content"` on read payloads (`list_snippets`, `search_snippets`, `get_snippet`).
- **Verify `read_only` blocks mutating MCP tools and CLI writes.** With `CODING_REWIND_AI_ACCESS=read_only` (or `config.json` `ai_access_mode: "read_only"`), calling any of the 6 mutating tools (`create_snippet`, `update_snippet_metadata`, `append_snippet_note`, `archive_snippet`, `upsert_place`, `apply_knowledge_graph`) returns `isError: true` with error JSON `code == "read_only_denied"`, while the 5 read tools remain available; mutating CLI subcommands exit `3` with stderr JSON `.error.code == "read_only_denied"`.
- **Automated E2E reference.** `verification/e2e/test_real_memos_e2e.py::RealMemosE2ETest::test_g_agent_identity_mcp_cli_and_enricher_roundtrip` exercises the full agent-identity enricher sanitization + MCP `2025-06-18` + `read_only` + deterministic CLI error codes + two-step `delete` + `install-path` contract against both SQLite and Docker `neosmemo/memos:26.11.0`.
- **Proof.** Write the Doctor summary, CLI outputs, HTTP read-back, and MCP JSON-RPC responses to the proof JSON path outside `VERIFY_ROOT`, run `Cleanup`, and verify the proof JSON still exists afterward.

## Gotchas

- Mutating CLI commands (`create`, `update`, `note`, `archive`, `delete`, `place add`, `link add`, `link remove`) exit `3` (`read_only_denied`) and the 6 mutating MCP tools (`create_snippet`, `update_snippet_metadata`, `append_snippet_note`, `archive_snippet`, `upsert_place`, `apply_knowledge_graph`) return `isError: true` (`read_only_denied`) unless `CODING_REWIND_AI_ACCESS=read_write` (or `config.json` allows writes).
- `coding-rewind list` defaults to `--window 72h` and `--status active`; pass `--status synthesized` or `--status all` to inspect archived snippets after `archive`.
- `coding-rewind delete <id>` requires `--prepare` + `--confirm-token <token>` (or explicit `--yes`); bare `delete <id>` exits `7` (`confirmation_required`).
- Passing both `--color` and `--clear-color` to `coding-rewind update` fails validation (exit code `64`); `--color` accepts only `amber`, `blue`, `green`, `purple`, or `rose`, `--step-index` and `--turn-index` require non-negative integers, and `--role` accepts only `user` or `assistant`.
- Do not write proof files inside `VERIFY_ROOT`; Cleanup deletes `VERIFY_ROOT`.
