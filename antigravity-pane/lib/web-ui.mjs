// SPDX-License-Identifier: MIT

import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { isSafeRequestId, readPrivateActionFile } from './action-queue.mjs';
import {
  buildPromptForSnippet,
  buildQuoteForSnippet,
  buildSnippetJumpTarget,
  buildUpdateArgs,
  compareSnippetsByPosition,
  exportSnippetsJson,
  exportSnippetsMarkdown,
  importSnippets,
  isReadOnlyError,
  normalizeMessageRole,
  normalizePlaceTag,
  normalizeSnippetColor,
  parseAntigravitySessionId,
  parseImportPayload,
} from './cli-bridge.mjs';
import { DEFAULT_PANE_SETTINGS, normalizePaneSettings } from './pane-settings.mjs';
import { findPreloadJs, manualLaunchCommand } from './paths.mjs';
import { getCurrentUid, validatePrivateDir } from './private-fs.mjs';

const MAX_BODY_BYTES = 256 * 1024;
const MAX_SSE_CLIENTS = 16;
const DEFAULT_PANE_ACTION_TIMEOUT_MS = 1500;
const HANDOFF_UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const PANE_ASSETS_DIR = join(dirname(fileURLToPath(import.meta.url)), 'pane-assets');
const PANE_CSS = fs.readFileSync(join(PANE_ASSETS_DIR, 'pane.css'), 'utf8');
const PANE_LOGO_SVG = fs.readFileSync(join(PANE_ASSETS_DIR, 'logo.svg'), 'utf8');
const PANE_HELPERS_JS = fs.readFileSync(join(PANE_ASSETS_DIR, 'pane-helpers.js'), 'utf8');
const PANE_CLIENT_JS = fs.readFileSync(join(PANE_ASSETS_DIR, 'pane-client.js'), 'utf8');
const MAX_IMPORT_BODY_BYTES = 2 * 1024 * 1024;
const MAX_TEXT_BYTES = 262144;
const ALLOWED_STATUS_FILTERS = new Set(['active', 'ready', 'pending', 'synthesized', 'all']);
const HTML_CSP =
  "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-ancestors *";

function timingSafeMatch(actual, expected) {
  if (typeof actual !== 'string' || typeof expected !== 'string') return false;
  const a = Buffer.from(actual, 'utf8');
  const b = Buffer.from(expected, 'utf8');
  if (a.length !== b.length) return false;
  return crypto.timingSafeEqual(a, b);
}

function isAuthorized(req, url, token, allowUnauthenticated) {
  if (!token) {
    return allowUnauthenticated === true;
  }
  const headerVal = req.headers['x-sidecar-token'];
  const headerToken = Array.isArray(headerVal) ? headerVal[0] : headerVal;
  if (typeof headerToken === 'string' && timingSafeMatch(headerToken, token)) {
    return true;
  }
  const queryToken = url.searchParams.get('token');
  if (typeof queryToken === 'string' && timingSafeMatch(queryToken, token)) {
    return true;
  }
  return false;
}

function isSameOriginWriteAllowed(req, actualPort) {
  const secFetchSite = req.headers['sec-fetch-site'];
  const normFetchSite = typeof secFetchSite === 'string' ? secFetchSite.trim().toLowerCase() : '';
  if (normFetchSite === 'cross-site') {
    return false;
  }
  const origin = req.headers.origin;
  const hasOrigin = typeof origin === 'string' && origin.trim().length > 0;
  if (normFetchSite === 'same-site' && !hasOrigin) {
    return false;
  }
  if (hasOrigin) {
    const normalized = origin.trim().toLowerCase();
    const allowed = new Set([
      `http://127.0.0.1:${actualPort}`,
      `http://localhost:${actualPort}`,
      `http://[::1]:${actualPort}`,
    ]);
    if (!allowed.has(normalized)) {
      return false;
    }
  }
  return true;
}

function makeHttpError(statusCode, message) {
  const err = new Error(message);
  err.statusCode = statusCode;
  return err;
}

function safeDecodeParam(raw) {
  try {
    return decodeURIComponent(raw);
  } catch {
    throw makeHttpError(400, 'Invalid snippet id encoding');
  }
}

function assertValidSnippetIdParam(raw) {
  const id = safeDecodeParam(raw).trim();
  if (!id || id.includes('\0') || id.startsWith('-') || /\s/.test(id)) {
    throw makeHttpError(400, 'Invalid snippet id');
  }
  return id;
}

function assertObjectBody(body) {
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    throw makeHttpError(400, 'Request body must be a JSON object');
  }
  return body;
}

function isTruthyParam(value) {
  const norm = String(value || '').trim().toLowerCase();
  return norm === '1' || norm === 'true' || norm === 'yes';
}

function checkPrivateDirIfPresent(dirPath) {
  try {
    validatePrivateDir(dirPath, 'Unsafe directory');
    return { status: 'ok' };
  } catch (error) {
    if (error?.code === 'ENOENT') return { status: 'missing' };
    return { status: 'unsafe', error: error?.message || 'Directory check failed' };
  }
}

function readHandoffReceiptFile(baseDataDir, rawRequestId) {
  const resolvedRoot = resolve(baseDataDir);
  let rootStat;
  try {
    rootStat = fs.lstatSync(resolvedRoot);
  } catch (error) {
    if (error?.code === 'ENOENT') return { ok: true, pending: true };
    throw makeHttpError(500, error?.message || 'Failed to inspect data directory');
  }
  if (rootStat.isSymbolicLink() || !rootStat.isDirectory() || rootStat.uid !== getCurrentUid()) {
    throw makeHttpError(500, 'Unsafe data directory');
  }
  const rootReal = fs.realpathSync(resolvedRoot);
  const handoffDir = join(rootReal, 'handoff');
  const handoffCheck = checkPrivateDirIfPresent(handoffDir);
  if (handoffCheck.status === 'missing') return { ok: true, pending: true };
  if (handoffCheck.status !== 'ok') throw makeHttpError(500, handoffCheck.error);

  const receiptsDir = join(handoffDir, 'receipts');
  const receiptsCheck = checkPrivateDirIfPresent(receiptsDir);
  if (receiptsCheck.status === 'missing') return { ok: true, pending: true };
  if (receiptsCheck.status !== 'ok') throw makeHttpError(500, receiptsCheck.error);

  const upper = rawRequestId.toUpperCase();
  const candidates = [upper];
  if (rawRequestId !== upper) candidates.push(rawRequestId);
  const lower = rawRequestId.toLowerCase();
  if (!candidates.includes(lower)) candidates.push(lower);

  for (const stem of candidates) {
    const filePath = join(receiptsDir, `${stem}.json`);
    const readRes = readPrivateActionFile(filePath);
    if (readRes.status === 'missing') continue;
    if (readRes.status !== 'ok') {
      throw makeHttpError(502, readRes.error || 'Invalid handoff receipt');
    }
    if (!readRes.value || typeof readRes.value !== 'object' || Array.isArray(readRes.value)) {
      throw makeHttpError(502, 'Invalid handoff receipt payload');
    }
    if (
      typeof readRes.value.requestId !== 'string' ||
      readRes.value.requestId.trim().toUpperCase() !== upper
    ) {
      throw makeHttpError(502, 'Handoff receipt requestId mismatch');
    }
    return { ok: true, receipt: readRes.value };
  }
  return { ok: true, pending: true };
}

function isSnippetNotFoundError(err) {
  if (!err) return false;
  if (err.statusCode === 404 || err.code === 'SNIPPET_NOT_FOUND') return true;
  if (err.code === 'ENOENT') return false;
  const text = `${err.message || ''}\n${err.stderr || ''}`;
  return /snippet\s*not\s*found|snippetNotFound|未找到片段|\bnot found\b/i.test(text);
}

function parseOptionalNonNegInt(value, fieldName) {
  if (value === undefined || value === null) return undefined;
  if (typeof value === 'number' && Number.isInteger(value) && value >= 0) {
    return value;
  }
  throw makeHttpError(400, `Invalid ${fieldName}`);
}

function parseOptionalRole(value) {
  if (value === undefined || value === null) return undefined;
  if (typeof value === 'string' && !value.trim()) return undefined;
  const role = normalizeMessageRole(value);
  if (!role) {
    throw makeHttpError(400, 'Invalid role');
  }
  return role;
}

function parseSnippetQueryParams(url) {
  const q = (url.searchParams.get('q') ?? url.searchParams.get('query') ?? '').trim();
  const rawScope = (url.searchParams.get('scope') || 'all').trim().toLowerCase();
  const scope = rawScope === 'current' ? 'current' : 'all';
  const win = (url.searchParams.get('window') || '72h').trim() || '72h';
  const rawStatus = (url.searchParams.get('status') || '').trim().toLowerCase();
  if (rawStatus && !ALLOWED_STATUS_FILTERS.has(rawStatus)) {
    throw makeHttpError(400, `Invalid status '${rawStatus}'`);
  }
  const source = (url.searchParams.get('source') || '').trim();
  const rawPlace = (url.searchParams.get('place') || '').trim();
  const unplaced = isTruthyParam(url.searchParams.get('unplaced'));
  if (rawPlace && unplaced) {
    throw makeHttpError(400, 'Specify either place or unplaced, not both');
  }
  let place = '';
  if (rawPlace) {
    place = normalizePlaceTag(rawPlace);
    if (!place) {
      throw makeHttpError(400, `Invalid place '${rawPlace}'`);
    }
  }
  const rawColor = (url.searchParams.get('color') || '').trim();
  let color = '';
  if (rawColor) {
    color = normalizeSnippetColor(rawColor);
    if (!color) {
      throw makeHttpError(400, `Invalid color '${rawColor}'`);
    }
  }
  const rawLimit = (url.searchParams.get('limit') || '').trim();
  let limit;
  if (rawLimit) {
    const parsedLimit = Number(rawLimit);
    if (!Number.isInteger(parsedLimit) || parsedLimit < 1 || parsedLimit > 500) {
      throw makeHttpError(400, `Invalid limit '${rawLimit}'`);
    }
    limit = parsedLimit;
  }
  const conversationId = (url.searchParams.get('conversationId') || '').trim();
  return {
    q,
    scope,
    window: win,
    status: rawStatus,
    source,
    place,
    unplaced,
    color,
    limit,
    conversationId,
  };
}

function sendJson(res, statusCode, payload) {
  const body = JSON.stringify(payload);
  res.writeHead(statusCode, {
    'Content-Type': 'application/json; charset=utf-8',
    'Cache-Control': 'no-store',
    'X-Content-Type-Options': 'nosniff',
    'Content-Length': Buffer.byteLength(body, 'utf8'),
  });
  res.end(body);
}

function readJsonBody(req, maxBytes = MAX_BODY_BYTES) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    let settled = false;

    req.on('data', (chunk) => {
      if (settled) return;
      total += chunk.length;
      if (total > maxBytes) {
        settled = true;
        reject(makeHttpError(413, 'Payload Too Large'));
        req.resume();
        return;
      }
      chunks.push(chunk);
    });

    req.on('end', () => {
      if (settled) return;
      settled = true;
      if (chunks.length === 0) {
        resolve({});
        return;
      }
      const raw = Buffer.concat(chunks).toString('utf8').trim();
      if (!raw) {
        resolve({});
        return;
      }
      try {
        resolve(JSON.parse(raw));
      } catch {
        reject(makeHttpError(400, 'Invalid JSON body'));
      }
    });

    req.on('error', (err) => {
      if (settled) return;
      settled = true;
      reject(err);
    });
  });
}

function escapeHtmlAttr(str) {
  return String(str ?? '')
    .replace(/&/g, '&amp;')
    .replace(/"/g, '&quot;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
}

export function snippetMatchesConversation(snippet, conversationId) {
  if (!snippet || !conversationId) return false;
  const convLower = String(conversationId).trim().toLowerCase();
  if (!convLower) return false;
  const fromUrl = parseAntigravitySessionId(snippet.sourceURL);
  if (fromUrl && fromUrl.toLowerCase() === convLower) return true;
  const fromContext =
    typeof snippet.conversationContext?.sessionID === 'string'
      ? snippet.conversationContext.sessionID.trim()
      : '';
  return Boolean(fromContext && fromContext.toLowerCase() === convLower);
}

export function renderAuxPaneHtml({ version = '0.10.0', language = 'zh-CN' } = {}) {
  const safeVersion = escapeHtmlAttr(version);
  const initialLang = String(language || 'zh-CN').toLowerCase().startsWith('en') ? 'en' : 'zh-CN';

  return `<!doctype html>
<html lang="${initialLang}" data-version="${safeVersion}">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Coding Rewind</title>
  <link rel="icon" type="image/svg+xml" href="/logo.svg" />
  <script src="/preload.js"></script>
  <style>
${PANE_CSS}
  </style>
</head>
<body>
  <div class="app">
    <header class="header">
      <div class="brand">
        <img class="brand-icon" src="/logo.svg" alt="" aria-hidden="true" width="24" height="24" />
        <span>Coding Rewind</span>
        <span class="version-tag">v${safeVersion}</span>
      </div>
      <div class="header-right">
        <span class="readonly-badge hidden" id="readOnlyBadge"></span>
        <button type="button" class="status-badge" id="statusBadge">
          <span class="dot"></span>
          <span id="statusText"></span>
        </button>
        <button type="button" class="btn" id="settingsBtn"></button>
        <button type="button" class="btn" id="langBtn"></button>
      </div>
    </header>

    <section class="settings-card hidden" id="settingsPanel">
      <div class="settings-heading" id="settingsHeading"></div>
      <label class="settings-check">
        <input type="checkbox" id="settingCanvasEnabled" />
        <span id="settingCanvasEnabledLabel"></span>
      </label>
      <div class="settings-help" id="settingCanvasHelp"></div>
      <div class="settings-subchecks">
        <label class="settings-check">
          <input type="checkbox" id="settingShowUser" />
          <span id="settingShowUserLabel"></span>
        </label>
        <label class="settings-check">
          <input type="checkbox" id="settingShowAssistant" />
          <span id="settingShowAssistantLabel"></span>
        </label>
      </div>
      <div class="settings-color-row">
        <span class="color-filter-label" id="settingDefaultColorLabel"></span>
        <div class="color-dots" id="settingDefaultColorBar"></div>
      </div>
    </section>

    <section class="setup-card" id="setupCard">
      <button type="button" class="setup-toggle" id="setupToggle" aria-expanded="false"></button>
      <div class="setup-body" id="setupBody">
        <div id="setupDesc"></div>
        <div class="cmd-box">
          <code class="cmd-text" id="manualCmd"></code>
          <button type="button" class="btn" id="copyCmdBtn"></button>
        </div>
      </div>
    </section>

    <section class="controls">
      <div class="tabs-row">
        <div class="tabs">
          <button type="button" class="tab" id="tabCurrent"></button>
          <button type="button" class="tab active" id="tabAll"></button>
        </div>
        <button type="button" class="btn" id="windowBtn"></button>
      </div>
      <button type="button" class="workspace-pill hidden" id="workspacePlaceBtn" aria-pressed="false"></button>
      <div class="search-row">
        <input type="search" class="search-input" id="searchInput" />
        <button type="button" class="btn" id="refreshBtn"></button>
      </div>
      <div class="filters-row">
        <select class="filter-select" id="placeFilter"></select>
        <select class="filter-select" id="sourceFilter"></select>
        <select class="filter-select" id="statusFilter"></select>
      </div>
      <div class="color-filter-row" id="colorFilterBar"></div>
    </section>

    <main class="list" id="snippetList"></main>

    <footer class="footer" id="footerBar">
      <button type="button" class="btn" id="exportMdBtn"></button>
      <button type="button" class="btn" id="exportJsonBtn"></button>
      <button type="button" class="btn" id="importJsonBtn"></button>
      <input type="file" id="importFileInput" accept=".json,application/json" style="display:none" />
    </footer>
  </div>

  <div class="toast" id="toast" role="status"></div>

  <script>
${PANE_HELPERS_JS}
${PANE_CLIENT_JS}
  </script>
</body>
</html>`;
}

export async function startWebUi({
  port,
  token,
  allowUnauthenticated = false,
  version = '0.10.0',
  dataDir = null,
  cliBridge = null,
  host = null,
  paneSettings = null,
  onMutation = null,
  manualCommand = manualLaunchCommand(),
  env = process.env,
} = {}) {
  const effectivePort =
    port !== undefined && port !== null
      ? Number(port)
      : Number(env.SIDECAR_PORT || env.ANTIGRAVITY_SIDECAR_WEB_PORT || 0);
  const rawToken =
    token !== undefined && token !== null
      ? String(token)
      : String(env.SIDECAR_TOKEN || env.ANTIGRAVITY_SIDECAR_UI_TOKEN || '');
  const effectiveToken = rawToken.trim();
  const effectiveDataDir =
    typeof dataDir === 'string' && dataDir.trim()
      ? dataDir.trim()
      : (cliBridge && typeof cliBridge.dataDir === 'string' ? cliBridge.dataDir : '');
  const effectiveManualCommand = manualCommand || manualLaunchCommand();
  const preloadPath = findPreloadJs(env);
  let actualPort = effectivePort;
  let nextSseClientId = 0;
  let acceptingActions = true;
  const sseClients = new Set();
  const pendingPaneActions = new Map();

  const pruneDeadSseClients = () => {
    for (const client of Array.from(sseClients)) {
      if (!client || !client.res || client.res.writableEnded || client.res.destroyed) {
        sseClients.delete(client);
      }
    }
  };

  const getCapableSseClients = (capability) => {
    pruneDeadSseClients();
    return Array.from(sseClients)
      .reverse()
      .filter((client) => Boolean(client.capabilities && client.capabilities[capability] === true));
  };

  const sendEventToClient = (client, eventName, payload = {}) => {
    const name = String(eventName || '').replace(/[\r\n]/g, '').trim();
    if (!name || !client || !client.res || client.res.writableEnded || client.res.destroyed) {
      sseClients.delete(client);
      return false;
    }
    let serialized = '{}';
    try {
      serialized = JSON.stringify(payload ?? {});
    } catch {
      serialized = '{}';
    }
    const frame = `event: ${name}\ndata: ${serialized}\n\n`;
    try {
      client.res.write(frame);
      return true;
    } catch {
      sseClients.delete(client);
      try {
        client.res.destroy();
      } catch {
      }
      return false;
    }
  };

  const handleSseClientDisconnect = (clientId) => {
    for (const entry of Array.from(pendingPaneActions.values())) {
      entry.onClientDisconnect(clientId);
    }
  };

  const broadcast = (eventName, payload = {}, predicate = null) => {
    const name = String(eventName || '').replace(/[\r\n]/g, '').trim();
    if (!name || sseClients.size === 0) return 0;
    let serialized = '{}';
    try {
      serialized = JSON.stringify(payload ?? {});
    } catch {
      serialized = '{}';
    }
    const frame = `event: ${name}\ndata: ${serialized}\n\n`;
    let delivered = 0;
    for (const client of Array.from(sseClients)) {
      if (!client || !client.res || client.res.writableEnded || client.res.destroyed) {
        sseClients.delete(client);
        continue;
      }
      if (typeof predicate === 'function' && !predicate(client)) {
        continue;
      }
      try {
        client.res.write(frame);
        delivered += 1;
      } catch {
        sseClients.delete(client);
        try {
          client.res.destroy();
        } catch {
        }
      }
    }
    return delivered;
  };

  const cancelPendingActions = (reason = 'Web UI server closed', { stopAccepting = true } = {}) => {
    if (stopAccepting) {
      acceptingActions = false;
    }
    for (const entry of Array.from(pendingPaneActions.values())) {
      entry.finish({
        ok: false,
        unavailable: true,
        error: reason,
      });
    }
  };

  const dispatchPaneAction = (actionReq, { timeoutMs = DEFAULT_PANE_ACTION_TIMEOUT_MS } = {}) => {
    if (!acceptingActions) {
      return Promise.resolve({
        ok: false,
        unavailable: true,
        error: 'Pane shutting down',
      });
    }
    if (!actionReq || typeof actionReq !== 'object' || Array.isArray(actionReq)) {
      return Promise.resolve({ ok: false, error: 'Invalid pane action request' });
    }
    const requestId = typeof actionReq.requestId === 'string' ? actionReq.requestId.trim() : '';
    if (!requestId || !isSafeRequestId(requestId)) {
      return Promise.resolve({ ok: false, error: 'Invalid pane action requestId' });
    }
    const action = typeof actionReq.action === 'string' ? actionReq.action.trim() : '';
    let requiredCap = '';
    let payload = null;
    if (action === 'jumpToSnippet') {
      const sessionId = typeof actionReq.sessionId === 'string' ? actionReq.sessionId.trim() : '';
      if (!sessionId) {
        return Promise.resolve({
          ok: false,
          unavailable: true,
          error: 'Missing sessionId for sidecar jumpToSnippet',
        });
      }
      requiredCap = 'toggleConversation';
      payload = {
        requestId,
        action,
        sessionId,
        ...(typeof actionReq.fingerprint === 'string' && actionReq.fingerprint.trim()
          ? { fingerprint: actionReq.fingerprint.trim() }
          : {}),
      };
    } else if (action === 'insertQuote') {
      const text = typeof actionReq.text === 'string' ? actionReq.text : '';
      if (!text.trim()) {
        return Promise.resolve({
          ok: false,
          unavailable: true,
          error: 'Missing text for sidecar insertQuote',
        });
      }
      requiredCap = 'addArtifactComment';
      payload = {
        requestId,
        action,
        text,
      };
    } else {
      return Promise.resolve({ ok: false, error: `Unsupported pane action: ${action}` });
    }

    if (getCapableSseClients(requiredCap).length === 0) {
      return Promise.resolve({
        ok: false,
        unavailable: true,
        error: 'No connected Antigravity window or sidecar UI',
      });
    }

    const existing = pendingPaneActions.get(requestId);
    if (existing) {
      existing.finish({
        ok: false,
        unavailable: true,
        error: 'Superseded by newer pane action request',
      });
    }

    const effectiveTimeoutMs =
      typeof timeoutMs === 'number' && Number.isFinite(timeoutMs) && timeoutMs > 0
        ? timeoutMs
        : DEFAULT_PANE_ACTION_TIMEOUT_MS;

    return new Promise((resolvePromise) => {
      let settled = false;
      const triedClientIds = new Set();
      let activeClientId = null;
      let activeDispatchId = null;
      let lastFailure = null;
      let entry = null;

      const finish = (outcome) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        if (pendingPaneActions.get(requestId) === entry) {
          pendingPaneActions.delete(requestId);
        }
        resolvePromise(outcome);
      };

      const tryNextClient = () => {
        if (settled) return;
        if (!acceptingActions) {
          finish({
            ok: false,
            unavailable: true,
            error: 'Pane shutting down',
          });
          return;
        }
        const candidates = getCapableSseClients(requiredCap).filter(
          (client) => !triedClientIds.has(client.id)
        );
        for (const candidate of candidates) {
          triedClientIds.add(candidate.id);
          const dispatchId = crypto.randomUUID();
          const delivered = sendEventToClient(candidate, 'pane.action', {
            ...payload,
            dispatchId,
          });
          if (delivered) {
            activeClientId = candidate.id;
            activeDispatchId = dispatchId;
            return;
          }
        }
        activeClientId = null;
        activeDispatchId = null;
        if (lastFailure) {
          finish({
            ok: false,
            ...(lastFailure.unavailable ? { unavailable: true } : {}),
            error: lastFailure.error,
          });
        } else {
          finish({
            ok: false,
            unavailable: true,
            error: 'No connected Antigravity window or sidecar UI',
          });
        }
      };

      const timer = setTimeout(() => {
        finish({
          ok: false,
          unavailable: true,
          error: 'Timed out waiting for sidecar UI action',
        });
      }, effectiveTimeoutMs);
      if (typeof timer.unref === 'function') {
        timer.unref();
      }

      entry = {
        finish,
        requiredCap,
        handleResult: ({ dispatchId, ok, strategy, error, unavailable }) => {
          if (settled) return false;
          if (dispatchId && dispatchId !== activeDispatchId) {
            return false;
          }
          if (ok) {
            finish({
              ok: true,
              ...(strategy ? { strategy } : {}),
            });
            return true;
          }
          lastFailure = {
            error: error || 'Sidecar UI action failed',
            unavailable: unavailable === true,
          };
          activeClientId = null;
          activeDispatchId = null;
          tryNextClient();
          return true;
        },
        onClientDisconnect: (clientId) => {
          if (settled) return;
          if (activeClientId === clientId) {
            activeClientId = null;
            activeDispatchId = null;
            tryNextClient();
          }
        },
      };
      pendingPaneActions.set(requestId, entry);
      tryNextClient();
    });
  };

  let memorySettings = normalizePaneSettings(null, DEFAULT_PANE_SETTINGS);
  const settingsApi =
    paneSettings && typeof paneSettings.get === 'function' && typeof paneSettings.update === 'function'
      ? paneSettings
      : {
          get: () => ({ ...memorySettings }),
          update: (patch) => {
            memorySettings = normalizePaneSettings(patch, memorySettings);
            return { ...memorySettings };
          },
        };

  const notifyMutation = async (eventName, payload) => {
    broadcast(eventName, payload);
    if (typeof onMutation !== 'function') return;
    try {
      await onMutation(eventName, payload);
    } catch {
    }
  };

  const isBridgeReadOnly = () =>
    Boolean(cliBridge && typeof cliBridge.isReadOnly === 'function' && cliBridge.isReadOnly());

  function sendMappedWriteError(res, err, fallbackMessage) {
    if (err && typeof err.statusCode === 'number') {
      sendJson(res, err.statusCode, { ok: false, error: err.message || fallbackMessage });
      return;
    }
    if (isReadOnlyError(err)) {
      sendJson(res, 403, {
        ok: false,
        error: err?.message || 'Write access is disabled in read-only mode',
        readOnly: true,
      });
      return;
    }
    if (isSnippetNotFoundError(err)) {
      sendJson(res, 404, { ok: false, error: err?.message || 'Snippet not found' });
      return;
    }
    sendJson(res, 502, { ok: false, error: err?.message || fallbackMessage });
  }

  async function querySnippets(params, { defaultLimit, includeGlobalCount = true } = {}) {
    const queryOptions = { window: params.window };
    if (params.status) queryOptions.status = params.status;
    if (params.source) queryOptions.source = params.source;
    if (params.place) queryOptions.place = params.place;
    if (params.unplaced) queryOptions.unplaced = true;
    if (params.color) queryOptions.color = params.color;
    const effectiveLimit = params.limit ?? defaultLimit;
    if (effectiveLimit !== undefined) queryOptions.limit = effectiveLimit;

    let activeConversationId = params.conversationId;
    if (!activeConversationId && host && typeof host.getActiveConversation === 'function') {
      try {
        const active = await host.getActiveConversation();
        activeConversationId = typeof active?.conversationId === 'string' ? active.conversationId.trim() : '';
      } catch {
      }
    }

    const scoped = params.scope === 'current' && Boolean(activeConversationId);
    const query = (options) => params.q
      ? cliBridge.searchSnippets(params.q, options)
      : cliBridge.listSnippets(options);
    let result;
    let globalResult;
    try {
      result = await query(scoped ? { ...queryOptions, conversationId: activeConversationId } : queryOptions);
      globalResult = scoped && includeGlobalCount ? await query(queryOptions) : result;
    } catch (err) {
      if (err && typeof err.statusCode === 'number') throw err;
      throw makeHttpError(502, err?.message || 'Failed to query snippets');
    }

    const matchedSnippets = Array.isArray(result?.snippets) ? result.snippets : [];
    const totalCount = Array.isArray(globalResult?.snippets) ? globalResult.snippets.length : 0;
    const currentSnippets = scoped
      ? matchedSnippets.slice().sort(compareSnippetsByPosition)
      : matchedSnippets.filter((snippet) => snippetMatchesConversation(snippet, activeConversationId));
    const snippets = params.scope === 'current' ? currentSnippets : matchedSnippets;
    const counts = {
      current: currentSnippets.length,
      all: totalCount,
    };

    return {
      snippets,
      counts,
      totalCount,
      filteredCount: snippets.length,
      scope: params.scope,
      activeConversationId,
      resolution: result?.resolution ?? null,
      pendingOutboxCount: Number(result?.pendingOutboxCount || 0),
    };
  }

  async function resolveSnippet(body) {
    if (body.snippet && typeof body.snippet === 'object' && !Array.isArray(body.snippet)) {
      return body.snippet;
    }
    if (typeof body.id === 'string' && body.id.trim()) {
      if (!cliBridge || typeof cliBridge.getSnippet !== 'function') {
        throw makeHttpError(503, 'CLI bridge unavailable');
      }
      try {
        const snippet = await cliBridge.getSnippet(body.id.trim());
        if (!snippet || typeof snippet !== 'object') {
          throw makeHttpError(404, 'Snippet not found');
        }
        return snippet;
      } catch (cause) {
        if (cause && typeof cause.statusCode === 'number') throw cause;
        const notFound = isSnippetNotFoundError(cause);
        throw makeHttpError(
          notFound ? 404 : 502,
          cause?.message || (notFound ? 'Snippet not found' : 'Failed to load snippet')
        );
      }
    }
    return null;
  }

  const server = http.createServer(async (req, res) => {
    try {
      const method = (req.method || 'GET').toUpperCase();
      const url = new URL(req.url || '/', 'http://127.0.0.1');
      const pathname = url.pathname;

      if (method === 'GET' && pathname === '/') {
        const html = renderAuxPaneHtml({ version });
        res.writeHead(200, {
          'Content-Type': 'text/html; charset=utf-8',
          'Cache-Control': 'no-store',
          'X-Content-Type-Options': 'nosniff',
          'Content-Security-Policy': HTML_CSP,
          'Content-Length': Buffer.byteLength(html, 'utf8'),
        });
        res.end(html);
        return;
      }

      if (method === 'GET' && pathname === '/logo.svg') {
        res.writeHead(200, {
          'Content-Type': 'image/svg+xml; charset=utf-8',
          'Cache-Control': 'no-store',
          'X-Content-Type-Options': 'nosniff',
          'Content-Length': Buffer.byteLength(PANE_LOGO_SVG, 'utf8'),
        });
        res.end(PANE_LOGO_SVG);
        return;
      }

      if (method === 'GET' && pathname === '/preload.js') {
        let content = 'window.sidecar = window.sidecar || {};\n';
        if (preloadPath) {
          try {
            content = fs.readFileSync(preloadPath, 'utf8');
          } catch {
          }
        }
        res.writeHead(200, {
          'Content-Type': 'application/javascript; charset=utf-8',
          'Cache-Control': 'no-store',
          'X-Content-Type-Options': 'nosniff',
          'Content-Length': Buffer.byteLength(content, 'utf8'),
        });
        res.end(content);
        return;
      }

      if (pathname.startsWith('/api/')) {
        if (!isAuthorized(req, url, effectiveToken, allowUnauthenticated)) {
          sendJson(res, 401, { ok: false, error: 'Unauthorized' });
          return;
        }

        if (method !== 'GET' && method !== 'HEAD') {
          if (!isSameOriginWriteAllowed(req, actualPort)) {
            sendJson(res, 403, { ok: false, error: 'Forbidden cross-origin write request' });
            return;
          }
        }

        if (method === 'GET' && pathname === '/api/events') {
          pruneDeadSseClients();
          if (sseClients.size >= MAX_SSE_CLIENTS) {
            sendJson(res, 503, { ok: false, error: 'Too many SSE clients' });
            return;
          }
          res.writeHead(200, {
            'Content-Type': 'text/event-stream; charset=utf-8',
            'Cache-Control': 'no-cache',
            Connection: 'keep-alive',
            'X-Content-Type-Options': 'nosniff',
          });
          if (typeof res.flushHeaders === 'function') {
            res.flushHeaders();
          }
          const client = {
            id: `sse-${++nextSseClientId}`,
            res,
            capabilities: {
              toggleConversation: isTruthyParam(url.searchParams.get('toggleConversation')),
              addArtifactComment: isTruthyParam(url.searchParams.get('addArtifactComment')),
            },
          };
          sseClients.add(client);
          const removeClient = () => {
            if (sseClients.delete(client)) {
              handleSseClientDisconnect(client.id);
            }
          };
          req.on('close', removeClient);
          res.on('close', removeClient);
          res.on('error', removeClient);
          try {
            res.write(': connected\n\n');
          } catch {
            removeClient();
          }
          return;
        }

        if (method === 'GET' && pathname === '/api/health') {
          const cdp =
            host && typeof host.health === 'function'
              ? await host.health()
              : { connected: false, healthy: false, windowCount: 0 };
          sendJson(res, 200, {
            ok: true,
            version,
            cdp,
            activeConversationId: cdp.activeConversationId || '',
            activeConversationTitle: cdp.activeConversationTitle || '',
            cliAvailable: Boolean(cliBridge && (typeof cliBridge.isAvailable !== 'function' || cliBridge.isAvailable())),
            readOnly: isBridgeReadOnly(),
            manualCommand: effectiveManualCommand,
          });
          return;
        }

        if (method === 'GET' && pathname === '/api/settings') {
          sendJson(res, 200, {
            ok: true,
            settings: settingsApi.get(),
            readOnly: isBridgeReadOnly(),
          });
          return;
        }

        if (method === 'POST' && pathname === '/api/settings') {
          const body = assertObjectBody(await readJsonBody(req));
          const updated = settingsApi.update(body);
          await notifyMutation('settings.changed', updated);
          sendJson(res, 200, {
            ok: true,
            settings: updated,
          });
          return;
        }

        if (method === 'GET' && pathname === '/api/places') {
          if (!cliBridge || typeof cliBridge.listPlaces !== 'function') {
            sendJson(res, 503, { ok: false, error: 'CLI bridge unavailable' });
            return;
          }
          const includeArchived = isTruthyParam(url.searchParams.get('all'));
          try {
            const result = await cliBridge.listPlaces({ includeArchived });
            sendJson(res, 200, {
              ok: true,
              places: Array.isArray(result?.places) ? result.places : [],
              resolution: result?.resolution ?? null,
            });
          } catch (err) {
            sendJson(res, 502, { ok: false, error: err?.message || 'Failed to list places' });
          }
          return;
        }

        if (method === 'GET' && pathname === '/api/snippets') {
          if (!cliBridge) {
            sendJson(res, 503, { ok: false, error: 'CLI bridge unavailable' });
            return;
          }
          const params = parseSnippetQueryParams(url);
          const queried = await querySnippets(params);
          sendJson(res, 200, {
            ok: true,
            ...queried,
            readOnly: isBridgeReadOnly(),
          });
          return;
        }

        if (method === 'GET' && pathname === '/api/export') {
          if (!cliBridge) {
            sendJson(res, 503, { ok: false, error: 'CLI bridge unavailable' });
            return;
          }
          const format = (url.searchParams.get('format') || 'md').trim().toLowerCase();
          if (format !== 'md' && format !== 'json') {
            sendJson(res, 400, { ok: false, error: "Invalid export format. Expected 'md' or 'json'." });
            return;
          }
          const lang = (url.searchParams.get('lang') || 'zh-CN').trim() || 'zh-CN';
          const params = parseSnippetQueryParams(url);
          const queried = await querySnippets(params, { defaultLimit: 500, includeGlobalCount: false });
          res.setHeader('X-Coding-Rewind-Truncated', String(queried.snippets.length >= (params.limit ?? 500)));
          if (format === 'json') {
            const body = JSON.stringify(exportSnippetsJson(queried.snippets), null, 2);
            res.writeHead(200, {
              'Content-Type': 'application/json; charset=utf-8',
              'Content-Disposition': 'attachment; filename="coding-rewind-export.json"',
              'Cache-Control': 'no-store',
              'X-Content-Type-Options': 'nosniff',
              'Content-Length': Buffer.byteLength(body, 'utf8'),
            });
            res.end(body);
          } else {
            const body = exportSnippetsMarkdown(queried.snippets, { language: lang });
            res.writeHead(200, {
              'Content-Type': 'text/markdown; charset=utf-8',
              'Content-Disposition': 'attachment; filename="coding-rewind-export.md"',
              'Cache-Control': 'no-store',
              'X-Content-Type-Options': 'nosniff',
              'Content-Length': Buffer.byteLength(body, 'utf8'),
            });
            res.end(body);
          }
          return;
        }

        if (method === 'POST' && pathname === '/api/import') {
          if (
            !cliBridge ||
            typeof cliBridge.createSnippet !== 'function' ||
            typeof cliBridge.listSnippets !== 'function'
          ) {
            sendJson(res, 503, { ok: false, error: 'CLI bridge unavailable' });
            return;
          }
          if (isBridgeReadOnly()) {
            sendJson(res, 403, {
              ok: false,
              error: 'Write access is disabled in read-only mode',
              readOnly: true,
            });
            return;
          }
          const body = await readJsonBody(req, MAX_IMPORT_BODY_BYTES);
          parseImportPayload(body);

          let existingResult;
          try {
            existingResult = await cliBridge.listSnippets({
              window: 'all',
              status: 'all',
              limit: 500,
            });
          } catch (err) {
            sendJson(res, 502, { ok: false, error: err?.message || 'Failed to load existing snippets' });
            return;
          }

          try {
            const existingSnippets = Array.isArray(existingResult?.snippets) ? existingResult.snippets : [];
            const report = await importSnippets(body, {
              existingSnippets,
              createSnippet: (input) => cliBridge.createSnippet(input),
            });
            await notifyMutation('snippets.changed', { imported: report.imported });
            sendJson(res, 200, { ok: true, ...report, existingTruncated: existingSnippets.length >= 500 });
          } catch (err) {
            sendMappedWriteError(res, err, 'Failed to import snippets');
          }
          return;
        }

        const noteMatch = /^\/api\/snippets\/([^/]+)\/notes$/.exec(pathname);
        if (method === 'POST' && noteMatch) {
          if (!cliBridge || typeof cliBridge.appendNote !== 'function') {
            sendJson(res, 503, { ok: false, error: 'CLI bridge unavailable' });
            return;
          }
          const id = assertValidSnippetIdParam(noteMatch[1]);
          const body = assertObjectBody(await readJsonBody(req));
          if (isBridgeReadOnly()) {
            sendJson(res, 403, {
              ok: false,
              error: 'Write access is disabled in read-only mode',
              readOnly: true,
            });
            return;
          }
          const text = typeof body.text === 'string' ? body.text : '';
          if (!text.trim() || text.includes('\0') || Buffer.byteLength(text, 'utf8') > MAX_TEXT_BYTES) {
            sendJson(res, 400, { ok: false, error: 'Invalid note text' });
            return;
          }
          let author;
          if (body.author !== undefined && body.author !== null) {
            if (typeof body.author !== 'string' || body.author.includes('\0')) {
              sendJson(res, 400, { ok: false, error: 'Invalid note author' });
              return;
            }
            const trimmedAuthor = body.author.trim();
            if (trimmedAuthor) author = trimmedAuthor;
          }
          try {
            const snippet = await cliBridge.appendNote(id, { text, author });
            await notifyMutation('snippets.changed', { id });
            sendJson(res, 200, { ok: true, snippet });
          } catch (err) {
            sendMappedWriteError(res, err, 'Failed to append note');
          }
          return;
        }

        const snippetMatch = /^\/api\/snippets\/([^/]+)$/.exec(pathname);
        if (method === 'GET' && snippetMatch) {
          if (!cliBridge || typeof cliBridge.getSnippet !== 'function') {
            sendJson(res, 503, { ok: false, error: 'CLI bridge unavailable' });
            return;
          }
          const id = safeDecodeParam(snippetMatch[1]);
          try {
            const snippet = await cliBridge.getSnippet(id);
            if (!snippet || typeof snippet !== 'object') {
              sendJson(res, 404, { ok: false, error: 'Snippet not found' });
              return;
            }
            sendJson(res, 200, { ok: true, snippet });
          } catch (err) {
            if (err && typeof err.statusCode === 'number') {
              sendJson(res, err.statusCode, { ok: false, error: err.message });
            } else if (isSnippetNotFoundError(err)) {
              sendJson(res, 404, { ok: false, error: err?.message || 'Snippet not found' });
            } else {
              sendJson(res, 502, { ok: false, error: err?.message || 'Failed to load snippet' });
            }
          }
          return;
        }

        if (method === 'PATCH' && snippetMatch) {
          if (!cliBridge || typeof cliBridge.updateSnippet !== 'function') {
            sendJson(res, 503, { ok: false, error: 'CLI bridge unavailable' });
            return;
          }
          const id = assertValidSnippetIdParam(snippetMatch[1]);
          const body = assertObjectBody(await readJsonBody(req));
          if (isBridgeReadOnly()) {
            sendJson(res, 403, {
              ok: false,
              error: 'Write access is disabled in read-only mode',
              readOnly: true,
            });
            return;
          }
          buildUpdateArgs(id, body);
          try {
            const snippet = await cliBridge.updateSnippet(id, body);
            await notifyMutation('snippets.changed', { id });
            sendJson(res, 200, { ok: true, snippet });
          } catch (err) {
            sendMappedWriteError(res, err, 'Failed to update snippet');
          }
          return;
        }

        if (method === 'DELETE' && snippetMatch) {
          if (!cliBridge || typeof cliBridge.deleteSnippet !== 'function') {
            sendJson(res, 503, { ok: false, error: 'CLI bridge unavailable' });
            return;
          }
          const id = assertValidSnippetIdParam(snippetMatch[1]);
          if (isBridgeReadOnly()) {
            sendJson(res, 403, {
              ok: false,
              error: 'Write access is disabled in read-only mode',
              readOnly: true,
            });
            return;
          }
          try {
            const result = await cliBridge.deleteSnippet(id);
            await notifyMutation('snippets.changed', { id });
            sendJson(res, 200, { ok: true, id, result });
          } catch (err) {
            sendMappedWriteError(res, err, 'Failed to delete snippet');
          }
          return;
        }

        if (method === 'POST' && pathname === '/api/jump') {
          const body = assertObjectBody(await readJsonBody(req));
          const explicit = {};
          const rawSessionId =
            typeof body.sessionId === 'string' && body.sessionId.trim()
              ? body.sessionId.trim()
              : (typeof body.conversationId === 'string' && body.conversationId.trim()
                  ? body.conversationId.trim()
                  : '');
          if (rawSessionId) explicit.sessionId = rawSessionId;
          if (typeof body.fingerprint === 'string' && body.fingerprint.trim()) {
            explicit.fingerprint = body.fingerprint.trim();
          }
          const stepIndex = parseOptionalNonNegInt(body.stepIndex, 'stepIndex');
          if (stepIndex !== undefined) explicit.stepIndex = stepIndex;
          const turnIndex = parseOptionalNonNegInt(body.turnIndex, 'turnIndex');
          if (turnIndex !== undefined) explicit.turnIndex = turnIndex;
          const role = parseOptionalRole(body.role);
          if (role !== undefined) explicit.role = role;
          if (typeof body.text === 'string' && body.text) {
            explicit.text = body.text;
          }

          let target = explicit;
          const hasSnippetRef =
            (typeof body.id === 'string' && body.id.trim().length > 0) ||
            (body.snippet && typeof body.snippet === 'object' && !Array.isArray(body.snippet));
          if (hasSnippetRef) {
            const snippet = await resolveSnippet(body);
            if (!snippet) {
              sendJson(res, 404, { ok: false, error: 'Snippet not found' });
              return;
            }
            target = { ...buildSnippetJumpTarget(snippet), ...explicit };
          }

          if (
            !target.sessionId &&
            !target.fingerprint &&
            target.stepIndex === undefined &&
            target.turnIndex === undefined &&
            !target.text
          ) {
            sendJson(res, 400, { ok: false, error: 'Missing jump target or snippet id' });
            return;
          }

          if (!host || typeof host.jumpToSnippet !== 'function') {
            sendJson(res, 200, {
              ok: false,
              jumped: false,
              unavailable: true,
              state: 'unavailable',
              error: 'No connected Antigravity window',
            });
            return;
          }

          const result = await host.jumpToSnippet(target);
          const ok = result?.ok === true;
          sendJson(res, 200, {
            ...result,
            ok,
            state: result?.unavailable ? 'unavailable' : (ok ? 'succeeded' : 'failed'),
          });
          return;
        }

        if (method === 'POST' && (pathname === '/api/insert-quote' || pathname === '/api/quote')) {
          const body = assertObjectBody(await readJsonBody(req));
          let text = typeof body.text === 'string' ? body.text : '';
          if (!text.trim()) {
            const snippet = await resolveSnippet(body);
            if (snippet) {
              text = buildQuoteForSnippet(snippet);
            }
          }
          if (!text.trim() || text.includes('\0') || Buffer.byteLength(text, 'utf8') > MAX_TEXT_BYTES) {
            sendJson(res, 400, { ok: false, error: 'Invalid quote text' });
            return;
          }

          if (!host || typeof host.insertQuote !== 'function') {
            sendJson(res, 200, {
              ok: false,
              inserted: false,
              unavailable: true,
              state: 'unavailable',
              error: 'No connected Antigravity window',
              text,
            });
            return;
          }

          const result = await host.insertQuote(text);
          const ok = result?.ok === true;
          sendJson(res, 200, {
            ...result,
            ok,
            state: result?.unavailable ? 'unavailable' : (ok ? 'succeeded' : 'failed'),
            text,
          });
          return;
        }

        if (method === 'POST' && pathname === '/api/new-conversation') {
          const body = assertObjectBody(await readJsonBody(req));
          if (!cliBridge || typeof cliBridge.launchNewConversation !== 'function') {
            sendJson(res, 503, { ok: false, error: 'CLI bridge unavailable' });
            return;
          }
          let prompt = typeof body.prompt === 'string' ? body.prompt : '';
          if (!prompt.trim()) {
            const snippet = await resolveSnippet(body);
            if (snippet) {
              prompt = buildPromptForSnippet(snippet, { language: body.language || 'zh-CN' });
            }
          }
          if (!prompt.trim() || prompt.includes('\0') || Buffer.byteLength(prompt, 'utf8') > MAX_TEXT_BYTES) {
            sendJson(res, 400, { ok: false, error: 'Invalid prompt' });
            return;
          }
          const launched = await cliBridge.launchNewConversation(prompt);
          sendJson(res, 200, launched);
          return;
        }

        if (method === 'POST' && pathname === '/api/action-result') {
          const body = assertObjectBody(await readJsonBody(req));
          const requestId = typeof body.requestId === 'string' ? body.requestId.trim() : '';
          if (!requestId || !isSafeRequestId(requestId)) {
            sendJson(res, 400, { ok: false, error: 'Invalid requestId' });
            return;
          }
          const entry = pendingPaneActions.get(requestId);
          if (!entry) {
            sendJson(res, 200, { ok: true, matched: false });
            return;
          }
          const dispatchId =
            typeof body.dispatchId === 'string' && body.dispatchId.trim()
              ? body.dispatchId.trim()
              : '';
          const ok = body.ok === true;
          const strategy =
            typeof body.strategy === 'string' && body.strategy.trim()
              ? body.strategy.trim()
              : undefined;
          const error =
            typeof body.error === 'string' && body.error.trim()
              ? body.error.trim()
              : (ok ? undefined : 'Sidecar UI action failed');
          const matched = entry.handleResult({
            dispatchId,
            ok,
            strategy,
            error,
            unavailable: body.unavailable === true,
          });
          sendJson(res, 200, { ok: true, matched });
          return;
        }

        const handoffMatch = /^\/api\/handoff\/([^/]+)$/.exec(pathname);
        if (method === 'GET' && handoffMatch) {
          const requestId = safeDecodeParam(handoffMatch[1]).trim();
          if (!HANDOFF_UUID_RE.test(requestId)) {
            sendJson(res, 400, { ok: false, error: 'Invalid handoff requestId UUID' });
            return;
          }
          if (!effectiveDataDir) {
            sendJson(res, 503, { ok: false, error: 'Handoff data directory unavailable' });
            return;
          }
          const result = readHandoffReceiptFile(effectiveDataDir, requestId);
          sendJson(res, 200, result);
          return;
        }

        sendJson(res, 404, { ok: false, error: 'Not Found' });
        return;
      }

      sendJson(res, 404, { ok: false, error: 'Not Found' });
    } catch (err) {
      const status = err && typeof err.statusCode === 'number' ? err.statusCode : 500;
      sendJson(res, status, { ok: false, error: err?.message || 'Internal Server Error' });
    }
  });

  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(effectivePort, '127.0.0.1', () => {
      server.removeListener('error', reject);
      resolve();
    });
  });

  const addr = server.address();
  actualPort = typeof addr === 'object' && addr ? addr.port : effectivePort;
  const baseUrl = `http://127.0.0.1:${actualPort}`;

  const close = async () => {
    cancelPendingActions('Web UI server closed');
    for (const client of Array.from(sseClients)) {
      sseClients.delete(client);
      if (!client || !client.res) continue;
      try {
        client.res.end();
      } catch {
      }
      try {
        client.res.destroy();
      } catch {
      }
    }
    await Promise.all([
      new Promise((resolve, reject) => server.close((err) => (err ? reject(err) : resolve()))),
      cliBridge?.close?.(),
    ]);
  };

  close.port = actualPort;
  close.url = baseUrl;
  close.server = server;
  close.broadcast = broadcast;
  close.dispatchPaneAction = dispatchPaneAction;
  close.cancelPendingActions = cancelPendingActions;
  close.close = close;

  return close;
}
