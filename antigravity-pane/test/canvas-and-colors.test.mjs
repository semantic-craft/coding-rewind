// SPDX-License-Identifier: MIT

import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import vm from 'node:vm';
import { startCdpHost } from '../lib/cdp-host.mjs';
import {
  buildCreateArgs,
  buildUpdateArgs,
  createCliBridge,
  exportSnippetsMarkdown,
  extractSnippetColor,
  importSnippets,
  isColorTag,
  normalizeCustomTag,
  normalizeSnippetColor,
  VALID_COLORS,
} from '../lib/cli-bridge.mjs';
import { loadInjectScriptSource } from '../lib/inject-bundle.mjs';
import {
  createPaneSettingsStore,
  DEFAULT_PANE_SETTINGS,
  normalizePaneSettings,
} from '../lib/pane-settings.mjs';
import { renderAuxPaneHtml, startWebUi } from '../lib/web-ui.mjs';
import { startAntigravityPane } from '../main.mjs';

const injectSource = loadInjectScriptSource();
const WS_MAGIC_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

function makeTempDir(prefix = 'coding-rewind-p2-test-') {
  return fs.mkdtempSync(join(tmpdir(), prefix));
}

function flush(ms = 25) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

function createStatefulColorCli(dir, { snippets = [] } = {}) {
  const scriptPath = join(dir, 'fake-coding-rewind-p2');
  const statePath = join(dir, 'state.json');
  const logPath = join(dir, 'calls.jsonl');
  fs.writeFileSync(statePath, JSON.stringify({ snippets, nextId: 200 }), 'utf8');

  const script = `#!/usr/bin/env node
import fs from 'node:fs';
const args = process.argv.slice(2);
const stdinText = args.includes('--stdin') ? fs.readFileSync(0, 'utf8') : '';
fs.appendFileSync(${JSON.stringify(logPath)}, JSON.stringify({ args, stdinText }) + '\\n');
const state = JSON.parse(fs.readFileSync(${JSON.stringify(statePath)}, 'utf8'));
const save = () => fs.writeFileSync(${JSON.stringify(statePath)}, JSON.stringify(state), 'utf8');
const fail = (msg, code = 1) => { console.error(msg); process.exit(code); };
const readOnly = String(process.env.CODING_REWIND_AI_ACCESS || '').trim().toLowerCase() === 'read_only';
const cmd = args[0];

function getFlag(name) {
  const prefix = name + '=';
  for (let i = 0; i < args.length; i += 1) {
    if (args[i].startsWith(prefix)) return args[i].slice(prefix.length);
    if (args[i] === name && i + 1 < args.length) return args[i + 1];
  }
  return undefined;
}

function getMultiFlag(name) {
  const prefix = name + '=';
  const out = [];
  for (let i = 0; i < args.length; i += 1) {
    if (args[i].startsWith(prefix)) out.push(args[i].slice(prefix.length));
    else if (args[i] === name && i + 1 < args.length) out.push(args[i + 1]);
  }
  return out;
}

function colorOf(s) {
  if (typeof s.color === 'string' && s.color) return s.color;
  for (const t of s.tags || []) {
    const cleaned = String(t || '').replace(/^#+/, '').toLowerCase();
    if (cleaned.startsWith('color/')) return cleaned.slice(6);
  }
  return null;
}

function filterSnippets(items, queryText) {
  const status = getFlag('--status') || 'active';
  const source = getFlag('--source');
  const color = getFlag('--color');
  const conversationId = getFlag('--conversation-id');
  const limit = Number(getFlag('--limit') || 50);
  let list = items.slice();
  if (conversationId) {
    list = list.filter((s) => s.sourceURL === 'conversation://' + conversationId ||
      s.sourceURL === conversationId || s.conversationContext?.sessionID === conversationId);
  }
  if (status === 'active') list = list.filter((s) => s.status !== 'synthesized');
  else if (status !== 'all') list = list.filter((s) => s.status === status);
  if (source) list = list.filter((s) => s.sourcePlatform === source);
  if (color) list = list.filter((s) => colorOf(s) === color.toLowerCase());
  if (queryText) {
    const q = queryText.toLowerCase();
    list = list.filter((s) =>
      [s.title, s.verbatimText, s.sourceURL, s.conversationContext?.sessionID]
        .filter(Boolean)
        .join('\\n')
        .toLowerCase()
        .includes(q)
    );
  }
  return list.slice(0, limit);
}

if (cmd === 'list') {
  console.log(JSON.stringify({ snippets: filterSnippets(state.snippets, ''), resolution: { online: {} }, pendingOutboxCount: 0 }));
} else if (cmd === 'search') {
  const dd = args.indexOf('--');
  const q = dd !== -1 ? args[dd + 1] : args[1];
  console.log(JSON.stringify({ snippets: filterSnippets(state.snippets, q), resolution: { online: {} }, pendingOutboxCount: 0 }));
} else if (cmd === 'get') {
  const found = state.snippets.find((s) => s.id === args[1]);
  if (!found) fail('Snippet not found: ' + args[1]);
  console.log(JSON.stringify(found));
} else if (cmd === 'place' && args[1] === 'list') {
  console.log(JSON.stringify({ places: [], resolution: { online: {} } }));
} else if (cmd === 'create') {
  if (readOnly) fail('AI write access is disabled in read-only mode (read_only).');
  state.nextId += 1;
  const id = 'rw-p2-' + state.nextId;
  const tags = getMultiFlag('--tag');
  const color = getFlag('--color') || null;
  const sourcePlatform = getFlag('--source') || 'antigravity';
  const stepRaw = getFlag('--step-index');
  const turnRaw = getFlag('--turn-index');
  const role = getFlag('--role') || undefined;
  const messageAnchor = {};
  if (stepRaw !== undefined) messageAnchor.stepIndex = Number(stepRaw);
  if (turnRaw !== undefined) messageAnchor.turnIndex = Number(turnRaw);
  if (role !== undefined) messageAnchor.role = role;
  const created = {
    id,
    status: 'ready',
    sourcePlatform,
    title: getFlag('--title') || null,
    sessionTopic: getFlag('--session') || null,
    contextSummary: getFlag('--context') || null,
    keywords: (getFlag('--keywords') || '').split(',').filter(Boolean),
    tags: ['rewind/ready', 'source/' + sourcePlatform, ...tags, ...(color ? ['color/' + color] : [])],
    color,
    places: [],
    sourceTitle: getFlag('--source-title') || 'Antigravity',
    sourceURL: getFlag('--source-url') || null,
    verbatimText: stdinText,
    createdAt: '2026-12-01T14:00:00Z',
    messageAnchor: Object.keys(messageAnchor).length > 0 ? messageAnchor : null,
    notes: [],
  };
  state.snippets.push(created);
  save();
  console.log(JSON.stringify(created));
} else if (cmd === 'update') {
  if (readOnly) fail('AI write access is disabled in read-only mode (read_only).');
  const found = state.snippets.find((s) => s.id === args[1]);
  if (!found) fail('Snippet not found: ' + args[1]);
  const title = getFlag('--title');
  if (title !== undefined) found.title = title || null;
  const color = getFlag('--color');
  const clearColor = args.includes('--clear-color');
  found.tags = Array.isArray(found.tags) ? found.tags : [];
  if (clearColor) {
    found.color = null;
    found.tags = found.tags.filter((t) => !String(t).replace(/^#+/, '').toLowerCase().startsWith('color/'));
  } else if (color !== undefined) {
    found.color = color;
    found.tags = found.tags.filter((t) => !String(t).replace(/^#+/, '').toLowerCase().startsWith('color/'));
    found.tags.push('color/' + color);
  }
  save();
  console.log(JSON.stringify(found));
} else if (cmd === 'note') {
  if (readOnly) fail('AI write access is disabled in read-only mode (read_only).');
  const found = state.snippets.find((s) => s.id === args[1]);
  if (!found) fail('Snippet not found: ' + args[1]);
  found.notes = Array.isArray(found.notes) ? found.notes : [];
  found.notes.push({ id: 'n-' + (found.notes.length + 1), author: 'me', content: stdinText, createdAt: '2026-12-01T14:05:00Z' });
  save();
  console.log(JSON.stringify(found));
} else if (cmd === 'delete') {
  if (readOnly) fail('AI write access is disabled in read-only mode (read_only).');
  const idx = state.snippets.findIndex((s) => s.id === args[1]);
  if (idx === -1) fail('Snippet not found: ' + args[1]);
  state.snippets.splice(idx, 1);
  save();
  console.log(JSON.stringify({ id: args[1], deleted: true }));
} else {
  fail('Unknown command: ' + cmd, 2);
}
`;
  fs.writeFileSync(scriptPath, script, { mode: 0o755 });
  fs.chmodSync(scriptPath, 0o755);

  const readCalls = () => {
    if (!fs.existsSync(logPath)) return [];
    const text = fs.readFileSync(logPath, 'utf8').trim();
    return text ? text.split('\n').map((l) => JSON.parse(l)) : [];
  };
  return { scriptPath, readCalls, statePath };
}

class MiniTextNode {
  constructor(value) {
    this.nodeType = 3;
    this.nodeValue = String(value ?? '');
    this.parentElement = null;
    this.childNodes = [];
  }
  get textContent() {
    return this.nodeValue;
  }
  set textContent(v) {
    this.nodeValue = String(v ?? '');
  }
}

class MiniElement {
  constructor(tagName, ownerDocument) {
    this.tagName = String(tagName || 'DIV').toUpperCase();
    this.nodeType = 1;
    this.ownerDocument = ownerDocument;
    this.attrs = new Map();
    this.dataset = {};
    this.style = {};
    this.childNodes = [];
    this.parentElement = null;
    this.listeners = new Map();
    this.value = '';
    this.checked = false;
    this.disabled = false;
    this._rect = { top: 120, left: 200, width: 26, height: 26, bottom: 146, right: 226 };
    this.classList = {
      _set: new Set(),
      add: (...cls) => cls.forEach((c) => this.classList._set.add(c)),
      remove: (...cls) => cls.forEach((c) => this.classList._set.delete(c)),
      toggle: (c, f) =>
        f === undefined
          ? (this.classList._set.has(c) ? this.classList._set.delete(c) : this.classList._set.add(c))
          : f
            ? this.classList._set.add(c)
            : this.classList._set.delete(c),
      contains: (c) => this.classList._set.has(c),
    };
  }
  get isConnected() {
    let cur = this;
    while (cur) {
      if (
        cur === this.ownerDocument.documentElement ||
        cur === this.ownerDocument.body ||
        cur === this.ownerDocument.head
      ) {
        return true;
      }
      cur = cur.parentElement;
    }
    return false;
  }
  get id() {
    return this.attrs.get('id') || '';
  }
  set id(val) {
    this.attrs.set('id', String(val));
  }
  get children() {
    return this.childNodes.filter((n) => n.nodeType === 1);
  }
  get firstElementChild() {
    return this.children[0] || null;
  }
  get textContent() {
    return this.childNodes.map((n) => (n.nodeType === 3 ? n.nodeValue : n.textContent)).join('');
  }
  set textContent(val) {
    this.childNodes = [];
    if (val !== '' && val != null) {
      this.appendChild(new MiniTextNode(val));
    }
  }
  get className() {
    return [...this.classList._set].join(' ');
  }
  set className(val) {
    this.classList._set = new Set(String(val || '').split(/\s+/).filter(Boolean));
  }
  setAttribute(name, value) {
    const v = String(value);
    this.attrs.set(name, v);
    if (name === 'class') this.className = v;
  }
  getAttribute(name) {
    return this.attrs.has(name) ? this.attrs.get(name) : null;
  }
  hasAttribute(name) {
    return this.attrs.has(name);
  }
  removeAttribute(name) {
    this.attrs.delete(name);
  }
  appendChild(child) {
    if (child.parentElement) child.parentElement.removeChild(child);
    child.parentElement = this;
    this.childNodes.push(child);
    return child;
  }
  removeChild(child) {
    const idx = this.childNodes.indexOf(child);
    if (idx >= 0) {
      this.childNodes.splice(idx, 1);
      child.parentElement = null;
    }
    return child;
  }
  remove() {
    if (this.parentElement) this.parentElement.removeChild(this);
  }
  contains(target) {
    for (let cur = target; cur; cur = cur.parentElement) {
      if (cur === this) return true;
    }
    return false;
  }
  addEventListener(type, fn) {
    if (!this.listeners.has(type)) this.listeners.set(type, new Set());
    this.listeners.get(type).add(fn);
  }
  removeEventListener(type, fn) {
    this.listeners.get(type)?.delete(fn);
  }
  dispatchEvent(ev) {
    const set = this.listeners.get(ev.type);
    if (set) for (const fn of [...set]) fn(ev);
    return !ev.defaultPrevented;
  }
  click() {
    this.dispatchEvent({
      type: 'click',
      target: this,
      currentTarget: this,
      preventDefault() {},
      stopPropagation() {},
    });
  }
  getBoundingClientRect() {
    return this._rect;
  }
  matches(selector) {
    return selector.split(',').some((part) => {
      let rest = part.trim();
      if (!rest) return false;
      const attrChecks = [];
      rest = rest.replace(/\[([^\]=*]+)(?:(\*?=)"([^"]*)"(?:\s+i)?)?\]/g, (full, name, op, val) => {
        attrChecks.push({ name: name.trim(), op, val, ci: /\s+i\]$/.test(full) });
        return '';
      });
      const idMatch = rest.match(/#([a-zA-Z0-9_-]+)/);
      if (idMatch) {
        if (this.id !== idMatch[1]) return false;
        rest = rest.replace(idMatch[0], '');
      }
      const tag = rest.trim().toUpperCase();
      if (tag && tag !== '*' && this.tagName !== tag) return false;
      for (const chk of attrChecks) {
        const actual = this.getAttribute(chk.name);
        if (!chk.op) {
          if (actual === null) return false;
        } else if (chk.op === '=') {
          if (actual !== chk.val) return false;
        } else if (chk.op === '*=') {
          if (actual === null) return false;
          const a = chk.ci ? actual.toLowerCase() : actual;
          const b = chk.ci ? chk.val.toLowerCase() : chk.val;
          if (!a.includes(b)) return false;
        }
      }
      return true;
    });
  }
  closest(selector) {
    for (let cur = this; cur; cur = cur.parentElement) {
      if (cur.matches(selector)) return cur;
    }
    return null;
  }
  querySelectorAll(selector) {
    const out = [];
    const walk = (node) => {
      for (const ch of node.children) {
        if (ch.matches(selector)) out.push(ch);
        walk(ch);
      }
    };
    walk(this);
    return out;
  }
  querySelector(selector) {
    return this.querySelectorAll(selector)[0] || null;
  }
}

function createCanvasHarness({ pathname = '/c/conv-p2', rpcHandler = null } = {}) {
  const docListeners = new Map();
  const winListeners = new Map();
  const rpcCalls = [];

  const doc = {
    readyState: 'complete',
    title: 'Canvas Session - Antigravity',
    documentElement: null,
    head: null,
    body: null,
    createElement(tag) {
      return new MiniElement(tag, doc);
    },
    createElementNS(_ns, tag) {
      return new MiniElement(tag, doc);
    },
    getElementById(id) {
      return doc.documentElement.querySelector('#' + id);
    },
    querySelectorAll(sel) {
      return doc.documentElement.querySelectorAll(sel);
    },
    querySelector(sel) {
      return doc.documentElement.querySelector(sel);
    },
    addEventListener(type, fn) {
      if (!docListeners.has(type)) docListeners.set(type, new Set());
      docListeners.get(type).add(fn);
    },
    removeEventListener(type, fn) {
      docListeners.get(type)?.delete(fn);
    },
    dispatchEvent(ev) {
      const set = docListeners.get(ev.type);
      if (set) for (const fn of [...set]) fn(ev);
      return !ev.defaultPrevented;
    },
  };

  doc.documentElement = new MiniElement('html', doc);
  doc.head = doc.documentElement.appendChild(new MiniElement('head', doc));
  doc.body = doc.documentElement.appendChild(new MiniElement('body', doc));

  const sandbox = {
    console,
    setTimeout,
    clearTimeout,
    Date,
    Math,
    JSON,
    Object,
    Array,
    Number,
    String,
    Boolean,
    RegExp,
    Promise,
    Set,
    WeakSet,
    Map,
    Error,
    encodeURIComponent,
    decodeURIComponent,
    innerWidth: 1200,
    innerHeight: 800,
    document: doc,
    location: { pathname, href: 'https://127.0.0.1:59839' + pathname },
    navigator: { language: 'zh-CN' },
    addEventListener(type, fn) {
      if (!winListeners.has(type)) winListeners.set(type, new Set());
      winListeners.get(type).add(fn);
    },
    removeEventListener(type, fn) {
      winListeners.get(type)?.delete(fn);
    },
    dispatchEvent(ev) {
      const set = winListeners.get(ev.type);
      if (set) for (const fn of [...set]) fn(ev);
    },
    MutationObserver: class {
      observe() {}
      disconnect() {}
    },
    __CODING_REWIND_BOOTSTRAP__: { version: '0.12.0' },
  };
  if (typeof rpcHandler === 'function') {
    sandbox.__codingRewindHost = (raw) => {
      const req = JSON.parse(raw);
      rpcCalls.push(req);
      Promise.resolve()
        .then(() => rpcHandler(req.method, req.params))
        .then(
          (res) => sandbox.__codingRewindOnReply?.(req.id, true, res),
          (err) => sandbox.__codingRewindOnReply?.(req.id, false, { message: err?.message || String(err) })
        );
    };
  }
  sandbox.window = sandbox;
  sandbox.globalThis = sandbox;
  vm.runInNewContext(injectSource, sandbox, { filename: 'inject-client.js' });
  return { doc, sandbox, api: sandbox.__codingRewind, rpcCalls, docListeners, winListeners };
}

function encodeWsFrame(opcode, payloadBuffer) {
  const payload = Buffer.isBuffer(payloadBuffer)
    ? payloadBuffer
    : Buffer.from(String(payloadBuffer || ''), 'utf8');
  const len = payload.length;
  let header;
  if (len < 126) {
    header = Buffer.from([0x80 | (opcode & 0x0f), len]);
  } else if (len < 65536) {
    header = Buffer.alloc(4);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = 126;
    header.writeUInt16BE(len, 2);
  } else {
    header = Buffer.alloc(10);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(len), 2);
  }
  return Buffer.concat([header, payload]);
}

function sendWsJson(socket, obj) {
  if (!socket.destroyed && socket.writable) {
    socket.write(encodeWsFrame(0x1, Buffer.from(JSON.stringify(obj), 'utf8')));
  }
}

async function startRpcMockCdpServer({
  origin = 'https://127.0.0.1:44444',
  conversationId = 'conv-rpc-1',
  conversationTitle = 'Fullstack RPC Chat',
  version = '0.12.0',
} = {}) {
  const sockets = new Set();
  const replies = [];
  const broadcasts = [];
  let activeSocket = null;
  let actualPort = 0;

  const server = http.createServer((req, res) => {
    if (req.method === 'GET' && req.url === '/json/list') {
      const targets = [
        {
          id: 'rpc-target-1',
          type: 'page',
          title: `${conversationTitle} - Antigravity`,
          url: `${origin}/c/${conversationId}`,
          webSocketDebuggerUrl: `ws://127.0.0.1:${actualPort}/devtools/page/rpc-target-1`,
        },
      ];
      const body = JSON.stringify(targets);
      res.writeHead(200, {
        'Content-Type': 'application/json; charset=utf-8',
        'Content-Length': Buffer.byteLength(body, 'utf8'),
      });
      res.end(body);
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const handleCmd = (socket, msg) => {
    const { id, method, params = {} } = msg;
    if (method === 'Page.enable' || method === 'Runtime.addBinding') {
      sendWsJson(socket, { id, result: {} });
      return;
    }
    if (method === 'Page.getFrameTree') {
      sendWsJson(socket, { id, result: { frameTree: { frame: { id: 'frame-main' } } } });
      return;
    }
    if (method === 'Runtime.enable') {
      sendWsJson(socket, {
        method: 'Runtime.executionContextCreated',
        params: {
          context: {
            id: 101,
            origin,
            auxData: { isDefault: true, frameId: 'frame-main' },
          },
        },
      });
      sendWsJson(socket, { id, result: {} });
      return;
    }
    if (method === 'Page.addScriptToEvaluateOnNewDocument') {
      sendWsJson(socket, { id, result: { identifier: 'rpc-script-1' } });
      return;
    }
    if (method === 'Runtime.evaluate') {
      const expr = String(params.expression || '');
      if (expr.includes('__codingRewindOnReply')) {
        const m = expr.match(/__codingRewindOnReply\?\.\((.*)\)$/);
        if (m) {
          const parsed = JSON.parse(`[${m[1]}]`);
          replies.push({ id: parsed[0], ok: parsed[1], payload: parsed[2] });
        }
      } else if (expr.includes('__codingRewindOnEvent')) {
        const m = expr.match(/__codingRewindOnEvent\((.*)\)$/);
        if (m) {
          const parsed = JSON.parse(`[${m[1]}]`);
          broadcasts.push({ eventName: parsed[0], payload: parsed[1] });
        }
      }
      if (expr.includes('conversationTitle') && params.returnByValue) {
        sendWsJson(socket, {
          id,
          result: {
            result: {
              value: {
                version,
                healthy: true,
                conversationId,
                conversationTitle,
                focused: true,
                error: '',
              },
            },
          },
        });
        return;
      }
      sendWsJson(socket, { id, result: { result: { value: undefined } } });
      return;
    }
    sendWsJson(socket, { id, result: {} });
  };

  server.on('upgrade', (req, socket, head) => {
    const key = req.headers['sec-websocket-key'];
    const accept = crypto.createHash('sha1').update(key + WS_MAGIC_GUID).digest('base64');
    socket.write(
      [
        'HTTP/1.1 101 Switching Protocols',
        'Upgrade: websocket',
        'Connection: Upgrade',
        `Sec-WebSocket-Accept: ${accept}`,
        '',
        '',
      ].join('\r\n')
    );
    sockets.add(socket);
    activeSocket = socket;
    socket.on('close', () => sockets.delete(socket));
    socket.on('error', () => sockets.delete(socket));

    let buffer = Buffer.alloc(0);
    let fragments = [];
    const consume = () => {
      while (buffer.length >= 2) {
        const fin = (buffer[0] & 0x80) !== 0;
        const opcode = buffer[0] & 0x0f;
        const masked = (buffer[1] & 0x80) !== 0;
        let len = buffer[1] & 0x7f;
        let off = 2;
        if (len === 126) {
          if (buffer.length < off + 2) return;
          len = buffer.readUInt16BE(off);
          off += 2;
        } else if (len === 127) {
          if (buffer.length < off + 8) return;
          len = Number(buffer.readBigUInt64BE(off));
          off += 8;
        }
        let mask = null;
        if (masked) {
          if (buffer.length < off + 4) return;
          mask = buffer.subarray(off, off + 4);
          off += 4;
        }
        if (buffer.length < off + len) return;
        const raw = Buffer.from(buffer.subarray(off, off + len));
        buffer = buffer.subarray(off + len);
        if (mask) {
          for (let i = 0; i < raw.length; i += 1) raw[i] ^= mask[i & 3];
        }
        if (opcode === 0x8) {
          socket.end();
          return;
        }
        if (opcode === 0x1 || opcode === 0x0) {
          fragments.push(raw);
          if (fin) {
            const text = Buffer.concat(fragments).toString('utf8');
            fragments = [];
            try {
              handleCmd(socket, JSON.parse(text));
            } catch {
            }
          }
        }
      }
    };
    if (head && head.length > 0) {
      buffer = Buffer.concat([buffer, head]);
      consume();
    }
    socket.on('data', (chunk) => {
      buffer = Buffer.concat([buffer, chunk]);
      consume();
    });
  });

  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => {
      server.removeListener('error', reject);
      resolve();
    });
  });
  actualPort = server.address().port;

  let rpcSeq = 0;
  const invokeBinding = async (method, params = {}) => {
    const id = String(++rpcSeq);
    const before = replies.length;
    sendWsJson(activeSocket, {
      method: 'Runtime.bindingCalled',
      params: {
        name: '__codingRewindHost',
        executionContextId: 101,
        payload: JSON.stringify({ id, method, params }),
      },
    });
    const deadline = Date.now() + 4000;
    while (Date.now() < deadline) {
      const found = replies.slice(before).find((r) => String(r.id) === id);
      if (found) return found;
      await flush(15);
    }
    throw new Error(`Timed out waiting for RPC reply to ${method}`);
  };

  return {
    port: actualPort,
    replies,
    broadcasts,
    invokeBinding,
    async close() {
      for (const s of sockets) {
        try {
          s.destroy();
        } catch {
        }
      }
      sockets.clear();
      await new Promise((resolve) => server.close(() => resolve()));
    },
  };
}

test('pane-settings enforces default OFF, 0700/0600 atomic persistence, invalid fallback, corrupt recovery, and symlink safety', () => {
  assert.deepEqual(DEFAULT_PANE_SETTINGS, {
    canvasButtonsEnabled: false,
    showOnUser: true,
    showOnAssistant: true,
    defaultColor: 'amber',
  });

  assert.deepEqual(
    normalizePaneSettings({
      canvasButtonsEnabled: 'yes',
      showOnUser: 0,
      showOnAssistant: null,
      defaultColor: 'neon-pink',
    }),
    DEFAULT_PANE_SETTINGS
  );

  assert.deepEqual(
    normalizePaneSettings(
      { defaultColor: '#COLOR/PURPLE', showOnUser: false },
      { canvasButtonsEnabled: true, showOnUser: true, showOnAssistant: false, defaultColor: 'blue' }
    ),
    {
      canvasButtonsEnabled: true,
      showOnUser: false,
      showOnAssistant: false,
      defaultColor: 'purple',
    }
  );

  const root = makeTempDir();
  const dataDir = join(root, 'private-data');
  try {
    const store = createPaneSettingsStore({ dataDir });
    assert.equal(store.filePath, join(dataDir, 'antigravity-pane-settings.json'));
    assert.deepEqual(store.get(), DEFAULT_PANE_SETTINGS);

    const updated = store.update({ canvasButtonsEnabled: true, defaultColor: 'rose', showOnUser: false });
    assert.deepEqual(updated, {
      canvasButtonsEnabled: true,
      showOnUser: false,
      showOnAssistant: true,
      defaultColor: 'rose',
    });

    const dirStat = fs.statSync(dataDir);
    assert.equal(dirStat.mode & 0o777, 0o700);
    const fileStat = fs.statSync(store.filePath);
    assert.equal(fileStat.mode & 0o777, 0o600);

    const reloaded = createPaneSettingsStore({ dataDir });
    assert.deepEqual(reloaded.get(), updated);

    const partial = reloaded.update({ defaultColor: 'invalid-color', showOnAssistant: false });
    assert.deepEqual(partial, {
      canvasButtonsEnabled: true,
      showOnUser: false,
      showOnAssistant: false,
      defaultColor: 'rose',
    });

    assert.throws(() => store.update(null), (err) => err.statusCode === 400);
    assert.throws(() => store.update(['bad']), (err) => err.statusCode === 400);

    const settings = '{"canvasButtonsEnabled":true}'.padEnd(65536);
    fs.writeFileSync(store.filePath, settings);
    assert.equal(store.get().canvasButtonsEnabled, true);
    fs.writeFileSync(store.filePath, settings + ' ');
    assert.deepEqual(store.get(), DEFAULT_PANE_SETTINGS);

    fs.writeFileSync(store.filePath, '{corrupt json!!!', { mode: 0o600 });
    assert.deepEqual(store.get(), DEFAULT_PANE_SETTINGS);

    const targetFile = join(root, 'decoy.json');
    fs.writeFileSync(targetFile, JSON.stringify({ canvasButtonsEnabled: true }), { mode: 0o600 });
    fs.unlinkSync(store.filePath);
    fs.symlinkSync(targetFile, store.filePath);
    assert.deepEqual(store.get(), DEFAULT_PANE_SETTINGS);
    assert.throws(() => store.update({ canvasButtonsEnabled: true }), /unsafe target/i);
  } finally {
    fs.rmSync(root, { recursive: true, force: true });
  }
});

test('knowledge roles cannot be edited through custom tag deltas', () => {
  for (const tag of ['role', '#ROLE', '##RoLe/claim', 'ROLE/EVIDENCE', 'role/decision']) {
    assert.equal(normalizeCustomTag(tag), '');
    assert.throws(() => buildUpdateArgs('rw-1', { removeTags: [tag] }), { statusCode: 400 });
  }
  assert.equal(normalizeCustomTag('roleplay'), 'roleplay');
});

test('cli-bridge handles 5-color validation, create anchors, update color/clear-color, markdown export, and import preservation', async () => {
  assert.deepEqual(VALID_COLORS, ['amber', 'blue', 'green', 'purple', 'rose']);
  assert.equal(normalizeSnippetColor('AMBER'), 'amber');
  assert.equal(normalizeSnippetColor('#color/blue'), 'blue');
  assert.equal(normalizeSnippetColor('color/rose'), 'rose');
  assert.equal(normalizeSnippetColor('orange'), '');
  assert.equal(isColorTag('#color/green'), true);
  assert.equal(isColorTag('color'), true);
  assert.equal(isColorTag('project/alpha'), false);
  assert.equal(normalizeCustomTag('color/blue'), '');
  assert.equal(normalizeCustomTag('#color/amber'), '');
  assert.equal(normalizeCustomTag('project/alpha'), 'project/alpha');

  assert.equal(extractSnippetColor({ color: 'purple', tags: ['color/blue'] }), 'purple');
  assert.equal(extractSnippetColor({ tags: ['rewind/ready', '#color/green'] }), 'green');
  assert.equal(extractSnippetColor({ tags: ['rewind/ready'] }), '');

  assert.deepEqual(buildUpdateArgs('rw-1', { color: 'blue' }), [
    'update',
    'rw-1',
    '--color=blue',
    '--json',
  ]);
  assert.deepEqual(buildUpdateArgs('rw-1', { color: null }), [
    'update',
    'rw-1',
    '--clear-color',
    '--json',
  ]);
  assert.deepEqual(buildUpdateArgs('rw-1', { color: '' }), [
    'update',
    'rw-1',
    '--clear-color',
    '--json',
  ]);
  assert.throws(() => buildUpdateArgs('rw-1', { color: 'yellow' }), (err) => err.statusCode === 400);
  assert.throws(() => buildUpdateArgs('rw-1', { addTags: ['color/amber'] }), (err) => err.statusCode === 400);

  const builtCreate = buildCreateArgs({
    text: 'Anchored colored snippet',
    sourcePlatform: 'antigravity',
    sourceTitle: 'Chat A',
    sourceURL: 'conversation://conv-a',
    color: 'rose',
    stepIndex: 12,
    turnIndex: 4,
    role: 'assistant',
  });
  assert.deepEqual(builtCreate.args, [
    'create',
    '--stdin',
    '--color=rose',
    '--source=antigravity',
    '--source-title=Chat A',
    '--source-url=conversation://conv-a',
    '--step-index=12',
    '--turn-index=4',
    '--role=assistant',
    '--json',
  ]);
  assert.throws(() => buildCreateArgs({ text: 'ok', color: 'cyan' }), (err) => err.statusCode === 400);
  assert.throws(() => buildCreateArgs({ text: 'ok', stepIndex: -1 }), (err) => err.statusCode === 400);
  assert.throws(() => buildCreateArgs({ text: 'ok', role: 'system' }), (err) => err.statusCode === 400);

  const mdEn = exportSnippetsMarkdown(
    [
      {
        id: 'rw-c1',
        title: 'Colored Card',
        color: 'purple',
        tags: ['rewind/ready', 'color/purple', 'project/alpha', 'note'],
        verbatimText: 'Body text',
        sourceURL: 'conversation://conv-a',
        createdAt: '2026-12-01T10:00:00Z',
      },
    ],
    { language: 'en' }
  );
  assert.match(mdEn, /- Color: purple/);
  assert.equal(mdEn.includes('#color/purple'), false);

  const mdZh = exportSnippetsMarkdown(
    [
      {
        id: 'rw-c2',
        title: '彩色卡片',
        tags: ['rewind/ready', 'color/amber'],
        verbatimText: '正文内容',
        createdAt: '2026-12-01T10:00:00Z',
      },
    ],
    { language: 'zh-CN' }
  );
  assert.match(mdZh, /- 色标：amber/);

  const capturedInputs = [];
  const report = await importSnippets(
    [
      {
        verbatimText: 'Imported colored anchored text',
        color: 'green',
        tags: ['rewind/ready', 'color/green', 'project/beta', 'custom'],
        sourcePlatform: 'antigravity',
        sourceURL: 'conversation://conv-imp',
        messageAnchor: { stepIndex: 5, turnIndex: 1, role: 'user' },
      },
    ],
    {
      existingSnippets: [],
      createSnippet: async (input) => {
        capturedInputs.push(input);
        return { id: 'rw-imp-1', ...input };
      },
    }
  );
  assert.equal(report.imported, 1);
  assert.equal(capturedInputs[0].color, 'green');
  assert.equal(capturedInputs[0].stepIndex, 5);
  assert.equal(capturedInputs[0].turnIndex, 1);
  assert.equal(capturedInputs[0].role, 'user');
  assert.deepEqual(capturedInputs[0].tags, ['project/beta', 'custom']);

  const dir = makeTempDir();
  try {
    const cli = createStatefulColorCli(dir, {
      snippets: [
        { id: 's-amber', status: 'ready', sourcePlatform: 'antigravity', color: 'amber', tags: ['color/amber'], verbatimText: 'Amber item' },
        { id: 's-blue', status: 'ready', sourcePlatform: 'antigravity', color: 'blue', tags: ['color/blue'], verbatimText: 'Blue item' },
      ],
    });
    const bridge = createCliBridge({ dataDir: dir, cliBin: cli.scriptPath });
    const blueList = await bridge.listSnippets({ window: 'all', color: 'blue' });
    assert.deepEqual(blueList.snippets.map((s) => s.id), ['s-blue']);
    const searchAmber = await bridge.searchSnippets('item', { color: 'amber' });
    assert.deepEqual(searchAmber.snippets.map((s) => s.id), ['s-amber']);
    await assert.rejects(() => bridge.listSnippets({ color: 'invalid' }), (err) => err.statusCode === 400);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('cdp-host.broadcast delivers events to all attached windows and isolates failing clients', async () => {
  const dir = makeTempDir();
  const portFile = join(dir, 'DevToolsActivePort');
  const injectFixture = join(dir, 'inject-fixture.js');
  fs.writeFileSync(portFile, '45678\n/devtools/browser/test\n', 'utf8');
  fs.writeFileSync(injectFixture, 'globalThis.__loaded = true;', 'utf8');

  const receivedByWin1 = [];
  const receivedByWin2 = [];
  let failWin2 = false;

  const makeMockClient = (bucket, shouldFailFn) => ({
    socket: { readyState: 1, addEventListener() {}, close() {} },
    onEvent() { return () => {}; },
    async send(method, params = {}) {
      if (method === 'Page.getFrameTree') return { frameTree: { frame: { id: 'f1' } } };
      if (method === 'Page.addScriptToEvaluateOnNewDocument') return { identifier: 'id-1' };
      if (method === 'Runtime.evaluate' && String(params.expression || '').includes('__codingRewindOnEvent')) {
        if (shouldFailFn()) throw new Error('Tab disconnected');
        bucket.push(String(params.expression));
      }
      return { result: { value: undefined } };
    },
    close() {},
  });

  const c1 = makeMockClient(receivedByWin1, () => false);
  const c2 = makeMockClient(receivedByWin2, () => failWin2);
  const clientsByUrl = new Map([
    ['ws://127.0.0.1:45678/w1', c1],
    ['ws://127.0.0.1:45678/w2', c2],
  ]);

  const targets = [
    { id: 'w1', type: 'page', title: 'Antigravity 1', url: 'https://127.0.0.1:44444/c/conv-1', webSocketDebuggerUrl: 'ws://127.0.0.1:45678/w1' },
    { id: 'w2', type: 'page', title: 'Antigravity 2', url: 'https://127.0.0.1:44444/c/conv-2', webSocketDebuggerUrl: 'ws://127.0.0.1:45678/w2' },
  ];

  const host = startCdpHost({
    version: '0.12.0',
    portFile,
    injectScriptPath: injectFixture,
    pollIntervalMs: 0,
    connect: async (wsUrl) => clientsByUrl.get(wsUrl),
    fetchImpl: async () => ({ ok: true, json: async () => targets }),
  });

  try {
    await host.ready;
    const res1 = await host.broadcast('settings.changed', { canvasButtonsEnabled: true });
    assert.deepEqual(res1, { delivered: 2, failed: 0 });
    assert.equal(receivedByWin1.length, 1);
    assert.equal(receivedByWin2.length, 1);
    assert.match(receivedByWin1[0], /__codingRewindOnEvent\("settings\.changed",\{"canvasButtonsEnabled":true\}\)/);

    failWin2 = true;
    const res2 = await host.broadcast('snippets.changed', { conversationId: 'conv-1' });
    assert.deepEqual(res2, { delivered: 1, failed: 1 });
    assert.equal(receivedByWin1.length, 2);
    assert.equal(receivedByWin2.length, 1);
  } finally {
    await host.stop();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('inject-client canvas buttons stay strictly OFF by default, migrate streaming fallback, handle stash/color/remove popover, read-only, isolation, and cleanup', async () => {
  assert.equal(injectSource.includes('agy-bm-fab'), false);
  assert.equal(injectSource.includes('Cmd+Shift+B'), false);
  assert.equal(injectSource.includes('Alt+B'), false);

  let hostSettings = {
    canvasButtonsEnabled: false,
    showOnUser: true,
    showOnAssistant: true,
    defaultColor: 'amber',
  };
  let hostReadOnly = false;
  let hostSnippets = [];

  const harness = createCanvasHarness({
    pathname: '/c/conv-p2',
    rpcHandler: (method, params) => {
      if (method === 'init') {
        return { version: '0.12.0', settings: hostSettings, readOnly: hostReadOnly, snippets: hostSnippets };
      }
      if (method === 'snippets.list') {
        return { ok: true, snippets: hostSnippets };
      }
      if (method === 'snippets.stash') {
        const created = {
          id: 'sn-1',
          color: params.color || 'amber',
          verbatimText: params.text,
          messageAnchor: {
            stepIndex: params.stepIndex,
            turnIndex: params.turnIndex,
            role: params.role,
          },
        };
        hostSnippets = [...hostSnippets, created];
        return { ok: true, snippet: created, deduplicated: false };
      }
      if (method === 'snippets.setColor') {
        hostSnippets = hostSnippets.map((s) =>
          s.id === params.id ? { ...s, color: params.color || null } : s
        );
        return { ok: true, snippet: { id: params.id, color: params.color || null } };
      }
      if (method === 'snippets.delete') {
        hostSnippets = hostSnippets.filter((s) => s.id !== params.id);
        return { ok: true, result: { deleted: true } };
      }
      throw new Error('Unexpected RPC: ' + method);
    },
  });

  const { doc, sandbox, api, rpcCalls } = harness;
  try {
    await flush();

    const userMsg = doc.body.appendChild(doc.createElement('div'));
    userMsg.setAttribute('data-testid', 'user-input-step');
    userMsg.setAttribute('data-step-index', '3');
    const userP = userMsg.appendChild(doc.createElement('p'));
    userP.textContent = 'Explain our Memos single source of truth design';
    const userActions = userMsg.appendChild(doc.createElement('div'));
    userActions.setAttribute('data-testid', 'user-message-actions');

    const agentMsg = doc.body.appendChild(doc.createElement('div'));
    agentMsg.setAttribute('data-testid', 'agent-response');
    agentMsg.setAttribute('data-step-index', '4');
    const preBlock = agentMsg.appendChild(doc.createElement('pre'));
    const codeCopyBtn = preBlock.appendChild(doc.createElement('button'));
    codeCopyBtn.setAttribute('aria-label', 'Copy');
    const agentP = agentMsg.appendChild(doc.createElement('p'));
    agentP.textContent = 'Memos remains the single source of truth via coding-rewind CLI';

    const ptRoot = doc.body.appendChild(doc.createElement('div'));
    ptRoot.setAttribute('data-agy-powertools-root', '1');
    const ptFakeUser = ptRoot.appendChild(doc.createElement('div'));
    ptFakeUser.setAttribute('data-testid', 'user-input-step');
    ptFakeUser.textContent = 'Ignored powertools node';

    const bmRoot = doc.body.appendChild(doc.createElement('div'));
    bmRoot.setAttribute('data-agy-bm-root', '1');
    const bmFakeAgent = bmRoot.appendChild(doc.createElement('div'));
    bmFakeAgent.setAttribute('data-testid', 'agent-response');
    bmFakeAgent.textContent = 'Ignored bm node';

    api.syncCanvasButtons();
    assert.equal(doc.querySelectorAll('[data-coding-rewind-btn]').length, 0);
    assert.equal(doc.querySelectorAll('[data-coding-rewind-inline-actions]').length, 0);
    assert.equal(doc.querySelectorAll('[data-coding-rewind-popover]').length, 0);

    hostSettings = { ...hostSettings, canvasButtonsEnabled: true };
    sandbox.__codingRewindOnEvent('settings.changed', hostSettings);
    await flush();

    assert.equal(userActions.querySelectorAll('[data-coding-rewind-btn]').length, 1);
    assert.equal(agentMsg.querySelectorAll('[data-coding-rewind-inline-actions]').length, 1);
    assert.equal(agentMsg.querySelectorAll('[data-coding-rewind-btn]').length, 1);
    assert.equal(preBlock.querySelectorAll('[data-coding-rewind-btn]').length, 0);
    assert.equal(ptRoot.querySelectorAll('[data-coding-rewind-btn]').length, 0);
    assert.equal(bmRoot.querySelectorAll('[data-coding-rewind-btn]').length, 0);

    const agentActionsRow = agentMsg.appendChild(doc.createElement('div'));
    const badBtn = agentActionsRow.appendChild(doc.createElement('button'));
    badBtn.setAttribute('aria-label', 'Bad response');
    api.syncCanvasButtons();
    assert.equal(agentMsg.querySelectorAll('[data-coding-rewind-inline-actions]').length, 0);
    assert.equal(agentActionsRow.querySelectorAll('[data-coding-rewind-btn]').length, 1);
    assert.equal(agentMsg.querySelectorAll('[data-coding-rewind-btn]').length, 1);

    sandbox.__codingRewindOnEvent('settings.changed', { ...hostSettings, showOnUser: false });
    await flush();
    assert.equal(userActions.querySelectorAll('[data-coding-rewind-btn]').length, 0);
    assert.equal(agentActionsRow.querySelectorAll('[data-coding-rewind-btn]').length, 1);

    sandbox.__codingRewindOnEvent('settings.changed', { ...hostSettings, showOnUser: true, showOnAssistant: false });
    await flush();
    assert.equal(userActions.querySelectorAll('[data-coding-rewind-btn]').length, 1);
    assert.equal(agentActionsRow.querySelectorAll('[data-coding-rewind-btn]').length, 0);

    sandbox.__codingRewindOnEvent('settings.changed', { ...hostSettings, showOnUser: true, showOnAssistant: true });
    await flush();
    const agentBtn = agentActionsRow.querySelector('[data-coding-rewind-btn]');
    assert.ok(agentBtn);
    const svgBefore = agentBtn.querySelector('svg');
    api.syncCanvasButtons();
    assert.equal(agentBtn.querySelector('svg'), svgBefore);

    agentBtn.click();
    await flush();
    const stashCall = rpcCalls.find((c) => c.method === 'snippets.stash');
    assert.ok(stashCall);
    assert.equal(stashCall.params.conversationId, 'conv-p2');
    assert.equal(stashCall.params.stepIndex, 4);
    assert.equal(stashCall.params.role, 'assistant');
    assert.equal(stashCall.params.color, 'amber');
    assert.match(stashCall.params.text, /Memos remains the single source of truth/);

    assert.equal(agentBtn.getAttribute('data-coding-rewind-saved'), '1');
    assert.equal(agentBtn.getAttribute('data-coding-rewind-color'), 'amber');
    assert.equal(agentBtn.querySelector('svg').getAttribute('fill'), '#f59e0b');

    agentBtn.click();
    const popover = doc.querySelector('[data-coding-rewind-popover]');
    assert.ok(popover);
    assert.equal(api.getCanvasState().popoverOpen, true);

    const purpleDot = popover.querySelector('[data-coding-rewind-color-opt="purple"]');
    assert.ok(purpleDot);
    purpleDot.click();
    await flush();
    assert.equal(
      rpcCalls.some((c) => c.method === 'snippets.setColor' && c.params.id === 'sn-1' && c.params.color === 'purple'),
      true
    );
    assert.equal(doc.querySelector('[data-coding-rewind-popover]'), null);
    assert.equal(agentBtn.getAttribute('data-coding-rewind-color'), 'purple');
    assert.equal(agentBtn.querySelector('svg').getAttribute('fill'), '#8b5cf6');

    agentBtn.click();
    const pop2 = doc.querySelector('[data-coding-rewind-popover]');
    assert.ok(pop2);
    pop2.querySelector('[data-coding-rewind-color-clear]').click();
    await flush();
    assert.equal(
      rpcCalls.some((c) => c.method === 'snippets.setColor' && c.params.id === 'sn-1' && c.params.color === null),
      true
    );
    assert.equal(agentBtn.getAttribute('data-coding-rewind-saved'), '1');
    assert.equal(agentBtn.getAttribute('data-coding-rewind-color'), '');
    assert.equal(agentBtn.querySelector('svg').getAttribute('fill'), '#3b82f6');

    agentBtn.click();
    assert.ok(doc.querySelector('[data-coding-rewind-popover]'));
    doc.dispatchEvent({ type: 'keydown', key: 'Escape' });
    assert.equal(doc.querySelector('[data-coding-rewind-popover]'), null);

    agentBtn.click();
    assert.ok(doc.querySelector('[data-coding-rewind-popover]'));
    doc.dispatchEvent({ type: 'mousedown', target: userP });
    assert.equal(doc.querySelector('[data-coding-rewind-popover]'), null);

    agentBtn.click();
    const pop3 = doc.querySelector('[data-coding-rewind-popover]');
    pop3.querySelector('[data-coding-rewind-remove]').click();
    await flush();
    assert.equal(
      rpcCalls.some((c) => c.method === 'snippets.delete' && c.params.id === 'sn-1'),
      true
    );
    assert.equal(agentBtn.getAttribute('data-coding-rewind-saved'), null);
    assert.equal(agentBtn.querySelector('svg').getAttribute('fill'), 'none');

    sandbox.__codingRewindOnEvent('settings.changed', { ...hostSettings, canvasButtonsEnabled: false });
    assert.equal(doc.querySelectorAll('[data-coding-rewind-btn]').length, 0);
    assert.equal(doc.querySelectorAll('[data-coding-rewind-inline-actions]').length, 0);
    assert.equal(doc.querySelectorAll('[data-coding-rewind-popover]').length, 0);
  } finally {
    api.dispose();
  }

  hostReadOnly = true;
  hostSettings = {
    canvasButtonsEnabled: true,
    showOnUser: true,
    showOnAssistant: true,
    defaultColor: 'blue',
  };
  hostSnippets = [
    {
      id: 'sn-ro',
      color: 'green',
      verbatimText: 'Read-only saved answer',
      messageAnchor: { stepIndex: 10, role: 'assistant' },
    },
  ];
  const roHarness = createCanvasHarness({
    pathname: '/c/conv-ro',
    rpcHandler: (method) => {
      if (method === 'init') {
        return { version: '0.12.0', settings: hostSettings, readOnly: true, snippets: hostSnippets };
      }
      if (method === 'snippets.list') return { ok: true, snippets: hostSnippets };
      throw new Error('Mutation must not be invoked in read-only mode: ' + method);
    },
  });
  try {
    await flush();
    const roMsg = roHarness.doc.body.appendChild(roHarness.doc.createElement('div'));
    roMsg.setAttribute('data-testid', 'agent-response');
    roMsg.setAttribute('data-step-index', '10');
    roMsg.textContent = 'Read-only saved answer';
    const roBar = roMsg.appendChild(roHarness.doc.createElement('div'));
    const roGood = roBar.appendChild(roHarness.doc.createElement('button'));
    roGood.setAttribute('aria-label', 'Good response');
    roHarness.api.syncCanvasButtons();

    const roBtn = roBar.querySelector('[data-coding-rewind-btn]');
    assert.ok(roBtn);
    assert.equal(roBtn.getAttribute('data-coding-rewind-saved'), '1');
    assert.equal(roBtn.getAttribute('data-coding-rewind-color'), 'green');

    const beforeRpcCount = roHarness.rpcCalls.length;
    roBtn.click();
    await flush();
    assert.equal(roHarness.rpcCalls.length, beforeRpcCount);
    assert.equal(roHarness.doc.querySelector('[data-coding-rewind-popover]'), null);
    const toast = roHarness.doc.querySelector('[role="status"]');
    assert.ok(toast);
    assert.match(toast.textContent, /只读|Read-only/);

    roHarness.api.dispose();
    assert.equal(roHarness.doc.querySelectorAll('[data-coding-rewind-btn]').length, 0);
  } finally {
    roHarness.api.dispose();
  }
});

test('web-ui exposes /api/settings auth/CSRF, color filtering & updates, mutation notifications, and VM UI for colors & settings', async () => {
  const dir = makeTempDir();
  const dataDir = join(dir, 'data');
  fs.mkdirSync(dataDir, { recursive: true });
  const cli = createStatefulColorCli(dir, {
    snippets: [
      {
        id: 'c-purple',
        status: 'ready',
        sourcePlatform: 'antigravity',
        title: 'Purple Card',
        color: 'purple',
        tags: ['rewind/ready', 'source/antigravity', 'color/purple', 'keep-me'],
        places: [],
        sourceTitle: 'Chat 1',
        sourceURL: 'conversation://conv-1',
        verbatimText: 'Purple body',
        createdAt: '2026-12-01T12:00:00Z',
        notes: [],
      },
      {
        id: 'c-amber',
        status: 'ready',
        sourcePlatform: 'web',
        title: 'Amber Card',
        color: 'amber',
        tags: ['rewind/ready', 'source/web', 'color/amber'],
        places: [],
        sourceTitle: 'Docs',
        sourceURL: 'https://example.com',
        verbatimText: 'Amber body',
        createdAt: '2026-12-01T11:00:00Z',
        notes: [],
      },
    ],
  });

  const paneSettings = createPaneSettingsStore({ dataDir });
  const cliBridge = createCliBridge({ dataDir, cliBin: cli.scriptPath });
  const mutations = [];
  const token = 'p2-webui-secret';
  const ui = await startWebUi({
    port: 0,
    token,
    version: '0.12.0',
    cliBridge,
    paneSettings,
    onMutation: (eventName, payload) => {
      mutations.push({ eventName, payload });
    },
  });

  const authHeaders = {
    'X-Sidecar-Token': token,
    'Content-Type': 'application/json',
  };

  try {
    const unauth = await fetch(`${ui.url}/api/settings`);
    assert.equal(unauth.status, 401);

    const getRes = await fetch(`${ui.url}/api/settings`, { headers: authHeaders });
    assert.equal(getRes.status, 200);
    const getJson = await getRes.json();
    assert.equal(getJson.ok, true);
    assert.deepEqual(getJson.settings, DEFAULT_PANE_SETTINGS);

    const csrfRes = await fetch(`${ui.url}/api/settings`, {
      method: 'POST',
      headers: { ...authHeaders, Origin: 'https://evil.example' },
      body: JSON.stringify({ canvasButtonsEnabled: true }),
    });
    assert.equal(csrfRes.status, 403);

    const badBodyRes = await fetch(`${ui.url}/api/settings`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify(['not-an-object']),
    });
    assert.equal(badBodyRes.status, 400);

    const postRes = await fetch(`${ui.url}/api/settings`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ canvasButtonsEnabled: true, defaultColor: 'blue', showOnAssistant: false }),
    });
    assert.equal(postRes.status, 200);
    const postJson = await postRes.json();
    assert.deepEqual(postJson.settings, {
      canvasButtonsEnabled: true,
      showOnUser: true,
      showOnAssistant: false,
      defaultColor: 'blue',
    });
    assert.deepEqual(mutations[0], { eventName: 'settings.changed', payload: postJson.settings });

    const colorListRes = await fetch(`${ui.url}/api/snippets?window=all&color=purple`, {
      headers: authHeaders,
    });
    assert.equal(colorListRes.status, 200);
    const colorListJson = await colorListRes.json();
    assert.deepEqual(colorListJson.snippets.map((s) => s.id), ['c-purple']);

    const badColorRes = await fetch(`${ui.url}/api/snippets?color=neon`, { headers: authHeaders });
    assert.equal(badColorRes.status, 400);

    const exportRes = await fetch(`${ui.url}/api/export?format=md&lang=en&window=all&color=purple`, {
      headers: authHeaders,
    });
    assert.equal(exportRes.status, 200);
    const exportText = await exportRes.text();
    assert.match(exportText, /Purple Card/);
    assert.match(exportText, /- Color: purple/);
    assert.equal(exportText.includes('Amber Card'), false);

    const patchColorRes = await fetch(`${ui.url}/api/snippets/c-purple`, {
      method: 'PATCH',
      headers: authHeaders,
      body: JSON.stringify({ color: 'green' }),
    });
    assert.equal(patchColorRes.status, 200);
    assert.equal((await patchColorRes.json()).snippet.color, 'green');
    assert.equal(mutations.some((m) => m.eventName === 'snippets.changed' && m.payload.id === 'c-purple'), true);

    const clearColorRes = await fetch(`${ui.url}/api/snippets/c-purple`, {
      method: 'PATCH',
      headers: authHeaders,
      body: JSON.stringify({ color: null }),
    });
    assert.equal(clearColorRes.status, 200);
    assert.equal((await clearColorRes.json()).snippet.color, null);

    const noteRes = await fetch(`${ui.url}/api/snippets/c-purple/notes`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify({ text: 'A note' }),
    });
    assert.equal(noteRes.status, 200);

    const importRes = await fetch(`${ui.url}/api/import`, {
      method: 'POST',
      headers: authHeaders,
      body: JSON.stringify([{ text: 'Imported colored', color: 'rose' }]),
    });
    assert.equal(importRes.status, 200);

    const delRes = await fetch(`${ui.url}/api/snippets/c-amber`, {
      method: 'DELETE',
      headers: authHeaders,
    });
    assert.equal(delRes.status, 200);
    assert.equal(
      mutations.filter((m) => m.eventName === 'snippets.changed').length >= 4,
      true
    );
  } finally {
    await ui.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }

  const html = renderAuxPaneHtml({ version: '0.12.0', language: 'zh-CN' });
  const scriptMatch = html.match(/<script>\s*([\s\S]*?)<\/script>/);
  assert.ok(scriptMatch);
  const inlineScript = scriptMatch[1];
  assert.doesNotThrow(() => new vm.Script(inlineScript, { filename: 'web-ui-p2-inline.js' }));

  const ids = [
    'readOnlyBadge',
    'statusBadge',
    'statusText',
    'settingsBtn',
    'langBtn',
    'settingsPanel',
    'settingsHeading',
    'settingCanvasEnabled',
    'settingCanvasEnabledLabel',
    'settingCanvasHelp',
    'settingShowUser',
    'settingShowUserLabel',
    'settingShowAssistant',
    'settingShowAssistantLabel',
    'settingDefaultColorLabel',
    'settingDefaultColorBar',
    'setupCard',
    'setupToggle',
    'setupBody',
    'setupDesc',
    'manualCmd',
    'copyCmdBtn',
    'tabCurrent',
    'tabAll',
    'windowBtn',
    'searchInput',
    'refreshBtn',
    'placeFilter',
    'sourceFilter',
    'statusFilter',
    'colorFilterBar',
    'snippetList',
    'exportMdBtn',
    'exportJsonBtn',
    'importJsonBtn',
    'importFileInput',
    'toast',
  ];

  const fakeDoc = {
    documentElement: { lang: 'zh-CN' },
    body: null,
    activeElement: null,
    createElement: (tag) => new MiniElement(tag, fakeDoc),
    getElementById: (id) => byId.get(id) || null,
    execCommand: () => true,
  };
  fakeDoc.body = new MiniElement('body', fakeDoc);
  const byId = new Map();
  for (const id of ids) {
    const tag = id.endsWith('Filter') ? 'select' : id.startsWith('setting') && !id.endsWith('Label') && !id.endsWith('Bar') && !id.endsWith('Panel') && !id.endsWith('Heading') && !id.endsWith('Help') && !id.endsWith('Btn') ? 'input' : 'div';
    const el = new MiniElement(tag, fakeDoc);
    el.id = id;
    if (id === 'settingsPanel' || id === 'readOnlyBadge') el.classList.add('hidden');
    byId.set(id, el);
  }

  const uiFetchCalls = [];
  let currentSettings = { ...DEFAULT_PANE_SETTINGS };
  const uiSnippets = [
    {
      id: 'ui-c1',
      status: 'ready',
      sourcePlatform: 'antigravity',
      title: 'Color Test Card',
      color: 'amber',
      tags: ['rewind/ready', 'source/antigravity', 'color/amber', 'project/alpha', 'keep-tag', 'role', '#RoLe/claim', 'ROLE/EVIDENCE'],
      places: [{ kind: 'project', slug: 'alpha' }],
      sourceTitle: 'Chat',
      sourceURL: 'conversation://conv-ui',
      verbatimText: 'Body with amber accent',
      createdAt: '2026-12-01T12:00:00Z',
      notes: [],
    },
  ];

  const uiSandbox = {
    document: fakeDoc,
    localStorage: { getItem: () => null, setItem: () => {} },
    location: { search: '?token=vm-p2-token' },
    navigator: { clipboard: { writeText: async () => {} } },
    URLSearchParams,
    Object,
    Array,
    Number,
    String,
    Boolean,
    Date,
    JSON,
    Promise,
    Error,
    isNaN,
    isFinite,
    encodeURIComponent,
    setTimeout: () => 1,
    clearTimeout: () => {},
    setInterval: () => 1,
    fetch: async (url, opts) => {
      uiFetchCalls.push({ url, opts });
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({ ok: true, readOnly: false, cdp: { connected: true }, activeConversationId: 'conv-ui' }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: [] }) };
      }
      if (url === '/api/settings' && (!opts || !opts.method || opts.method === 'GET')) {
        return { ok: true, status: 200, json: async () => ({ ok: true, settings: currentSettings, readOnly: false }) };
      }
      if (url === '/api/settings' && opts?.method === 'POST') {
        currentSettings = { ...currentSettings, ...JSON.parse(opts.body) };
        return { ok: true, status: 200, json: async () => ({ ok: true, settings: currentSettings }) };
      }
      if (url.startsWith('/api/snippets?')) {
        return {
          ok: true,
          status: 200,
          json: async () => ({ ok: true, snippets: uiSnippets, counts: { current: 1, all: 1 }, readOnly: false }),
        };
      }
      if (url.startsWith('/api/snippets/') && opts?.method === 'PATCH') {
        const body = JSON.parse(opts.body);
        const updated = { ...uiSnippets[0], color: body.color ?? uiSnippets[0].color };
        return { ok: true, status: 200, json: async () => ({ ok: true, snippet: updated }) };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  };
  uiSandbox.window = uiSandbox;
  vm.runInNewContext(inlineScript, uiSandbox, { filename: 'web-ui-p2-inline.js' });
  await flush();

  const purpleFilterBtn = byId.get('colorFilterBar').querySelector('[data-color-filter="purple"]');
  assert.ok(purpleFilterBtn);
  purpleFilterBtn.click();
  await flush();
  assert.equal(
    uiFetchCalls.some((c) => c.url.includes('color=purple')),
    true
  );
  byId.get('colorFilterBar').querySelector('[data-color-filter="purple"]').click();
  await flush();

  const card = byId.get('snippetList').querySelector('[data-snippet-id="ui-c1"]');
  assert.ok(card);
  assert.equal(card.getAttribute('data-snippet-color'), 'amber');
  assert.equal(card.style.borderLeftColor, '#f59e0b');
  assert.ok(card.querySelector('[data-color-pill="amber"]'));

  card.querySelector('[data-action="edit"]').click();
  const cardEditing = byId.get('snippetList').querySelector('[data-snippet-id="ui-c1"]');
  const editPanel = cardEditing.querySelector('[data-edit-panel="ui-c1"]');
  assert.ok(editPanel);
  const customTagsInput = editPanel.querySelector('[data-edit-field="customTagsText"]');
  assert.equal(customTagsInput.value, 'keep-tag');
  customTagsInput.value = 'keep-tag color/rose project/ignored ROLE/decision new-custom';
  customTagsInput.dispatchEvent({ type: 'input' });
  editPanel.querySelector('[data-edit-color="blue"]').click();
  editPanel.querySelector('[data-action="save-edit"]').click();
  await flush();

  const patchCall = uiFetchCalls.find((c) => c.url === '/api/snippets/ui-c1' && c.opts?.method === 'PATCH');
  assert.ok(patchCall);
  const patchBody = JSON.parse(patchCall.opts.body);
  assert.equal(patchBody.color, 'blue');
  assert.deepEqual(patchBody.addTags, ['new-custom']);
  assert.equal(patchBody.removeTags, undefined);

  assert.equal(byId.get('settingsPanel').classList.contains('hidden'), true);
  byId.get('settingsBtn').click();
  assert.equal(byId.get('settingsPanel').classList.contains('hidden'), false);
  const cb = byId.get('settingCanvasEnabled');
  cb.checked = true;
  cb.dispatchEvent({ type: 'change' });
  await flush();
  const settingsPost = uiFetchCalls.find((c) => c.url === '/api/settings' && c.opts?.method === 'POST');
  assert.ok(settingsPost);
  assert.deepEqual(JSON.parse(settingsPost.opts.body), { canvasButtonsEnabled: true });

  byId.get('settingDefaultColorBar').querySelector('[data-setting-default-color="rose"]').click();
  await flush();
  assert.equal(
    uiFetchCalls.some(
      (c) => c.url === '/api/settings' && c.opts?.method === 'POST' && JSON.parse(c.opts.body).defaultColor === 'rose'
    ),
    true
  );
});

test('full-stack startAntigravityPane wires canvas RPC stash (with dedup), setColor, delete, and cdpHost.broadcast', async () => {
  const dir = makeTempDir();
  const dataDir = join(dir, 'data');
  fs.mkdirSync(dataDir, { recursive: true });
  const portFile = join(dir, 'DevToolsActivePort');
  const cli = createStatefulColorCli(dir, { snippets: [] });
  const mockCdp = await startRpcMockCdpServer({
    conversationId: 'conv-rpc-1',
    conversationTitle: 'Fullstack RPC Chat',
  });
  fs.writeFileSync(portFile, `${mockCdp.port}\n/devtools/browser/rpc\n`, 'utf8');

  const token = 'fullstack-p2-token';
  const app = await startAntigravityPane({
    dataDir,
    cliBin: cli.scriptPath,
    portFile,
    webPort: 0,
    webToken: token,
    version: '0.12.0',
    pollIntervalMs: 0,
    actionPollIntervalMs: 0,
  });

  try {
    await app.cdpHost.ready;
    assert.deepEqual(app.paneSettings.get(), DEFAULT_PANE_SETTINGS);
    await app.cdpHost.check();

    const initReply = await mockCdp.invokeBinding('init', { conversationId: 'conv-rpc-1' });
    assert.equal(initReply.ok, true);
    assert.equal(initReply.payload.settings.canvasButtonsEnabled, false);
    assert.equal(initReply.payload.readOnly, false);
    assert.deepEqual(initReply.payload.snippets, []);

    const settingsRes = await fetch(`${app.webUi.url}/api/settings`, {
      method: 'POST',
      headers: { 'X-Sidecar-Token': token, 'Content-Type': 'application/json' },
      body: JSON.stringify({ canvasButtonsEnabled: true, defaultColor: 'amber' }),
    });
    assert.equal(settingsRes.status, 200);
    assert.equal(
      mockCdp.broadcasts.some(
        (b) => b.eventName === 'settings.changed' && b.payload?.canvasButtonsEnabled === true
      ),
      true
    );

    const stashReply = await mockCdp.invokeBinding('snippets.stash', {
      conversationId: 'conv-rpc-1',
      conversationTitle: 'Fullstack RPC Chat',
      text: 'Important architectural invariant\nwith two lines',
      stepIndex: 7,
      turnIndex: 2,
      role: 'assistant',
    });
    assert.equal(stashReply.ok, true);
    assert.equal(stashReply.payload.deduplicated, false);
    const createdId = stashReply.payload.snippet.id;
    assert.ok(createdId);
    assert.equal(stashReply.payload.snippet.color, 'amber');
    assert.deepEqual(stashReply.payload.snippet.messageAnchor, {
      stepIndex: 7,
      turnIndex: 2,
      role: 'assistant',
    });
    assert.equal(
      mockCdp.broadcasts.some(
        (b) => b.eventName === 'snippets.changed' && b.payload?.conversationId === 'conv-rpc-1'
      ),
      true
    );

    const dupByStep = await mockCdp.invokeBinding('snippets.stash', {
      conversationId: 'conv-rpc-1',
      text: 'Different wording same step',
      stepIndex: 7,
      role: 'assistant',
    });
    assert.equal(dupByStep.ok, true);
    assert.equal(dupByStep.payload.deduplicated, true);
    assert.equal(dupByStep.payload.snippet.id, createdId);

    const dupByText = await mockCdp.invokeBinding('snippets.stash', {
      conversationId: 'conv-rpc-1',
      text: 'Important   architectural invariant   with two lines',
      stepIndex: 99,
      role: 'assistant',
    });
    assert.equal(dupByText.ok, true);
    assert.equal(dupByText.payload.deduplicated, true);
    assert.equal(dupByText.payload.snippet.id, createdId);

    assert.equal(cli.readCalls().filter((c) => c.args[0] === 'create').length, 1);

    const setColorReply = await mockCdp.invokeBinding('snippets.setColor', {
      id: createdId,
      color: 'blue',
    });
    assert.equal(setColorReply.ok, true);
    assert.equal(setColorReply.payload.snippet.color, 'blue');

    const clearColorReply = await mockCdp.invokeBinding('snippets.setColor', {
      id: createdId,
      color: null,
    });
    assert.equal(clearColorReply.ok, true);
    assert.equal(clearColorReply.payload.snippet.color, null);

    const listReply = await mockCdp.invokeBinding('snippets.list', { conversationId: 'conv-rpc-1' });
    assert.equal(listReply.ok, true);
    assert.equal(listReply.payload.snippets.length, 1);

    const broadcastsBeforeDelete = mockCdp.broadcasts.length;
    const deleteReply = await mockCdp.invokeBinding('snippets.delete', { id: createdId });
    assert.equal(deleteReply.ok, true);
    assert.equal(
      mockCdp.broadcasts.slice(broadcastsBeforeDelete).some((b) => b.eventName === 'snippets.changed'),
      true
    );

    const listAfterDelete = await mockCdp.invokeBinding('snippets.list', {
      conversationId: 'conv-rpc-1',
    });
    assert.deepEqual(listAfterDelete.payload.snippets, []);
  } finally {
    await app.shutdown();
    await mockCdp.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }

  const roDir = makeTempDir();
  const roDataDir = join(roDir, 'data');
  fs.mkdirSync(roDataDir, { recursive: true });
  const roPortFile = join(roDir, 'DevToolsActivePort');
  const roCli = createStatefulColorCli(roDir, { snippets: [] });
  const roMockCdp = await startRpcMockCdpServer({ conversationId: 'conv-ro-rpc' });
  fs.writeFileSync(roPortFile, `${roMockCdp.port}\n/devtools/browser/ro\n`, 'utf8');

  const roApp = await startAntigravityPane({
    dataDir: roDataDir,
    cliBin: roCli.scriptPath,
    portFile: roPortFile,
    webPort: 0,
    webToken: 'ro-token',
    pollIntervalMs: 0,
    actionPollIntervalMs: 0,
    env: { ...process.env, CODING_REWIND_AI_ACCESS: 'read_only' },
  });

  try {
    await roApp.cdpHost.ready;
    await roApp.cdpHost.check();
    const roInit = await roMockCdp.invokeBinding('init', { conversationId: 'conv-ro-rpc' });
    assert.equal(roInit.ok, true);
    assert.equal(roInit.payload.readOnly, true);

    const roStash = await roMockCdp.invokeBinding('snippets.stash', {
      conversationId: 'conv-ro-rpc',
      text: 'Blocked text',
    });
    assert.equal(roStash.ok, false);
    assert.match(roStash.payload.message, /Read-only mode is enabled/);

    const roColor = await roMockCdp.invokeBinding('snippets.setColor', {
      id: 'any-id',
      color: 'amber',
    });
    assert.equal(roColor.ok, false);
    assert.match(roColor.payload.message, /Read-only mode is enabled/);

    const roDelete = await roMockCdp.invokeBinding('snippets.delete', { id: 'any-id' });
    assert.equal(roDelete.ok, false);
    assert.match(roDelete.payload.message, /Read-only mode is enabled/);
  } finally {
    await roApp.shutdown();
    await roMockCdp.close();
    fs.rmSync(roDir, { recursive: true, force: true });
  }
});

test('startAntigravityPane RPC filters before the 500-item limit and deduplicates archived and macOS snippets by conversation', async () => {
  const dir = makeTempDir();
  const dataDir = join(dir, 'data');
  fs.mkdirSync(dataDir, { recursive: true });
  const portFile = join(dir, 'DevToolsActivePort');
  const cli = createStatefulColorCli(dir, {
    snippets: [
      ...Array.from({ length: 500 }, (_, i) => ({
        id: 'noise-' + i, status: 'ready', title: 'mentions conv-archived', sourceURL: 'conversation://other',
      })),
      {
        id: 'sn-archived',
        status: 'synthesized',
        sourcePlatform: 'antigravity',
        title: 'Archived Session Note',
        color: 'purple',
        tags: ['rewind/synthesized', 'source/antigravity', 'color/purple'],
        places: [],
        sourceTitle: 'Archived Session',
        sourceURL: 'conversation://conv-archived',
        verbatimText: 'Archived architectural summary from earlier session',
        createdAt: '2026-12-01T10:00:00Z',
        messageAnchor: { stepIndex: 11, turnIndex: 3, role: 'assistant' },
        notes: [],
      },
      {
        id: 'sn-macos',
        status: 'ready',
        sourcePlatform: 'macos',
        title: 'MacOS Captured Snippet',
        color: 'blue',
        tags: ['rewind/ready', 'source/macos', 'color/blue'],
        places: [],
        sourceTitle: 'Archived Session',
        sourceURL: 'conv-archived',
        verbatimText: 'Captured from macOS hotkey inside Antigravity',
        createdAt: '2026-12-01T10:05:00Z',
        messageAnchor: { stepIndex: 15, turnIndex: 4, role: 'user' },
        notes: [],
      },
      {
        id: 'sn-other-conv',
        status: 'ready',
        sourcePlatform: 'antigravity',
        title: 'Other Chat Snippet',
        color: 'amber',
        tags: ['rewind/ready', 'source/antigravity', 'color/amber'],
        places: [],
        sourceTitle: 'Other Session',
        sourceURL: 'conversation://conv-other',
        verbatimText: 'Unrelated conversation content',
        createdAt: '2026-12-01T10:10:00Z',
        messageAnchor: { stepIndex: 11, turnIndex: 3, role: 'assistant' },
        notes: [],
      },
    ],
  });
  const mockCdp = await startRpcMockCdpServer({
    conversationId: 'conv-archived',
    conversationTitle: 'Archived Session',
  });
  fs.writeFileSync(portFile, `${mockCdp.port}\n/devtools/browser/archived\n`, 'utf8');

  const app = await startAntigravityPane({
    dataDir,
    cliBin: cli.scriptPath,
    portFile,
    webPort: 0,
    webToken: 'archived-dedup-token',
    version: '0.12.0',
    pollIntervalMs: 0,
    actionPollIntervalMs: 0,
  });

  try {
    await app.cdpHost.ready;
    await app.cdpHost.check();

    const global = await mockCdp.invokeBinding('snippets.list', { conversationId: '  ' });
    assert.equal(global.payload.snippets.length, 500);
    assert.equal(global.payload.snippets[0].id, 'noise-0');

    const initReply = await mockCdp.invokeBinding('init', { conversationId: 'conv-archived' });
    assert.equal(initReply.ok, true);

    const listReply = await mockCdp.invokeBinding('snippets.list', {
      conversationId: 'conv-archived',
    });
    assert.equal(listReply.ok, true);

    const stashArchived = await mockCdp.invokeBinding('snippets.stash', {
      conversationId: 'conv-archived',
      conversationTitle: 'Archived Session',
      text: 'Archived architectural summary from earlier session',
      stepIndex: 11,
      turnIndex: 3,
      role: 'assistant',
    });
    assert.equal(stashArchived.ok, true);

    const stashMacos = await mockCdp.invokeBinding('snippets.stash', {
      conversationId: 'conv-archived',
      conversationTitle: 'Archived Session',
      text: 'Captured from macOS hotkey inside Antigravity',
      stepIndex: 15,
      turnIndex: 4,
      role: 'user',
    });
    assert.equal(stashMacos.ok, true);

    assert.deepEqual(
      {
        initIds: initReply.payload.snippets.map((s) => s.id).sort(),
        listIds: listReply.payload.snippets.map((s) => s.id).sort(),
        archivedDedup: stashArchived.payload.deduplicated,
        archivedId: stashArchived.payload.snippet?.id,
        macosDedup: stashMacos.payload.deduplicated,
        macosId: stashMacos.payload.snippet?.id,
        createCallCount: cli.readCalls().filter((c) => c.args[0] === 'create').length,
      },
      {
        initIds: ['sn-archived', 'sn-macos'],
        listIds: ['sn-archived', 'sn-macos'],
        archivedDedup: true,
        archivedId: 'sn-archived',
        macosDedup: true,
        macosId: 'sn-macos',
        createCallCount: 0,
      }
    );
  } finally {
    await app.shutdown();
    await mockCdp.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('inject-client mounts assistant bookmark button inside agy-powertools localized native action bar instead of fallback container', async () => {
  const settings = {
    canvasButtonsEnabled: true,
    showOnUser: true,
    showOnAssistant: true,
    defaultColor: 'amber',
  };
  const harness = createCanvasHarness({
    pathname: '/c/conv-localized-bar',
    rpcHandler: (method) => {
      if (method === 'init') {
        return { version: '0.12.0', settings, readOnly: false, snippets: [] };
      }
      if (method === 'snippets.list') {
        return { ok: true, snippets: [] };
      }
      throw new Error('Unexpected RPC: ' + method);
    },
  });

  const { doc, api } = harness;
  try {
    await flush();

    const agentMsg = doc.body.appendChild(doc.createElement('div'));
    agentMsg.setAttribute('data-testid', 'agent-response');
    agentMsg.setAttribute('data-step-index', '6');
    const preBlock = agentMsg.appendChild(doc.createElement('pre'));
    const codeCopyBtn = preBlock.appendChild(doc.createElement('button'));
    codeCopyBtn.setAttribute('aria-label', '复制');
    codeCopyBtn.setAttribute('data-agy-original-aria-label', 'Copy');
    const bodyP = agentMsg.appendChild(doc.createElement('p'));
    bodyP.textContent = 'Localized assistant answer with agy-powertools labels';

    const nativeBar = agentMsg.appendChild(doc.createElement('div'));
    const localizedCopyBtn = nativeBar.appendChild(doc.createElement('button'));
    localizedCopyBtn.setAttribute('aria-label', '复制');
    localizedCopyBtn.setAttribute('data-agy-original-aria-label', 'Copy');
    const localizedBadBtn = nativeBar.appendChild(doc.createElement('button'));
    localizedBadBtn.setAttribute('aria-label', '糟糕的回复');
    localizedBadBtn.setAttribute('data-agy-original-aria-label', 'Bad response');

    const copyOnlyMsg = doc.body.appendChild(doc.createElement('div'));
    copyOnlyMsg.setAttribute('data-testid', 'agent-response');
    copyOnlyMsg.setAttribute('data-step-index', '8');
    const copyOnlyPre = copyOnlyMsg.appendChild(doc.createElement('pre'));
    const copyOnlyCodeBtn = copyOnlyPre.appendChild(doc.createElement('button'));
    copyOnlyCodeBtn.setAttribute('aria-label', '复制');
    copyOnlyCodeBtn.setAttribute('data-agy-original-aria-label', 'Copy');
    const copyOnlyP = copyOnlyMsg.appendChild(doc.createElement('p'));
    copyOnlyP.textContent = 'Assistant message whose native bar only exposes localized Copy';
    const copyOnlyBar = copyOnlyMsg.appendChild(doc.createElement('div'));
    const copyOnlyActionBtn = copyOnlyBar.appendChild(doc.createElement('button'));
    copyOnlyActionBtn.setAttribute('aria-label', '复制');
    copyOnlyActionBtn.setAttribute('data-agy-original-aria-label', 'Copy');

    api.syncCanvasButtons();

    assert.equal(nativeBar.querySelectorAll('[data-coding-rewind-btn]').length, 1);
    assert.equal(agentMsg.querySelectorAll('[data-coding-rewind-inline-actions]').length, 0);
    assert.equal(preBlock.querySelectorAll('[data-coding-rewind-btn]').length, 0);

    assert.equal(copyOnlyBar.querySelectorAll('[data-coding-rewind-btn]').length, 1);
    assert.equal(copyOnlyMsg.querySelectorAll('[data-coding-rewind-inline-actions]').length, 0);
    assert.equal(copyOnlyPre.querySelectorAll('[data-coding-rewind-btn]').length, 0);
  } finally {
    api.dispose();
  }
});

test('inject-client openColorPopover localizes color dot aria-label and title under zh-CN', async () => {
  const settings = {
    canvasButtonsEnabled: true,
    showOnUser: true,
    showOnAssistant: true,
    defaultColor: 'amber',
  };
  const savedSnippets = [
    {
      id: 'sn-zh-color',
      color: 'amber',
      verbatimText: 'Localized popover test message',
      messageAnchor: { stepIndex: 4, role: 'assistant' },
    },
  ];
  const harness = createCanvasHarness({
    pathname: '/c/conv-zh-popover',
    rpcHandler: (method) => {
      if (method === 'init') {
        return { version: '0.12.0', settings, readOnly: false, snippets: savedSnippets };
      }
      if (method === 'snippets.list') {
        return { ok: true, snippets: savedSnippets };
      }
      throw new Error('Unexpected RPC: ' + method);
    },
  });

  const { doc, sandbox, api } = harness;
  try {
    assert.equal(sandbox.navigator.language, 'zh-CN');
    await flush();

    const agentMsg = doc.body.appendChild(doc.createElement('div'));
    agentMsg.setAttribute('data-testid', 'agent-response');
    agentMsg.setAttribute('data-step-index', '4');
    agentMsg.textContent = 'Localized popover test message';
    const nativeBar = agentMsg.appendChild(doc.createElement('div'));
    const goodBtn = nativeBar.appendChild(doc.createElement('button'));
    goodBtn.setAttribute('aria-label', 'Good response');

    api.syncCanvasButtons();
    const btn = nativeBar.querySelector('[data-coding-rewind-btn]');
    assert.ok(btn);
    btn.click();

    const popover = doc.querySelector('[data-coding-rewind-popover]');
    assert.ok(popover);
    const amberDot = popover.querySelector('[data-coding-rewind-color-opt="amber"]');
    assert.ok(amberDot);
    assert.equal(amberDot.getAttribute('aria-label'), '琥珀');
    assert.equal(amberDot.getAttribute('title'), '琥珀');

    for (const colorKey of VALID_COLORS) {
      const dot = popover.querySelector(`[data-coding-rewind-color-opt="${colorKey}"]`);
      assert.ok(dot);
      assert.notEqual(dot.getAttribute('aria-label'), colorKey);
      assert.notEqual(dot.getAttribute('title'), colorKey);
      assert.equal(dot.getAttribute('aria-label'), dot.getAttribute('title'));
    }
  } finally {
    api.dispose();
  }
});

test('startAntigravityPane snippets.stash surfaces lookup errors instead of creating duplicates while init and snippets.list degrade gracefully', async () => {
  const dir = makeTempDir('coding-rewind-stash-err-');
  const dataDir = join(dir, 'data');
  fs.mkdirSync(dataDir, { recursive: true });
  const portFile = join(dir, 'DevToolsActivePort');
  const logPath = join(dir, 'calls.jsonl');
  const cliBin = join(dir, 'failing-lookup-cli');

  const script = `#!/usr/bin/env node
import fs from 'node:fs';
const args = process.argv.slice(2);
fs.appendFileSync(${JSON.stringify(logPath)}, JSON.stringify(args) + '\\n');
const cmd = args[0];
if (cmd === 'search' || cmd === 'list') {
  console.error('Transient lookup failure');
  process.exit(1);
}
if (cmd === 'create') {
  console.log(JSON.stringify({
    id: 'rw-dup-should-not-exist',
    status: 'ready',
    sourcePlatform: 'antigravity',
    verbatimText: 'duplicate',
    createdAt: '2026-12-01T15:00:00Z',
    notes: [],
  }));
  process.exit(0);
}
process.exit(2);
`;
  fs.writeFileSync(cliBin, script, { mode: 0o755 });
  fs.chmodSync(cliBin, 0o755);

  const mockCdp = await startRpcMockCdpServer({
    conversationId: 'conv-lookup-fail',
    conversationTitle: 'Lookup Fail Session',
  });
  fs.writeFileSync(portFile, `${mockCdp.port}\n/devtools/browser/lookup-fail\n`, 'utf8');

  const app = await startAntigravityPane({
    dataDir,
    cliBin,
    portFile,
    webPort: 0,
    webToken: 'lookup-fail-token',
    version: '0.12.0',
    pollIntervalMs: 0,
    actionPollIntervalMs: 0,
  });

  try {
    await app.cdpHost.ready;
    await app.cdpHost.check();

    const initReply = await mockCdp.invokeBinding('init', { conversationId: 'conv-lookup-fail' });
    assert.equal(initReply.ok, true);
    assert.deepEqual(initReply.payload.snippets, []);

    const listReply = await mockCdp.invokeBinding('snippets.list', {
      conversationId: 'conv-lookup-fail',
    });
    assert.equal(listReply.ok, true);
    assert.deepEqual(listReply.payload.snippets, []);

    const stashReply = await mockCdp.invokeBinding('snippets.stash', {
      conversationId: 'conv-lookup-fail',
      conversationTitle: 'Lookup Fail Session',
      text: 'Must not create duplicate when lookup fails',
      stepIndex: 3,
      role: 'assistant',
    });
    assert.equal(stashReply.ok, false);
    assert.match(String(stashReply.payload?.message || ''), /Transient lookup failure/);

    const calls = fs
      .readFileSync(logPath, 'utf8')
      .trim()
      .split('\n')
      .filter(Boolean)
      .map((line) => JSON.parse(line));
    assert.equal(calls.filter((args) => args[0] === 'create').length, 0);
  } finally {
    await app.shutdown();
    await mockCdp.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('startAntigravityPane does ZERO idle CDP polling when canvasButtonsEnabled is false and connects lazily on demand or settings toggle', async () => {
  const dir = makeTempDir('coding-rewind-lazy-cdp-');
  const dataDir = join(dir, 'data');
  fs.mkdirSync(dataDir, { recursive: true });
  const portFile = join(dir, 'DevToolsActivePort');
  const cli = createStatefulColorCli(dir, { snippets: [] });

  let listRequests = 0;
  let evaluateRequests = 0;
  const sockets = new Set();
  let actualPort = 0;

  const sendWsJson = (socket, obj) => {
    if (socket.destroyed || !socket.writable) return;
    const payload = Buffer.from(JSON.stringify(obj), 'utf8');
    let header;
    if (payload.length < 126) {
      header = Buffer.from([0x81, payload.length]);
    } else {
      header = Buffer.alloc(4);
      header[0] = 0x81;
      header[1] = 126;
      header.writeUInt16BE(payload.length, 2);
    }
    socket.write(Buffer.concat([header, payload]));
  };

  const server = http.createServer((req, res) => {
    if (req.method === 'GET' && req.url === '/json/list') {
      listRequests += 1;
      const body = JSON.stringify([
        {
          id: 'lazy-target-1',
          type: 'page',
          title: 'Lazy Chat - Antigravity',
          url: 'https://127.0.0.1:44444/c/conv-lazy',
          webSocketDebuggerUrl: `ws://127.0.0.1:${actualPort}/devtools/page/lazy-target-1`,
        },
      ]);
      res.writeHead(200, { 'Content-Type': 'application/json; charset=utf-8' });
      res.end(body);
      return;
    }
    res.writeHead(404);
    res.end();
  });

  server.on('upgrade', (req, socket, head) => {
    const accept = crypto
      .createHash('sha1')
      .update(req.headers['sec-websocket-key'] + WS_MAGIC_GUID)
      .digest('base64');
    socket.write(
      `HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n`
    );
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
    socket.on('error', () => sockets.delete(socket));
    let buffer = Buffer.alloc(0);
    const consume = () => {
      while (buffer.length >= 2) {
        const opcode = buffer[0] & 0x0f;
        const masked = (buffer[1] & 0x80) !== 0;
        let len = buffer[1] & 0x7f;
        let off = 2;
        if (len === 126) {
          if (buffer.length < off + 2) return;
          len = buffer.readUInt16BE(off);
          off += 2;
        } else if (len === 127) {
          if (buffer.length < off + 8) return;
          len = Number(buffer.readBigUInt64BE(off));
          off += 8;
        }
        let mask = null;
        if (masked) {
          if (buffer.length < off + 4) return;
          mask = buffer.subarray(off, off + 4);
          off += 4;
        }
        if (buffer.length < off + len) return;
        const raw = Buffer.from(buffer.subarray(off, off + len));
        buffer = buffer.subarray(off + len);
        if (mask) for (let i = 0; i < raw.length; i += 1) raw[i] ^= mask[i & 3];
        if (opcode === 0x8) {
          socket.end();
          return;
        }
        if (opcode === 0x1) {
          const { id, method, params = {} } = JSON.parse(raw.toString('utf8'));
          if (method === 'Page.getFrameTree') {
            sendWsJson(socket, { id, result: { frameTree: { frame: { id: 'frame-main' } } } });
          } else if (method === 'Runtime.enable') {
            sendWsJson(socket, {
              method: 'Runtime.executionContextCreated',
              params: {
                context: {
                  id: 101,
                  origin: 'https://127.0.0.1:44444',
                  auxData: { isDefault: true, frameId: 'frame-main' },
                },
              },
            });
            sendWsJson(socket, { id, result: {} });
          } else if (method === 'Page.addScriptToEvaluateOnNewDocument') {
            sendWsJson(socket, { id, result: { identifier: 'lazy-script-1' } });
          } else if (method === 'Runtime.evaluate') {
            evaluateRequests += 1;
            const expr = String(params.expression || '');
            if (expr.includes('jumpToSnippet')) {
              sendWsJson(socket, { id, result: { result: { value: { ok: true, jumped: true } } } });
            } else if (expr.includes('conversationTitle')) {
              sendWsJson(socket, {
                id,
                result: {
                  result: {
                    value: {
                      version: '0.12.0',
                      healthy: true,
                      conversationId: 'conv-lazy',
                      conversationTitle: 'Lazy Chat',
                      focused: true,
                      error: '',
                    },
                  },
                },
              });
            } else {
              sendWsJson(socket, { id, result: { result: { value: false } } });
            }
          } else {
            sendWsJson(socket, { id, result: {} });
          }
        }
      }
    };
    if (head?.length) {
      buffer = Buffer.concat([buffer, head]);
      consume();
    }
    socket.on('data', (chunk) => {
      buffer = Buffer.concat([buffer, chunk]);
      consume();
    });
  });

  await new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => {
      server.removeListener('error', reject);
      resolve();
    });
  });
  actualPort = server.address().port;
  fs.writeFileSync(portFile, `${actualPort}\n/devtools/browser/lazy\n`, 'utf8');

  const token = 'lazy-cdp-token';
  const headers = { 'X-Sidecar-Token': token, 'Content-Type': 'application/json' };
  const app = await startAntigravityPane({
    dataDir,
    cliBin: cli.scriptPath,
    portFile,
    webPort: 0,
    webToken: token,
    version: '0.12.0',
    pollIntervalMs: 30,
    actionPollIntervalMs: 0,
  });

  try {
    await flush(110);
    assert.equal(listRequests, 0, 'default canvasButtonsEnabled=false must perform ZERO /json/list polling');
    assert.equal(evaluateRequests, 0, 'default canvasButtonsEnabled=false must perform ZERO Runtime.evaluate polling');

    // Passive /api/health must not trigger CDP polling
    const idleHealth = await (await fetch(`${app.webUi.url}/api/health`, { headers })).json();
    assert.equal(idleHealth.cdp.connected, false);
    assert.equal(listRequests, 0);

    // Explicit /api/jump lazily connects once and succeeds without starting periodic polling
    const jumpRes = await (await fetch(`${app.webUi.url}/api/jump`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ sessionId: 'conv-lazy', fingerprint: 'hello' }),
    })).json();
    assert.equal(jumpRes.ok, true);
    assert.equal(listRequests, 1);

    const evalsAfterJump = evaluateRequests;
    await flush(100);
    assert.equal(listRequests, 1, 'lazy jump must not start periodic /json/list polling');
    assert.equal(evaluateRequests, evalsAfterJump, 'lazy jump must not start periodic Runtime.evaluate polling');

    // Enabling canvasButtonsEnabled via POST /api/settings starts periodic polling; disabling stops it
    const enableRes = await fetch(`${app.webUi.url}/api/settings`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ canvasButtonsEnabled: true }),
    });
    assert.equal(enableRes.status, 200);
    const listAtEnable = listRequests;
    await flush(100);
    assert.ok(listRequests > listAtEnable, 'enabling canvasButtonsEnabled must start periodic CDP polling');

    const disableRes = await fetch(`${app.webUi.url}/api/settings`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ canvasButtonsEnabled: false }),
    });
    assert.equal(disableRes.status, 200);
    const listAtDisable = listRequests;
    await flush(100);
    assert.equal(listRequests, listAtDisable, 'disabling canvasButtonsEnabled must stop periodic CDP polling');
  } finally {
    await app.shutdown();
    for (const s of sockets) s.destroy();
    await new Promise((resolve) => server.close(() => resolve()));
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
