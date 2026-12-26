# Deployment Stacks (`deploy`)

## Overview
Self-hosted deployment configurations and companion services for Coding Rewind's optional cloud sync and AI enrichment backend.

## Subdirectories & Boundaries
- `vps`: [`./vps/README.md`](./vps/README.md) — Docker Compose deployment stack pairing pinned `neosmemo/memos:26.11.0`, reverse-proxy Caddy configuration, and the Python `rewind-enricher` companion service.
- `gw-rewind`: [`./gw-rewind/README.md`](./gw-rewind/README.md) — Standalone OAuth 2.1 MCP & Mobile REST gateway exposing only the 6 typed X-Rewind MCP tools and `/api/mobile/v1/*`.
