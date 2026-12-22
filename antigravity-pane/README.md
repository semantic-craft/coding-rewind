# Antigravity Aux Pane Sidecar (`antigravity-pane`)

## Overview
Top-level Node entrypoint (`main.mjs`) for the official Antigravity Aux Pane sidecar (`coding-rewind/pane`). It composes the settings store, `coding-rewind` CLI/MCP bridge, optional CDP host with canvas RPC handlers, local loopback Web UI/SSE server, and `antigravity-actions` queue dispatcher without ever touching Memos credentials directly.

## Interface
- Child package:
  - [`./lib/README.md`](./lib/README.md) — Core sidecar modules (private FS, paths, CLI/MCP bridge, CDP host, action queue, Web UI server, injected scripts, and pane browser assets).
- `startAntigravityPane({ dataDir, cliBin, portFile, webPort, webToken, allowUnauthenticated, version, pollIntervalMs, actionPollIntervalMs, enableCdp, onStatus, env })` returning `{ dataDir, cliBin, paneSettings, cliBridge, cdpHost, actionQueue, webUi, shutdown }` (`[main.mjs:startAntigravityPane]`).
- Internal CDP RPC dispatcher `onRpc` serving `ping`, `init`, `snippets.list`, `snippets.stash`, `snippets.setColor`, and `snippets.delete`, plus snippet projection helpers `projectCanvasSnippet` and `buildCompactAnchor` (`[main.mjs:onRpc,projectCanvasSnippet,buildCompactAnchor]`).
- Direct-run CLI entrypoint invoking `parseCliArgs(process.argv.slice(2), process.env)` and `startAntigravityPane` (`[main.mjs:isDirectRun]`).

## Invariants
- Mutating CDP RPCs (`snippets.stash`, `snippets.setColor`, `snippets.delete`) reject with `'Read-only mode is enabled'` when `cliBridge.isReadOnly()` is true (`[main.mjs:onRpc]`).
- `snippets.stash` enforces `conversationId` matching `/^[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}$/`, non-empty NUL-free text `<= MAX_PROMPT_BYTES`, non-negative integer `stepIndex`/`turnIndex`, valid role/color, deduplication across up to 500 existing conversation snippets by `stepIndex` (compatible role) or collapsed `verbatimText`, and sets `sourcePlatform: 'antigravity'` with `sourceURL: 'conversation://<conversationId>'` (`[main.mjs:onRpc,CONVERSATION_ID_RE,normalizeOptionalNonNegInt]`).
- `snippets.setColor` and `snippets.delete` reject snippet IDs that are empty, contain NUL or whitespace, or start with `'-'` (`[main.mjs:normalizeRpcSnippetId]`).
- Startup failure cleans up `webUi`/`cliBridge` and `cdpHost`; `shutdown()` is idempotent via `shutdownPromise`, cancels pending web UI actions, and stops `actionQueue` and `cdpHost` before closing `webUi` (`[main.mjs:startAntigravityPane]`).

## Side Effects
- Initializes `paneSettings`, `cliBridge`, optional `cdpHost`, `webUi` (forwarding mutations to CDP broadcasts), and `actionQueue` (falling back to `webUi.dispatchPaneAction`) (`[main.mjs:startAntigravityPane]`).
- Mutates snippets through `cliBridge` and broadcasts `'snippets.changed'` to both `cdpHost` and `webUi` on canvas RPC writes (`[main.mjs:onRpc]`).
- Logs status messages via `console.error` by default and installs `SIGINT`/`SIGTERM` shutdown handlers when executed directly (`[main.mjs:startAntigravityPane,isDirectRun]`).

## Verification
- Run: `node --test antigravity-pane/test/*.test.mjs`
- Run (full gate): `./scripts/check`
