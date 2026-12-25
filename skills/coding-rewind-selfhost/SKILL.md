---
name: coding-rewind-selfhost
description: Guide a user through self-hosting Coding Rewind's private Memos + AI enricher backend (deploy/vps), installing the notarized macOS CodingRewind.app, wiring coding-rewind mcp for Claude Code / Codex / Antigravity, and connecting the Coding Rewind Web Clipper Chrome extension.
---

# Coding Rewind Self-Host & macOS Setup

Use this skill when a user asks you to self-host Coding Rewind on their own VPS or local Docker host and connect it to their macOS desktop app, AI coding agent (`coding-rewind mcp`), and Chrome Web Clipper extension.

## Scope & Hard Security Boundaries

- **Supported primary stack**: Self-hosted Docker Compose (`deploy/vps/` running upstream `neosmemo/memos:26.11.0` + zero-dependency Python `rewind-enricher`) + notarized macOS Apple Silicon app (`CodingRewind.app`, macOS 14+) + Chrome Web Clipper extension. Non-macOS desktop clients are not supported as part of this primary flow.
- **Single source of truth**: Upstream `neosmemo/memos` (`/api/memos`) is the sole durable store. Never introduce a second sync database.
- **Zero credential leaks**:
  - Never write `MEMOS_ACCESS_TOKEN`, `AI_API_KEY`, or `REWIND_WEBHOOK_SECRET` into Git, MCP JSON configs, shell history scripts committed to disk, or chat replies.
  - Have the user paste secrets directly into their server-local `.env` (gitignored) and into macOS `CodingRewind.app` Settings (stored in macOS Keychain `com.codingrewind.memos`) or Chrome extension Settings (`chrome.storage.local`).
- **HTTPS required for remote servers**: Plain `http://` is allowed only for loopback (`127.0.0.1` / `localhost`, e.g., local Docker or SSH/Tailscale tunnel). Any public domain must serve HTTPS (see `deploy/vps/Caddyfile.example`).
- **No `sudo` by the agent**: If a VPS operation requires root (e.g., installing Docker or Caddy), write the exact commands/script and ask the user to run them.

## Step 1: Preflight Check (Read-Only)

1. Ask the user (or inspect if already inside the target host) where they want Memos hosted:
   - **Option A — Private VPS** (recommended for cross-device & mobile sync): requires Docker + `docker compose` + either a domain with Caddy TLS or a private Tailscale/SSH loopback tunnel (`127.0.0.1:5230`).
   - **Option B — Local Mac Docker** (fastest trial on one machine): runs on `http://127.0.0.1:5230`.
2. Check local prerequisites:
   ```sh
   uname -sm
   docker compose version
   ```
3. Ensure the user has `semantic-craft/coding-rewind` checked out (or `deploy/vps/` downloaded):
   ```sh
   git clone https://github.com/semantic-craft/coding-rewind.git
   cd coding-rewind/deploy/vps
   ```

## Step 2: Deploy Private Memos + AI Enricher (`deploy/vps/`)

Follow `deploy/vps/README.md` exactly:

1. Create the untracked `.env` from the template:
   ```sh
   cp .env.example .env
   ```
2. Ask the user to edit `.env` locally with their OpenAI-compatible model endpoint & key:
   - `AI_API_KEY`: required for `rewind-enricher` (summaries, titles, keywords, auto-placement).
   - `AI_BASE_URL` & `AI_MODEL`: defaults to DeepSeek (`https://api.deepseek.com` / `deepseek-flash`), also supports DashScope (`qwen3.8-flash`), OpenAI, or any OpenAI-compatible `/chat/completions` endpoint.
   - `REWIND_SUMMARY_LANGUAGE`: `auto` (default), `zh-Hans`, or `en`.
3. **Bootstrap Memos first** (needed before a Personal Access Token exists):
   ```sh
   MEMOS_ACCESS_TOKEN=pending AI_API_KEY=pending docker compose up -d memos
   ```
4. Guide the user to open Memos in their browser (`http://127.0.0.1:5230` locally, or their `https://<domain>` behind `Caddyfile.example`), create the owner account, go to **Settings → My Account → Access Tokens**, and create a read/write Personal Access Token.
5. Have the user place that token into `MEMOS_ACCESS_TOKEN` in `.env`, then start the full stack:
   ```sh
   docker compose up -d
   docker compose ps
   ```
6. Verify Memos responds on `/api/memos` (without echoing the token):
   ```sh
   curl -fsS "http://127.0.0.1:5230/api/memos?pageSize=1" | head -c 200
   ```

## Step 3: Install macOS `CodingRewind.app` & Wire `coding-rewind mcp`

1. Have the user download and install the latest Apple-notarized release from:
   `https://github.com/semantic-craft/coding-rewind/releases/latest` (`CodingRewind-v*-macos-arm64.zip`), unzip, and drag `CodingRewind.app` to `/Applications`.
2. Launch `/Applications/CodingRewind.app` once so it automatically installs the fixed helper binaries into `~/Library/Application Support/CodingRewind/bin/`:
   - `~/Library/Application Support/CodingRewind/bin/coding-rewind`
   - `~/Library/Application Support/CodingRewind/bin/coding-rewind-sidecar`
3. In `CodingRewind.app` → **Settings → Cloud Sync**, have the user enter their Memos URL + Personal Access Token and click **Save & Verify** (token is stored securely in macOS Keychain, never in JSON).
4. On macOS, have the user grant Accessibility permission (on macOS 27.3+: **Privacy & Security → System & App Protection Override**) using the app's built-in side-by-side permission guide so selection popups work in ChatGPT.app and Antigravity.app.
5. Wire the zero-secret `coding-rewind mcp` stdio server into the user's Agent host (verify the binary exists first):
   ```sh
   BIN="$HOME/Library/Application Support/CodingRewind/bin/coding-rewind"
   "$BIN" --version --json
   ```
   - **Claude Code**:
     ```sh
     claude mcp add --transport stdio coding-rewind -- "$HOME/Library/Application Support/CodingRewind/bin/coding-rewind" mcp
     ```
   - **Codex (`~/.codex/config.toml`)**:
     ```toml
     [mcp_servers.coding-rewind]
     command = "/Users/<YOUR_USER>/Library/Application Support/CodingRewind/bin/coding-rewind"
     args = ["mcp"]
     ```
   - **Antigravity**: Click **Install / Repair Plugin** inside `CodingRewind.app` → **Settings → Integrations**.
   - Note: Never pass `MEMOS_ACCESS_TOKEN` in MCP env vars; `coding-rewind mcp` reads credentials directly from macOS Keychain.

## Step 4: Connect the Chrome Web Clipper Extension

1. Install **Coding Rewind Web Clipper** from the Chrome Web Store (or load `extensions/web-clipper` unpacked if developing from source).
2. Open the extension's **Options** page:
   - Enter the exact Memos Server URL (`https://<your-domain>` or `http://127.0.0.1:5230`).
   - Enter the Memos Personal Access Token.
   - Click **Save Settings** — Chrome will display a single-origin permission prompt (`optional_host_permissions`) for only your Memos server. Approve it and confirm the green connection status.

## Step 5: End-to-End Verification

1. Ask the user to select any short paragraph on a web page or inside `ChatGPT.app` and click **Stash / 暂存**.
2. Confirm the clip synced and is readable from the CLI/MCP (without printing secrets):
   ```sh
   "$HOME/Library/Application Support/CodingRewind/bin/coding-rewind" list --fresh --limit 3 --json
   ```
3. Confirm the user can open the `⌘K` Rewind Palette in `CodingRewind.app` and search the clip. Report completion with the verified version, Memos endpoint (host only), and MCP registration status.
