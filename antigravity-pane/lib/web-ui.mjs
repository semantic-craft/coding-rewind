// SPDX-License-Identifier: MIT

import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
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

const MAX_BODY_BYTES = 256 * 1024;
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
  if (typeof secFetchSite === 'string' && secFetchSite.trim().toLowerCase() === 'cross-site') {
    return false;
  }
  const origin = req.headers.origin;
  if (typeof origin === 'string' && origin.trim()) {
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
  const fromUrl = parseAntigravitySessionId(snippet.sourceURL);
  if (fromUrl && fromUrl === conversationId) return true;
  const fromContext =
    typeof snippet.conversationContext?.sessionID === 'string'
      ? snippet.conversationContext.sessionID.trim()
      : '';
  return Boolean(fromContext && fromContext === conversationId);
}

export function renderAuxPaneHtml({ version = '0.8.0', language = 'zh-CN' } = {}) {
  const safeVersion = escapeHtmlAttr(version);
  const initialLang = String(language || 'zh-CN').toLowerCase().startsWith('en') ? 'en' : 'zh-CN';

  return `<!doctype html>
<html lang="${initialLang}" data-version="${safeVersion}">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>Coding Rewind</title>
  <script src="/preload.js"></script>
  <style>
    :root {
      color-scheme: dark light;
      --bg: var(--background, #0f1117);
      --surface: var(--card, #171a23);
      --surface-elevated: #1e2230;
      --border-line: var(--border, rgba(148, 163, 184, 0.2));
      --border-strong: rgba(148, 163, 184, 0.34);
      --fg: var(--foreground, #f3f4f6);
      --muted: var(--muted-foreground, #94a3b8);
      --accent: var(--primary, #3b82f6);
      --accent-soft: rgba(59, 130, 246, 0.16);
      --success: #10b981;
      --warn: #f59e0b;
      --danger: #ef4444;
      --danger-soft: rgba(239, 68, 68, 0.14);
      --shadow: 0 6px 20px rgba(0, 0, 0, 0.2);
    }
    @media (prefers-color-scheme: light) {
      :root {
        --bg: var(--background, #f6f7fb);
        --surface: var(--card, #ffffff);
        --surface-elevated: #f1f5f9;
        --border-line: var(--border, rgba(15, 23, 42, 0.12));
        --border-strong: rgba(15, 23, 42, 0.22);
        --fg: var(--foreground, #0f172a);
        --muted: var(--muted-foreground, #64748b);
        --accent: var(--primary, #2563eb);
        --accent-soft: rgba(37, 99, 235, 0.11);
        --danger: #dc2626;
        --danger-soft: rgba(220, 38, 38, 0.1);
        --shadow: 0 4px 14px rgba(15, 23, 42, 0.08);
      }
    }
    * { box-sizing: border-box; }
    html, body {
      margin: 0; padding: 0; height: 100%;
      background: var(--bg); color: var(--fg);
      font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", Roboto, sans-serif;
      font-size: 13px; line-height: 1.45;
      -webkit-font-smoothing: antialiased;
    }
    .app { display: flex; flex-direction: column; height: 100vh; }
    .header {
      padding: 10px 14px 9px;
      border-bottom: 1px solid var(--border-line);
      background: var(--surface);
      display: flex; align-items: center; justify-content: space-between; gap: 8px;
    }
    .brand { display: flex; align-items: center; gap: 7px; font-size: 14px; font-weight: 700; min-width: 0; }
    .brand-icon {
      width: 22px; height: 22px; border-radius: 6px;
      background: linear-gradient(135deg, #2563eb, #06b6d4);
      color: #fff; display: inline-flex; align-items: center; justify-content: center;
      font-size: 11px; font-weight: 800; flex-shrink: 0;
    }
    .version-tag {
      font-size: 10.5px; font-weight: 600; color: var(--muted);
      padding: 1px 6px; border-radius: 999px; border: 1px solid var(--border-line);
    }
    .header-right { display: flex; align-items: center; gap: 6px; min-width: 0; }
    .readonly-badge {
      padding: 2px 7px; border-radius: 999px; font-size: 10.5px; font-weight: 700;
      color: var(--warn); border: 1px solid rgba(245, 158, 11, 0.45);
      background: rgba(245, 158, 11, 0.12); white-space: nowrap;
    }
    .readonly-badge.hidden { display: none; }
    .status-badge {
      display: inline-flex; align-items: center; gap: 5px;
      padding: 3px 9px; border-radius: 999px; font-size: 11px; font-weight: 600;
      border: 1px solid var(--border-line); background: var(--surface-elevated);
      color: var(--muted); cursor: pointer; max-width: 155px;
      overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
    }
    .status-badge.connected { border-color: rgba(16, 185, 129, 0.35); color: var(--success); cursor: default; }
    .dot { width: 6px; height: 6px; border-radius: 999px; flex-shrink: 0; background: currentColor; }
    .setup-card {
      margin: 10px 14px 0; padding: 8px 11px; border-radius: 10px;
      border: 1px solid rgba(245, 158, 11, 0.35); background: rgba(245, 158, 11, 0.08);
      display: flex; flex-direction: column; font-size: 12px; color: var(--muted);
    }
    .setup-card.hidden { display: none; }
    .setup-toggle {
      width: 100%; padding: 0; border: none; background: transparent;
      color: var(--fg); font-size: 12px; font-weight: 600; text-align: left;
      cursor: pointer; display: flex; align-items: center; gap: 4px;
    }
    .setup-toggle:hover { color: var(--accent); }
    .setup-body {
      display: none; flex-direction: column; gap: 7px; margin-top: 7px;
    }
    .setup-card.open .setup-body { display: flex; }
    .settings-card {
      margin: 10px 14px 0; padding: 10px 12px; border-radius: 10px;
      border: 1px solid var(--border-strong); background: var(--surface);
      display: flex; flex-direction: column; gap: 8px; font-size: 12px;
    }
    .settings-card.hidden { display: none; }
    .settings-heading { font-size: 12px; font-weight: 700; color: var(--fg); }
    .settings-check {
      display: flex; align-items: center; gap: 7px; cursor: pointer;
      color: var(--fg); font-weight: 500;
    }
    .settings-subchecks {
      display: flex; align-items: center; gap: 14px; padding-left: 20px; flex-wrap: wrap;
    }
    .settings-help { font-size: 11px; color: var(--muted); line-height: 1.4; }
    .settings-color-row {
      display: flex; align-items: center; gap: 8px; flex-wrap: wrap;
    }
    .color-filter-row {
      display: flex; align-items: center; gap: 6px; flex-wrap: wrap;
    }
    .color-filter-label { font-size: 11px; font-weight: 600; color: var(--muted); }
    .color-dots { display: inline-flex; align-items: center; gap: 6px; }
    .color-dot-btn {
      width: 17px; height: 17px; padding: 0; border-radius: 999px;
      border: 2px solid transparent; cursor: pointer; flex-shrink: 0;
      display: inline-flex; align-items: center; justify-content: center;
      font-size: 10.5px; font-weight: 700; line-height: 1;
    }
    .color-dot-btn.active {
      box-shadow: 0 0 0 2px var(--surface), 0 0 0 3.5px var(--fg);
    }
    .color-dot-clear {
      background: var(--surface-elevated); color: var(--muted);
      border: 1px dashed var(--border-strong); width: auto; padding: 0 7px; height: 18px;
      font-size: 10.5px;
    }
    .card-colored { border-left-width: 4px; border-left-style: solid; }
    .pill-color {
      display: inline-flex; align-items: center; gap: 4px;
    }
    .color-dot-sm {
      width: 7px; height: 7px; border-radius: 999px; display: inline-block; flex-shrink: 0;
    }
    .cmd-box {
      display: flex; align-items: center; gap: 6px; padding: 6px 8px;
      border-radius: 7px; background: var(--bg); border: 1px solid var(--border-line);
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 11px; color: var(--fg);
    }
    .cmd-text { flex: 1; word-break: break-all; }
    .controls { padding: 10px 14px 8px; display: flex; flex-direction: column; gap: 7px; }
    .tabs-row { display: flex; align-items: center; gap: 6px; }
    .tabs {
      flex: 1; display: flex; gap: 4px; background: var(--surface);
      padding: 3px; border-radius: 9px; border: 1px solid var(--border-line);
    }
    .tab {
      flex: 1; padding: 5px 8px; border-radius: 6px; border: none;
      background: transparent; color: var(--muted); font-size: 12px; font-weight: 600;
      cursor: pointer; white-space: nowrap;
    }
    .tab.active { background: var(--accent-soft); color: var(--accent); }
    .search-row { display: flex; gap: 6px; }
    .search-input {
      flex: 1; padding: 6px 10px; border-radius: 8px;
      border: 1px solid var(--border-line); background: var(--surface);
      color: var(--fg); font-size: 12.5px; outline: none; min-width: 0;
    }
    .search-input:focus { border-color: var(--accent); }
    .filters-row { display: grid; grid-template-columns: 1.2fr 1fr 0.9fr; gap: 6px; }
    .filter-select {
      width: 100%; padding: 5px 7px; border-radius: 7px;
      border: 1px solid var(--border-line); background: var(--surface);
      color: var(--fg); font-size: 11.5px; outline: none; min-width: 0;
    }
    .filter-select:focus { border-color: var(--accent); }
    .list {
      flex: 1; overflow-y: auto; padding: 4px 14px 14px;
      display: flex; flex-direction: column; gap: 9px;
    }
    .card {
      border-radius: 11px; background: var(--surface); border: 1px solid var(--border-line);
      box-shadow: var(--shadow); padding: 10px 12px; display: flex; flex-direction: column; gap: 6px;
    }
    .card:hover { border-color: var(--border-strong); }
    .card-meta { display: flex; align-items: center; gap: 6px; font-size: 11px; color: var(--muted); flex-wrap: wrap; }
    .pill {
      padding: 1px 6px; border-radius: 5px; font-size: 10.5px; font-weight: 600;
      background: var(--surface-elevated); border: 1px solid var(--border-line);
    }
    .pill-ready { color: var(--success); border-color: rgba(16, 185, 129, 0.35); }
    .pill-pending { color: var(--warn); border-color: rgba(245, 158, 11, 0.35); }
    .pill-synth { color: var(--muted); border-color: var(--border-strong); }
    .pill-role-user { color: var(--accent); border-color: rgba(59, 130, 246, 0.35); background: var(--accent-soft); }
    .pill-role-assistant { color: #a855f7; border-color: rgba(168, 85, 247, 0.35); background: rgba(168, 85, 247, 0.12); }
    .time-pill { margin-left: auto; font-variant-numeric: tabular-nums; }
    .card-title { font-size: 13px; font-weight: 600; word-break: break-word; }
    .card-ctx { font-size: 11.5px; color: var(--muted); word-break: break-word; }
    .card-verbatim {
      font-size: 12px; color: var(--fg); white-space: pre-wrap; word-break: break-word;
      background: var(--bg); border: 1px solid var(--border-line); border-radius: 7px;
      padding: 7px 9px; max-height: 110px; overflow: hidden;
    }
    .card-verbatim.expanded { max-height: none; }
    .card-actions { display: flex; flex-wrap: wrap; gap: 5px; margin-top: 2px; }
    .card-places { display: flex; flex-wrap: wrap; align-items: center; gap: 5px; margin-top: 2px; }
    .place-chip {
      display: inline-flex; align-items: center; gap: 4px;
      padding: 2px 7px; border-radius: 999px; font-size: 11px; font-weight: 600;
      background: var(--accent-soft); color: var(--accent);
      border: 1px solid rgba(59, 130, 246, 0.28);
    }
    .chip-remove {
      border: none; background: transparent; color: inherit; cursor: pointer;
      padding: 0 2px; font-size: 12px; line-height: 1; font-weight: 700; opacity: 0.8;
    }
    .chip-remove:hover { opacity: 1; }
    .place-add-select {
      padding: 2px 6px; border-radius: 999px; font-size: 11px;
      border: 1px dashed var(--border-strong); background: var(--surface-elevated);
      color: var(--muted); cursor: pointer; max-width: 150px;
    }
    .card-panel {
      margin-top: 4px; padding: 8px 10px; border-radius: 8px;
      border: 1px solid var(--border-line); background: var(--bg);
      display: flex; flex-direction: column; gap: 7px; font-size: 12px;
    }
    .card-confirm-bar {
      margin-top: 4px; padding: 7px 9px; border-radius: 8px;
      border: 1px solid rgba(239, 68, 68, 0.35); background: var(--danger-soft);
      display: flex; align-items: center; justify-content: space-between; gap: 8px; flex-wrap: wrap;
      font-size: 12px;
    }
    .confirm-actions { display: flex; gap: 6px; }
    .panel-section-title { font-size: 11px; font-weight: 700; color: var(--muted); text-transform: uppercase; letter-spacing: 0.02em; }
    .ctx-block { display: flex; flex-direction: column; gap: 4px; }
    .ctx-item { font-size: 11.5px; color: var(--fg); white-space: pre-wrap; word-break: break-word; }
    .ctx-item-label { font-weight: 600; color: var(--muted); margin-right: 4px; }
    .turn-list { display: flex; flex-direction: column; gap: 4px; padding-left: 6px; border-left: 2px solid var(--border-line); }
    .note-list { display: flex; flex-direction: column; gap: 5px; }
    .note-item {
      padding: 6px 8px; border-radius: 6px; background: var(--surface);
      border: 1px solid var(--border-line); display: flex; flex-direction: column; gap: 2px;
    }
    .note-meta { font-size: 10.5px; color: var(--muted); display: flex; justify-content: space-between; gap: 6px; }
    .note-body { font-size: 12px; white-space: pre-wrap; word-break: break-word; }
    .field-group { display: flex; flex-direction: column; gap: 3px; }
    .field-label { font-size: 11px; font-weight: 600; color: var(--muted); }
    .field-input, .field-textarea {
      width: 100%; padding: 6px 8px; border-radius: 6px;
      border: 1px solid var(--border-line); background: var(--surface);
      color: var(--fg); font-size: 12px; font-family: inherit; outline: none;
    }
    .field-input:focus, .field-textarea:focus { border-color: var(--accent); }
    .field-textarea { resize: vertical; min-height: 52px; }
    .form-actions { display: flex; gap: 6px; justify-content: flex-end; }
    .btn {
      padding: 4px 8px; border-radius: 7px; font-size: 11.5px; font-weight: 600;
      border: 1px solid var(--border-line); background: var(--surface-elevated);
      color: var(--fg); cursor: pointer;
    }
    .btn:hover:not(:disabled) { border-color: var(--accent); color: var(--accent); }
    .btn:disabled { opacity: 0.45; cursor: not-allowed; }
    .btn-primary { background: var(--accent); border-color: var(--accent); color: #fff; }
    .btn-primary:hover:not(:disabled) { filter: brightness(1.08); color: #fff; }
    .btn-danger { background: var(--danger); border-color: var(--danger); color: #fff; }
    .btn-danger:hover:not(:disabled) { filter: brightness(1.08); color: #fff; }
    .footer {
      padding: 8px 14px; border-top: 1px solid var(--border-line);
      background: var(--surface); display: flex; align-items: center; gap: 6px; flex-wrap: wrap;
    }
    .empty {
      text-align: center; padding: 40px 18px; color: var(--muted);
      display: flex; flex-direction: column; align-items: center; gap: 6px;
    }
    .empty-title { font-size: 13.5px; font-weight: 600; color: var(--fg); }
    .toast {
      position: fixed; left: 50%; bottom: 52px; transform: translate(-50%, 8px);
      padding: 7px 13px; border-radius: 999px; font-size: 12px; font-weight: 600;
      background: var(--surface-elevated); color: var(--fg);
      border: 1px solid var(--border-strong); box-shadow: var(--shadow);
      opacity: 0; pointer-events: none; transition: all 0.16s ease; z-index: 99;
    }
    .toast.show { opacity: 1; transform: translate(-50%, 0); }
  </style>
</head>
<body>
  <div class="app">
    <header class="header">
      <div class="brand">
        <span class="brand-icon" aria-hidden="true">CR</span>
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
    (function () {
      'use strict';

      var LANG_STORAGE_KEY = 'coding-rewind-pane-lang';
      var STANDARD_SOURCES = ['antigravity', 'web', 'agent', 'claude', 'chatgpt', 'cursor', 'dsh'];
      var COLOR_ORDER = ['amber', 'blue', 'green', 'purple', 'rose'];
      var COLOR_HEX = {
        amber: '#f59e0b',
        blue: '#3b82f6',
        green: '#10b981',
        purple: '#8b5cf6',
        rose: '#f43f5e'
      };

      var I18N = {
        'zh-CN': {
          connected: '已连接主窗口',
          browseOnly: '仅浏览',
          readOnly: '只读',
          settings: '设置',
          settingsHeading: '画布收藏按钮与默认色标',
          settingCanvasEnabled: '画布消息旁显示一键收藏按钮',
          settingCanvasHelp: '默认关闭；需开启 Antigravity 调试端口，收藏与改色直接同步至 Memos。',
          settingShowUser: '用户提问',
          settingShowAssistant: 'AI 回答',
          settingDefaultColor: '默认色标',
          settingsSaved: '设置已保存',
          colorFilterLabel: '色标',
          fieldColor: '色标',
          colorNone: '无',
          colorAmber: '琥珀',
          colorBlue: '蓝色',
          colorGreen: '绿色',
          colorPurple: '紫色',
          colorRose: '玫瑰',
          setupToggleClosed: '▸ 如何开启精准跳转与插入输入框？',
          setupToggleOpen: '▾ 如何开启精准跳转与插入输入框？',
          setupDesc: '未检测到 Antigravity 调试端口时可正常浏览、复制或发起新对话。该调试端口可与 agy-powertools 自动共享，无需额外配置。如需“跳到原消息”与直接写入输入框，请以此命令启动：',
          copyCmd: '复制命令',
          copied: '已复制到剪贴板',
          copyFailed: '复制失败',
          tabCurrent: '本会话',
          tabAll: '全部',
          win72h: '近 72h',
          winAll: '全部时间',
          searchPlaceholder: '搜索标题、关键词、上下文或原文…',
          refresh: '刷新',
          filterAllPlaces: '全部位置',
          filterUnplaced: '未落位',
          filterAllSources: '全部来源',
          filterStatusActive: '活跃',
          filterStatusPending: '待整理',
          filterStatusReady: '已就绪',
          filterStatusSynth: '已归档',
          filterStatusAll: '全部',
          addPlacePlaceholder: '+ 位置',
          jump: '跳到原消息',
          quote: '引用到输入框',
          newChat: '新开对话',
          copyVerbatim: '复制原文',
          details: '详情/笔记',
          edit: '编辑',
          archive: '归档',
          unarchive: '取消归档',
          deleteAction: '删除',
          confirmDeletePrompt: '确认永久删除此片段？',
          confirmDelete: '确认删除',
          cancel: '取消',
          save: '保存',
          expand: '展开全文',
          collapse: '收起',
          contextHeading: '完整上下文',
          sessionOpeningLabel: '会话开场：',
          pageLeadLabel: '页面导语：',
          promptLabel: '触发提问：',
          recentTurnsLabel: '最近轮次：',
          noContext: '暂无捕获上下文',
          notesHeading: '笔记',
          noNotes: '暂无笔记',
          notePlaceholder: '追加一条笔记…',
          noteReadOnlyPlaceholder: '当前为只读模式，无法添加笔记',
          addNote: '添加笔记',
          loadingDetails: '正在加载详情…',
          fieldTitle: '标题',
          fieldSession: '会话主题',
          fieldContext: '上下文摘要',
          fieldKeywords: '关键词（逗号分隔）',
          fieldCustomTags: '普通标签（空格或逗号分隔，不影响位置标签）',
          savedOk: '已保存修改',
          noteAddedOk: '已添加笔记',
          placeUpdatedOk: '已更新位置',
          archivedOk: '已归档',
          unarchivedOk: '已取消归档',
          deletedOk: '已删除片段',
          exportMd: '导出 MD',
          exportJson: '导出 JSON',
          importJson: '导入 JSON',
          exportedMdOk: '已导出 Markdown',
          exportedJsonOk: '已导出 JSON',
          importInvalidJson: '所选文件不是有效的 JSON',
          importSummary: '导入完成：新增 {imported} 条，跳过 {skipped} 条重复',
          emptyTitle: '暂无片段',
          emptyDesc: '在浏览器或桌面端划词暂存片段后将在此处显示。',
          noMatchTitle: '未找到匹配片段',
          noMatchDesc: '尝试切换时间窗、筛选条件或调整搜索关键词。',
          statusReady: '已就绪',
          statusPending: '待整理',
          statusSynth: '已归档',
          roleUser: '我',
          roleAssistant: 'AI',
          jumpedOk: '已定位到原消息',
          jumpedPending: '正在切换到目标会话…',
          jumpFailed: '未连接主窗口或消息暂未定位',
          quotedOk: '已插入引用到输入框',
          quotedCopied: '已复制引用，请按 Cmd+V 粘贴',
          newChatOk: '已提交新对话请求',
          newChatFailed: '新开对话失败',
          langSwitch: 'En'
        },
        en: {
          connected: 'CDP Connected',
          browseOnly: 'Browse Only',
          readOnly: 'Read-only',
          settings: 'Settings',
          settingsHeading: 'Canvas Stash Buttons & Color Defaults',
          settingCanvasEnabled: 'Show one-click stash buttons on chat messages',
          settingCanvasHelp: 'Off by default; requires Antigravity debug port and syncs directly with Memos.',
          settingShowUser: 'User messages',
          settingShowAssistant: 'AI responses',
          settingDefaultColor: 'Default color',
          settingsSaved: 'Settings saved',
          colorFilterLabel: 'Color',
          fieldColor: 'Color Tag',
          colorNone: 'None',
          colorAmber: 'Amber',
          colorBlue: 'Blue',
          colorGreen: 'Green',
          colorPurple: 'Purple',
          colorRose: 'Rose',
          setupToggleClosed: '▸ Enable jump & quote via debug port?',
          setupToggleOpen: '▾ Enable jump & quote via debug port?',
          setupDesc: 'Browse, copy, and start new chats anytime. This debug port is automatically shared with agy-powertools. To enable Jump to Message and direct input insertion, launch Antigravity with:',
          copyCmd: 'Copy',
          copied: 'Copied to clipboard',
          copyFailed: 'Copy failed',
          tabCurrent: 'This Chat',
          tabAll: 'All',
          win72h: 'Last 72h',
          winAll: 'All Time',
          searchPlaceholder: 'Search title, keywords, context, or text…',
          refresh: 'Refresh',
          filterAllPlaces: 'All Places',
          filterUnplaced: 'Unplaced',
          filterAllSources: 'All Sources',
          filterStatusActive: 'Active',
          filterStatusPending: 'Pending',
          filterStatusReady: 'Ready',
          filterStatusSynth: 'Archived',
          filterStatusAll: 'All',
          addPlacePlaceholder: '+ Place',
          jump: 'Jump',
          quote: 'Insert Quote',
          newChat: 'New Chat',
          copyVerbatim: 'Copy Verbatim',
          details: 'Details',
          edit: 'Edit',
          archive: 'Archive',
          unarchive: 'Unarchive',
          deleteAction: 'Delete',
          confirmDeletePrompt: 'Delete this snippet permanently?',
          confirmDelete: 'Confirm Delete',
          cancel: 'Cancel',
          save: 'Save',
          expand: 'Expand',
          collapse: 'Collapse',
          contextHeading: 'Full Context',
          sessionOpeningLabel: 'Session Opening: ',
          pageLeadLabel: 'Page Lead: ',
          promptLabel: 'Prompt: ',
          recentTurnsLabel: 'Recent Turns:',
          noContext: 'No captured context',
          notesHeading: 'Notes',
          noNotes: 'No notes yet',
          notePlaceholder: 'Add a note…',
          noteReadOnlyPlaceholder: 'Read-only mode: adding notes is disabled',
          addNote: 'Add Note',
          loadingDetails: 'Loading details…',
          fieldTitle: 'Title',
          fieldSession: 'Session Topic',
          fieldContext: 'Context Summary',
          fieldKeywords: 'Keywords (comma-separated)',
          fieldCustomTags: 'Custom Tags (space/comma-separated; places stay untouched)',
          savedOk: 'Saved changes',
          noteAddedOk: 'Note added',
          placeUpdatedOk: 'Place updated',
          archivedOk: 'Archived',
          unarchivedOk: 'Unarchived',
          deletedOk: 'Snippet deleted',
          exportMd: 'Export MD',
          exportJson: 'Export JSON',
          importJson: 'Import JSON',
          exportedMdOk: 'Exported Markdown',
          exportedJsonOk: 'Exported JSON',
          importInvalidJson: 'Selected file is not valid JSON',
          importSummary: 'Imported {imported}, skipped {skipped} duplicates',
          emptyTitle: 'No snippets yet',
          emptyDesc: 'Clip highlights from your browser or desktop chats to see them here.',
          noMatchTitle: 'No matching snippets',
          noMatchDesc: 'Try expanding the time window, filters, or changing your search.',
          statusReady: 'Ready',
          statusPending: 'Pending',
          statusSynth: 'Archived',
          roleUser: 'You',
          roleAssistant: 'AI',
          jumpedOk: 'Jumped to message',
          jumpedPending: 'Switching conversation…',
          jumpFailed: 'Window unavailable or message not found',
          quotedOk: 'Quote inserted',
          quotedCopied: 'Quote copied — press Cmd+V to paste',
          newChatOk: 'New conversation queued',
          newChatFailed: 'Failed to start conversation',
          langSwitch: '中文'
        }
      };

      function loadSavedLang(fallbackLang) {
        try {
          var stored = window.localStorage && window.localStorage.getItem(LANG_STORAGE_KEY);
          if (stored === 'zh-CN' || stored === 'en') return stored;
        } catch (_) {
        }
        return fallbackLang;
      }

      function saveLang(lang) {
        try {
          if (window.localStorage) {
            window.localStorage.setItem(LANG_STORAGE_KEY, lang);
          }
        } catch (_) {
        }
      }

      function normalizeRole(value) {
        if (typeof value !== 'string') return undefined;
        var norm = value.trim().toLowerCase();
        return norm === 'user' || norm === 'assistant' ? norm : undefined;
      }

      function normalizeNonNegInt(value) {
        return typeof value === 'number' && Number.isInteger(value) && value >= 0 ? value : undefined;
      }

      function isPlaceTag(raw) {
        var cleaned = String(raw || '').trim().replace(/^#+/, '').toLowerCase();
        return (
          cleaned.indexOf('project/') === 0 ||
          cleaned.indexOf('topic/') === 0 ||
          cleaned.indexOf('person/') === 0
        );
      }

      function isColorTag(raw) {
        var cleaned = String(raw || '').trim().replace(/^#+/, '').toLowerCase();
        return cleaned === 'color' || cleaned.indexOf('color/') === 0;
      }

      function normalizeColor(raw) {
        if (typeof raw !== 'string') return '';
        var cleaned = raw.trim().replace(/^#+/, '').toLowerCase();
        var candidate = cleaned.indexOf('color/') === 0 ? cleaned.slice(6) : cleaned;
        return Object.prototype.hasOwnProperty.call(COLOR_HEX, candidate) ? candidate : '';
      }

      function extractSnippetColor(snippet) {
        if (!snippet || typeof snippet !== 'object') return '';
        var direct = normalizeColor(snippet.color);
        if (direct) return direct;
        if (Array.isArray(snippet.tags)) {
          for (var i = 0; i < snippet.tags.length; i += 1) {
            if (isColorTag(snippet.tags[i])) {
              var fromTag = normalizeColor(snippet.tags[i]);
              if (fromTag) return fromTag;
            }
          }
        }
        return '';
      }

      function colorDisplayName(colorKey, d) {
        if (colorKey === 'amber') return d.colorAmber;
        if (colorKey === 'blue') return d.colorBlue;
        if (colorKey === 'green') return d.colorGreen;
        if (colorKey === 'purple') return d.colorPurple;
        if (colorKey === 'rose') return d.colorRose;
        return d.colorNone;
      }

      function isReservedTag(raw) {
        var cleaned = String(raw || '').trim().replace(/^#+/, '').toLowerCase();
        return (
          cleaned === 'rewind' ||
          cleaned.indexOf('rewind/') === 0 ||
          cleaned === 'source' ||
          cleaned.indexOf('source/') === 0 ||
          cleaned === 'color' ||
          cleaned.indexOf('color/') === 0
        );
      }

      function extractPlaceTags(snippet) {
        var seen = {};
        var out = [];
        function add(raw) {
          var cleaned = String(raw || '').trim().replace(/^#+/, '').toLowerCase();
          if (!isPlaceTag(cleaned) || seen[cleaned]) return;
          seen[cleaned] = true;
          out.push(cleaned);
        }
        if (snippet && Array.isArray(snippet.places)) {
          snippet.places.forEach(function (p) {
            if (typeof p === 'string') add(p);
            else if (p && typeof p === 'object' && p.kind && p.slug) add(p.kind + '/' + p.slug);
          });
        }
        if (snippet && Array.isArray(snippet.tags)) {
          snippet.tags.forEach(function (t) {
            if (typeof t === 'string') add(t);
          });
        }
        return out;
      }

      function extractEditableCustomTags(snippet) {
        var seen = {};
        var out = [];
        if (!snippet || !Array.isArray(snippet.tags)) return out;
        snippet.tags.forEach(function (t) {
          if (typeof t !== 'string') return;
          var cleaned = t.trim().replace(/^#+/, '');
          if (!cleaned || isReservedTag(cleaned) || isPlaceTag(cleaned)) return;
          var key = cleaned.toLowerCase();
          if (!seen[key]) {
            seen[key] = true;
            out.push(cleaned);
          }
        });
        return out;
      }

      function parseCustomTagsText(raw) {
        var seen = {};
        var out = [];
        String(raw || '').split(/[\\s,]+/).forEach(function (tok) {
          var cleaned = tok.trim().replace(/^#+/, '');
          if (!cleaned || isReservedTag(cleaned) || isPlaceTag(cleaned)) return;
          var key = cleaned.toLowerCase();
          if (!seen[key]) {
            seen[key] = true;
            out.push(cleaned);
          }
        });
        return out;
      }

      function placeTagOfRecord(place) {
        if (!place || typeof place !== 'object') return '';
        if (place.ref && place.ref.kind && place.ref.slug) {
          return String(place.ref.kind).toLowerCase() + '/' + String(place.ref.slug).toLowerCase();
        }
        if (typeof place.tag === 'string') {
          return place.tag.trim().replace(/^#+/, '').toLowerCase();
        }
        return '';
      }

      function extractAnchor(snippet) {
        if (!snippet || typeof snippet !== 'object') {
          return { stepIndex: undefined, turnIndex: undefined, role: undefined };
        }
        var primary = snippet.messageAnchor && typeof snippet.messageAnchor === 'object'
          ? snippet.messageAnchor
          : null;
        var fallback =
          snippet.conversationContext &&
          snippet.conversationContext.messageAnchor &&
          typeof snippet.conversationContext.messageAnchor === 'object'
            ? snippet.conversationContext.messageAnchor
            : null;
        var stepIndex = normalizeNonNegInt(primary && primary.stepIndex);
        if (stepIndex === undefined) stepIndex = normalizeNonNegInt(fallback && fallback.stepIndex);
        var turnIndex = normalizeNonNegInt(primary && primary.turnIndex);
        if (turnIndex === undefined) turnIndex = normalizeNonNegInt(fallback && fallback.turnIndex);
        var role = normalizeRole(primary && primary.role);
        if (role === undefined) role = normalizeRole(fallback && fallback.role);
        return { stepIndex: stepIndex, turnIndex: turnIndex, role: role };
      }

      function parseCreatedAtMs(snippet, fallbackMs) {
        var raw = snippet && typeof snippet.createdAt === 'string' ? Date.parse(snippet.createdAt) : NaN;
        return isFinite(raw) ? raw : fallbackMs;
      }

      function compareByPosition(a, b) {
        var aa = extractAnchor(a);
        var ba = extractAnchor(b);
        var ga = aa.stepIndex !== undefined ? 0 : (aa.turnIndex !== undefined ? 1 : 2);
        var gb = ba.stepIndex !== undefined ? 0 : (ba.turnIndex !== undefined ? 1 : 2);
        if (ga !== gb) return ga - gb;
        var sa = aa.stepIndex !== undefined ? aa.stepIndex : Number.MAX_SAFE_INTEGER;
        var sb = ba.stepIndex !== undefined ? ba.stepIndex : Number.MAX_SAFE_INTEGER;
        if (sa !== sb) return sa - sb;
        var ta = aa.turnIndex !== undefined ? aa.turnIndex : Number.MAX_SAFE_INTEGER;
        var tb = ba.turnIndex !== undefined ? ba.turnIndex : Number.MAX_SAFE_INTEGER;
        if (ta !== tb) return ta - tb;
        var ca = parseCreatedAtMs(a, Number.MAX_SAFE_INTEGER);
        var cb = parseCreatedAtMs(b, Number.MAX_SAFE_INTEGER);
        if (ca !== cb) return ca - cb;
        var ia = String((a && a.id) || '');
        var ib = String((b && b.id) || '');
        if (ia < ib) return -1;
        if (ia > ib) return 1;
        return 0;
      }

      function compareByCreatedAtDesc(a, b) {
        var ca = parseCreatedAtMs(a, -Infinity);
        var cb = parseCreatedAtMs(b, -Infinity);
        if (ca !== cb) return cb - ca;
        var ia = String((a && a.id) || '');
        var ib = String((b && b.id) || '');
        if (ia < ib) return -1;
        if (ia > ib) return 1;
        return 0;
      }

      var initialLang = loadSavedLang(document.documentElement.lang === 'en' ? 'en' : 'zh-CN');
      document.documentElement.lang = initialLang;

      var state = {
        lang: initialLang,
        scope: 'all',
        windowMode: '72h',
        statusFilter: 'active',
        sourceFilter: '',
        placeFilter: '',
        colorFilter: '',
        query: '',
        snippets: [],
        places: [],
        counts: { current: 0, all: 0 },
        health: { cdp: { connected: false }, readOnly: false },
        settings: {
          canvasButtonsEnabled: false,
          showOnUser: true,
          showOnAssistant: true,
          defaultColor: 'amber'
        },
        settingsOpen: false,
        setupOpen: false,
        expandedIds: {},
        detailOpenIds: {},
        detailLoadingIds: {},
        detailsById: {},
        noteDrafts: {},
        editingId: null,
        editDraft: null,
        deletingId: null,
        scopeInitialized: false
      };

      var elReadOnlyBadge = document.getElementById('readOnlyBadge');
      var elStatusBadge = document.getElementById('statusBadge');
      var elStatusText = document.getElementById('statusText');
      var elSettingsBtn = document.getElementById('settingsBtn');
      var elLangBtn = document.getElementById('langBtn');
      var elSettingsPanel = document.getElementById('settingsPanel');
      var elSettingsHeading = document.getElementById('settingsHeading');
      var elSettingCanvasEnabled = document.getElementById('settingCanvasEnabled');
      var elSettingCanvasEnabledLabel = document.getElementById('settingCanvasEnabledLabel');
      var elSettingCanvasHelp = document.getElementById('settingCanvasHelp');
      var elSettingShowUser = document.getElementById('settingShowUser');
      var elSettingShowUserLabel = document.getElementById('settingShowUserLabel');
      var elSettingShowAssistant = document.getElementById('settingShowAssistant');
      var elSettingShowAssistantLabel = document.getElementById('settingShowAssistantLabel');
      var elSettingDefaultColorLabel = document.getElementById('settingDefaultColorLabel');
      var elSettingDefaultColorBar = document.getElementById('settingDefaultColorBar');
      var elSetupCard = document.getElementById('setupCard');
      var elSetupToggle = document.getElementById('setupToggle');
      var elSetupDesc = document.getElementById('setupDesc');
      var elManualCmd = document.getElementById('manualCmd');
      var elCopyCmdBtn = document.getElementById('copyCmdBtn');
      var elTabCurrent = document.getElementById('tabCurrent');
      var elTabAll = document.getElementById('tabAll');
      var elWindowBtn = document.getElementById('windowBtn');
      var elSearchInput = document.getElementById('searchInput');
      var elRefreshBtn = document.getElementById('refreshBtn');
      var elPlaceFilter = document.getElementById('placeFilter');
      var elSourceFilter = document.getElementById('sourceFilter');
      var elStatusFilter = document.getElementById('statusFilter');
      var elColorFilterBar = document.getElementById('colorFilterBar');
      var elList = document.getElementById('snippetList');
      var elExportMdBtn = document.getElementById('exportMdBtn');
      var elExportJsonBtn = document.getElementById('exportJsonBtn');
      var elImportJsonBtn = document.getElementById('importJsonBtn');
      var elImportFileInput = document.getElementById('importFileInput');
      var elToast = document.getElementById('toast');
      var toastTimer = null;

      function dict() {
        return I18N[state.lang] || I18N['zh-CN'];
      }

      function isReadOnlyMode() {
        return Boolean(state.health && state.health.readOnly);
      }

      function getToken() {
        if (window.__ANTIGRAVITY_SIDECAR_TOKEN__) return String(window.__ANTIGRAVITY_SIDECAR_TOKEN__);
        try {
          return new URLSearchParams(window.location.search).get('token') || '';
        } catch (_) {
          return '';
        }
      }

      function getActiveConversationId() {
        if (state.health && state.health.activeConversationId) {
          return state.health.activeConversationId;
        }
        if (window.sidecar && window.sidecar.conversationId) {
          return String(window.sidecar.conversationId);
        }
        try {
          return new URLSearchParams(window.location.search).get('conversationId') || '';
        } catch (_) {
          return '';
        }
      }

      function apiFetch(path, options) {
        var opts = Object.assign({}, options || {});
        var headers = Object.assign({}, opts.headers || {});
        var token = getToken();
        if (token) headers['X-Sidecar-Token'] = token;
        if (opts.body && !headers['Content-Type']) {
          headers['Content-Type'] = 'application/json';
        }
        opts.headers = headers;
        return fetch(path, opts).then(function (res) {
          return res.json().catch(function () { return {}; }).then(function (data) {
            if (!res.ok) {
              throw new Error(data.error || ('HTTP ' + res.status));
            }
            return data;
          });
        });
      }

      function showToast(msg) {
        elToast.textContent = String(msg || '');
        elToast.classList.add('show');
        if (toastTimer) clearTimeout(toastTimer);
        toastTimer = setTimeout(function () {
          elToast.classList.remove('show');
        }, 2400);
      }

      function copyTextSafe(text) {
        var str = String(text || '');
        if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
          return navigator.clipboard.writeText(str).then(
            function () { return true; },
            function () { return fallbackCopy(str); }
          );
        }
        return Promise.resolve(fallbackCopy(str));
      }

      function fallbackCopy(str) {
        try {
          var ta = document.createElement('textarea');
          ta.value = str;
          ta.style.position = 'fixed';
          ta.style.opacity = '0';
          document.body.appendChild(ta);
          ta.select();
          var ok = document.execCommand('copy');
          ta.remove();
          return Boolean(ok);
        } catch (_) {
          return false;
        }
      }

      function formatTime(iso) {
        if (!iso) return '';
        var d = new Date(iso);
        if (isNaN(d.getTime())) return '';
        var mm = String(d.getMonth() + 1).padStart(2, '0');
        var dd = String(d.getDate()).padStart(2, '0');
        var hh = String(d.getHours()).padStart(2, '0');
        var mi = String(d.getMinutes()).padStart(2, '0');
        return mm + '-' + dd + ' ' + hh + ':' + mi;
      }

      function isUserEditing() {
        if (state.editingId !== null || state.deletingId !== null) return true;
        var active = document.activeElement;
        if (!active) return false;
        var tag = String(active.tagName || '').toUpperCase();
        if (tag !== 'INPUT' && tag !== 'TEXTAREA' && tag !== 'SELECT') return false;
        var cur = active;
        while (cur) {
          if (cur === elList) return true;
          cur = cur.parentNode || null;
        }
        return false;
      }

      function buildFilterQueryString(extraParams) {
        var parts = [];
        parts.push('q=' + encodeURIComponent(state.query.trim()));
        parts.push('scope=' + encodeURIComponent(state.scope));
        parts.push('window=' + encodeURIComponent(state.windowMode));
        if (state.statusFilter && state.statusFilter !== 'active') {
          parts.push('status=' + encodeURIComponent(state.statusFilter));
        }
        if (state.sourceFilter) {
          parts.push('source=' + encodeURIComponent(state.sourceFilter));
        }
        if (state.placeFilter === '__unplaced__') {
          parts.push('unplaced=1');
        } else if (state.placeFilter) {
          parts.push('place=' + encodeURIComponent(state.placeFilter));
        }
        if (state.colorFilter) {
          parts.push('color=' + encodeURIComponent(state.colorFilter));
        }
        var convId = getActiveConversationId();
        if (convId) {
          parts.push('conversationId=' + encodeURIComponent(convId));
        }
        if (extraParams) {
          Object.keys(extraParams).forEach(function (k) {
            if (extraParams[k] !== undefined && extraParams[k] !== '') {
              parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(extraParams[k])));
            }
          });
        }
        return '?' + parts.join('&');
      }

      function renderSelectOptions(selectEl, options, selectedValue) {
        if (!selectEl) return;
        selectEl.textContent = '';
        options.forEach(function (opt) {
          var o = document.createElement('option');
          o.value = opt.value;
          o.textContent = opt.label;
          if (opt.value === selectedValue) {
            o.selected = true;
          }
          selectEl.appendChild(o);
        });
        selectEl.value = selectedValue;
      }

      function renderFilterOptions() {
        var d = dict();
        if (elPlaceFilter) {
          var placeOpts = [
            { value: '', label: d.filterAllPlaces },
            { value: '__unplaced__', label: d.filterUnplaced }
          ];
          var seenPlace = {};
          state.places.forEach(function (p) {
            if (p && p.archived) return;
            var tag = placeTagOfRecord(p);
            if (!tag || seenPlace[tag]) return;
            seenPlace[tag] = true;
            var label = p.title ? (p.title + ' (#' + tag + ')') : ('#' + tag);
            placeOpts.push({ value: tag, label: label });
          });
          if (state.placeFilter && state.placeFilter !== '__unplaced__' && !seenPlace[state.placeFilter]) {
            placeOpts.push({ value: state.placeFilter, label: '#' + state.placeFilter });
          }
          renderSelectOptions(elPlaceFilter, placeOpts, state.placeFilter);
        }

        if (elSourceFilter) {
          var sourceOpts = [{ value: '', label: d.filterAllSources }];
          var seenSrc = {};
          STANDARD_SOURCES.forEach(function (s) {
            seenSrc[s] = true;
            sourceOpts.push({ value: s, label: s });
          });
          state.snippets.forEach(function (item) {
            var sp = item && typeof item.sourcePlatform === 'string' ? item.sourcePlatform.trim() : '';
            if (sp && !seenSrc[sp]) {
              seenSrc[sp] = true;
              sourceOpts.push({ value: sp, label: sp });
            }
          });
          if (state.sourceFilter && !seenSrc[state.sourceFilter]) {
            sourceOpts.push({ value: state.sourceFilter, label: state.sourceFilter });
          }
          renderSelectOptions(elSourceFilter, sourceOpts, state.sourceFilter);
        }

        if (elStatusFilter) {
          var statusOpts = [
            { value: 'active', label: d.filterStatusActive },
            { value: 'pending', label: d.filterStatusPending },
            { value: 'ready', label: d.filterStatusReady },
            { value: 'synthesized', label: d.filterStatusSynth },
            { value: 'all', label: d.filterStatusAll }
          ];
          renderSelectOptions(elStatusFilter, statusOpts, state.statusFilter);
        }
      }

      function saveSettingsPatch(patch) {
        return apiFetch('/api/settings', {
          method: 'POST',
          body: JSON.stringify(patch)
        }).then(function (res) {
          if (res && res.settings && typeof res.settings === 'object') {
            state.settings = {
              canvasButtonsEnabled: Boolean(res.settings.canvasButtonsEnabled),
              showOnUser: res.settings.showOnUser !== false,
              showOnAssistant: res.settings.showOnAssistant !== false,
              defaultColor: normalizeColor(res.settings.defaultColor) || 'amber'
            };
          }
          renderSettingsPanel();
          showToast(dict().settingsSaved);
        }).catch(function (err) {
          renderSettingsPanel();
          showToast(err && err.message ? err.message : 'Error');
        });
      }

      function renderColorFilterBar() {
        if (!elColorFilterBar) return;
        var d = dict();
        elColorFilterBar.textContent = '';
        var lbl = document.createElement('span');
        lbl.className = 'color-filter-label';
        lbl.textContent = d.colorFilterLabel;
        elColorFilterBar.appendChild(lbl);

        var dots = document.createElement('div');
        dots.className = 'color-dots';
        COLOR_ORDER.forEach(function (c) {
          var btn = document.createElement('button');
          btn.type = 'button';
          var active = state.colorFilter === c;
          btn.className = 'color-dot-btn' + (active ? ' active' : '');
          btn.setAttribute('data-color-filter', c);
          btn.setAttribute('aria-pressed', active ? 'true' : 'false');
          var cname = colorDisplayName(c, d);
          btn.setAttribute('aria-label', cname);
          btn.setAttribute('title', cname);
          btn.style.backgroundColor = COLOR_HEX[c];
          btn.addEventListener('click', function () {
            state.colorFilter = state.colorFilter === c ? '' : c;
            renderColorFilterBar();
            loadAll();
          });
          dots.appendChild(btn);
        });
        if (state.colorFilter) {
          var clearBtn = document.createElement('button');
          clearBtn.type = 'button';
          clearBtn.className = 'color-dot-btn color-dot-clear';
          clearBtn.setAttribute('data-color-filter-clear', '1');
          clearBtn.textContent = d.colorNone;
          clearBtn.addEventListener('click', function () {
            state.colorFilter = '';
            renderColorFilterBar();
            loadAll();
          });
          dots.appendChild(clearBtn);
        }
        elColorFilterBar.appendChild(dots);
      }

      function renderSettingsPanel() {
        var d = dict();
        if (elSettingsBtn) {
          elSettingsBtn.textContent = d.settings;
          elSettingsBtn.setAttribute('aria-expanded', state.settingsOpen ? 'true' : 'false');
        }
        if (!elSettingsPanel) return;
        elSettingsPanel.classList.toggle('hidden', !state.settingsOpen);
        if (elSettingsHeading) elSettingsHeading.textContent = d.settingsHeading;
        if (elSettingCanvasEnabledLabel) elSettingCanvasEnabledLabel.textContent = d.settingCanvasEnabled;
        if (elSettingCanvasHelp) elSettingCanvasHelp.textContent = d.settingCanvasHelp;
        if (elSettingShowUserLabel) elSettingShowUserLabel.textContent = d.settingShowUser;
        if (elSettingShowAssistantLabel) elSettingShowAssistantLabel.textContent = d.settingShowAssistant;
        if (elSettingDefaultColorLabel) elSettingDefaultColorLabel.textContent = d.settingDefaultColor;
        if (elSettingCanvasEnabled) {
          elSettingCanvasEnabled.checked = Boolean(state.settings.canvasButtonsEnabled);
        }
        if (elSettingShowUser) {
          elSettingShowUser.checked = state.settings.showOnUser !== false;
        }
        if (elSettingShowAssistant) {
          elSettingShowAssistant.checked = state.settings.showOnAssistant !== false;
        }
        if (elSettingDefaultColorBar) {
          elSettingDefaultColorBar.textContent = '';
          COLOR_ORDER.forEach(function (c) {
            var btn = document.createElement('button');
            btn.type = 'button';
            var active = state.settings.defaultColor === c;
            btn.className = 'color-dot-btn' + (active ? ' active' : '');
            btn.setAttribute('data-setting-default-color', c);
            btn.setAttribute('aria-pressed', active ? 'true' : 'false');
            var cname = colorDisplayName(c, d);
            btn.setAttribute('aria-label', cname);
            btn.setAttribute('title', cname);
            btn.style.backgroundColor = COLOR_HEX[c];
            btn.addEventListener('click', function () {
              state.settings.defaultColor = c;
              renderSettingsPanel();
              saveSettingsPatch({ defaultColor: c });
            });
            elSettingDefaultColorBar.appendChild(btn);
          });
        }
      }

      function renderLabels() {
        var d = dict();
        elLangBtn.textContent = d.langSwitch;
        elSetupToggle.textContent = state.setupOpen ? d.setupToggleOpen : d.setupToggleClosed;
        elSetupToggle.setAttribute('aria-expanded', state.setupOpen ? 'true' : 'false');
        elSetupDesc.textContent = d.setupDesc;
        elCopyCmdBtn.textContent = d.copyCmd;
        var currentCount = Number(state.counts && state.counts.current) || 0;
        var allCount = Number(state.counts && state.counts.all) || 0;
        elTabCurrent.textContent = d.tabCurrent + ' (' + currentCount + ')';
        elTabAll.textContent = d.tabAll + ' (' + allCount + ')';
        elWindowBtn.textContent = state.windowMode === 'all' ? d.winAll : d.win72h;
        elSearchInput.placeholder = d.searchPlaceholder;
        elRefreshBtn.textContent = d.refresh;
        elTabCurrent.classList.toggle('active', state.scope === 'current');
        elTabAll.classList.toggle('active', state.scope === 'all');
        if (elExportMdBtn) elExportMdBtn.textContent = d.exportMd;
        if (elExportJsonBtn) elExportJsonBtn.textContent = d.exportJson;
        if (elImportJsonBtn) {
          elImportJsonBtn.textContent = d.importJson;
          elImportJsonBtn.disabled = isReadOnlyMode();
        }
        renderFilterOptions();
        renderColorFilterBar();
        renderSettingsPanel();
      }

      function renderHealth() {
        var d = dict();
        var cdpConnected = Boolean(state.health && state.health.cdp && state.health.cdp.connected);
        var ro = isReadOnlyMode();
        if (elReadOnlyBadge) {
          elReadOnlyBadge.textContent = d.readOnly;
          elReadOnlyBadge.classList.toggle('hidden', !ro);
        }
        if (elImportJsonBtn) {
          elImportJsonBtn.disabled = ro;
        }
        elStatusBadge.className = 'status-badge ' + (cdpConnected ? 'connected' : '');
        elSetupToggle.textContent = state.setupOpen ? d.setupToggleOpen : d.setupToggleClosed;
        elSetupToggle.setAttribute('aria-expanded', state.setupOpen ? 'true' : 'false');
        if (cdpConnected) {
          var title = state.health.activeConversationTitle || '';
          elStatusText.textContent = title ? d.connected + ' · ' + title : d.connected;
          elSetupCard.classList.add('hidden');
          elSetupCard.classList.remove('open');
        } else {
          elStatusText.textContent = d.browseOnly;
          elManualCmd.textContent =
            (state.health && state.health.manualCommand) ||
            'open -a Antigravity --args --remote-debugging-port=0';
          elSetupCard.classList.remove('hidden');
          elSetupCard.classList.toggle('open', state.setupOpen);
        }
      }

      function mergeUpdatedSnippet(updated) {
        if (!updated || !updated.id) return;
        var prev = state.detailsById[updated.id];
        var merged = Object.assign({}, updated);
        if (prev && !merged.conversationContext && prev.conversationContext) {
          merged.conversationContext = prev.conversationContext;
        }
        if (
          prev &&
          (!Array.isArray(merged.notes) || merged.notes.length === 0) &&
          Array.isArray(prev.notes) &&
          prev.notes.length > 0
        ) {
          merged.notes = prev.notes;
        }
        state.detailsById[updated.id] = merged;
        state.snippets = state.snippets.map(function (item) {
          return item && item.id === updated.id ? merged : item;
        });
      }

      function findPlaceRecordByTag(tag) {
        for (var i = 0; i < state.places.length; i += 1) {
          if (placeTagOfRecord(state.places[i]) === tag) return state.places[i];
        }
        return null;
      }

      function renderSnippets() {
        var d = dict();
        var ro = isReadOnlyMode();
        elList.textContent = '';
        var hasFilters = Boolean(
          state.query.trim() ||
          state.placeFilter ||
          state.sourceFilter ||
          state.colorFilter ||
          state.statusFilter !== 'active'
        );
        if (!state.snippets || state.snippets.length === 0) {
          var empty = document.createElement('div');
          empty.className = 'empty';
          var et = document.createElement('div');
          et.className = 'empty-title';
          et.textContent = hasFilters ? d.noMatchTitle : d.emptyTitle;
          var ed = document.createElement('div');
          ed.textContent = hasFilters ? d.noMatchDesc : d.emptyDesc;
          empty.appendChild(et);
          empty.appendChild(ed);
          elList.appendChild(empty);
          return;
        }

        var cdpConnected = Boolean(state.health && state.health.cdp && state.health.cdp.connected);
        var activePlaces = state.places.filter(function (p) {
          return p && !p.archived && Boolean(placeTagOfRecord(p));
        });
        var items = state.snippets.slice();
        if (state.scope === 'current') {
          items.sort(compareByPosition);
        } else {
          items.sort(compareByCreatedAtDesc);
        }

        items.forEach(function (s) {
          var anchor = extractAnchor(s);
          var cardColor = extractSnippetColor(s);
          var card = document.createElement('article');
          card.className = cardColor ? 'card card-colored' : 'card';
          if (s.id) card.setAttribute('data-snippet-id', String(s.id));
          if (cardColor) {
            card.setAttribute('data-snippet-color', cardColor);
            card.style.borderLeftColor = COLOR_HEX[cardColor];
            card.style.borderLeftWidth = '4px';
          }

          var meta = document.createElement('div');
          meta.className = 'card-meta';

          var statusPill = document.createElement('span');
          var statusClass =
            s.status === 'pending'
              ? 'pill-pending'
              : (s.status === 'synthesized' ? 'pill-synth' : 'pill-ready');
          statusPill.className = 'pill ' + statusClass;
          statusPill.textContent =
            s.status === 'pending'
              ? d.statusPending
              : (s.status === 'synthesized' ? d.statusSynth : d.statusReady);
          meta.appendChild(statusPill);

          if (cardColor) {
            var colorPill = document.createElement('span');
            colorPill.className = 'pill pill-color';
            colorPill.setAttribute('data-color-pill', cardColor);
            var colorDotSm = document.createElement('span');
            colorDotSm.className = 'color-dot-sm';
            colorDotSm.style.backgroundColor = COLOR_HEX[cardColor];
            var colorTxt = document.createElement('span');
            colorTxt.textContent = colorDisplayName(cardColor, d);
            colorPill.appendChild(colorDotSm);
            colorPill.appendChild(colorTxt);
            meta.appendChild(colorPill);
          }

          if (anchor.role) {
            var rolePill = document.createElement('span');
            rolePill.className = 'pill ' + (anchor.role === 'user' ? 'pill-role-user' : 'pill-role-assistant');
            rolePill.setAttribute('data-role-pill', anchor.role);
            rolePill.textContent = anchor.role === 'user' ? d.roleUser : d.roleAssistant;
            meta.appendChild(rolePill);
          }

          if (s.sourcePlatform) {
            var platPill = document.createElement('span');
            platPill.className = 'pill';
            platPill.textContent = s.sourcePlatform;
            meta.appendChild(platPill);
          }

          var timePill = document.createElement('span');
          timePill.className = 'time-pill';
          timePill.textContent = formatTime(s.createdAt);
          meta.appendChild(timePill);
          card.appendChild(meta);

          var titleEl = document.createElement('div');
          titleEl.className = 'card-title';
          titleEl.textContent = s.title || s.sourceTitle || s.id;
          card.appendChild(titleEl);

          if (s.contextSummary || s.sessionTopic) {
            var ctxEl = document.createElement('div');
            ctxEl.className = 'card-ctx';
            ctxEl.textContent = s.contextSummary || s.sessionTopic;
            card.appendChild(ctxEl);
          }

          var expanded = Boolean(state.expandedIds[s.id]);
          var verbEl = document.createElement('div');
          verbEl.className = 'card-verbatim' + (expanded ? ' expanded' : '');
          verbEl.textContent = s.verbatimText || '';
          card.appendChild(verbEl);

          var actions = document.createElement('div');
          actions.className = 'card-actions';

          var hasSession = Boolean(
            (s.sourceURL && s.sourceURL.indexOf('conversation://') === 0) ||
            (s.conversationContext && s.conversationContext.sessionID)
          );
          if (hasSession && cdpConnected) {
            var jumpBtn = document.createElement('button');
            jumpBtn.type = 'button';
            jumpBtn.className = 'btn btn-primary';
            jumpBtn.setAttribute('data-action', 'jump');
            jumpBtn.textContent = d.jump;
            jumpBtn.addEventListener('click', function () {
              var jumpPayload = { id: s.id };
              if (anchor.stepIndex !== undefined) jumpPayload.stepIndex = anchor.stepIndex;
              if (anchor.turnIndex !== undefined) jumpPayload.turnIndex = anchor.turnIndex;
              if (anchor.role !== undefined) jumpPayload.role = anchor.role;
              apiFetch('/api/jump', {
                method: 'POST',
                body: JSON.stringify(jumpPayload)
              }).then(function (res) {
                if (res.pending) showToast(d.jumpedPending);
                else if (res.ok) showToast(d.jumpedOk);
                else showToast(d.jumpFailed);
              }).catch(function () { showToast(d.jumpFailed); });
            });
            actions.appendChild(jumpBtn);
          }

          var quoteBtn = document.createElement('button');
          quoteBtn.type = 'button';
          quoteBtn.className = 'btn';
          quoteBtn.setAttribute('data-action', 'quote');
          quoteBtn.textContent = d.quote;
          quoteBtn.addEventListener('click', function () {
            apiFetch('/api/insert-quote', {
              method: 'POST',
              body: JSON.stringify({ id: s.id })
            }).then(function (res) {
              if (res.ok && res.inserted) {
                showToast(d.quotedOk);
              } else {
                copyTextSafe(res.text || s.verbatimText || '').then(function (ok) {
                  showToast(ok ? d.quotedCopied : d.copyFailed);
                });
              }
            }).catch(function () {
              copyTextSafe(s.verbatimText || '').then(function (ok) {
                showToast(ok ? d.quotedCopied : d.copyFailed);
              });
            });
          });
          actions.appendChild(quoteBtn);

          var newChatBtn = document.createElement('button');
          newChatBtn.type = 'button';
          newChatBtn.className = 'btn';
          newChatBtn.setAttribute('data-action', 'new-chat');
          newChatBtn.textContent = d.newChat;
          newChatBtn.addEventListener('click', function () {
            apiFetch('/api/new-conversation', {
              method: 'POST',
              body: JSON.stringify({ id: s.id, language: state.lang })
            }).then(function () {
              showToast(d.newChatOk);
            }).catch(function () {
              showToast(d.newChatFailed);
            });
          });
          actions.appendChild(newChatBtn);

          var copyBtn = document.createElement('button');
          copyBtn.type = 'button';
          copyBtn.className = 'btn';
          copyBtn.setAttribute('data-action', 'copy');
          copyBtn.textContent = d.copyVerbatim;
          copyBtn.addEventListener('click', function () {
            copyTextSafe(s.verbatimText || '').then(function (ok) {
              showToast(ok ? d.copied : d.copyFailed);
            });
          });
          actions.appendChild(copyBtn);

          var detailObj = state.detailsById[s.id] || s;
          var noteCount = Array.isArray(detailObj.notes) ? detailObj.notes.length : 0;
          var detailsBtn = document.createElement('button');
          detailsBtn.type = 'button';
          detailsBtn.className = 'btn';
          detailsBtn.setAttribute('data-action', 'details');
          detailsBtn.textContent = noteCount > 0 ? (d.details + ' (' + noteCount + ')') : d.details;
          detailsBtn.addEventListener('click', function () {
            var nextOpen = !state.detailOpenIds[s.id];
            state.detailOpenIds[s.id] = nextOpen;
            if (nextOpen && !state.detailsById[s.id]) {
              state.detailLoadingIds[s.id] = true;
              renderSnippets();
              apiFetch('/api/snippets/' + encodeURIComponent(s.id))
                .then(function (res) {
                  if (res && res.snippet) {
                    mergeUpdatedSnippet(res.snippet);
                  }
                })
                .catch(function (err) {
                  showToast(err && err.message ? err.message : 'Error');
                })
                .then(function () {
                  delete state.detailLoadingIds[s.id];
                  renderSnippets();
                });
            } else {
              renderSnippets();
            }
          });
          actions.appendChild(detailsBtn);

          var editBtn = document.createElement('button');
          editBtn.type = 'button';
          editBtn.className = 'btn';
          editBtn.setAttribute('data-action', 'edit');
          editBtn.textContent = d.edit;
          editBtn.disabled = ro;
          editBtn.addEventListener('click', function () {
            if (isReadOnlyMode()) return;
            if (state.editingId === s.id) {
              state.editingId = null;
              state.editDraft = null;
            } else {
              var initialCustomTags = extractEditableCustomTags(s);
              var initialColor = extractSnippetColor(s);
              state.deletingId = null;
              state.editingId = s.id;
              state.editDraft = {
                title: s.title || '',
                sessionTopic: s.sessionTopic || '',
                contextSummary: s.contextSummary || '',
                keywords: Array.isArray(s.keywords) ? s.keywords.join(', ') : '',
                customTagsText: initialCustomTags.join(' '),
                initialCustomTags: initialCustomTags,
                color: initialColor,
                initialColor: initialColor
              };
            }
            renderSnippets();
          });
          actions.appendChild(editBtn);

          var archiveBtn = document.createElement('button');
          archiveBtn.type = 'button';
          archiveBtn.className = 'btn';
          archiveBtn.setAttribute('data-action', 'toggle-archive');
          var isArchived = s.status === 'synthesized';
          archiveBtn.textContent = isArchived ? d.unarchive : d.archive;
          archiveBtn.disabled = ro;
          archiveBtn.addEventListener('click', function () {
            if (isReadOnlyMode()) return;
            apiFetch('/api/snippets/' + encodeURIComponent(s.id), {
              method: 'PATCH',
              body: JSON.stringify({ archived: !isArchived })
            }).then(function (res) {
              if (res && res.snippet) mergeUpdatedSnippet(res.snippet);
              showToast(isArchived ? d.unarchivedOk : d.archivedOk);
              loadAll();
            }).catch(function (err) {
              showToast(err && err.message ? err.message : 'Error');
            });
          });
          actions.appendChild(archiveBtn);

          var deleteBtn = document.createElement('button');
          deleteBtn.type = 'button';
          deleteBtn.className = 'btn';
          deleteBtn.setAttribute('data-action', 'delete');
          deleteBtn.textContent = d.deleteAction;
          deleteBtn.disabled = ro;
          deleteBtn.addEventListener('click', function () {
            if (isReadOnlyMode()) return;
            state.editingId = null;
            state.editDraft = null;
            state.deletingId = state.deletingId === s.id ? null : s.id;
            renderSnippets();
          });
          actions.appendChild(deleteBtn);

          if ((s.verbatimText || '').length > 180) {
            var expandBtn = document.createElement('button');
            expandBtn.type = 'button';
            expandBtn.className = 'btn';
            expandBtn.setAttribute('data-action', 'expand');
            expandBtn.textContent = expanded ? d.collapse : d.expand;
            expandBtn.addEventListener('click', function () {
              state.expandedIds[s.id] = !expanded;
              renderSnippets();
            });
            actions.appendChild(expandBtn);
          }

          card.appendChild(actions);

          var placeTags = extractPlaceTags(s);
          var assignedMap = {};
          placeTags.forEach(function (pt) { assignedMap[pt] = true; });
          var unassignedPlaces = activePlaces.filter(function (p) {
            return !assignedMap[placeTagOfRecord(p)];
          });

          if (placeTags.length > 0 || (!ro && unassignedPlaces.length > 0)) {
            var placesRow = document.createElement('div');
            placesRow.className = 'card-places';

            placeTags.forEach(function (pt) {
              var chip = document.createElement('span');
              chip.className = 'place-chip';
              chip.setAttribute('data-place-chip', pt);
              var rec = findPlaceRecordByTag(pt);
              var chipText = document.createElement('span');
              chipText.textContent = rec && rec.title ? (rec.title + ' · #' + pt) : ('#' + pt);
              chip.appendChild(chipText);
              if (!ro) {
                var rmBtn = document.createElement('button');
                rmBtn.type = 'button';
                rmBtn.className = 'chip-remove';
                rmBtn.setAttribute('data-remove-place', pt);
                rmBtn.textContent = '×';
                rmBtn.addEventListener('click', function () {
                  if (isReadOnlyMode()) return;
                  apiFetch('/api/snippets/' + encodeURIComponent(s.id), {
                    method: 'PATCH',
                    body: JSON.stringify({ removeTags: [pt] })
                  }).then(function (res) {
                    if (res && res.snippet) mergeUpdatedSnippet(res.snippet);
                    showToast(d.placeUpdatedOk);
                    renderSnippets();
                    loadAll();
                  }).catch(function (err) {
                    showToast(err && err.message ? err.message : 'Error');
                  });
                });
                chip.appendChild(rmBtn);
              }
              placesRow.appendChild(chip);
            });

            if (!ro && unassignedPlaces.length > 0) {
              var addSelect = document.createElement('select');
              addSelect.className = 'place-add-select';
              addSelect.setAttribute('data-place-add', s.id);
              var placeholderOpt = document.createElement('option');
              placeholderOpt.value = '';
              placeholderOpt.textContent = d.addPlacePlaceholder;
              addSelect.appendChild(placeholderOpt);
              unassignedPlaces.forEach(function (p) {
                var tag = placeTagOfRecord(p);
                var opt = document.createElement('option');
                opt.value = tag;
                opt.textContent = p.title ? (p.title + ' (#' + tag + ')') : ('#' + tag);
                addSelect.appendChild(opt);
              });
              addSelect.addEventListener('change', function () {
                var chosen = addSelect.value;
                if (!chosen || isReadOnlyMode()) return;
                apiFetch('/api/snippets/' + encodeURIComponent(s.id), {
                  method: 'PATCH',
                  body: JSON.stringify({ addTags: [chosen] })
                }).then(function (res) {
                  if (res && res.snippet) mergeUpdatedSnippet(res.snippet);
                  showToast(d.placeUpdatedOk);
                  renderSnippets();
                  loadAll();
                }).catch(function (err) {
                  showToast(err && err.message ? err.message : 'Error');
                });
              });
              placesRow.appendChild(addSelect);
            }

            card.appendChild(placesRow);
          }

          if (state.deletingId === s.id && !ro) {
            var confirmBar = document.createElement('div');
            confirmBar.className = 'card-confirm-bar';
            confirmBar.setAttribute('data-delete-confirm', s.id);
            var confirmMsg = document.createElement('span');
            confirmMsg.textContent = d.confirmDeletePrompt;
            confirmBar.appendChild(confirmMsg);

            var confirmBtns = document.createElement('div');
            confirmBtns.className = 'confirm-actions';

            var confirmDelBtn = document.createElement('button');
            confirmDelBtn.type = 'button';
            confirmDelBtn.className = 'btn btn-danger';
            confirmDelBtn.setAttribute('data-action', 'confirm-delete');
            confirmDelBtn.textContent = d.confirmDelete;
            confirmDelBtn.addEventListener('click', function () {
              apiFetch('/api/snippets/' + encodeURIComponent(s.id), {
                method: 'DELETE'
              }).then(function () {
                state.deletingId = null;
                delete state.detailsById[s.id];
                delete state.detailOpenIds[s.id];
                showToast(d.deletedOk);
                loadAll();
              }).catch(function (err) {
                showToast(err && err.message ? err.message : 'Error');
              });
            });
            confirmBtns.appendChild(confirmDelBtn);

            var cancelDelBtn = document.createElement('button');
            cancelDelBtn.type = 'button';
            cancelDelBtn.className = 'btn';
            cancelDelBtn.setAttribute('data-action', 'cancel-delete');
            cancelDelBtn.textContent = d.cancel;
            cancelDelBtn.addEventListener('click', function () {
              state.deletingId = null;
              renderSnippets();
            });
            confirmBtns.appendChild(cancelDelBtn);

            confirmBar.appendChild(confirmBtns);
            card.appendChild(confirmBar);
          }

          if (state.editingId === s.id && state.editDraft && !ro) {
            var draft = state.editDraft;
            var editPanel = document.createElement('div');
            editPanel.className = 'card-panel';
            editPanel.setAttribute('data-edit-panel', s.id);

            function appendField(labelText, fieldKey, isTextarea) {
              var grp = document.createElement('div');
              grp.className = 'field-group';
              var lbl = document.createElement('label');
              lbl.className = 'field-label';
              lbl.textContent = labelText;
              grp.appendChild(lbl);
              var inp = document.createElement(isTextarea ? 'textarea' : 'input');
              if (!isTextarea) inp.type = 'text';
              inp.className = isTextarea ? 'field-textarea' : 'field-input';
              inp.setAttribute('data-edit-field', fieldKey);
              inp.value = draft[fieldKey] || '';
              inp.addEventListener('input', function () {
                draft[fieldKey] = inp.value;
              });
              grp.appendChild(inp);
              editPanel.appendChild(grp);
            }

            appendField(d.fieldTitle, 'title', false);
            appendField(d.fieldSession, 'sessionTopic', false);
            appendField(d.fieldContext, 'contextSummary', true);
            appendField(d.fieldKeywords, 'keywords', false);
            appendField(d.fieldCustomTags, 'customTagsText', false);

            var colorGroup = document.createElement('div');
            colorGroup.className = 'field-group';
            var colorLbl = document.createElement('label');
            colorLbl.className = 'field-label';
            colorLbl.textContent = d.fieldColor;
            colorGroup.appendChild(colorLbl);
            var editColorDots = document.createElement('div');
            editColorDots.className = 'color-dots';
            var editColorBtns = [];
            function syncEditColorBtns() {
              editColorBtns.forEach(function (entry) {
                var isAct = (draft.color || '') === entry.value;
                entry.btn.classList.toggle('active', isAct);
                entry.btn.setAttribute('aria-pressed', isAct ? 'true' : 'false');
              });
            }
            COLOR_ORDER.forEach(function (c) {
              var cBtn = document.createElement('button');
              cBtn.type = 'button';
              cBtn.className = 'color-dot-btn';
              cBtn.setAttribute('data-edit-color', c);
              var cname = colorDisplayName(c, d);
              cBtn.setAttribute('aria-label', cname);
              cBtn.setAttribute('title', cname);
              cBtn.style.backgroundColor = COLOR_HEX[c];
              cBtn.addEventListener('click', function () {
                draft.color = c;
                syncEditColorBtns();
              });
              editColorBtns.push({ value: c, btn: cBtn });
              editColorDots.appendChild(cBtn);
            });
            var clearColorBtn = document.createElement('button');
            clearColorBtn.type = 'button';
            clearColorBtn.className = 'color-dot-btn color-dot-clear';
            clearColorBtn.setAttribute('data-edit-color', '');
            clearColorBtn.textContent = d.colorNone;
            clearColorBtn.addEventListener('click', function () {
              draft.color = '';
              syncEditColorBtns();
            });
            editColorBtns.push({ value: '', btn: clearColorBtn });
            editColorDots.appendChild(clearColorBtn);
            syncEditColorBtns();
            colorGroup.appendChild(editColorDots);
            editPanel.appendChild(colorGroup);

            var editActions = document.createElement('div');
            editActions.className = 'form-actions';

            var cancelEditBtn = document.createElement('button');
            cancelEditBtn.type = 'button';
            cancelEditBtn.className = 'btn';
            cancelEditBtn.setAttribute('data-action', 'cancel-edit');
            cancelEditBtn.textContent = d.cancel;
            cancelEditBtn.addEventListener('click', function () {
              state.editingId = null;
              state.editDraft = null;
              renderSnippets();
            });
            editActions.appendChild(cancelEditBtn);

            var saveEditBtn = document.createElement('button');
            saveEditBtn.type = 'button';
            saveEditBtn.className = 'btn btn-primary';
            saveEditBtn.setAttribute('data-action', 'save-edit');
            saveEditBtn.textContent = d.save;
            saveEditBtn.addEventListener('click', function () {
              var patch = {};
              if (draft.title !== (s.title || '')) {
                patch.title = draft.title;
              }
              if (draft.sessionTopic !== (s.sessionTopic || '')) {
                patch.sessionTopic = draft.sessionTopic;
              }
              if (draft.contextSummary !== (s.contextSummary || '')) {
                patch.contextSummary = draft.contextSummary;
              }
              var nextKeywords = String(draft.keywords || '')
                .split(',')
                .map(function (k) { return k.trim(); })
                .filter(Boolean);
              var origKeywords = Array.isArray(s.keywords) ? s.keywords : [];
              if (JSON.stringify(nextKeywords) !== JSON.stringify(origKeywords)) {
                patch.keywords = nextKeywords;
              }

              var nextCustomTags = parseCustomTagsText(draft.customTagsText);
              var initialCustomTags = Array.isArray(draft.initialCustomTags) ? draft.initialCustomTags : [];
              var initMap = {};
              initialCustomTags.forEach(function (t) { initMap[t.toLowerCase()] = true; });
              var nextMap = {};
              nextCustomTags.forEach(function (t) { nextMap[t.toLowerCase()] = true; });
              var addTags = nextCustomTags.filter(function (t) { return !initMap[t.toLowerCase()]; });
              var removeTags = initialCustomTags.filter(function (t) { return !nextMap[t.toLowerCase()]; });
              if (addTags.length > 0) patch.addTags = addTags;
              if (removeTags.length > 0) patch.removeTags = removeTags;
              if ((draft.color || '') !== (draft.initialColor || '')) {
                patch.color = draft.color ? draft.color : null;
              }

              if (Object.keys(patch).length === 0) {
                state.editingId = null;
                state.editDraft = null;
                renderSnippets();
                return;
              }

              apiFetch('/api/snippets/' + encodeURIComponent(s.id), {
                method: 'PATCH',
                body: JSON.stringify(patch)
              }).then(function (res) {
                if (res && res.snippet) mergeUpdatedSnippet(res.snippet);
                state.editingId = null;
                state.editDraft = null;
                showToast(d.savedOk);
                renderSnippets();
                loadAll();
              }).catch(function (err) {
                showToast(err && err.message ? err.message : 'Error');
              });
            });
            editActions.appendChild(saveEditBtn);

            editPanel.appendChild(editActions);
            card.appendChild(editPanel);
          }

          if (state.detailOpenIds[s.id]) {
            var detailPanel = document.createElement('div');
            detailPanel.className = 'card-panel';
            detailPanel.setAttribute('data-details-panel', s.id);

            if (state.detailLoadingIds[s.id]) {
              var loadingEl = document.createElement('div');
              loadingEl.className = 'card-ctx';
              loadingEl.textContent = d.loadingDetails;
              detailPanel.appendChild(loadingEl);
            } else {
              var full = state.detailsById[s.id] || s;
              var cc = full.conversationContext || null;

              var ctxTitle = document.createElement('div');
              ctxTitle.className = 'panel-section-title';
              ctxTitle.textContent = d.contextHeading;
              detailPanel.appendChild(ctxTitle);

              var ctxBlock = document.createElement('div');
              ctxBlock.className = 'ctx-block';
              var hasAnyCtx = false;

              if (cc && cc.sessionOpening) {
                hasAnyCtx = true;
                var openRow = document.createElement('div');
                openRow.className = 'ctx-item';
                var openLbl = document.createElement('span');
                openLbl.className = 'ctx-item-label';
                openLbl.textContent = d.sessionOpeningLabel;
                var openVal = document.createElement('span');
                openVal.textContent = cc.sessionOpening;
                openRow.appendChild(openLbl);
                openRow.appendChild(openVal);
                ctxBlock.appendChild(openRow);
              }
              if (cc && cc.pageLead) {
                hasAnyCtx = true;
                var leadRow = document.createElement('div');
                leadRow.className = 'ctx-item';
                var leadLbl = document.createElement('span');
                leadLbl.className = 'ctx-item-label';
                leadLbl.textContent = d.pageLeadLabel;
                var leadVal = document.createElement('span');
                leadVal.textContent = cc.pageLead;
                leadRow.appendChild(leadLbl);
                leadRow.appendChild(leadVal);
                ctxBlock.appendChild(leadRow);
              }
              if (cc && cc.prompt) {
                hasAnyCtx = true;
                var promptRow = document.createElement('div');
                promptRow.className = 'ctx-item';
                var promptLbl = document.createElement('span');
                promptLbl.className = 'ctx-item-label';
                promptLbl.textContent = d.promptLabel;
                var promptVal = document.createElement('span');
                promptVal.textContent = cc.prompt;
                promptRow.appendChild(promptLbl);
                promptRow.appendChild(promptVal);
                ctxBlock.appendChild(promptRow);
              }
              if (cc && Array.isArray(cc.recentTurns) && cc.recentTurns.length > 0) {
                hasAnyCtx = true;
                var turnsLbl = document.createElement('div');
                turnsLbl.className = 'ctx-item-label';
                turnsLbl.textContent = d.recentTurnsLabel;
                ctxBlock.appendChild(turnsLbl);
                var turnsList = document.createElement('div');
                turnsList.className = 'turn-list';
                cc.recentTurns.forEach(function (turn) {
                  var tEl = document.createElement('div');
                  tEl.className = 'ctx-item';
                  tEl.textContent = (turn.role ? (turn.role + ': ') : '') + (turn.text || '');
                  turnsList.appendChild(tEl);
                });
                ctxBlock.appendChild(turnsList);
              }
              if (!hasAnyCtx) {
                var noCtx = document.createElement('div');
                noCtx.className = 'card-ctx';
                noCtx.textContent = d.noContext;
                ctxBlock.appendChild(noCtx);
              }
              detailPanel.appendChild(ctxBlock);

              var notesTitle = document.createElement('div');
              notesTitle.className = 'panel-section-title';
              var notesArr = Array.isArray(full.notes) ? full.notes : [];
              notesTitle.textContent = d.notesHeading + ' (' + notesArr.length + ')';
              detailPanel.appendChild(notesTitle);

              if (notesArr.length === 0) {
                var emptyNote = document.createElement('div');
                emptyNote.className = 'card-ctx';
                emptyNote.textContent = d.noNotes;
                detailPanel.appendChild(emptyNote);
              } else {
                var noteList = document.createElement('div');
                noteList.className = 'note-list';
                notesArr.forEach(function (note) {
                  var nEl = document.createElement('div');
                  nEl.className = 'note-item';
                  var nMeta = document.createElement('div');
                  nMeta.className = 'note-meta';
                  var nAuthor = document.createElement('span');
                  nAuthor.textContent = note.author || 'Note';
                  var nTime = document.createElement('span');
                  nTime.textContent = formatTime(note.createdAt);
                  nMeta.appendChild(nAuthor);
                  nMeta.appendChild(nTime);
                  var nBody = document.createElement('div');
                  nBody.className = 'note-body';
                  nBody.textContent = note.content || '';
                  nEl.appendChild(nMeta);
                  nEl.appendChild(nBody);
                  noteList.appendChild(nEl);
                });
                detailPanel.appendChild(noteList);
              }

              var noteInput = document.createElement('textarea');
              noteInput.className = 'field-textarea';
              noteInput.setAttribute('data-note-input', s.id);
              noteInput.placeholder = ro ? d.noteReadOnlyPlaceholder : d.notePlaceholder;
              noteInput.disabled = ro;
              noteInput.value = state.noteDrafts[s.id] || '';
              noteInput.addEventListener('input', function () {
                state.noteDrafts[s.id] = noteInput.value;
              });
              detailPanel.appendChild(noteInput);

              var noteActions = document.createElement('div');
              noteActions.className = 'form-actions';
              var noteSubmitBtn = document.createElement('button');
              noteSubmitBtn.type = 'button';
              noteSubmitBtn.className = 'btn btn-primary';
              noteSubmitBtn.setAttribute('data-action', 'submit-note');
              noteSubmitBtn.textContent = d.addNote;
              noteSubmitBtn.disabled = ro;
              noteSubmitBtn.addEventListener('click', function () {
                if (isReadOnlyMode()) return;
                var text = String(state.noteDrafts[s.id] || noteInput.value || '').trim();
                if (!text) return;
                apiFetch('/api/snippets/' + encodeURIComponent(s.id) + '/notes', {
                  method: 'POST',
                  body: JSON.stringify({ text: text })
                }).then(function (res) {
                  state.noteDrafts[s.id] = '';
                  if (res && res.snippet) {
                    mergeUpdatedSnippet(res.snippet);
                  }
                  showToast(d.noteAddedOk);
                  renderSnippets();
                }).catch(function (err) {
                  showToast(err && err.message ? err.message : 'Error');
                });
              });
              noteActions.appendChild(noteSubmitBtn);
              detailPanel.appendChild(noteActions);
            }

            card.appendChild(detailPanel);
          }

          elList.appendChild(card);
        });
      }

      function triggerExport(format) {
        var d = dict();
        var qs = buildFilterQueryString({ format: format, lang: state.lang });
        var headers = {};
        var token = getToken();
        if (token) headers['X-Sidecar-Token'] = token;
        return fetch('/api/export' + qs, { headers: headers })
          .then(function (res) {
            if (!res.ok) {
              return res.json().catch(function () { return {}; }).then(function (data) {
                throw new Error(data.error || ('HTTP ' + res.status));
              });
            }
            return res.text();
          })
          .then(function (text) {
            var ext = format === 'json' ? 'json' : 'md';
            var mime = format === 'json' ? 'application/json;charset=utf-8' : 'text/markdown;charset=utf-8';
            var filename = 'coding-rewind-export.' + ext;
            if (typeof Blob === 'function' && window.URL && typeof window.URL.createObjectURL === 'function') {
              var blob = new Blob([text], { type: mime });
              var url = window.URL.createObjectURL(blob);
              var link = document.createElement('a');
              link.href = url;
              link.download = filename;
              document.body.appendChild(link);
              link.click();
              link.remove();
              setTimeout(function () {
                try { window.URL.revokeObjectURL(url); } catch (_) {}
              }, 1000);
            }
            showToast(format === 'json' ? d.exportedJsonOk : d.exportedMdOk);
          })
          .catch(function (err) {
            showToast(err && err.message ? err.message : 'Error');
          });
      }

      function handleImportText(rawText) {
        var d = dict();
        var parsed;
        try {
          parsed = JSON.parse(String(rawText || ''));
        } catch (_) {
          showToast(d.importInvalidJson);
          return Promise.resolve();
        }
        return apiFetch('/api/import', {
          method: 'POST',
          body: JSON.stringify(parsed)
        }).then(function (res) {
          var msg = d.importSummary
            .replace('{imported}', String(res.imported || 0))
            .replace('{skipped}', String(res.skipped || 0));
          showToast(msg);
          return loadAll();
        }).catch(function (err) {
          showToast(err && err.message ? err.message : 'Error');
        });
      }

      function loadAll(opts) {
        var isBackground = Boolean(opts && opts.background);
        return apiFetch('/api/health')
          .then(function (healthData) {
            state.health = healthData || { cdp: { connected: false }, readOnly: false };
            if (!state.scopeInitialized) {
              state.scope = getActiveConversationId() ? 'current' : 'all';
              state.scopeInitialized = true;
            }
            if (isReadOnlyMode()) {
              state.editingId = null;
              state.editDraft = null;
              state.deletingId = null;
            }
            renderLabels();
            renderHealth();
          })
          .catch(function () {})
          .then(function () {
            return apiFetch('/api/places')
              .then(function (placesData) {
                if (placesData && Array.isArray(placesData.places)) {
                  state.places = placesData.places;
                }
              })
              .catch(function () {});
          })
          .then(function () {
            return apiFetch('/api/settings')
              .then(function (settingsData) {
                if (settingsData && settingsData.settings && typeof settingsData.settings === 'object') {
                  state.settings = {
                    canvasButtonsEnabled: Boolean(settingsData.settings.canvasButtonsEnabled),
                    showOnUser: settingsData.settings.showOnUser !== false,
                    showOnAssistant: settingsData.settings.showOnAssistant !== false,
                    defaultColor: normalizeColor(settingsData.settings.defaultColor) || 'amber'
                  };
                  renderSettingsPanel();
                }
              })
              .catch(function () {});
          })
          .then(function () {
            return apiFetch('/api/snippets' + buildFilterQueryString());
          })
          .then(function (data) {
            state.snippets = Array.isArray(data && data.snippets) ? data.snippets : [];
            if (data && typeof data.readOnly === 'boolean') {
              state.health.readOnly = data.readOnly;
            }
            if (data && data.counts && typeof data.counts === 'object') {
              state.counts = {
                current: Number(data.counts.current) || 0,
                all: Number(data.counts.all) || 0
              };
            } else {
              var len = state.snippets.length;
              state.counts = {
                current: state.scope === 'current' ? len : state.counts.current,
                all: state.scope === 'all' ? len : Math.max(state.counts.all, len)
              };
            }
            renderLabels();
            renderHealth();
            if (!(isBackground && isUserEditing())) {
              renderSnippets();
            }
          })
          .catch(function (err) {
            if (!isBackground) {
              showToast(err && err.message ? err.message : 'Error');
            }
          });
      }

      elSetupToggle.addEventListener('click', function () {
        state.setupOpen = !state.setupOpen;
        renderHealth();
      });

      elStatusBadge.addEventListener('click', function () {
        if (!(state.health && state.health.cdp && state.health.cdp.connected)) {
          state.setupOpen = !state.setupOpen;
          renderHealth();
        }
      });

      elCopyCmdBtn.addEventListener('click', function () {
        copyTextSafe(elManualCmd.textContent || '').then(function (ok) {
          showToast(ok ? dict().copied : dict().copyFailed);
        });
      });

      if (elSettingsBtn) {
        elSettingsBtn.addEventListener('click', function () {
          state.settingsOpen = !state.settingsOpen;
          renderSettingsPanel();
        });
      }

      if (elSettingCanvasEnabled) {
        elSettingCanvasEnabled.addEventListener('change', function () {
          var nextVal = Boolean(elSettingCanvasEnabled.checked);
          state.settings.canvasButtonsEnabled = nextVal;
          saveSettingsPatch({ canvasButtonsEnabled: nextVal });
        });
      }

      if (elSettingShowUser) {
        elSettingShowUser.addEventListener('change', function () {
          var nextVal = Boolean(elSettingShowUser.checked);
          state.settings.showOnUser = nextVal;
          saveSettingsPatch({ showOnUser: nextVal });
        });
      }

      if (elSettingShowAssistant) {
        elSettingShowAssistant.addEventListener('change', function () {
          var nextVal = Boolean(elSettingShowAssistant.checked);
          state.settings.showOnAssistant = nextVal;
          saveSettingsPatch({ showOnAssistant: nextVal });
        });
      }

      elLangBtn.addEventListener('click', function () {
        state.lang = state.lang === 'zh-CN' ? 'en' : 'zh-CN';
        document.documentElement.lang = state.lang;
        saveLang(state.lang);
        renderLabels();
        renderHealth();
        renderSnippets();
      });

      elTabCurrent.addEventListener('click', function () {
        state.scope = 'current';
        renderLabels();
        loadAll();
      });

      elTabAll.addEventListener('click', function () {
        state.scope = 'all';
        renderLabels();
        loadAll();
      });

      elWindowBtn.addEventListener('click', function () {
        state.windowMode = state.windowMode === '72h' ? 'all' : '72h';
        renderLabels();
        loadAll();
      });

      elRefreshBtn.addEventListener('click', function () {
        loadAll();
      });

      elSearchInput.addEventListener('input', function () {
        state.query = elSearchInput.value;
        loadAll();
      });

      if (elPlaceFilter) {
        elPlaceFilter.addEventListener('change', function () {
          state.placeFilter = elPlaceFilter.value || '';
          loadAll();
        });
      }

      if (elSourceFilter) {
        elSourceFilter.addEventListener('change', function () {
          state.sourceFilter = elSourceFilter.value || '';
          loadAll();
        });
      }

      if (elStatusFilter) {
        elStatusFilter.addEventListener('change', function () {
          state.statusFilter = elStatusFilter.value || 'active';
          loadAll();
        });
      }

      if (elExportMdBtn) {
        elExportMdBtn.addEventListener('click', function () {
          triggerExport('md');
        });
      }

      if (elExportJsonBtn) {
        elExportJsonBtn.addEventListener('click', function () {
          triggerExport('json');
        });
      }

      if (elImportJsonBtn) {
        elImportJsonBtn.addEventListener('click', function () {
          if (isReadOnlyMode() || !elImportFileInput) return;
          elImportFileInput.click();
        });
      }

      if (elImportFileInput) {
        elImportFileInput.addEventListener('change', function () {
          var files = elImportFileInput.files;
          var file = files && files[0];
          if (!file) return;
          var done = function () {
            try { elImportFileInput.value = ''; } catch (_) {}
          };
          if (typeof file.text === 'function') {
            file.text().then(handleImportText).then(done, done);
          } else if (typeof FileReader === 'function') {
            var reader = new FileReader();
            reader.onload = function () {
              handleImportText(reader.result).then(done, done);
            };
            reader.readAsText(file);
          }
        });
      }

      renderLabels();
      renderHealth();
      loadAll();
      setInterval(function () {
        loadAll({ background: true });
      }, 5000);
    })();
  </script>
</body>
</html>`;
}

export async function startWebUi({
  port,
  token,
  allowUnauthenticated = false,
  version = '0.8.0',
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
  const effectiveManualCommand = manualCommand || manualLaunchCommand();
  const preloadPath = findPreloadJs(env);
  let actualPort = effectivePort;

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

  async function querySnippets(params, { defaultLimit } = {}) {
    const queryOptions = { window: params.window };
    if (params.status) queryOptions.status = params.status;
    if (params.source) queryOptions.source = params.source;
    if (params.place) queryOptions.place = params.place;
    if (params.unplaced) queryOptions.unplaced = true;
    if (params.color) queryOptions.color = params.color;
    const effectiveLimit = params.limit ?? defaultLimit;
    if (effectiveLimit !== undefined) queryOptions.limit = effectiveLimit;

    let result;
    try {
      result = params.q
        ? await cliBridge.searchSnippets(params.q, queryOptions)
        : await cliBridge.listSnippets(queryOptions);
    } catch (err) {
      if (err && typeof err.statusCode === 'number') throw err;
      throw makeHttpError(502, err?.message || 'Failed to query snippets');
    }

    const allSnippets = Array.isArray(result?.snippets) ? result.snippets : [];
    let activeConversationId = params.conversationId;
    if (!activeConversationId && host && typeof host.getActiveConversation === 'function') {
      try {
        const active = await host.getActiveConversation();
        activeConversationId = active?.conversationId || '';
      } catch {
      }
    }

    const currentSnippets = activeConversationId
      ? allSnippets
          .filter((s) => snippetMatchesConversation(s, activeConversationId))
          .sort(compareSnippetsByPosition)
      : [];
    const snippets = params.scope === 'current' ? currentSnippets : allSnippets;
    const counts = {
      current: currentSnippets.length,
      all: allSnippets.length,
    };

    return {
      snippets,
      counts,
      totalCount: allSnippets.length,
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
          const queried = await querySnippets(params, { defaultLimit: 500 });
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
            const report = await importSnippets(body, {
              existingSnippets: Array.isArray(existingResult?.snippets) ? existingResult.snippets : [],
              createSnippet: (input) => cliBridge.createSnippet(input),
            });
            await notifyMutation('snippets.changed', { imported: report.imported });
            sendJson(res, 200, { ok: true, ...report });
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

  const close = () =>
    new Promise((resolve, reject) => {
      server.close((err) => (err ? reject(err) : resolve()));
    });

  close.port = actualPort;
  close.url = baseUrl;
  close.server = server;
  close.close = close;

  return close;
}
