# DSH Desktop Plugin (`dsh-plugin/coding-rewind-dsh`)

## Overview
Zero-dependency DeepSeek Harness (DSH) Cordis plugin package (`coding-rewind-dsh@0.1.0`) combining the web client (`client.js`), Cordis manifest/patch files (`package.json`, `cordis.patch.yml`), and Node host bridge (`./lib/README.md`). Inside DSH Desktop, the web client renders a closed Shadow DOM selection stash pill, reports active sessions, extracts markdown selections, and executes `prefillDraft` and `openSession` commands polled from the host bridge.

## Interface
- Child package:
  - [`./lib/README.md`](./lib/README.md) — Node-side Cordis host bridge (`/coding-rewind/api`) and private filesystem store (`DshPrivateStore`).
- Package and Cordis manifests: `package.json` (`exports`: `.` -> `./lib/index.js`, `./client` -> `./client.js`, `./cordis.patch.yml`, `./package.json`; `dsh.bundle.patch` and `dsh.client` web service injections) and `cordis.patch.yml` (`insert` plugin `{ id: "coding-rewind-dsh", name: "coding-rewind-dsh" }`) (`[package.json:exports,dsh]`, `[cordis.patch.yml:insert]`).
- Module factory registration via `root.__ModuleLoader__.load({ id: "coding-rewind-dsh", factory: createClientModule })` or `globalThis.__CODING_REWIND_DSH_CLIENT_FACTORY__` (`[client.js:createClientModule]`).
- Exported client functions: `name` (`"coding-rewind-dsh-client"`), `apply(ctx, options)`, `findActiveSession`, `resolveTargetWorkspaceId`, `resolveClientLanguage`, `isValidChatSelection`, `computePillPosition`, `extractSelectionMarkdown`, and `executeCommand(ctx, command)` (`prefillDraft` / `openSession`) (`[client.js:name,apply,findActiveSession,resolveTargetWorkspaceId,resolveClientLanguage,isValidChatSelection,computePillPosition,extractSelectionMarkdown,executeCommand]`).
- `apply(ctx, options)` returns `{ clientId, dispose, updatePillFromSelection, captureCurrentSelection, reportActiveSessionIfChanged, getPillDebugState }` and communicates with `POST /coding-rewind/api` (`capture`, `activeSession`, `poll`, `completeCommand`, `disconnect`) (`[client.js:apply,API_PATH,postApi,captureCurrentSelection,reportActiveSessionIfChanged,pollLoop]`).

## Invariants
- `isValidChatSelection` requires a non-collapsed, non-empty range whose endpoints both reside inside `[data-text-interaction-source]` and outside excluded/editable ancestors (`textarea`, `input`, `nav`, `aside`, `.LexicalEditor`, `role=textbox|navigation`, `[data-sidebar]`, `[hidden]`, `[inert]`, `[data-text-interaction-exclude]`, active `contenteditable`) (`[client.js:isValidChatSelection,isDisallowedAncestor]`).
- `extractSelectionMarkdown` omits `SKIP_TAGS`, `[data-text-interaction-exclude]`, and `[aria-hidden="true"]`, keeps only `http(s)`/`mailto` links, and chooses inline/fenced backtick lengths longer than embedded backtick runs (`[client.js:SKIP_TAGS,convertNode,formatFencedCodeBlock,formatInlineCode]`).
- `computePillPosition` clamps within `VIEWPORT_MARGIN` (`8`) / `PILL_GAP` (`8`) and flips from `"below"` to `"above"` when below-selection placement would overlap the composer or viewport edge (`[client.js:computePillPosition,findComposerTop]`).
- `resolveTargetWorkspaceId` prefers the active session's workspace (`retainedBy.mainView > 0`), then most recently updated session/workspace, then `defaultWorkspaceId`, then the first workspace (`[client.js:findActiveSession,resolveTargetWorkspaceId]`).
- `executeCommand("prefillDraft")` always uses `whenDraftExists: "append"` (never overwriting or auto-sending) and reports `"open_superseded"`, `"draft_blocked"`, or `"draft_preserved"` on non-appended outcomes; `"openSession"` refreshes sessions once before returning `"session_not_found"` (`[client.js:executeCommand]`).
- Poll errors back off exponentially from `500ms` to `5000ms`; `activeCaptureSeq` drops stale capture responses; `pillState === "saving"` prevents premature hiding/re-rendering (`[client.js:pollLoop,captureCurrentSelection,updatePillFromSelection]`).

## Side Effects
- Registers the client module factory globally, subscribes to Cordis session/locale services, and attaches DOM/window listeners (`mousedown`, `mouseup`, `keyup`, `keydown`, `scroll`, `selectionchange`, `pagehide`) with `ctx.effect`/`dispose` cleanup (`[client.js:createClientModule,apply,bindSessionsService,bindLocaleService]`).
- Creates and updates a closed Shadow DOM floating pill (`[data-coding-rewind-dsh-ui="1"]`) synced to document `data-theme` (`[client.js:ensurePillDom,syncHostTheme]`).
- Sends JSON `POST` requests to `/coding-rewind/api` (including `keepalive` disconnect on `pagehide`) and mutates DSH UI state via `uiWorkspace.openWorkspace`, `conversation.input.requestDraftInitialization`, `sessions.refresh`, and `uiWorkspace.openSession` (`[client.js:postApi,pollLoop,reportActiveSessionIfChanged,captureCurrentSelection,executeCommand]`).

## Verification
- Run: `node --test dsh-plugin/coding-rewind-dsh/test/plugin.test.mjs`
- Run (full gate): `./scripts/check`
