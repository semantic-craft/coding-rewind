# Sources

## Overview
Swift Package Manager targets defined in `Package.swift` for macOS 14+: the shared domain/storage/coordination core, the macOS menu bar / HUD / Library desktop application, the single-binary CLI & embedded stdio MCP server, and the Antigravity handoff sidecar worker.

## Subdirectories & Boundaries
- `CodingRewindCore`: [`./CodingRewindCore/README.md`](./CodingRewindCore/README.md) — Shared Swift 6 domain models, Memos `/api/memos` client and wire format, private atomic storage/outbox/caches, knowledge graph, host integrations, Library projector, and `AppCoordinator`.
- `CodingRewindApp`: [`./CodingRewindApp/README.md`](./CodingRewindApp/README.md) — Native macOS AppKit/SwiftUI application (status bar tray, 72h Quick Peek HUD, three-column Library window, selection capture & floating capsule, Settings, shortcuts, and signed self-updater).
- `CodingRewindCLI`: [`./CodingRewindCLI/README.md`](./CodingRewindCLI/README.md) — Single-binary `coding-rewind` CLI (11 snippet/place/graph subcommands + `install-path`) and embedded stdio JSON-RPC 2.0 MCP server (`coding-rewind mcp`) with read/write gating and no AI delete surface.
- `ConversationSidecar`: [`./ConversationSidecar/README.md`](./ConversationSidecar/README.md) — Minimal `coding-rewind-sidecar` worker polling the private Antigravity `handoff/` queue, invoking `SidecarAgentAPI`, and exiting cleanly on binary identity change.
