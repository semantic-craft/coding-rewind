#!/usr/bin/env node
// SPDX-License-Identifier: MIT

import { execFile, spawn } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import https from 'node:https';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { promisify } from 'node:util';

import {
  captureSanitizedCdpFailure,
  redactText,
  resolveArtifactDir,
  resolveChromeBinary,
} from './e2e_failure_capture.mjs';

const execFileAsync = promisify(execFile);

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const REPO_ROOT = path.resolve(__dirname, '..', '..');
const JSON_MODE = process.argv.includes('--json');
const ARTIFACT_DIR = resolveArtifactDir();
const suiteSecrets = [];

const CONV_A_ID = '11111111-2222-4333-8444-555555555501';
const CONV_B_ID = '11111111-2222-4333-8444-555555555502';
const CONV_A_OPENING = 'Explain the architecture tradeoff for alpha storage.';
const CONV_A_PROMPT = 'How fast does canvas stashing appear in the auxiliary pane?';
const SNIPPET_A_TEXT = 'Alpha architecture uses single-writer SQLite WAL with deterministic replay.';
const SNIPPET_B_TEXT = 'Beta scroll target memo verifies cross-conversation navigation and anti-drift scroll lock.';
const CANVAS_STASH_TEXT = 'Live SSE push delivers canvas stashes to the auxiliary pane without waiting for the 30-second poll.';
const UPDATED_TITLE_A = 'Alpha Architecture Updated via UI';
const APPENDED_NOTE_TEXT = 'Browser E2E note appended directly through Aux Pane UI.';
const DESKTOP_QUOTE_TEXT = '> Desktop HUD zero-CDP quote bridge verification';

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function assert(condition, message) {
  if (!condition) {
    throw new Error(message || 'Assertion failed');
  }
}

async function waitFor(fn, { timeoutMs = 10000, intervalMs = 80, label = 'condition' } = {}) {
  const deadline = Date.now() + timeoutMs;
  let lastError = null;
  while (Date.now() < deadline) {
    try {
      const value = await fn();
      if (value) return value;
    } catch (err) {
      lastError = err;
    }
    await sleep(intervalMs);
  }
  const suffix = lastError ? ` (last error: ${lastError.message || String(lastError)})` : '';
  throw new Error(`Timed out waiting for ${label} after ${timeoutMs}ms${suffix}`);
}

function resolveCliBinary() {
  const candidates = [];
  if (typeof process.env.CODING_REWIND_E2E_CLI_BIN === 'string' && process.env.CODING_REWIND_E2E_CLI_BIN.trim()) {
    candidates.push(path.resolve(process.env.CODING_REWIND_E2E_CLI_BIN.trim()));
  }
  candidates.push(path.join(REPO_ROOT, '.build', 'out', 'Products', 'Debug', 'coding-rewind'));
  candidates.push(path.join(REPO_ROOT, '.build', 'debug', 'coding-rewind'));
  for (const candidate of candidates) {
    try {
      fs.accessSync(candidate, fs.constants.X_OK);
      return candidate;
    } catch {
    }
  }
  throw new Error(`coding-rewind CLI binary not found (checked: ${candidates.join(', ')})`);
}

function allocateLoopbackPort() {
  return new Promise((resolve, reject) => {
    const srv = net.createServer();
    srv.once('error', reject);
    srv.listen(0, '127.0.0.1', () => {
      const addr = srv.address();
      const port = typeof addr === 'object' && addr ? addr.port : 0;
      srv.close((closeErr) => {
        if (closeErr) reject(closeErr);
        else resolve(port);
      });
    });
  });
}

function resolveOfficialPreloadJs() {
  const candidates = [];
  if (typeof process.env.ANTIGRAVITY_SIDECAR_PRELOAD_JS === 'string' && process.env.ANTIGRAVITY_SIDECAR_PRELOAD_JS.trim()) {
    candidates.push(process.env.ANTIGRAVITY_SIDECAR_PRELOAD_JS.trim());
  }
  if (typeof process.env.ANTIGRAVITY_APP_DATA_DIR === 'string' && process.env.ANTIGRAVITY_APP_DATA_DIR.trim()) {
    candidates.push(
      path.join(process.env.ANTIGRAVITY_APP_DATA_DIR.trim(), 'lib', 'node_modules', 'sidecar_sdk', 'preload.js')
    );
  }
  candidates.push(path.join(os.homedir(), '.gemini', 'antigravity', 'lib', 'node_modules', 'sidecar_sdk', 'preload.js'));
  for (const candidate of candidates) {
    try {
      if (candidate && fs.existsSync(candidate) && fs.statSync(candidate).isFile()) {
        return candidate;
      }
    } catch {
    }
  }
  throw new Error(`Official sidecar preload.js not found (checked: ${candidates.join(', ')})`);
}

function writePrivateJsonAtomic(filePath, value) {
  const dir = path.dirname(filePath);
  const tempPath = path.join(dir, `.write-${crypto.randomUUID()}.tmp`);
  const payload = Buffer.from(JSON.stringify(value), 'utf8');
  let fd;
  let renamed = false;
  try {
    fd = fs.openSync(
      tempPath,
      fs.constants.O_WRONLY | fs.constants.O_CREAT | fs.constants.O_EXCL | (fs.constants.O_NOFOLLOW || 0),
      0o600
    );
    let written = 0;
    while (written < payload.length) {
      written += fs.writeSync(fd, payload, written, payload.length - written);
    }
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = undefined;
    fs.renameSync(tempPath, filePath);
    renamed = true;
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
      }
    }
    if (!renamed) {
      try {
        fs.unlinkSync(tempPath);
      } catch {
      }
    }
  }
}

function writeIsolatedTranscript(homeDir, conversationId, records) {
  const logsDir = path.join(homeDir, '.gemini', 'antigravity', 'brain', conversationId, '.system_generated', 'logs');
  fs.mkdirSync(logsDir, { recursive: true, mode: 0o700 });
  const lines = records.map((rec) => JSON.stringify(rec)).join('\n') + '\n';
  fs.writeFileSync(path.join(logsDir, 'transcript.jsonl'), lines, { encoding: 'utf8', mode: 0o600 });
}

function buildIsolatedEnv(overrides = {}) {
  const clean = { ...process.env };
  const stripKeys = [
    'CODING_REWIND_QA',
    'CODING_REWIND_DATA_DIR',
    'CODING_REWIND_MEMOS_URL',
    'CODING_REWIND_MEMOS_TOKEN',
    'CODING_REWIND_AI_ACCESS',
    'CODING_REWIND_CLI_BIN',
    'ANTIGRAVITY_USER_DATA_DIR',
    'ANTIGRAVITY_CDP_PORT_FILE',
    'AGY_BROWSER_ACTIVE_PORT_FILE',
    'ANTIGRAVITY_SIDECAR_WEB_PORT',
    'ANTIGRAVITY_SIDECAR_UI_TOKEN',
    'ANTIGRAVITY_SIDECAR_PRELOAD_JS',
    'ANTIGRAVITY_APP_DATA_DIR',
    'SIDECAR_PORT',
    'SIDECAR_TOKEN',
  ];
  for (const key of stripKeys) {
    delete clean[key];
  }
  return { ...clean, ...overrides };
}

async function runCliJson(cliBin, args, env) {
  const { stdout } = await execFileAsync(cliBin, args, {
    env,
    encoding: 'utf8',
    timeout: 20000,
    maxBuffer: 4 * 1024 * 1024,
  });
  const text = String(stdout || '').trim();
  if (!text) {
    throw new Error(`Empty stdout from coding-rewind ${args.join(' ')}`);
  }
  return JSON.parse(text);
}

async function terminateProcess(proc, { timeoutMs = 4000 } = {}) {
  if (!proc || proc.exitCode !== null || proc.signalCode !== null) {
    return;
  }
  const exited = new Promise((resolve) => {
    proc.once('exit', () => resolve());
    proc.once('close', () => resolve());
  });
  try {
    proc.kill('SIGTERM');
  } catch {
    return;
  }
  await Promise.race([exited, sleep(timeoutMs)]);
  if (proc.exitCode === null && proc.signalCode === null) {
    try {
      proc.kill('SIGKILL');
    } catch {
    }
    await Promise.race([exited, sleep(2000)]);
  }
}

async function generateSelfSignedCert(runRoot) {
  const keyPath = path.join(runRoot, 'key.pem');
  const certPath = path.join(runRoot, 'cert.pem');
  await execFileAsync(
    'openssl',
    [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-keyout',
      keyPath,
      '-out',
      certPath,
      '-days',
      '1',
      '-subj',
      '/CN=127.0.0.1',
      '-addext',
      'subjectAltName=IP:127.0.0.1',
    ],
    { timeout: 15000 }
  );
  return {
    key: fs.readFileSync(keyPath),
    cert: fs.readFileSync(certPath),
  };
}

function buildSpaPageHtml() {
  const conversationsJson = JSON.stringify({
    [CONV_A_ID]: {
      title: 'Auto Conv A',
      messages: [
        {
          role: 'user',
          stepIndex: 0,
          text: CONV_A_OPENING,
          minHeight: 120,
        },
        {
          role: 'assistant',
          stepIndex: 1,
          text: SNIPPET_A_TEXT,
          minHeight: 160,
        },
        {
          role: 'user',
          stepIndex: 2,
          text: CONV_A_PROMPT,
          minHeight: 120,
        },
        {
          role: 'assistant',
          stepIndex: 3,
          text: CANVAS_STASH_TEXT,
          minHeight: 180,
        },
      ],
    },
    [CONV_B_ID]: {
      title: 'Auto Conv B',
      messages: [
        {
          role: 'user',
          stepIndex: 0,
          text: 'Walk through the long scroll layout for conversation beta.',
          minHeight: 540,
        },
        {
          role: 'assistant',
          stepIndex: 1,
          text: 'Preliminary tall assistant response placing the target message far below the initial fold.',
          minHeight: 720,
        },
        {
          role: 'assistant',
          stepIndex: 2,
          text: SNIPPET_B_TEXT,
          minHeight: 280,
        },
        {
          role: 'user',
          stepIndex: 3,
          text: 'Follow-up turn below target to keep generous scroll slack.',
          minHeight: 560,
        },
        {
          role: 'assistant',
          stepIndex: 4,
          text: 'Trailing assistant response ensuring the viewport can align target near the upper quarter.',
          minHeight: 720,
        },
      ],
    },
  });

  return `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <title>Auto Conv A - Antigravity</title>
  <style>
    * { box-sizing: border-box; }
    body { margin: 0; font-family: -apple-system, BlinkMacSystemFont, sans-serif; background: #121318; color: #f4f4f5; display: flex; height: 100vh; overflow: hidden; }
    aside { width: 220px; border-right: 1px solid #27272a; padding: 16px; display: flex; flex-direction: column; gap: 10px; background: #18181b; }
    aside a { color: #d4d4d8; text-decoration: none; padding: 8px 10px; border-radius: 6px; display: block; }
    aside a.active { background: #27272a; color: #ffffff; font-weight: 600; }
    main { flex: 1; display: flex; flex-direction: column; height: 100vh; padding: 16px; gap: 12px; }
    #viewport { height: 500px; overflow-y: auto; border: 1px solid #27272a; border-radius: 10px; padding: 16px; background: #16171d; position: relative; }
    .msg-card { border: 1px solid #2e2f38; border-radius: 10px; padding: 14px; margin-bottom: 24px; background: #1d1f27; display: flex; flex-direction: column; justify-content: space-between; }
    .msg-body { margin: 0 0 12px 0; line-height: 1.5; white-space: pre-wrap; }
    .msg-actions { display: inline-flex; align-items: center; gap: 6px; }
    .msg-actions button { background: #27272a; color: #d4d4d8; border: 1px solid #3f3f46; border-radius: 6px; padding: 4px 8px; cursor: pointer; font-size: 12px; }
    #composer { min-height: 76px; border: 1px solid #3f3f46; border-radius: 8px; padding: 10px; background: #18181b; color: #f4f4f5; outline: none; white-space: pre-wrap; }
  </style>
</head>
<body>
  <aside id="sidebar">
    <a href="/c/${CONV_A_ID}" data-conv-link="${CONV_A_ID}">Auto Conv A</a>
    <a href="/c/${CONV_B_ID}" data-conv-link="${CONV_B_ID}">Auto Conv B</a>
  </aside>
  <main id="root">
    <div id="viewport" data-testid="autoscroll-viewport"></div>
    <div id="composer" contenteditable="true" role="textbox" aria-label="输入消息" data-agy-original-aria-label="Message input"></div>
  </main>
  <script>
    (function () {
      var CONVERSATIONS = ${conversationsJson};
      var DEFAULT_CONV_ID = ${JSON.stringify(CONV_A_ID)};
      var viewport = document.getElementById('viewport');
      var composer = document.getElementById('composer');
      var sidebar = document.getElementById('sidebar');

      window.__lastPasteText = '';
      window.__pasteCount = 0;

      composer.addEventListener('paste', function (ev) {
        var text = ev.clipboardData ? ev.clipboardData.getData('text/plain') : '';
        if (text) {
          ev.preventDefault();
          window.__lastPasteText = text;
          window.__pasteCount += 1;
          composer.textContent = (composer.textContent || '') + text;
        }
      });

      function currentConvId() {
        var m = /^\\/c\\/([a-zA-Z0-9_-]+)/.exec(window.location.pathname || '');
        return m && CONVERSATIONS[m[1]] ? m[1] : DEFAULT_CONV_ID;
      }

      function createActionButton(cnLabel, origLabel, text) {
        var btn = document.createElement('button');
        btn.type = 'button';
        btn.setAttribute('aria-label', cnLabel);
        btn.setAttribute('data-agy-original-aria-label', origLabel);
        btn.textContent = text;
        return btn;
      }

      function renderConversation(convId) {
        var conv = CONVERSATIONS[convId] || CONVERSATIONS[DEFAULT_CONV_ID];
        document.title = conv.title + ' - Antigravity';
        var links = sidebar.querySelectorAll('a[data-conv-link]');
        for (var k = 0; k < links.length; k += 1) {
          links[k].classList.toggle('active', links[k].getAttribute('data-conv-link') === convId);
        }
        viewport.textContent = '';

        var spacer = document.createElement('div');
        spacer.id = 'layout-shift-spacer';
        spacer.style.height = '0px';
        viewport.appendChild(spacer);

        for (var i = 0; i < conv.messages.length; i += 1) {
          var item = conv.messages[i];
          var card = document.createElement('div');
          card.className = 'msg-card';
          card.setAttribute('data-testid', item.role === 'user' ? 'user-input-step' : 'agent-response');
          card.setAttribute('data-step-index', String(item.stepIndex));
          card.style.minHeight = String(item.minHeight) + 'px';

          var body = document.createElement('p');
          body.className = 'msg-body';
          body.textContent = item.text;
          card.appendChild(body);

          var bar = document.createElement('div');
          bar.className = 'msg-actions';
          if (item.role === 'user') {
            bar.setAttribute('data-testid', 'user-message-actions');
            bar.appendChild(createActionButton('复制', 'Copy', 'Copy'));
          } else {
            bar.setAttribute('data-testid', 'assistant-message-actions');
            bar.appendChild(createActionButton('回答不错', 'Good response', 'Good'));
            bar.appendChild(createActionButton('回答不佳', 'Bad response', 'Bad'));
            bar.appendChild(createActionButton('复制', 'Copy', 'Copy'));
          }
          card.appendChild(bar);
          viewport.appendChild(card);
        }
        viewport.scrollTop = 0;
      }

      window.__triggerLayoutShift = function (deltaPx, resetScrollTop) {
        var spacer = document.getElementById('layout-shift-spacer');
        if (spacer) {
          var prev = parseInt(spacer.style.height || '0', 10) || 0;
          spacer.style.height = String(prev + (Number(deltaPx) || 0)) + 'px';
        }
        if (typeof resetScrollTop === 'number') {
          viewport.scrollTop = resetScrollTop;
        }
      };

      var links = sidebar.querySelectorAll('a[data-conv-link]');
      for (var i = 0; i < links.length; i += 1) {
        (function (link) {
          link.addEventListener('click', function (ev) {
            ev.preventDefault();
            var convId = link.getAttribute('data-conv-link');
            window.history.pushState({}, '', '/c/' + convId);
            renderConversation(convId);
          });
        })(links[i]);
      }

      window.addEventListener('popstate', function () {
        renderConversation(currentConvId());
      });

      renderConversation(currentConvId());
    })();
  </script>
</body>
</html>`;
}

async function startHttpsAntigravityServer(certBundle) {
  const html = buildSpaPageHtml();
  const sockets = new Set();
  const server = https.createServer(
    { key: certBundle.key, cert: certBundle.cert },
    (req, res) => {
      const url = new URL(req.url || '/', 'https://127.0.0.1');
      if (url.pathname === '/favicon.ico') {
        res.writeHead(204);
        res.end();
        return;
      }
      res.writeHead(200, {
        'Content-Type': 'text/html; charset=utf-8',
        'Cache-Control': 'no-store',
        'Content-Length': Buffer.byteLength(html, 'utf8'),
      });
      res.end(html);
    }
  );
  server.on('connection', (sock) => {
    sockets.add(sock);
    sock.on('close', () => sockets.delete(sock));
  });
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => {
      server.removeListener('error', reject);
      resolve();
    });
  });
  const addr = server.address();
  const port = typeof addr === 'object' && addr ? addr.port : 0;
  return {
    port,
    close: async () => {
      for (const sock of sockets) {
        try {
          sock.destroy();
        } catch {
        }
      }
      await new Promise((resolve) => server.close(() => resolve()));
    },
  };
}

function buildSidecarHostHtml() {
  return `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <title>Antigravity Official Sidecar Host</title>
</head>
<body style="margin:0;padding:0;background:#0f1117;">
  <iframe id="sidecarFrame" style="width:420px;height:820px;border:0;display:block;"></iframe>
  <script>
    (function () {
      var params = new URLSearchParams(window.location.search);
      var src = params.get('src') || '';
      var frame = document.getElementById('sidecarFrame');
      window.__hostMessages = [];
      window.addEventListener('message', function (ev) {
        var data = ev && ev.data;
        if (data && typeof data === 'object' && typeof data.type === 'string') {
          window.__hostMessages.push({
            type: data.type,
            payload: data.payload === undefined ? null : data.payload,
          });
        }
      });
      window.__pushWorkspaceUris = function (uris) {
        if (!frame || !frame.contentWindow) return false;
        frame.contentWindow.postMessage(
          {
            type: 'workspace-change',
            payload: { workspaceUris: Array.isArray(uris) ? uris : [] },
          },
          '*'
        );
        return true;
      };
      if (/^http:\\/\\/127\\.0\\.0\\.1:\\d+\\//.test(src)) {
        frame.src = src;
      }
    })();
  </script>
</body>
</html>`;
}

async function startSidecarHostServer() {
  const html = buildSidecarHostHtml();
  const sockets = new Set();
  const server = http.createServer((req, res) => {
    const url = new URL(req.url || '/', 'http://127.0.0.1');
    if (url.pathname === '/favicon.ico') {
      res.writeHead(204);
      res.end();
      return;
    }
    res.writeHead(200, {
      'Content-Type': 'text/html; charset=utf-8',
      'Cache-Control': 'no-store',
      'Content-Length': Buffer.byteLength(html, 'utf8'),
    });
    res.end(html);
  });
  server.on('connection', (sock) => {
    sockets.add(sock);
    sock.on('close', () => sockets.delete(sock));
  });
  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => {
      server.removeListener('error', reject);
      resolve();
    });
  });
  const addr = server.address();
  const port = typeof addr === 'object' && addr ? addr.port : 0;
  return {
    port,
    close: async () => {
      for (const sock of sockets) {
        try {
          sock.destroy();
        } catch {
        }
      }
      await new Promise((resolve) => server.close(() => resolve()));
    },
  };
}

function connectCdpSocket(wsUrl, { timeoutMs = 8000 } = {}) {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(wsUrl);
    const pending = new Map();
    const listeners = new Set();
    let seq = 0;
    let settled = false;

    const timer = setTimeout(() => {
      if (settled) return;
      settled = true;
      try {
        socket.close();
      } catch {
      }
      reject(new Error(`CDP socket timeout connecting to ${wsUrl}`));
    }, timeoutMs);

    const rejectAll = (reason) => {
      for (const entry of pending.values()) {
        clearTimeout(entry.timer);
        entry.reject(new Error(reason));
      }
      pending.clear();
    };

    socket.addEventListener('error', () => {
      if (!settled) {
        settled = true;
        clearTimeout(timer);
        reject(new Error(`CDP socket error connecting to ${wsUrl}`));
      }
    });

    socket.addEventListener('close', () => {
      rejectAll('CDP socket closed');
    });

    socket.addEventListener('message', (event) => {
      let msg;
      try {
        msg = JSON.parse(typeof event.data === 'string' ? event.data : String(event.data));
      } catch {
        return;
      }
      if (msg && msg.id !== undefined && pending.has(msg.id)) {
        const entry = pending.get(msg.id);
        clearTimeout(entry.timer);
        pending.delete(msg.id);
        if (msg.error) {
          entry.reject(new Error(msg.error.message || 'CDP command failed'));
        } else {
          entry.resolve(msg.result);
        }
        return;
      }
      for (const fn of listeners) {
        try {
          fn(msg);
        } catch {
        }
      }
    });

    socket.addEventListener('open', () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve({
        onEvent(fn) {
          listeners.add(fn);
          return () => listeners.delete(fn);
        },
        send(method, params = {}, callTimeoutMs = 15000) {
          if (socket.readyState !== WebSocket.OPEN) {
            return Promise.reject(new Error('CDP socket is not open'));
          }
          return new Promise((res, rej) => {
            const id = ++seq;
            const callTimer = setTimeout(() => {
              pending.delete(id);
              rej(new Error(`CDP timeout: ${method}`));
            }, callTimeoutMs);
            pending.set(id, { resolve: res, reject: rej, timer: callTimer });
            socket.send(JSON.stringify({ id, method, params }));
          });
        },
        async evalValue(expression, contextId) {
          const params = {
            expression,
            awaitPromise: true,
            returnByValue: true,
          };
          if (typeof contextId === 'number') {
            params.contextId = contextId;
          }
          const result = await this.send('Runtime.evaluate', params);
          if (result?.exceptionDetails) {
            const detail =
              result.exceptionDetails.exception?.description ||
              result.exceptionDetails.text ||
              'Evaluation exception';
            throw new Error(`Page eval error: ${detail}`);
          }
          return result?.result?.value;
        },
        close() {
          rejectAll('CDP socket closed');
          try {
            socket.close();
          } catch {
          }
        },
      });
    });
  });
}

async function listCdpTargets(cdpPort) {
  const res = await fetch(`http://127.0.0.1:${cdpPort}/json/list`, {
    signal: AbortSignal.timeout(5000),
  });
  if (!res.ok) {
    throw new Error(`CDP /json/list HTTP ${res.status}`);
  }
  return res.json();
}

function attachConsoleRecorder(pageClient, consoleLogs) {
  if (!pageClient || !Array.isArray(consoleLogs)) return;
  pageClient.onEvent((msg) => {
    if (msg?.method === 'Runtime.consoleAPICalled') {
      const params = msg.params || {};
      const args = Array.isArray(params.args)
        ? params.args.map((a) => (a?.value !== undefined ? String(a.value) : a?.description || a?.type || '')).join(' ')
        : '';
      consoleLogs.push({ type: params.type || 'log', text: args.slice(0, 500) });
      if (consoleLogs.length > 80) consoleLogs.splice(0, consoleLogs.length - 80);
    } else if (msg?.method === 'Runtime.exceptionThrown') {
      const detail = msg.params?.exceptionDetails?.exception?.description || msg.params?.exceptionDetails?.text || 'exception';
      consoleLogs.push({ type: 'exception', text: String(detail).slice(0, 500) });
      if (consoleLogs.length > 80) consoleLogs.splice(0, consoleLogs.length - 80);
    }
  });
}

async function openTabAndConnect(browserClient, cdpPort, url, consoleLogs = null) {
  const created = await browserClient.send('Target.createTarget', { url });
  const targetId = created.targetId;
  const target = await waitFor(
    async () => {
      const targets = await listCdpTargets(cdpPort);
      return targets.find((t) => t.id === targetId && t.webSocketDebuggerUrl);
    },
    { timeoutMs: 8000, intervalMs: 60, label: `CDP target ${targetId}` }
  );
  const pageClient = await connectCdpSocket(target.webSocketDebuggerUrl);
  attachConsoleRecorder(pageClient, consoleLogs);
  const contexts = new Map();
  pageClient.onEvent((msg) => {
    if (msg?.method === 'Runtime.executionContextCreated' && msg.params?.context) {
      contexts.set(msg.params.context.id, msg.params.context);
    } else if (msg?.method === 'Runtime.executionContextDestroyed') {
      contexts.delete(msg.params?.executionContextId);
    } else if (msg?.method === 'Runtime.executionContextsCleared') {
      contexts.clear();
    }
  });
  await pageClient.send('Page.enable');
  await pageClient.send('Runtime.enable');
  await waitFor(
    () => pageClient.evalValue(`document.readyState === 'complete'`),
    { timeoutMs: 10000, intervalMs: 80, label: `document load for ${url}` }
  );
  return { targetId, client: pageClient, contexts };
}

async function connectIframeClient(parentTab, cdpPort, iframeOrigin) {
  let dedicatedSocket = null;
  const resolved = await waitFor(
    async () => {
      for (const ctx of parentTab.contexts.values()) {
        if (ctx?.origin === iframeOrigin && ctx?.auxData?.isDefault === true) {
          return { mode: 'context', contextId: ctx.id };
        }
      }
      const targets = await listCdpTargets(cdpPort);
      const iframeTarget = targets.find(
        (t) =>
          t.type === 'iframe' &&
          typeof t.url === 'string' &&
          t.url.startsWith(iframeOrigin) &&
          t.webSocketDebuggerUrl
      );
      if (iframeTarget) {
        return { mode: 'target', wsUrl: iframeTarget.webSocketDebuggerUrl };
      }
      return null;
    },
    { timeoutMs: 10000, intervalMs: 60, label: `sidecar iframe execution context for ${iframeOrigin}` }
  );
  if (resolved.mode === 'target') {
    dedicatedSocket = await connectCdpSocket(resolved.wsUrl);
    await dedicatedSocket.send('Runtime.enable');
    return {
      evalValue: (expr) => dedicatedSocket.evalValue(expr),
      close: () => dedicatedSocket.close(),
    };
  }
  return {
    evalValue: (expr) => parentTab.client.evalValue(expr, resolved.contextId),
    close: () => {},
  };
}

async function closeTab(browserClient, tab) {
  if (!tab) return;
  try {
    tab.client?.close?.();
  } catch {
  }
  if (tab.targetId) {
    try {
      await browserClient.send('Target.closeTarget', { targetId: tab.targetId });
    } catch {
    }
  }
}

async function fetchMemosApi(memosUrl, memosToken, apiPath) {
  const res = await fetch(`${memosUrl}${apiPath}`, {
    headers: {
      Authorization: `Bearer ${memosToken}`,
      Accept: 'application/json',
    },
    signal: AbortSignal.timeout(5000),
  });
  const text = await res.text();
  let json = null;
  try {
    json = text ? JSON.parse(text) : null;
  } catch {
  }
  return { status: res.status, ok: res.ok, json, text };
}

async function startPaneProcess({
  dataDir,
  cliBin,
  antigravityUserDataDir,
  webPort,
  webToken,
  memosUrl,
  memosToken,
  homeDir,
  preloadJsPath,
}) {
  const overrides = {
    CODING_REWIND_DATA_DIR: dataDir,
    CODING_REWIND_MEMOS_URL: memosUrl,
    CODING_REWIND_MEMOS_TOKEN: memosToken,
    CODING_REWIND_AI_ACCESS: 'read_write',
    ANTIGRAVITY_USER_DATA_DIR: antigravityUserDataDir,
    ANTIGRAVITY_SIDECAR_WEB_PORT: String(webPort),
    ANTIGRAVITY_SIDECAR_UI_TOKEN: webToken,
  };
  if (homeDir) {
    overrides.HOME = homeDir;
  }
  if (preloadJsPath) {
    overrides.ANTIGRAVITY_SIDECAR_PRELOAD_JS = preloadJsPath;
  }
  const env = buildIsolatedEnv(overrides);
  const stderrLines = [];
  const proc = spawn(
    process.execPath,
    [
      path.join(REPO_ROOT, 'antigravity-pane', 'main.mjs'),
      '--data-dir',
      dataDir,
      '--cli-bin',
      cliBin,
    ],
    {
      cwd: REPO_ROOT,
      env,
      stdio: ['ignore', 'pipe', 'pipe'],
    }
  );
  proc.stderr.on('data', (chunk) => {
    stderrLines.push(chunk.toString('utf8'));
  });
  proc.stdout.on('data', (chunk) => {
    stderrLines.push(chunk.toString('utf8'));
  });

  await waitFor(
    async () => {
      if (proc.exitCode !== null) {
        throw new Error(`antigravity-pane exited early (${proc.exitCode}): ${stderrLines.join('')}`);
      }
      const res = await fetch(`http://127.0.0.1:${webPort}/api/health`, {
        headers: { 'X-Sidecar-Token': webToken },
        signal: AbortSignal.timeout(2000),
      });
      if (!res.ok) return false;
      return res.json();
    },
    { timeoutMs: 12000, intervalMs: 100, label: `antigravity-pane on port ${webPort}` }
  );

  return { proc, stderrLines };
}

async function runSuite() {
  const checks = [];
  const recordCheck = (name, details = {}) => {
    checks.push({ name, ok: true, ...details });
    if (!JSON_MODE) {
      console.log(`PASS [${name}] ${JSON.stringify(details)}`);
    }
  };

  const buildDir = path.join(REPO_ROOT, '.build');
  fs.mkdirSync(buildDir, { recursive: true });
  const runRoot = path.join(buildDir, `verify-pane-browser-${Date.now()}-${process.pid}`);
  fs.mkdirSync(runRoot, { recursive: true, mode: 0o700 });

  const isolatedHome = path.join(runRoot, 'home');
  fs.mkdirSync(isolatedHome, { recursive: true, mode: 0o700 });
  writeIsolatedTranscript(isolatedHome, CONV_A_ID, [
    { type: 'USER_INPUT', source: 'USER_EXPLICIT', step_index: 0, content: CONV_A_OPENING },
    { type: 'PLANNER_RESPONSE', step_index: 1, content: SNIPPET_A_TEXT },
    { type: 'USER_INPUT', source: 'USER_EXPLICIT', step_index: 2, content: CONV_A_PROMPT },
    { type: 'PLANNER_RESPONSE', step_index: 3, content: CANVAS_STASH_TEXT },
  ]);

  const dataDir = path.join(runRoot, 'data-dir');
  fs.mkdirSync(dataDir, { recursive: true, mode: 0o700 });
  const emptyAgyDir = path.join(runRoot, 'empty-agy');
  fs.mkdirSync(emptyAgyDir, { recursive: true, mode: 0o700 });
  const chromeProfileDir = path.join(runRoot, 'chrome-profile');
  fs.mkdirSync(chromeProfileDir, { recursive: true, mode: 0o700 });

  let memosProc = null;
  let memosUrl = '';
  let memosToken = '';
  let phaseAToken = '';
  let phaseBToken = '';
  let httpsServer = null;
  let sidecarHostServer = null;
  let chromeProc = null;
  let phaseAPane = null;
  let phaseBPane = null;
  let browserClient = null;
  let tab1Client = null;
  let tab2A = null;
  let tabSidecar = null;
  let iframeClient = null;
  let tab2B = null;
  let activePageCdp = null;
  const consoleLogs = [];
  const networkFailures = [];

  try {
    const cliBin = resolveCliBinary();
    const chromeBin = resolveChromeBinary();
    try {
      fs.accessSync(chromeBin, fs.constants.X_OK);
    } catch {
      throw new Error(`Chrome binary not found or not executable: ${chromeBin}`);
    }
    const officialPreloadJs = resolveOfficialPreloadJs();

    memosToken = `cr-e2e-${crypto.randomBytes(16).toString('hex')}`;
    suiteSecrets.push(memosToken);
    const memosDbPath = path.join(runRoot, 'memos.sqlite3');
    const memosReadyPath = path.join(runRoot, 'ready.json');
    const memosStderr = [];

    memosProc = spawn(
      'python3',
      [
        '-B',
        path.join(REPO_ROOT, 'verification', 'e2e', 'sqlite_memos_server.py'),
        '--port',
        '0',
        '--db',
        memosDbPath,
        '--token',
        memosToken,
        '--ready-file',
        memosReadyPath,
      ],
      { cwd: REPO_ROOT, stdio: ['ignore', 'pipe', 'pipe'] }
    );
    memosProc.stderr.on('data', (chunk) => memosStderr.push(chunk.toString('utf8')));

    const readyInfo = await waitFor(
      () => {
        if (memosProc.exitCode !== null) {
          throw new Error(`sqlite_memos_server exited early: ${memosStderr.join('')}`);
        }
        if (!fs.existsSync(memosReadyPath)) return false;
        return JSON.parse(fs.readFileSync(memosReadyPath, 'utf8'));
      },
      { timeoutMs: 10000, intervalMs: 60, label: 'sqlite_memos_server ready file' }
    );
    memosUrl = readyInfo.url;

    const cliEnv = buildIsolatedEnv({
      HOME: isolatedHome,
      CODING_REWIND_DATA_DIR: dataDir,
      CODING_REWIND_MEMOS_URL: memosUrl,
      CODING_REWIND_MEMOS_TOKEN: memosToken,
      CODING_REWIND_AI_ACCESS: 'read_write',
    });

    await runCliJson(
      cliBin,
      [
        'place',
        'add',
        '--kind',
        'project',
        '--slug',
        'alpha',
        '--title',
        'Project Alpha',
        '--ref',
        '/Users/dev/alpha',
        '--json',
      ],
      cliEnv
    );

    const snippetA = await runCliJson(
      cliBin,
      [
        'create',
        '--text',
        SNIPPET_A_TEXT,
        '--title',
        'Alpha Architecture Decision',
        '--session',
        'Auto Conv A',
        '--context',
        'Context for alpha storage decision',
        '--keywords',
        'alpha,sqlite',
        '--tag',
        'project/alpha',
        '--color',
        'amber',
        '--step-index',
        '1',
        '--turn-index',
        '0',
        '--role',
        'assistant',
        '--source',
        'antigravity',
        '--source-title',
        'Auto Conv A',
        '--source-url',
        `conversation://${CONV_A_ID}`,
        '--json',
      ],
      cliEnv
    );

    const snippetB = await runCliJson(
      cliBin,
      [
        'create',
        '--text',
        SNIPPET_B_TEXT,
        '--title',
        'Beta Scroll Target Memo',
        '--session',
        'Auto Conv B',
        '--context',
        'Context for beta scroll target',
        '--keywords',
        'beta,scroll',
        '--color',
        'blue',
        '--step-index',
        '2',
        '--turn-index',
        '1',
        '--role',
        'assistant',
        '--source',
        'antigravity',
        '--source-title',
        'Auto Conv B',
        '--source-url',
        `conversation://${CONV_B_ID}`,
        '--json',
      ],
      cliEnv
    );

    assert(snippetA?.id && snippetB?.id, 'Seeded snippets must return valid ids');
    recordCheck('seed_memos_via_real_cli', {
      memosUrl,
      place: 'project/alpha',
      snippetAId: snippetA.id,
      snippetBId: snippetB.id,
    });

    const certBundle = await generateSelfSignedCert(runRoot);
    httpsServer = await startHttpsAntigravityServer(certBundle);
    sidecarHostServer = await startSidecarHostServer();
    const convAUrl = `https://127.0.0.1:${httpsServer.port}/c/${CONV_A_ID}`;

    const chromeStderr = [];
    chromeProc = spawn(
      chromeBin,
      [
        '--headless=new',
        '--ignore-certificate-errors',
        '--no-first-run',
        '--no-default-browser-check',
        '--disable-background-timer-throttling',
        '--disable-renderer-backgrounding',
        '--disable-backgrounding-occluded-windows',
        `--user-data-dir=${chromeProfileDir}`,
        '--remote-debugging-port=0',
        '--window-size=1280,900',
        convAUrl,
      ],
      { stdio: ['ignore', 'pipe', 'pipe'] }
    );
    chromeProc.stderr.on('data', (chunk) => chromeStderr.push(chunk.toString('utf8')));

    const activePortPath = path.join(chromeProfileDir, 'DevToolsActivePort');
    const cdpInfo = await waitFor(
      () => {
        if (chromeProc.exitCode !== null) {
          throw new Error(`Chrome exited early (${chromeProc.exitCode}): ${chromeStderr.join('')}`);
        }
        if (!fs.existsSync(activePortPath)) return false;
        const lines = fs.readFileSync(activePortPath, 'utf8').trim().split(/\r?\n/);
        const port = Number.parseInt(lines[0] || '', 10);
        const wsPath = (lines[1] || '').trim();
        if (!Number.isInteger(port) || port <= 0 || !wsPath) return false;
        return { port, wsPath };
      },
      { timeoutMs: 15000, intervalMs: 100, label: 'Chrome DevToolsActivePort' }
    );

    browserClient = await connectCdpSocket(`ws://127.0.0.1:${cdpInfo.port}${cdpInfo.wsPath}`);
    const tab1Target = await waitFor(
      async () => {
        const targets = await listCdpTargets(cdpInfo.port);
        return targets.find(
          (t) =>
            t.type === 'page' &&
            typeof t.url === 'string' &&
            t.url.startsWith(`https://127.0.0.1:${httpsServer.port}/c/${CONV_A_ID}`) &&
            t.webSocketDebuggerUrl
        );
      },
      { timeoutMs: 10000, intervalMs: 100, label: 'Tab 1 Antigravity SPA target' }
    );

    tab1Client = await connectCdpSocket(tab1Target.webSocketDebuggerUrl);
    attachConsoleRecorder(tab1Client, consoleLogs);
    activePageCdp = tab1Client;
    await tab1Client.send('Page.enable');
    await tab1Client.send('Runtime.enable');
    await waitFor(
      () => tab1Client.evalValue(`document.readyState === 'complete' && Boolean(document.getElementById('composer'))`),
      { timeoutMs: 10000, intervalMs: 80, label: 'Tab 1 SPA DOM ready' }
    );
    recordCheck('chrome_real_cdp_ready', {
      cdpPort: cdpInfo.port,
      spaPort: httpsServer.port,
    });

    const phaseAPort = await allocateLoopbackPort();
    phaseAToken = crypto.randomBytes(16).toString('hex');
    suiteSecrets.push(phaseAToken);
    phaseAPane = await startPaneProcess({
      dataDir,
      cliBin,
      antigravityUserDataDir: emptyAgyDir,
      webPort: phaseAPort,
      webToken: phaseAToken,
      memosUrl,
      memosToken,
      homeDir: isolatedHome,
      preloadJsPath: officialPreloadJs,
    });

    const phaseAUrl = `http://127.0.0.1:${phaseAPort}/?token=${encodeURIComponent(phaseAToken)}`;
    tab2A = await openTabAndConnect(browserClient, cdpInfo.port, phaseAUrl, consoleLogs);
    activePageCdp = tab2A.client;
    const phaseAState = await waitFor(
      () =>
        tab2A.client.evalValue(`(() => {
          const badge = document.getElementById('statusBadge');
          const text = document.getElementById('statusText');
          const setup = document.getElementById('setupCard');
          const cards = Array.from(document.querySelectorAll('#snippetList .card'));
          if (!badge || !text || !setup || cards.length < 2) return null;
          return {
            connected: badge.classList.contains('connected'),
            sidecar: badge.classList.contains('sidecar'),
            statusText: text.textContent || '',
            setupVisible: !setup.classList.contains('hidden'),
            jumpBtnCount: document.querySelectorAll('#snippetList button[data-action="jump"]').length,
            cardIds: cards.map((c) => c.getAttribute('data-snippet-id')),
          };
        })()`),
      { timeoutMs: 12000, intervalMs: 100, label: 'Phase A degraded standalone pane render' }
    );
    assert(phaseAState.connected === false, 'Phase A standalone statusBadge must NOT be connected');
    assert(phaseAState.sidecar === false, 'Phase A standalone statusBadge must NOT have sidecar class');
    assert(
      phaseAState.statusText === '仅浏览' || phaseAState.statusText === 'Browse Only',
      `Phase A standalone statusText must be browse-only, got ${phaseAState.statusText}`
    );
    assert(phaseAState.jumpBtnCount === 0, 'Phase A standalone tab must NOT render Jump buttons without CDP');
    assert(phaseAState.setupVisible === true, 'Phase A setupCard must be visible');
    assert(
      phaseAState.cardIds.includes(snippetA.id) && phaseAState.cardIds.includes(snippetB.id),
      'Phase A must still load seeded snippets from sqlite_memos_server'
    );
    recordCheck('phase_a_no_debug_port_degradation', phaseAState);

    await closeTab(browserClient, tab2A);
    tab2A = null;
    activePageCdp = tab1Client;

    const phaseAOrigin = `http://127.0.0.1:${phaseAPort}`;
    const sidecarIframeSrc = `${phaseAOrigin}/?token=${encodeURIComponent(phaseAToken)}&conversationId=${encodeURIComponent(CONV_A_ID)}`;
    const sidecarHostUrl = `http://127.0.0.1:${sidecarHostServer.port}/sidecar-host?src=${encodeURIComponent(sidecarIframeSrc)}`;
    tabSidecar = await openTabAndConnect(browserClient, cdpInfo.port, sidecarHostUrl, consoleLogs);
    activePageCdp = tabSidecar.client;
    iframeClient = await connectIframeClient(tabSidecar, cdpInfo.port, phaseAOrigin);

    const sidecarInitialState = await waitFor(
      () =>
        iframeClient.evalValue(`(() => {
          const badge = document.getElementById('statusBadge');
          const text = document.getElementById('statusText');
          const cards = Array.from(document.querySelectorAll('#snippetList .card'));
          if (!badge || !text || !badge.classList.contains('sidecar') || cards.length < 1) return null;
          return {
            connected: badge.classList.contains('connected'),
            sidecar: badge.classList.contains('sidecar'),
            statusText: text.textContent || '',
            hasRealSidecarToggle: typeof window.sidecar?.ui?.toggleConversation === 'function',
            hasRealSidecarComment: typeof window.sidecar?.ui?.addArtifactComment === 'function',
            hasRealWorkspaceChange: typeof window.sidecar?.onWorkspaceChange === 'function',
            jumpBtnCount: document.querySelectorAll('#snippetList button[data-action="jump"]').length,
            currentCardIds: cards.map((c) => c.getAttribute('data-snippet-id')),
          };
        })()`),
      { timeoutMs: 12000, intervalMs: 100, label: 'Phase A zero-CDP official sidecar iframe render' }
    );
    assert(sidecarInitialState.connected === false, 'Zero-CDP sidecar iframe must NOT be CDP connected');
    assert(sidecarInitialState.sidecar === true, 'Zero-CDP sidecar iframe statusBadge must have class sidecar');
    assert(
      sidecarInitialState.statusText !== '仅浏览' && sidecarInitialState.statusText !== 'Browse Only',
      `Zero-CDP sidecar iframe statusText must not be standalone browse-only, got ${sidecarInitialState.statusText}`
    );
    assert(sidecarInitialState.hasRealSidecarToggle, 'Official preload.js toggleConversation must be present');
    assert(sidecarInitialState.hasRealSidecarComment, 'Official preload.js addArtifactComment must be present');
    assert(sidecarInitialState.hasRealWorkspaceChange, 'Official preload.js onWorkspaceChange must be present');
    assert(sidecarInitialState.jumpBtnCount >= 1, 'Zero-CDP sidecar iframe must render Jump button');

    await iframeClient.evalValue(`document.getElementById('tabAll').click()`);
    await waitFor(
      () =>
        iframeClient.evalValue(`(() => {
          const ids = Array.from(document.querySelectorAll('#snippetList .card')).map((c) => c.getAttribute('data-snippet-id'));
          return ids.includes(${JSON.stringify(snippetA.id)}) && ids.includes(${JSON.stringify(snippetB.id)}) ? ids : null;
        })()`),
      { timeoutMs: 8000, intervalMs: 80, label: 'Zero-CDP sidecar All tab rendering both snippets' }
    );

    await iframeClient.evalValue(`(() => {
      const cardB = document.querySelector('article.card[data-snippet-id=' + ${JSON.stringify(snippetB.id)} + ']');
      const jumpBtn = cardB && cardB.querySelector('button[data-action="jump"]');
      if (!jumpBtn) throw new Error('Zero-CDP snippetB jump button not found');
      jumpBtn.click();
    })()`);
    const uiJumpMessage = await waitFor(
      () =>
        tabSidecar.client.evalValue(`(() => {
          const msgs = Array.isArray(window.__hostMessages) ? window.__hostMessages : [];
          return msgs.find((m) => m.type === 'toggle-conversation' && m.payload && m.payload.conversationId === ${JSON.stringify(CONV_B_ID)}) || null;
        })()`),
      { timeoutMs: 8000, intervalMs: 60, label: 'Zero-CDP UI Jump postMessage toggle-conversation' }
    );
    assert(uiJumpMessage.payload.conversationId === CONV_B_ID, 'Zero-CDP Jump must post snippetB conversationId');

    await iframeClient.evalValue(`(() => {
      const cardA = document.querySelector('article.card[data-snippet-id=' + ${JSON.stringify(snippetA.id)} + ']');
      const quoteBtn = cardA && cardA.querySelector('button[data-action="quote"]');
      if (!quoteBtn) throw new Error('Zero-CDP snippetA quote button not found');
      quoteBtn.click();
    })()`);
    const uiQuoteMessage = await waitFor(
      () =>
        tabSidecar.client.evalValue(`(() => {
          const msgs = Array.isArray(window.__hostMessages) ? window.__hostMessages : [];
          return msgs.find((m) => m.type === 'add-artifact-comment' && m.payload && typeof m.payload.selection === 'string' && m.payload.selection.includes(${JSON.stringify(SNIPPET_A_TEXT)})) || null;
        })()`),
      { timeoutMs: 8000, intervalMs: 60, label: 'Zero-CDP UI Quote postMessage add-artifact-comment' }
    );
    assert(
      uiQuoteMessage.payload.selection.includes(SNIPPET_A_TEXT),
      'Zero-CDP Quote must post snippetA verbatim selection'
    );

    await tabSidecar.client.evalValue(`window.__pushWorkspaceUris(['file:///Users/dev/alpha'])`);
    const workspaceBtnState = await waitFor(
      () =>
        iframeClient.evalValue(`(() => {
          const btn = document.getElementById('workspacePlaceBtn');
          if (!btn || btn.classList.contains('hidden')) return null;
          return {
            placeTag: btn.getAttribute('data-place-tag') || '',
            label: btn.textContent || '',
          };
        })()`),
      { timeoutMs: 8000, intervalMs: 60, label: 'Zero-CDP workspacePlaceBtn visible for project/alpha' }
    );
    assert(
      workspaceBtnState.placeTag === 'project/alpha',
      `Expected workspacePlaceBtn for project/alpha, got ${workspaceBtnState.placeTag}`
    );

    await iframeClient.evalValue(`document.getElementById('workspacePlaceBtn').click()`);
    const workspaceFilteredIds = await waitFor(
      () =>
        iframeClient.evalValue(`(() => {
          const cards = Array.from(document.querySelectorAll('#snippetList .card'));
          if (cards.length !== 1) return null;
          const id = cards[0].getAttribute('data-snippet-id');
          return id === ${JSON.stringify(snippetA.id)} ? [id] : null;
        })()`),
      { timeoutMs: 8000, intervalMs: 80, label: 'Zero-CDP workspacePlaceBtn filtering card list' }
    );
    assert(workspaceFilteredIds[0] === snippetA.id, 'Workspace place filter must show only snippetA');

    await iframeClient.evalValue(`document.getElementById('workspacePlaceBtn').click()`);
    await waitFor(
      () => iframeClient.evalValue(`document.querySelectorAll('#snippetList .card').length === 2`),
      { timeoutMs: 8000, intervalMs: 80, label: 'Zero-CDP clearing workspace place filter' }
    );

    const msgCountBeforeDesktopActions = await tabSidecar.client.evalValue(
      `Array.isArray(window.__hostMessages) ? window.__hostMessages.length : 0`
    );

    const actionsRequestsDir = path.join(dataDir, 'antigravity-actions', 'requests');
    const actionsReceiptsDir = path.join(dataDir, 'antigravity-actions', 'receipts');
    const reqJumpId = `e2e-zero-cdp-jump-${Date.now()}`;
    const reqQuoteId = `e2e-zero-cdp-quote-${Date.now()}`;
    const nowMs = Date.now();

    writePrivateJsonAtomic(path.join(actionsRequestsDir, `${reqJumpId}.json`), {
      version: 1,
      requestId: reqJumpId,
      action: 'jumpToSnippet',
      sessionId: CONV_B_ID,
      fingerprint: SNIPPET_B_TEXT.slice(0, 60),
      createdAtMs: nowMs,
      expiresAtMs: nowMs + 10000,
    });
    writePrivateJsonAtomic(path.join(actionsRequestsDir, `${reqQuoteId}.json`), {
      version: 1,
      requestId: reqQuoteId,
      action: 'insertQuote',
      text: DESKTOP_QUOTE_TEXT,
      createdAtMs: nowMs + 1,
      expiresAtMs: nowMs + 10000,
    });

    const jumpReceiptPath = path.join(actionsReceiptsDir, `${reqJumpId}.json`);
    const quoteReceiptPath = path.join(actionsReceiptsDir, `${reqQuoteId}.json`);
    const desktopJumpReceipt = await waitFor(
      () => (fs.existsSync(jumpReceiptPath) ? JSON.parse(fs.readFileSync(jumpReceiptPath, 'utf8')) : null),
      { timeoutMs: 8000, intervalMs: 60, label: 'Desktop zero-CDP jumpToSnippet receipt' }
    );
    const desktopQuoteReceipt = await waitFor(
      () => (fs.existsSync(quoteReceiptPath) ? JSON.parse(fs.readFileSync(quoteReceiptPath, 'utf8')) : null),
      { timeoutMs: 8000, intervalMs: 60, label: 'Desktop zero-CDP insertQuote receipt' }
    );
    assert(
      desktopJumpReceipt.state === 'succeeded' && desktopJumpReceipt.strategy === 'sidecar:toggleConversation',
      `Unexpected Desktop jump receipt: ${JSON.stringify(desktopJumpReceipt)}`
    );
    assert(
      desktopQuoteReceipt.state === 'succeeded' && desktopQuoteReceipt.strategy === 'sidecar:addArtifactComment',
      `Unexpected Desktop quote receipt: ${JSON.stringify(desktopQuoteReceipt)}`
    );

    const desktopHostMessages = await waitFor(
      () =>
        tabSidecar.client.evalValue(`(() => {
          const tail = (Array.isArray(window.__hostMessages) ? window.__hostMessages : []).slice(${msgCountBeforeDesktopActions});
          const jumpMsg = tail.find((m) => m.type === 'toggle-conversation' && m.payload && m.payload.conversationId === ${JSON.stringify(CONV_B_ID)});
          const quoteMsg = tail.find((m) => m.type === 'add-artifact-comment' && m.payload && typeof m.payload.selection === 'string' && m.payload.selection.includes(${JSON.stringify(DESKTOP_QUOTE_TEXT)}));
          if (!jumpMsg || !quoteMsg) return null;
          return { jumpMsg, quoteMsg };
        })()`),
      { timeoutMs: 8000, intervalMs: 60, label: 'Parent host receiving Desktop SSE action postMessages' }
    );
    assert(desktopHostMessages.jumpMsg.payload.conversationId === CONV_B_ID, 'Desktop SSE jump must reach parent host');
    assert(
      desktopHostMessages.quoteMsg.payload.selection.includes(DESKTOP_QUOTE_TEXT),
      'Desktop SSE quote must reach parent host'
    );

    recordCheck('phase_a_zero_cdp_sidecar_ui_and_sse_bridge', {
      statusText: sidecarInitialState.statusText,
      jumpBtnCount: sidecarInitialState.jumpBtnCount,
      uiJumpConvId: uiJumpMessage.payload.conversationId,
      uiQuoteUri: uiQuoteMessage.payload.uri,
      workspacePlaceTag: workspaceBtnState.placeTag,
      workspaceFilteredCount: workspaceFilteredIds.length,
      desktopJumpStrategy: desktopJumpReceipt.strategy,
      desktopQuoteStrategy: desktopQuoteReceipt.strategy,
    });

    iframeClient.close();
    iframeClient = null;
    await closeTab(browserClient, tabSidecar);
    tabSidecar = null;
    activePageCdp = tab1Client;
    await terminateProcess(phaseAPane.proc);
    phaseAPane = null;

    const phaseBPort = await allocateLoopbackPort();
    phaseBToken = crypto.randomBytes(16).toString('hex');
    suiteSecrets.push(phaseBToken);
    phaseBPane = await startPaneProcess({
      dataDir,
      cliBin,
      antigravityUserDataDir: chromeProfileDir,
      webPort: phaseBPort,
      webToken: phaseBToken,
      memosUrl,
      memosToken,
      homeDir: isolatedHome,
      preloadJsPath: officialPreloadJs,
    });

    await waitFor(
      async () => {
        const res = await fetch(`http://127.0.0.1:${phaseBPort}/api/health`, {
          headers: { 'X-Sidecar-Token': phaseBToken },
          signal: AbortSignal.timeout(3000),
        });
        if (!res.ok) return false;
        const body = await res.json();
        return body?.cdp?.connected === true && body?.cdp?.healthy === true ? body : false;
      },
      { timeoutMs: 15000, intervalMs: 150, label: 'Phase B CDP host attach' }
    );

    const phaseBUrl = `http://127.0.0.1:${phaseBPort}/?token=${encodeURIComponent(phaseBToken)}&conversationId=${encodeURIComponent(CONV_A_ID)}`;
    tab2B = await openTabAndConnect(browserClient, cdpInfo.port, phaseBUrl, consoleLogs);
    activePageCdp = tab2B.client;
    await tab2B.client.send('Page.bringToFront');

    const initialBState = await waitFor(
      () =>
        tab2B.client.evalValue(`(() => {
          const badge = document.getElementById('statusBadge');
          const setup = document.getElementById('setupCard');
          const tabAll = document.getElementById('tabAll');
          const cards = Array.from(document.querySelectorAll('#snippetList .card'));
          if (!badge || !badge.classList.contains('connected') || cards.length < 1) return null;
          return {
            connected: badge.classList.contains('connected'),
            setupHidden: setup ? setup.classList.contains('hidden') : false,
            tabAllText: tabAll ? tabAll.textContent : '',
            currentCardIds: cards.map((c) => c.getAttribute('data-snippet-id')),
          };
        })()`),
      { timeoutMs: 12000, intervalMs: 100, label: 'Phase B connected Aux Pane initial render' }
    );
    assert(initialBState.connected === true, 'Phase B statusBadge must be connected');
    assert(initialBState.setupHidden === true, 'Phase B setupCard must be hidden when connected');
    assert(initialBState.currentCardIds.includes(snippetA.id), 'Initial current tab should show snippetA');

    await tab2B.client.evalValue(`document.getElementById('tabAll').click()`);
    await waitFor(
      () =>
        tab2B.client.evalValue(`(() => {
          const ids = Array.from(document.querySelectorAll('#snippetList .card')).map((c) => c.getAttribute('data-snippet-id'));
          return ids.includes(${JSON.stringify(snippetA.id)}) && ids.includes(${JSON.stringify(snippetB.id)}) ? ids : null;
        })()`),
      { timeoutMs: 8000, intervalMs: 80, label: 'All tab rendering both seeded snippets' }
    );

    const colorPillCount = await tab2B.client.evalValue(
      `document.querySelectorAll('#colorFilterBar [data-color-filter]').length`
    );
    assert(colorPillCount === 5, `Expected 5 color filter pills, got ${colorPillCount}`);

    await tab2B.client.evalValue(`document.querySelector('#colorFilterBar [data-color-filter="amber"]').click()`);
    const amberIds = await waitFor(
      () =>
        tab2B.client.evalValue(`(() => {
          const cards = Array.from(document.querySelectorAll('#snippetList .card'));
          if (cards.length !== 1) return null;
          const id = cards[0].getAttribute('data-snippet-id');
          return id === ${JSON.stringify(snippetA.id)} ? [id] : null;
        })()`),
      { timeoutMs: 8000, intervalMs: 80, label: 'Amber color filter result' }
    );
    assert(amberIds[0] === snippetA.id, 'Amber filter must return only snippetA');

    await tab2B.client.evalValue(`document.querySelector('#colorFilterBar [data-color-filter="blue"]').click()`);
    const blueIds = await waitFor(
      () =>
        tab2B.client.evalValue(`(() => {
          const cards = Array.from(document.querySelectorAll('#snippetList .card'));
          if (cards.length !== 1) return null;
          const id = cards[0].getAttribute('data-snippet-id');
          return id === ${JSON.stringify(snippetB.id)} ? [id] : null;
        })()`),
      { timeoutMs: 8000, intervalMs: 80, label: 'Blue color filter result' }
    );
    assert(blueIds[0] === snippetB.id, 'Blue filter must return only snippetB');

    await tab2B.client.evalValue(`document.querySelector('#colorFilterBar [data-color-filter-clear="1"]').click()`);
    await waitFor(
      () => tab2B.client.evalValue(`document.querySelectorAll('#snippetList .card').length === 2`),
      { timeoutMs: 8000, intervalMs: 80, label: 'Clearing color filter' }
    );

    await tab2B.client.evalValue(`(() => {
      const inp = document.getElementById('searchInput');
      inp.value = 'Beta Scroll Target';
      inp.dispatchEvent(new Event('input', { bubbles: true }));
    })()`);
    const searchMatchedId = await waitFor(
      () =>
        tab2B.client.evalValue(`(() => {
          const cards = Array.from(document.querySelectorAll('#snippetList .card'));
          if (cards.length !== 1) return null;
          const id = cards[0].getAttribute('data-snippet-id');
          return id === ${JSON.stringify(snippetB.id)} ? id : null;
        })()`),
      { timeoutMs: 8000, intervalMs: 80, label: 'Debounced search filter result' }
    );
    assert(searchMatchedId === snippetB.id, 'Search must match snippetB');

    await tab2B.client.evalValue(`(() => {
      const inp = document.getElementById('searchInput');
      inp.value = '';
      inp.dispatchEvent(new Event('input', { bubbles: true }));
    })()`);
    await waitFor(
      () => tab2B.client.evalValue(`document.querySelectorAll('#snippetList .card').length === 2`),
      { timeoutMs: 8000, intervalMs: 80, label: 'Reset search input' }
    );
    recordCheck('phase_b_connected_filters_and_search', {
      colorPillCount,
      amberFiltered: amberIds[0],
      blueFiltered: blueIds[0],
      searchMatchedId,
    });

    await tab2B.client.send('Page.bringToFront');
    const prePollResourceCount = await tab2B.client.evalValue(`(() => {
      const sel = document.querySelector('select.place-add-select[data-place-add=' + ${JSON.stringify(snippetB.id)} + ']');
      if (!sel) throw new Error('Card place-add-select not found');
      sel.focus();
      window.__focusedSel = sel;
      if (document.activeElement !== sel) throw new Error('Failed to focus card place-add-select');
      return performance.getEntriesByType('resource').filter((r) => r.name.includes('/api/snippets')).length;
    })()`);

    await waitFor(
      () =>
        tab2B.client.evalValue(
          `performance.getEntriesByType('resource').filter((r) => r.name.includes('/api/snippets')).length > ${prePollResourceCount}`
        ),
      { timeoutMs: 35000, intervalMs: 250, label: '30s background poll' }
    );
    await sleep(100);

    const cardSelectAfterPoll = await tab2B.client.evalValue(`(() => {
      const postCount = performance.getEntriesByType('resource').filter((r) => r.name.includes('/api/snippets')).length;
      return {
        sameActiveElement: document.activeElement === window.__focusedSel,
        isConnected: Boolean(window.__focusedSel && window.__focusedSel.isConnected),
        pollCountDelta: postCount - ${prePollResourceCount},
      };
    })()`);
    assert(cardSelectAfterPoll.pollCountDelta >= 1, '30s background poll must have executed during wait');
    assert(cardSelectAfterPoll.sameActiveElement === true, 'Focused card <select> lost activeElement after 30s poll');
    assert(cardSelectAfterPoll.isConnected === true, 'Focused card <select> was detached from DOM after 30s poll');

    await tab2B.client.evalValue(`(() => {
      const pf = document.getElementById('placeFilter');
      pf.focus();
      window.__focusedPlaceFilter = pf;
      window.__placeFilterOpt0 = pf.options[0];
      if (document.activeElement !== pf) throw new Error('Failed to focus placeFilter');
    })()`);

    await runCliJson(
      cliBin,
      ['place', 'add', '--kind', 'topic', '--slug', 'focus-guard', '--title', 'Focus Guard', '--json'],
      cliEnv
    );
    await waitFor(
      async () => {
        const res = await fetch(`http://127.0.0.1:${phaseBPort}/api/places`, {
          headers: { 'X-Sidecar-Token': phaseBToken },
          signal: AbortSignal.timeout(3000),
        });
        if (!res.ok) return false;
        const body = await res.json();
        return Array.isArray(body?.places) && body.places.some((p) => p?.ref?.kind === 'topic' && p?.ref?.slug === 'focus-guard');
      },
      { timeoutMs: 8000, intervalMs: 250, label: 'MCP 5s snapshot cache to surface topic/focus-guard' }
    );
    const prePlaceRefreshCount = await tab2B.client.evalValue(
      `performance.getEntriesByType('resource').filter((r) => r.name.includes('/api/places')).length`
    );
    await tab2B.client.evalValue(`document.getElementById('refreshBtn').click()`);
    await waitFor(
      () =>
        tab2B.client.evalValue(
          `performance.getEntriesByType('resource').filter((r) => r.name.includes('/api/places')).length > ${prePlaceRefreshCount}`
        ),
      { timeoutMs: 5000, intervalMs: 80, label: 'refreshBtn /api/places request' }
    );
    await sleep(100);

    const placeFilterState = await tab2B.client.evalValue(`(() => {
      const pf = window.__focusedPlaceFilter;
      const focusedBeforeBlur = document.activeElement === pf;
      const connectedBeforeBlur = Boolean(pf && pf.isConnected);
      const sameOpt0BeforeBlur = pf.options[0] === window.__placeFilterOpt0;
      const hasNewBeforeBlur = Array.from(pf.options).some((o) => o.value === 'topic/focus-guard');
      pf.blur();
      const hasNewAfterBlur = Array.from(pf.options).some((o) => o.value === 'topic/focus-guard');
      return {
        focusedBeforeBlur,
        connectedBeforeBlur,
        sameOpt0BeforeBlur,
        hasNewBeforeBlur,
        hasNewAfterBlur,
      };
    })()`);
    assert(placeFilterState.focusedBeforeBlur, 'placeFilter must stay focused across refresh');
    assert(placeFilterState.connectedBeforeBlur, 'placeFilter must stay connected');
    assert(placeFilterState.sameOpt0BeforeBlur, 'placeFilter options must not be torn down while focused');
    assert(placeFilterState.hasNewAfterBlur, 'placeFilter must flush deferred options on blur');
    recordCheck('phase_b_focused_select_stability', {
      cardSelect: cardSelectAfterPoll,
      placeFilter: placeFilterState,
    });

    await tab2B.client.evalValue(`(() => {
      const card = document.querySelector('article.card[data-snippet-id=' + ${JSON.stringify(snippetA.id)} + ']');
      card.querySelector('button[data-action="edit"]').click();
    })()`);
    await waitFor(
      () =>
        tab2B.client.evalValue(
          `Boolean(document.querySelector('[data-edit-panel=' + ${JSON.stringify(snippetA.id)} + ']'))`
        ),
      { timeoutMs: 5000, intervalMs: 60, label: 'Edit panel open' }
    );
    await tab2B.client.evalValue(`(() => {
      const panel = document.querySelector('[data-edit-panel=' + ${JSON.stringify(snippetA.id)} + ']');
      const titleInput = panel.querySelector('[data-edit-field="title"]');
      titleInput.value = ${JSON.stringify(UPDATED_TITLE_A)};
      titleInput.dispatchEvent(new Event('input', { bubbles: true }));
      panel.querySelector('button[data-action="save-edit"]').click();
    })()`);
    await waitFor(
      () =>
        tab2B.client.evalValue(`(() => {
          const panel = document.querySelector('[data-edit-panel=' + ${JSON.stringify(snippetA.id)} + ']');
          const titleEl = document.querySelector('article.card[data-snippet-id=' + ${JSON.stringify(snippetA.id)} + '] .card-title');
          return !panel && titleEl && titleEl.textContent === ${JSON.stringify(UPDATED_TITLE_A)};
        })()`),
      { timeoutMs: 10000, intervalMs: 80, label: 'Updated title saved in UI' }
    );

    const memosAfterEdit = await fetchMemosApi(memosUrl, memosToken, '/api/memos?pageSize=50');
    assert(memosAfterEdit.ok, 'GET /api/memos after edit must succeed');
    const editedMemo = (memosAfterEdit.json?.memos || []).find((m) => m.name === `memos/${snippetA.id}`);
    assert(editedMemo, 'Edited memo must exist on sqlite_memos_server');
    assert(editedMemo.content.includes(`> **Title:** ${UPDATED_TITLE_A}`), 'Updated title must persist on Memos server');
    assert(editedMemo.content.includes(SNIPPET_A_TEXT), 'Original verbatim text must remain intact after edit');

    await tab2B.client.evalValue(`(() => {
      const card = document.querySelector('article.card[data-snippet-id=' + ${JSON.stringify(snippetA.id)} + ']');
      card.querySelector('button[data-action="details"]').click();
    })()`);
    await waitFor(
      () =>
        tab2B.client.evalValue(
          `Boolean(document.querySelector('[data-note-input=' + ${JSON.stringify(snippetA.id)} + ']'))`
        ),
      { timeoutMs: 8000, intervalMs: 80, label: 'Details panel note textarea ready' }
    );
    await tab2B.client.evalValue(`(() => {
      const panel = document.querySelector('[data-details-panel=' + ${JSON.stringify(snippetA.id)} + ']');
      const noteInput = panel.querySelector('[data-note-input=' + ${JSON.stringify(snippetA.id)} + ']');
      noteInput.value = ${JSON.stringify(APPENDED_NOTE_TEXT)};
      noteInput.dispatchEvent(new Event('input', { bubbles: true }));
      panel.querySelector('button[data-action="submit-note"]').click();
    })()`);
    await waitFor(
      () =>
        tab2B.client.evalValue(`(() => {
          const panel = document.querySelector('[data-details-panel=' + ${JSON.stringify(snippetA.id)} + ']');
          if (!panel) return false;
          return Array.from(panel.querySelectorAll('.note-body')).some((el) => (el.textContent || '').includes(${JSON.stringify(APPENDED_NOTE_TEXT)}));
        })()`),
      { timeoutMs: 10000, intervalMs: 80, label: 'Appended note visible in UI' }
    );

    const commentsAfterNote = await fetchMemosApi(memosUrl, memosToken, `/api/memos/${snippetA.id}/comments`);
    assert(commentsAfterNote.ok, 'GET /comments must succeed');
    const persistedNote = (commentsAfterNote.json?.memos || commentsAfterNote.json?.comments || []).find(
      (c) =>
        typeof c.content === 'string' &&
        c.content.includes('<!-- rewind-note-v1 -->') &&
        c.content.includes(APPENDED_NOTE_TEXT)
    );
    assert(Boolean(persistedNote), 'Appended note comment must persist on sqlite_memos_server');

    await tab2B.client.evalValue(`(() => {
      const card = document.querySelector('article.card[data-snippet-id=' + ${JSON.stringify(snippetA.id)} + ']');
      card.querySelector('button[data-action="details"]').click();
    })()`);
    recordCheck('phase_b_inline_edit_and_note_persisted', {
      snippetId: snippetA.id,
      updatedTitle: UPDATED_TITLE_A,
      noteCommentName: persistedNote.name,
    });

    const initialCanvasState = await tab1Client.evalValue(`({
      btnCount: document.querySelectorAll('[data-coding-rewind-btn]').length,
      canvasButtonsEnabled: Boolean(globalThis.__codingRewind?.getCanvasState?.()?.settings?.canvasButtonsEnabled),
    })`);
    assert(initialCanvasState.btnCount === 0, 'Canvas buttons must be OFF by default');
    assert(initialCanvasState.canvasButtonsEnabled === false, 'canvasButtonsEnabled must default to false');

    await tab2B.client.evalValue(`document.getElementById('settingsBtn').click()`);
    await waitFor(
      () => tab2B.client.evalValue(`!document.getElementById('settingsPanel').classList.contains('hidden')`),
      { timeoutMs: 5000, intervalMs: 60, label: 'Settings panel open' }
    );
    const checkboxBefore = await tab2B.client.evalValue(`document.getElementById('settingCanvasEnabled').checked`);
    assert(checkboxBefore === false, 'Settings canvasButtonsEnabled checkbox must start unchecked');

    await tab2B.client.evalValue(`document.getElementById('settingCanvasEnabled').click()`);

    const injectedCanvasInfo = await waitFor(
      () =>
        tab1Client.evalValue(`(() => {
          const msg1 = document.querySelector('[data-testid="agent-response"][data-step-index="1"]');
          const msg3 = document.querySelector('[data-testid="agent-response"][data-step-index="3"]');
          if (!msg1 || !msg3) return null;
          const good1 = msg1.querySelector('[data-agy-original-aria-label="Good response"]');
          const good3 = msg3.querySelector('[data-agy-original-aria-label="Good response"]');
          const bar1 = good1 ? good1.parentElement : null;
          const bar3 = good3 ? good3.parentElement : null;
          const btn1 = bar1 ? bar1.querySelector('[data-coding-rewind-btn="1"]') : null;
          const btn3 = bar3 ? bar3.querySelector('[data-coding-rewind-btn="1"]') : null;
          if (!btn1 || !btn3) return null;
          return {
            totalBtns: document.querySelectorAll('[data-coding-rewind-btn="1"]').length,
            msg1Saved: btn1.getAttribute('data-coding-rewind-saved') === '1',
            msg1Color: btn1.getAttribute('data-coding-rewind-color') || '',
            msg3Saved: btn3.getAttribute('data-coding-rewind-saved') === '1',
            good3AriaLabel: good3.getAttribute('aria-label') || '',
          };
        })()`),
      { timeoutMs: 8000, intervalMs: 80, label: 'Canvas buttons injected into localized action bars' }
    );
    assert(injectedCanvasInfo.msg1Saved === true && injectedCanvasInfo.msg1Color === 'amber', 'Existing snippetA message should show amber saved badge');
    assert(injectedCanvasInfo.msg3Saved === false, 'Unsaved message 3 should show unsaved bookmark button');
    assert(injectedCanvasInfo.good3AriaLabel === '回答不错', 'Action bar should carry localized Chinese aria-label');

    await tab1Client.send('Page.bringToFront');
    activePageCdp = tab1Client;
    const stashClickStartMs = Date.now();
    await tab1Client.evalValue(`(() => {
      const msg3 = document.querySelector('[data-testid="agent-response"][data-step-index="3"]');
      const bar3 = msg3.querySelector('[data-agy-original-aria-label="Good response"]').parentElement;
      bar3.querySelector('[data-coding-rewind-btn="1"]').click();
    })()`);

    const stashedCardInPane = await waitFor(
      () =>
        tab2B.client.evalValue(`(() => {
          const cards = Array.from(document.querySelectorAll('#snippetList .card'));
          for (const card of cards) {
            const verb = card.querySelector('.card-verbatim');
            if (verb && (verb.textContent || '').includes(${JSON.stringify(CANVAS_STASH_TEXT)})) {
              return {
                id: card.getAttribute('data-snippet-id'),
                color: card.getAttribute('data-snippet-color') || '',
              };
            }
          }
          return null;
        })()`),
      { timeoutMs: 2950, intervalMs: 50, label: 'Real SSE push rendering stashed card under 3s' }
    );
    const sseLatencyMs = Date.now() - stashClickStartMs;
    assert(sseLatencyMs < 3000, `SSE push took ${sseLatencyMs}ms, expected < 3000ms`);
    assert(stashedCardInPane.id, 'Stashed card must have an id');
    assert(stashedCardInPane.color === 'amber', 'Default stashed color should be amber');

    const stashedMemoRes = await fetchMemosApi(memosUrl, memosToken, `/api/memos/${stashedCardInPane.id}`);
    assert(stashedMemoRes.ok, 'Stashed memo must exist on sqlite_memos_server');
    assert(stashedMemoRes.json.content.includes('#color/amber'), 'Stashed memo must contain #color/amber');
    assert(stashedMemoRes.json.content.includes('#rewind/has-ctx'), 'Stashed memo must include #rewind/has-ctx from Antigravity transcript');
    assert(stashedMemoRes.json.content.includes(CANVAS_STASH_TEXT), 'Stashed memo must preserve exact verbatim text');

    const stashedCommentsRes = await fetchMemosApi(memosUrl, memosToken, `/api/memos/${stashedCardInPane.id}/comments`);
    assert(stashedCommentsRes.ok, 'GET /comments for stashed memo must succeed');
    const stashedCtxComment = (stashedCommentsRes.json?.memos || stashedCommentsRes.json?.comments || []).find(
      (c) =>
        typeof c.content === 'string' &&
        c.content.includes('<!-- rewind-context-v1 -->') &&
        c.content.includes(`Session ID: ${CONV_A_ID}`) &&
        c.content.includes(CONV_A_OPENING) &&
        c.content.includes(CONV_A_PROMPT)
    );
    assert(
      Boolean(stashedCtxComment),
      'Canvas bookmark stash must persist <!-- rewind-context-v1 --> context comment from isolated transcript.jsonl'
    );

    await waitFor(
      () =>
        tab1Client.evalValue(`(() => {
          const msg3 = document.querySelector('[data-testid="agent-response"][data-step-index="3"]');
          const btn3 = msg3.querySelector('[data-coding-rewind-btn="1"]');
          return btn3 && btn3.getAttribute('data-coding-rewind-saved') === '1';
        })()`),
      { timeoutMs: 5000, intervalMs: 60, label: 'Message 3 button saved state' }
    );

    await tab1Client.evalValue(`(() => {
      const msg3 = document.querySelector('[data-testid="agent-response"][data-step-index="3"]');
      msg3.querySelector('[data-coding-rewind-btn="1"]').click();
    })()`);
    await waitFor(
      () => tab1Client.evalValue(`Boolean(document.querySelector('[data-coding-rewind-popover="1"]'))`),
      { timeoutMs: 5000, intervalMs: 60, label: 'Canvas color popover open' }
    );
    await tab1Client.evalValue(
      `document.querySelector('[data-coding-rewind-popover="1"] [data-coding-rewind-color-opt="purple"]').click()`
    );
    await waitFor(
      () =>
        tab1Client.evalValue(`(() => {
          const pop = document.querySelector('[data-coding-rewind-popover="1"]');
          const msg3 = document.querySelector('[data-testid="agent-response"][data-step-index="3"]');
          const btn3 = msg3.querySelector('[data-coding-rewind-btn="1"]');
          return !pop && btn3 && btn3.getAttribute('data-coding-rewind-color') === 'purple';
        })()`),
      { timeoutMs: 8000, intervalMs: 80, label: 'Canvas button recolored to purple' }
    );

    const recoloredMemoRes = await fetchMemosApi(memosUrl, memosToken, `/api/memos/${stashedCardInPane.id}`);
    assert(recoloredMemoRes.ok, 'Recolored memo fetch must succeed');
    assert(recoloredMemoRes.json.content.includes('#color/purple'), 'Recolored memo must persist #color/purple');
    assert(!recoloredMemoRes.json.content.includes('#color/amber'), 'Old #color/amber tag must be replaced');

    await waitFor(
      () =>
        tab2B.client.evalValue(`(() => {
          const card = document.querySelector('article.card[data-snippet-id=' + ${JSON.stringify(stashedCardInPane.id)} + ']');
          return card && card.getAttribute('data-snippet-color') === 'purple';
        })()`),
      { timeoutMs: 3000, intervalMs: 60, label: 'Aux Pane SSE update to purple' }
    );

    await tab1Client.evalValue(`(() => {
      const msg3 = document.querySelector('[data-testid="agent-response"][data-step-index="3"]');
      msg3.querySelector('[data-coding-rewind-btn="1"]').click();
    })()`);
    await waitFor(
      () => tab1Client.evalValue(`Boolean(document.querySelector('[data-coding-rewind-popover="1"]'))`),
      { timeoutMs: 5000, intervalMs: 60, label: 'Canvas popover reopen for remove' }
    );
    await tab1Client.evalValue(
      `document.querySelector('[data-coding-rewind-popover="1"] [data-coding-rewind-remove="1"]').click()`
    );
    await waitFor(
      () =>
        tab1Client.evalValue(`(() => {
          const pop = document.querySelector('[data-coding-rewind-popover="1"]');
          const msg3 = document.querySelector('[data-testid="agent-response"][data-step-index="3"]');
          const btn3 = msg3.querySelector('[data-coding-rewind-btn="1"]');
          return !pop && btn3 && btn3.getAttribute('data-coding-rewind-saved') === null;
        })()`),
      { timeoutMs: 8000, intervalMs: 80, label: 'Canvas bookmark removed' }
    );

    const deletedMemoRes = await fetchMemosApi(memosUrl, memosToken, `/api/memos/${stashedCardInPane.id}`);
    assert(deletedMemoRes.status === 404, `Deleted memo should return 404, got ${deletedMemoRes.status}`);

    await waitFor(
      () =>
        tab2B.client.evalValue(
          `!document.querySelector('article.card[data-snippet-id=' + ${JSON.stringify(stashedCardInPane.id)} + ']')`
        ),
      { timeoutMs: 3000, intervalMs: 60, label: 'Aux Pane SSE removal of deleted card' }
    );

    await tab2B.client.evalValue(`document.getElementById('settingsBtn').click()`);
    recordCheck('phase_b_canvas_buttons_sse_recolor_remove', {
      initialBtnCount: initialCanvasState.btnCount,
      injectedTotalBtns: injectedCanvasInfo.totalBtns,
      stashedSnippetId: stashedCardInPane.id,
      hasCtxTag: true,
      contextCommentName: stashedCtxComment.name,
      sseLatencyMs,
      recoloredTo: 'purple',
      removedVerified404: true,
    });

    const convBeforeJump = await tab1Client.evalValue(`window.location.pathname`);
    assert(convBeforeJump === `/c/${CONV_A_ID}`, `Expected Tab 1 on /c/${CONV_A_ID}, got ${convBeforeJump}`);

    await tab2B.client.evalValue(`(() => {
      const cardB = document.querySelector('article.card[data-snippet-id=' + ${JSON.stringify(snippetB.id)} + ']');
      if (!cardB) throw new Error('snippetB card not found');
      const jumpBtn = cardB.querySelector('button[data-action="jump"]');
      if (!jumpBtn) throw new Error('snippetB jump button not found');
      jumpBtn.click();
    })()`);

    await tab1Client.send('Page.bringToFront');
    activePageCdp = tab1Client;

    const initialJumpAlign = await waitFor(
      () =>
        tab1Client.evalValue(`(() => {
          if (window.location.pathname !== ${JSON.stringify(`/c/${CONV_B_ID}`)}) return null;
          const vp = document.querySelector('[data-testid="autoscroll-viewport"]');
          const target = document.querySelector('[data-testid="agent-response"][data-step-index="2"]');
          if (!vp || !target) return null;
          if (!target.classList.contains('coding-rewind-highlight')) return null;
          const vpRect = vp.getBoundingClientRect();
          const elRect = target.getBoundingClientRect();
          const desiredOffset = Math.max(72, Math.min(160, Math.round(vpRect.height * 0.24)));
          const drift = elRect.top - (vpRect.top + desiredOffset);
          if (Math.abs(drift) > 16 || vp.scrollTop < 200) return null;
          return {
            pathname: window.location.pathname,
            scrollTop: Math.round(vp.scrollTop),
            drift: Math.round(drift),
            highlighted: true,
          };
        })()`),
      { timeoutMs: 8000, intervalMs: 50, label: `Cross-conversation jump alignment in ${CONV_B_ID}` }
    );

    const perturbationMetrics = await tab1Client.evalValue(`(() => {
      const vp = document.querySelector('[data-testid="autoscroll-viewport"]');
      const target = document.querySelector('[data-testid="agent-response"][data-step-index="2"]');
      window.__triggerLayoutShift(320, 0);
      const vpRect = vp.getBoundingClientRect();
      const elRect = target.getBoundingClientRect();
      const desiredOffset = Math.max(72, Math.min(160, Math.round(vpRect.height * 0.24)));
      return {
        scrollTopAfterPerturb: Math.round(vp.scrollTop),
        driftAfterPerturb: Math.round(elRect.top - (vpRect.top + desiredOffset)),
      };
    })()`);
    assert(
      Math.abs(perturbationMetrics.driftAfterPerturb) > 300,
      `Perturbation should push target far off anchor, got drift ${perturbationMetrics.driftAfterPerturb}`
    );

    const reanchoredMetrics = await waitFor(
      () =>
        tab1Client.evalValue(`(() => {
          const vp = document.querySelector('[data-testid="autoscroll-viewport"]');
          const target = document.querySelector('[data-testid="agent-response"][data-step-index="2"]');
          const vpRect = vp.getBoundingClientRect();
          const elRect = target.getBoundingClientRect();
          const desiredOffset = Math.max(72, Math.min(160, Math.round(vpRect.height * 0.24)));
          const drift = elRect.top - (vpRect.top + desiredOffset);
          if (Math.abs(drift) > 16) return null;
          return {
            scrollTopAfterLock: Math.round(vp.scrollTop),
            driftAfterLock: Math.round(drift),
            inViewport: elRect.top >= vpRect.top && elRect.top < vpRect.bottom,
          };
        })()`),
      { timeoutMs: 2500, intervalMs: 40, label: '2.8s anti-drift scroll lock recovery' }
    );
    assert(reanchoredMetrics.inViewport === true, 'Target message must be re-anchored inside viewport');
    recordCheck('phase_b_cross_conversation_jump_and_antidrift', {
      initialJumpAlign,
      perturbationMetrics,
      reanchoredMetrics,
    });

    await tab2B.client.evalValue(`(() => {
      const cardB = document.querySelector('article.card[data-snippet-id=' + ${JSON.stringify(snippetB.id)} + ']');
      const quoteBtn = cardB.querySelector('button[data-action="quote"]');
      if (!quoteBtn) throw new Error('snippetB quote button not found');
      quoteBtn.click();
    })()`);

    const pasteResult = await waitFor(
      () =>
        tab1Client.evalValue(`(() => {
          const composer = document.getElementById('composer');
          if (!window.__pasteCount || window.__pasteCount < 1) return null;
          return {
            pasteCount: window.__pasteCount,
            lastPasteText: window.__lastPasteText || '',
            composerText: composer ? composer.textContent || '' : '',
          };
        })()`),
      { timeoutMs: 8000, intervalMs: 60, label: 'Lexical composer real ClipboardEvent paste' }
    );
    assert(pasteResult.lastPasteText.includes(SNIPPET_B_TEXT), 'Pasted quote must include snippetB verbatim text');
    assert(pasteResult.lastPasteText.startsWith('> '), 'Pasted quote must be markdown blockquote');
    assert(pasteResult.composerText.includes(SNIPPET_B_TEXT), 'Composer textContent must receive pasted quote');
    recordCheck('phase_b_insert_quote_lexical_paste', {
      pasteCount: pasteResult.pasteCount,
      pastedLength: pasteResult.lastPasteText.length,
    });

    return {
      ok: true,
      suite: 'antigravity-pane-browser-e2e',
      checks,
    };
  } catch (err) {
    if (ARTIFACT_DIR) {
      try {
        await captureSanitizedCdpFailure({
          pageCdp: activePageCdp,
          outDir: ARTIFACT_DIR,
          suite: 'antigravity-pane-browser-e2e',
          error: err,
          extraSecrets: suiteSecrets,
          steps: checks,
          consoleLogs,
          networkFailures,
          memosUrl,
          memosToken,
        });
      } catch {
      }
    }
    throw err;
  } finally {
    try {
      iframeClient?.close?.();
    } catch {
    }
    await closeTab(browserClient, tabSidecar);
    await closeTab(browserClient, tab2A);
    await closeTab(browserClient, tab2B);
    try {
      tab1Client?.close?.();
    } catch {
    }
    try {
      browserClient?.close?.();
    } catch {
    }
    await terminateProcess(phaseAPane?.proc);
    await terminateProcess(phaseBPane?.proc);
    await terminateProcess(chromeProc);
    await terminateProcess(memosProc);
    if (sidecarHostServer) {
      try {
        await sidecarHostServer.close();
      } catch {
      }
    }
    if (httpsServer) {
      try {
        await httpsServer.close();
      } catch {
      }
    }
    for (let attempt = 0; attempt < 10; attempt += 1) {
      try {
        fs.rmSync(runRoot, { recursive: true, force: true });
        if (!fs.existsSync(runRoot)) break;
      } catch {
        await sleep(150);
      }
    }
  }
}

runSuite()
  .then((report) => {
    if (JSON_MODE) {
      console.log(JSON.stringify(report, null, 2));
    } else {
      console.log(`PASS: ${report.suite} (${report.checks.length} checks)`);
    }
    process.exit(0);
  })
  .catch((err) => {
    const safeMessage = redactText(err?.message || String(err), suiteSecrets);
    const safeStack = err?.stack ? redactText(err.stack, suiteSecrets) : '';
    const message = safeStack || safeMessage;
    if (JSON_MODE) {
      console.log(
        JSON.stringify(
          {
            ok: false,
            suite: 'antigravity-pane-browser-e2e',
            error: message,
          },
          null,
          2
        )
      );
    } else {
      console.error(`FAIL: ${message}`);
    }
    process.exit(1);
  });
