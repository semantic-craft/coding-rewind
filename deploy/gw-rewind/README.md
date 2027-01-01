# Coding Rewind Gateway (`gw-rewind`)

Standalone, least-privilege OAuth 2.1 MCP and Mobile REST gateway for Coding Rewind's X (Twitter), WeChat, and web article extraction, project relevance analysis, and iOS companion workflows.

## Architecture & Security Boundaries

- **Zero Shell / Zero Filesystem Tools**: Exposes only the 6 typed X-Rewind MCP tools (`x_fetch_post`, `x_sync_bookmarks`, `rewind_list_projects`, `rewind_save_x_clip`, `rewind_list_inbox`, `rewind_update_clip`) and the `/api/mobile/v1/*` mobile endpoints.
- **Persistent OAuth 2.1**: SQLite WAL (`oauth.sqlite`) storing SHA-256 token hashes only, with sliding non-rotating refresh tokens (`rotateRefreshTokens: false`, 180-day TTL) and S256 PKCE + RFC 8707 `resource` enforcement.
- **Network Hardening**: Refuses wildcard bind (`0.0.0.0`, `::`, `*`) by default; supports Tailscale + loopback binding and `PeerGuard` source-IP allowlisting.
- **Reverse Proxy Surface**: Caddy exposes only OAuth endpoints, `/mcp`, and `/api/mobile/v1/*`; `/healthz`, `/rearview/*`, and `/web` return `404` on the public internet.
- **Rearview Observability**: Closed-vocabulary, zero-privacy trajectory ledger (`/rearview/stats`, `/rearview/show`, `/rearview/freeze`).

## Default Paths & Port

| Setting | Default | Environment Override |
|---|---|---|
| Config directory | `~/.config/coding-rewind-gateway` | `CODING_REWIND_GATEWAY_CONFIG_DIR` |
| State directory | `~/.local/share/coding-rewind-gateway` | `storage.stateDir` in `config.jsonc` |
| Listen port | `7677` | `CODING_REWIND_GW_PORT` |
| LaunchAgent label | `dev.codingrewind.gw-rewind` | — |

## Credential Precedence

Secrets are never committed or stored in `config.jsonc`. Resolution order:

1. **Environment variables**: `CODING_REWIND_GW_OWNER_TOKEN`, `CODING_REWIND_MEMOS_URL`, `CODING_REWIND_MEMOS_TOKEN`, `X_REWIND_*`, `DASHSCOPE_API_KEY`, `DASHSCOPE_BASE_URL`, `FIRECRAWL_API_KEY`, `GH_TOKEN`.
2. **Local secret files (`0600`)**: `<configDir>/rewind-secrets.json` (fields: `memosToken`, `aiApiKey`, `githubToken`, `firecrawlApiKey`) and `<configDir>/auth.json` (`ownerToken`).
3. **Non-secret defaults**: `<configDir>/config.jsonc`.

The gateway also accepts `MEMOS_BASE_URL` and `MEMOS_ACCESS_TOKEN` when `CODING_REWIND_MEMOS_URL` and `CODING_REWIND_MEMOS_TOKEN`, respectively, are unset. Supply tokens through the environment.

## Article ingest

Authenticated mobile clients can post a WeChat Official Account link or a public web URL to `POST /api/mobile/v1/ingest`. The gateway checks the URL and resolved addresses at each hop, then uses Defuddle to extract Markdown locally. For WeChat, it reads the account metadata and restores lazy-loaded images and code blocks. The final canonical URL determines the Memos ID (`wx-*` or `web-*`), so a redirected share and a direct link identify the same article.

Automatic extraction can fall back to configured Firecrawl and Jina Reader services. Set `preferBackend` to `"defuddle"` in the request to use only the local extractor.

## Quick Start

```bash
cd deploy/gw-rewind
pnpm install
pnpm build

# 1. Initialize local config and random ownerToken (0600)
./bin/gw-rewind init --public-url https://rewind.example.com

# 2. Install as macOS LaunchAgent (dev.codingrewind.gw-rewind)
GW_REWIND_DOMAIN=rewind.example.com \
GW_REWIND_TAILSCALE_IP="<your-tailscale-ipv4>" \
GW_REWIND_TRUSTED_PROXY_IPS="<your-caddy-tailscale-ipv4>" \
  ./bin/gw-rewind install

# Keep an existing config.jsonc during upgrades:
./bin/gw-rewind install --keep-config

# 3. Pair an iOS client (5-minute single-use code)
./bin/gw-rewind pair --name "iPhone"

# 4. Deploy Caddy site config (validates + auto-rolls back on error)
GW_REWIND_CADDY_HOST="<your-caddy-ssh-host>" \
GW_REWIND_DOMAIN=rewind.example.com \
GW_REWIND_TAILSCALE_IP="<your-tailscale-ipv4>" \
  ./bin/gw-rewind deploy-caddy

# 5. Run end-to-end health and surface doctor
GW_REWIND_DOMAIN=rewind.example.com \
GW_REWIND_TAILSCALE_IP="<your-tailscale-ipv4>" \
GW_REWIND_EXPECTED_DNS_IP="<your-public-ipv4>" \
  ./bin/gw-rewind doctor
```

## Dynamic Kill Switches

Evaluated live from `process.env` on every call (no restart required):

- `CODING_REWIND_NO_GW_REARVIEW=1`: Disables Rearview trajectory writes.
- `CODING_REWIND_NO_GW_INDEXES=1`: Forces SQLite `NOT INDEXED` fallback on `ingest_jobs` and `bookmark_sync_runs` queries.
- `CODING_REWIND_NO_GW_IMAGES=1`: Disables X post image fetching and MCP `ImageContent` attachment in `x_fetch_post`.
- `CODING_REWIND_NO_GW_IMAGE_VISION=1`: Disables server-side batched multimodal image transcription (`visualSummary` / `visibleText`) in `x_fetch_post` while preserving raw MCP `ImageContent` attachment.
- `CODING_REWIND_NO_GW_REPLAY=1` disables startup recovery of pending mobile ingest jobs and delayed Memos receipt checks. New requests still run.
- `CODING_REWIND_NO_GW_WEB_INGEST=1`: Disables WeChat Official Account (`mp.weixin.qq.com`) and generic web article ingest on `/api/mobile/v1/ingest`, falling back to X-only ingest.

Inspect active switches anytime with `./bin/gw-rewind rearview stats` or `./bin/gw-rewind doctor`.

## Verification

```bash
cd deploy/gw-rewind
pnpm typecheck
pnpm build
pnpm test
bash -n bin/gw-rewind
shellcheck bin/gw-rewind
```
