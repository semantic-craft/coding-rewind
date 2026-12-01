// SPDX-License-Identifier: MIT

import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import {
  buildPromptForSnippet,
  buildQuoteForSnippet,
  buildSnippetJumpTarget,
  compareSnippetsByPosition,
  normalizeMessageRole,
  parseAntigravitySessionId,
} from './cli-bridge.mjs';
import { findPreloadJs, manualLaunchCommand } from './paths.mjs';

const MAX_BODY_BYTES = 2 * 1024 * 1024;
const MAX_TEXT_BYTES = 262144;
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

function safeDecodeParam(raw) {
  try {
    return decodeURIComponent(raw);
  } catch {
    const err = new Error('Invalid snippet id encoding');
    err.statusCode = 400;
    throw err;
  }
}

function assertObjectBody(body) {
  if (!body || typeof body !== 'object' || Array.isArray(body)) {
    const err = new Error('Request body must be a JSON object');
    err.statusCode = 400;
    throw err;
  }
  return body;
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
  const err = new Error(`Invalid ${fieldName}`);
  err.statusCode = 400;
  throw err;
}

function parseOptionalRole(value) {
  if (value === undefined || value === null) return undefined;
  if (typeof value === 'string' && !value.trim()) return undefined;
  const role = normalizeMessageRole(value);
  if (!role) {
    const err = new Error('Invalid role');
    err.statusCode = 400;
    throw err;
  }
  return role;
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

function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    const chunks = [];
    let total = 0;
    let settled = false;

    req.on('data', (chunk) => {
      if (settled) return;
      total += chunk.length;
      if (total > MAX_BODY_BYTES) {
        settled = true;
        const err = new Error('Payload Too Large');
        err.statusCode = 413;
        reject(err);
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
        const err = new Error('Invalid JSON body');
        err.statusCode = 400;
        reject(err);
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
      padding: 12px 14px 10px;
      border-bottom: 1px solid var(--border-line);
      background: var(--surface);
      display: flex; align-items: center; justify-content: space-between; gap: 8px;
    }
    .brand { display: flex; align-items: center; gap: 8px; font-size: 14px; font-weight: 700; }
    .brand-icon {
      width: 22px; height: 22px; border-radius: 6px;
      background: linear-gradient(135deg, #2563eb, #06b6d4);
      color: #fff; display: inline-flex; align-items: center; justify-content: center;
      font-size: 11px; font-weight: 800;
    }
    .version-tag {
      font-size: 10.5px; font-weight: 600; color: var(--muted);
      padding: 1px 6px; border-radius: 999px; border: 1px solid var(--border-line);
    }
    .header-right { display: flex; align-items: center; gap: 6px; min-width: 0; }
    .status-badge {
      display: inline-flex; align-items: center; gap: 5px;
      padding: 3px 9px; border-radius: 999px; font-size: 11px; font-weight: 600;
      border: 1px solid var(--border-line); background: var(--surface-elevated);
      color: var(--muted); cursor: pointer; max-width: 170px;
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
    .cmd-box {
      display: flex; align-items: center; gap: 6px; padding: 6px 8px;
      border-radius: 7px; background: var(--bg); border: 1px solid var(--border-line);
      font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 11px; color: var(--fg);
    }
    .cmd-text { flex: 1; word-break: break-all; }
    .controls { padding: 10px 14px 8px; display: flex; flex-direction: column; gap: 8px; }
    .tabs-row { display: flex; align-items: center; gap: 6px; }
    .tabs {
      flex: 1; display: flex; gap: 4px; background: var(--surface);
      padding: 3px; border-radius: 9px; border: 1px solid var(--border-line);
    }
    .tab {
      flex: 1; padding: 5px 8px; border-radius: 6px; border: none;
      background: transparent; color: var(--muted); font-size: 12px; font-weight: 600;
      cursor: pointer;
    }
    .tab.active { background: var(--accent-soft); color: var(--accent); }
    .search-row { display: flex; gap: 6px; }
    .search-input {
      flex: 1; padding: 7px 10px; border-radius: 8px;
      border: 1px solid var(--border-line); background: var(--surface);
      color: var(--fg); font-size: 12.5px; outline: none;
    }
    .search-input:focus { border-color: var(--accent); }
    .list {
      flex: 1; overflow-y: auto; padding: 4px 14px 16px;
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
    .card-actions { display: flex; flex-wrap: wrap; gap: 6px; margin-top: 2px; }
    .btn {
      padding: 4px 9px; border-radius: 7px; font-size: 11.5px; font-weight: 600;
      border: 1px solid var(--border-line); background: var(--surface-elevated);
      color: var(--fg); cursor: pointer;
    }
    .btn:hover:not(:disabled) { border-color: var(--accent); color: var(--accent); }
    .btn:disabled { opacity: 0.45; cursor: not-allowed; }
    .btn-primary { background: var(--accent); border-color: var(--accent); color: #fff; }
    .btn-primary:hover:not(:disabled) { filter: brightness(1.08); color: #fff; }
    .empty {
      text-align: center; padding: 44px 18px; color: var(--muted);
      display: flex; flex-direction: column; align-items: center; gap: 6px;
    }
    .empty-title { font-size: 13.5px; font-weight: 600; color: var(--fg); }
    .toast {
      position: fixed; left: 50%; bottom: 20px; transform: translate(-50%, 8px);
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
        <button type="button" class="status-badge" id="statusBadge">
          <span class="dot"></span>
          <span id="statusText"></span>
        </button>
        <button type="button" class="btn" id="langBtn"></button>
      </div>
    </header>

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
    </section>

    <main class="list" id="snippetList"></main>
  </div>

  <div class="toast" id="toast" role="status"></div>

  <script>
    (function () {
      'use strict';

      var LANG_STORAGE_KEY = 'coding-rewind-pane-lang';

      var I18N = {
        'zh-CN': {
          connected: '已连接主窗口',
          browseOnly: '仅浏览',
          setupToggleClosed: '▸ 如何开启精准跳转与插入输入框？',
          setupToggleOpen: '▾ 如何开启精准跳转与插入输入框？',
          setupDesc: '未检测到 Antigravity 调试端口时可正常浏览、复制或发起新对话。该调试端口可与 agy-powertools 自动共享，无需额外配置。如需“跳到原消息”与直接写入输入框，请以此命令启动：',
          copyCmd: '复制命令',
          copied: '已复制到剪贴板',
          copyFailed: '复制失败',
          tabCurrent: '本会话',
          tabAll: '全部片段',
          win72h: '近 72h',
          winAll: '全部时间',
          searchPlaceholder: '搜索标题、关键词、上下文或原文…',
          refresh: '刷新',
          jump: '跳到原消息',
          quote: '引用到输入框',
          newChat: '新开对话',
          copyVerbatim: '复制原文',
          expand: '展开全文',
          collapse: '收起',
          emptyTitle: '暂无片段',
          emptyDesc: '在浏览器或桌面端划词暂存片段后将在此处显示。',
          noMatchTitle: '未找到匹配片段',
          noMatchDesc: '尝试切换时间窗或调整搜索关键词。',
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
          setupToggleClosed: '▸ Enable jump & quote via debug port?',
          setupToggleOpen: '▾ Enable jump & quote via debug port?',
          setupDesc: 'Browse, copy, and start new chats anytime. This debug port is automatically shared with agy-powertools. To enable Jump to Message and direct input insertion, launch Antigravity with:',
          copyCmd: 'Copy',
          copied: 'Copied to clipboard',
          copyFailed: 'Copy failed',
          tabCurrent: 'This Chat',
          tabAll: 'All Snippets',
          win72h: 'Last 72h',
          winAll: 'All Time',
          searchPlaceholder: 'Search title, keywords, context, or text…',
          refresh: 'Refresh',
          jump: 'Jump',
          quote: 'Insert Quote',
          newChat: 'New Chat',
          copyVerbatim: 'Copy Verbatim',
          expand: 'Expand',
          collapse: 'Collapse',
          emptyTitle: 'No snippets yet',
          emptyDesc: 'Clip highlights from your browser or desktop chats to see them here.',
          noMatchTitle: 'No matching snippets',
          noMatchDesc: 'Try expanding the time window or changing your search.',
          statusReady: 'Ready',
          statusPending: 'Pending',
          statusSynth: 'Synthesized',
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
        query: '',
        snippets: [],
        health: { cdp: { connected: false } },
        setupOpen: false,
        expandedIds: {},
        scopeInitialized: false
      };

      var elStatusBadge = document.getElementById('statusBadge');
      var elStatusText = document.getElementById('statusText');
      var elLangBtn = document.getElementById('langBtn');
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
      var elList = document.getElementById('snippetList');
      var elToast = document.getElementById('toast');
      var toastTimer = null;

      function dict() {
        return I18N[state.lang] || I18N['zh-CN'];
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
        }, 2300);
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

      function renderLabels() {
        var d = dict();
        elLangBtn.textContent = d.langSwitch;
        elSetupToggle.textContent = state.setupOpen ? d.setupToggleOpen : d.setupToggleClosed;
        elSetupToggle.setAttribute('aria-expanded', state.setupOpen ? 'true' : 'false');
        elSetupDesc.textContent = d.setupDesc;
        elCopyCmdBtn.textContent = d.copyCmd;
        elTabCurrent.textContent = d.tabCurrent;
        elTabAll.textContent = d.tabAll;
        elWindowBtn.textContent = state.windowMode === 'all' ? d.winAll : d.win72h;
        elSearchInput.placeholder = d.searchPlaceholder;
        elRefreshBtn.textContent = d.refresh;
        elTabCurrent.classList.toggle('active', state.scope === 'current');
        elTabAll.classList.toggle('active', state.scope === 'all');
      }

      function renderHealth() {
        var d = dict();
        var cdpConnected = Boolean(state.health && state.health.cdp && state.health.cdp.connected);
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

      function renderSnippets() {
        var d = dict();
        elList.textContent = '';
        if (!state.snippets || state.snippets.length === 0) {
          var empty = document.createElement('div');
          empty.className = 'empty';
          var et = document.createElement('div');
          et.className = 'empty-title';
          et.textContent = state.query.trim() ? d.noMatchTitle : d.emptyTitle;
          var ed = document.createElement('div');
          ed.textContent = state.query.trim() ? d.noMatchDesc : d.emptyDesc;
          empty.appendChild(et);
          empty.appendChild(ed);
          elList.appendChild(empty);
          return;
        }

        var cdpConnected = Boolean(state.health && state.health.cdp && state.health.cdp.connected);
        var items = state.snippets.slice();
        if (state.scope === 'current') {
          items.sort(compareByPosition);
        } else {
          items.sort(compareByCreatedAtDesc);
        }

        items.forEach(function (s) {
          var anchor = extractAnchor(s);
          var card = document.createElement('article');
          card.className = 'card';
          if (s.id) card.setAttribute('data-snippet-id', String(s.id));

          var meta = document.createElement('div');
          meta.className = 'card-meta';

          var statusPill = document.createElement('span');
          var statusClass = s.status === 'pending' ? 'pill-pending' : 'pill-ready';
          statusPill.className = 'pill ' + statusClass;
          statusPill.textContent =
            s.status === 'pending'
              ? d.statusPending
              : (s.status === 'synthesized' ? d.statusSynth : d.statusReady);
          meta.appendChild(statusPill);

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
          copyBtn.textContent = d.copyVerbatim;
          copyBtn.addEventListener('click', function () {
            copyTextSafe(s.verbatimText || '').then(function (ok) {
              showToast(ok ? d.copied : d.copyFailed);
            });
          });
          actions.appendChild(copyBtn);

          if ((s.verbatimText || '').length > 180) {
            var expandBtn = document.createElement('button');
            expandBtn.type = 'button';
            expandBtn.className = 'btn';
            expandBtn.textContent = expanded ? d.collapse : d.expand;
            expandBtn.addEventListener('click', function () {
              state.expandedIds[s.id] = !expanded;
              renderSnippets();
            });
            actions.appendChild(expandBtn);
          }

          card.appendChild(actions);
          elList.appendChild(card);
        });
      }

      function loadAll() {
        return apiFetch('/api/health')
          .then(function (healthData) {
            state.health = healthData || { cdp: { connected: false } };
            if (!state.scopeInitialized) {
              state.scope = getActiveConversationId() ? 'current' : 'all';
              state.scopeInitialized = true;
            }
            renderLabels();
            renderHealth();
          })
          .catch(function () {})
          .then(function () {
            var convId = getActiveConversationId();
            var qs =
              '?q=' + encodeURIComponent(state.query.trim()) +
              '&scope=' + encodeURIComponent(state.scope) +
              '&window=' + encodeURIComponent(state.windowMode) +
              (convId ? '&conversationId=' + encodeURIComponent(convId) : '');
            return apiFetch('/api/snippets' + qs);
          })
          .then(function (data) {
            state.snippets = Array.isArray(data && data.snippets) ? data.snippets : [];
            renderSnippets();
          })
          .catch(function (err) {
            showToast(err && err.message ? err.message : 'Error');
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

      elRefreshBtn.addEventListener('click', loadAll);
      elSearchInput.addEventListener('input', function () {
        state.query = elSearchInput.value;
        loadAll();
      });

      renderLabels();
      renderHealth();
      loadAll();
      setInterval(loadAll, 5000);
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

  async function resolveSnippet(body) {
    if (body.snippet && typeof body.snippet === 'object' && !Array.isArray(body.snippet)) {
      return body.snippet;
    }
    if (typeof body.id === 'string' && body.id.trim()) {
      if (!cliBridge || typeof cliBridge.getSnippet !== 'function') {
        const err = new Error('CLI bridge unavailable');
        err.statusCode = 503;
        throw err;
      }
      try {
        const snippet = await cliBridge.getSnippet(body.id.trim());
        if (!snippet || typeof snippet !== 'object') {
          const err = new Error('Snippet not found');
          err.statusCode = 404;
          throw err;
        }
        return snippet;
      } catch (cause) {
        if (cause && typeof cause.statusCode === 'number') throw cause;
        const notFound = isSnippetNotFoundError(cause);
        const err = new Error(cause?.message || (notFound ? 'Snippet not found' : 'Failed to load snippet'));
        err.statusCode = notFound ? 404 : 502;
        throw err;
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
            manualCommand: effectiveManualCommand,
          });
          return;
        }

        if (method === 'GET' && pathname === '/api/snippets') {
          if (!cliBridge) {
            sendJson(res, 503, { ok: false, error: 'CLI bridge unavailable' });
            return;
          }
          const q = (url.searchParams.get('q') || '').trim();
          const scope = (url.searchParams.get('scope') || 'all').trim().toLowerCase();
          const win = (url.searchParams.get('window') || '72h').trim();
          const explicitConvId = (url.searchParams.get('conversationId') || '').trim();

          let result;
          try {
            result = q
              ? await cliBridge.searchSnippets(q, { window: win })
              : await cliBridge.listSnippets({ window: win });
          } catch (err) {
            sendJson(res, 502, { ok: false, error: err?.message || 'Failed to query snippets' });
            return;
          }

          let snippets = Array.isArray(result?.snippets) ? result.snippets : [];
          let activeConversationId = explicitConvId;
          if (!activeConversationId && host && typeof host.getActiveConversation === 'function') {
            try {
              const active = await host.getActiveConversation();
              activeConversationId = active?.conversationId || '';
            } catch {
            }
          }

          const totalCount = snippets.length;
          if (scope === 'current') {
            snippets = activeConversationId
              ? snippets
                  .filter((s) => snippetMatchesConversation(s, activeConversationId))
                  .sort(compareSnippetsByPosition)
              : [];
          }

          sendJson(res, 200, {
            ok: true,
            snippets,
            totalCount,
            filteredCount: snippets.length,
            scope: scope === 'current' ? 'current' : 'all',
            activeConversationId,
            resolution: result?.resolution ?? null,
            pendingOutboxCount: Number(result?.pendingOutboxCount || 0),
          });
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
            if (isSnippetNotFoundError(err)) {
              sendJson(res, 404, { ok: false, error: err?.message || 'Snippet not found' });
            } else {
              sendJson(res, 502, { ok: false, error: err?.message || 'Failed to load snippet' });
            }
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
