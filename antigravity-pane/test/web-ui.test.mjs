// SPDX-License-Identifier: MIT

import assert from 'node:assert/strict';
import fs from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import vm from 'node:vm';
import {
  APPLE_EPOCH_OFFSET_SEC,
  buildSnippetJumpTarget,
  compareSnippetsByPosition,
  createCliBridge,
  extractMessageAnchor,
} from '../lib/cli-bridge.mjs';
import { renderAuxPaneHtml, startWebUi } from '../lib/web-ui.mjs';
import { startAntigravityPane } from '../main.mjs';

function makeTempDir() {
  return fs.mkdtempSync(join(tmpdir(), 'coding-rewind-webui-test-'));
}

function createFakeCliScript(dir, snippets) {
  const scriptPath = join(dir, 'fake-coding-rewind');
  const dataPath = join(dir, 'fake-snippets.json');
  const logPath = join(dir, 'fake-cli-calls.jsonl');
  fs.writeFileSync(dataPath, JSON.stringify(snippets), 'utf8');
  const script = `#!/usr/bin/env node
import fs from 'node:fs';
const args = process.argv.slice(2);
fs.appendFileSync(${JSON.stringify(logPath)}, JSON.stringify(args) + '\\n');
const items = JSON.parse(fs.readFileSync(${JSON.stringify(dataPath)}, 'utf8'));
const cmd = args[0];
if (cmd === 'list') {
  console.log(JSON.stringify({ snippets: items, resolution: { online: {} }, pendingOutboxCount: 0 }));
} else if (cmd === 'search') {
  const q = (args[1] === '--json' && args[2] === '--') ? args[3] : args[1];
  const lower = String(q || '').toLowerCase();
  const filtered = items.filter((s) =>
    [s.title, s.verbatimText, s.contextSummary, s.sessionTopic].filter(Boolean).join('\\n').toLowerCase().includes(lower)
  );
  console.log(JSON.stringify({ snippets: filtered, resolution: { online: {} }, pendingOutboxCount: 0 }));
} else if (cmd === 'get') {
  const id = args[1];
  const found = items.find((s) => s.id === id);
  if (!found) {
    console.error('Not found');
    process.exit(1);
  }
  console.log(JSON.stringify(found));
} else {
  process.exit(2);
}
`;
  fs.writeFileSync(scriptPath, script, { mode: 0o755 });
  fs.chmodSync(scriptPath, 0o755);
  return { scriptPath, logPath };
}

test('renderAuxPaneHtml renders pure textContent without innerHTML or hardcoded 9222', () => {
  const html = renderAuxPaneHtml({ version: '0.8.0', language: 'zh-CN' });
  assert.match(html, /<!doctype html>/i);
  assert.match(html, /<script src="\/preload\.js"><\/script>/);
  assert.equal(/\binnerHTML\b|\bouterHTML\b|\binsertAdjacentHTML\b|\bdocument\.write\b|\beval\s*\(/.test(html), false);
  assert.equal(html.includes('9222'), false);
  assert.equal(html.includes('--remote-debugging-port=0'), true);
});

test('startWebUi enforces Fail-Closed X-Sidecar-Token and same-origin write checks', async () => {
  const host = { async health() { return { connected: false, windowCount: 0 }; } };

  const locked = await startWebUi({ port: 0, token: '', host });
  try {
    const res = await fetch(`${locked.url}/api/health`);
    assert.equal(res.status, 401);
  } finally {
    await locked.close();
  }

  const secret = 'sidecar-secret-token-xyz';
  const ui = await startWebUi({ port: 0, token: secret, host });
  try {
    assert.equal((await fetch(`${ui.url}/api/health`)).status, 401);
    assert.equal((await fetch(`${ui.url}/api/health`, { headers: { 'X-Sidecar-Token': 'wrong' } })).status, 401);
    assert.equal((await fetch(`${ui.url}/api/health`, { headers: { 'X-Sidecar-Token': secret } })).status, 200);
    assert.equal((await fetch(`${ui.url}/api/health?token=${encodeURIComponent(secret)}`)).status, 200);

    const crossSite = await fetch(`${ui.url}/api/insert-quote`, {
      method: 'POST',
      headers: {
        'X-Sidecar-Token': secret,
        'Content-Type': 'application/json',
        'Sec-Fetch-Site': 'cross-site',
      },
      body: JSON.stringify({ text: 'hello' }),
    });
    assert.equal(crossSite.status, 403);

    const badOrigin = await fetch(`${ui.url}/api/insert-quote`, {
      method: 'POST',
      headers: {
        'X-Sidecar-Token': secret,
        'Content-Type': 'application/json',
        Origin: 'https://evil.example',
      },
      body: JSON.stringify({ text: 'hello' }),
    });
    assert.equal(badOrigin.status, 403);

    const sameOrigin = await fetch(`${ui.url}/api/insert-quote`, {
      method: 'POST',
      headers: {
        'X-Sidecar-Token': secret,
        'Content-Type': 'application/json',
        Origin: ui.url,
      },
      body: JSON.stringify({ text: 'hello' }),
    });
    assert.equal(sameOrigin.status, 200);
    const sameJson = await sameOrigin.json();
    assert.equal(sameJson.ok, false);
    assert.equal(sameJson.unavailable, true);

    const huge = await fetch(`${ui.url}/api/insert-quote`, {
      method: 'POST',
      headers: { 'X-Sidecar-Token': secret, 'Content-Type': 'application/json' },
      body: JSON.stringify({ text: 'x'.repeat(2 * 1024 * 1024 + 512) }),
    });
    assert.equal(huge.status, 413);
  } finally {
    await ui.close();
  }
});

test('webUi serves /preload.js, /api/snippets scope/search, /api/jump, /api/insert-quote, and /api/new-conversation handoff', async () => {
  const dir = makeTempDir();
  const dataDir = join(dir, 'data');
  const appDataDir = join(dir, 'antigravity-app');
  const preloadDir = join(appDataDir, 'lib', 'node_modules', 'sidecar_sdk');
  fs.mkdirSync(preloadDir, { recursive: true });
  fs.writeFileSync(join(preloadDir, 'preload.js'), 'window.__preloadFixture = true;\n', 'utf8');

  const snippets = [
    {
      id: 'rw-1',
      status: 'ready',
      sourcePlatform: 'antigravity',
      title: 'Keep Verbatim Exact',
      sessionTopic: 'Architecture',
      contextSummary: 'Zero-truncation rule',
      keywords: ['verbatim'],
      tags: ['rewind/ready', 'source/antigravity'],
      sourceTitle: 'Antigravity',
      sourceURL: 'conversation://conv-alpha',
      verbatimText: 'Line 1 verbatim\nLine 2 verbatim',
      createdAt: '2026-11-30T10:00:00Z',
      dataOrigin: 'remote',
      notes: [],
      hasOriginal: false,
    },
    {
      id: 'rw-2',
      status: 'pending',
      sourcePlatform: 'web',
      title: 'Web Reference',
      sourceTitle: 'Example Docs',
      sourceURL: 'https://example.com/docs',
      verbatimText: 'External citation paragraph',
      createdAt: '2026-11-30T11:00:00Z',
      dataOrigin: 'remote',
      notes: [],
      hasOriginal: false,
    },
  ];

  const { scriptPath, logPath } = createFakeCliScript(dir, snippets);
  const cliBridge = createCliBridge({ dataDir, cliBin: scriptPath });

  const jumpCalls = [];
  const quoteCalls = [];
  const host = {
    async health() {
      return {
        connected: true,
        healthy: true,
        windowCount: 1,
        activeConversationId: 'conv-alpha',
        activeConversationTitle: 'Architecture',
      };
    },
    async getActiveConversation() {
      return { conversationId: 'conv-alpha', conversationTitle: 'Architecture' };
    },
    async jumpToSnippet(target) {
      jumpCalls.push(target);
      return { ok: true, jumped: true, strategy: 'fingerprint' };
    },
    async insertQuote(text) {
      quoteCalls.push(text);
      return { ok: true, inserted: true, method: 'paste', strategy: 'paste' };
    },
  };

  const token = 'ui-token-abc';
  const ui = await startWebUi({
    port: 0,
    token,
    version: '0.8.0',
    cliBridge,
    host,
    env: { ...process.env, ANTIGRAVITY_APP_DATA_DIR: appDataDir },
  });

  try {
    const htmlRes = await fetch(`${ui.url}/`);
    assert.equal(htmlRes.status, 200);
    assert.match(htmlRes.headers.get('content-security-policy') || '', /default-src 'self'/);

    const preloadRes = await fetch(`${ui.url}/preload.js`);
    assert.equal(preloadRes.status, 200);
    assert.match(await preloadRes.text(), /__preloadFixture/);

    const headers = { 'X-Sidecar-Token': token, 'Content-Type': 'application/json' };

    const healthRes = await fetch(`${ui.url}/api/health`, { headers });
    const healthJson = await healthRes.json();
    assert.equal(healthJson.ok, true);
    assert.equal(healthJson.cdp.connected, true);
    assert.equal(healthJson.activeConversationId, 'conv-alpha');
    assert.equal(healthJson.cliAvailable, true);

    const allRes = await fetch(`${ui.url}/api/snippets?scope=all`, { headers });
    const allJson = await allRes.json();
    assert.equal(allJson.snippets.length, 2);

    const curRes = await fetch(`${ui.url}/api/snippets?scope=current`, { headers });
    const curJson = await curRes.json();
    assert.equal(curJson.snippets.length, 1);
    assert.equal(curJson.snippets[0].id, 'rw-1');

    const searchRes = await fetch(`${ui.url}/api/snippets?q=citation&scope=all`, { headers });
    const searchJson = await searchRes.json();
    assert.equal(searchJson.snippets.length, 1);
    assert.equal(searchJson.snippets[0].id, 'rw-2');

    const jumpRes = await fetch(`${ui.url}/api/jump`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ id: 'rw-1' }),
    });
    assert.equal(jumpRes.status, 200);
    const jumpJson = await jumpRes.json();
    assert.equal(jumpJson.ok, true);
    assert.equal(jumpCalls.length, 1);
    assert.equal(jumpCalls[0].sessionId, 'conv-alpha');
    assert.equal(jumpCalls[0].fingerprint, 'Line 1 verbatim Line 2 verbatim');

    const quoteRes = await fetch(`${ui.url}/api/insert-quote`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ id: 'rw-1' }),
    });
    assert.equal(quoteRes.status, 200);
    assert.equal(quoteCalls.length, 1);
    assert.match(quoteCalls[0], /Line 1 verbatim/);
    assert.match(quoteCalls[0], /conversation:\/\/conv-alpha/);

    const newChatRes = await fetch(`${ui.url}/api/new-conversation`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ id: 'rw-1', language: 'en' }),
    });
    assert.equal(newChatRes.status, 200);
    const newChatJson = await newChatRes.json();
    assert.equal(newChatJson.ok, true);
    assert.equal(fs.statSync(newChatJson.requestPath).mode & 0o777, 0o600);
    const reqPayload = JSON.parse(fs.readFileSync(newChatJson.requestPath, 'utf8'));
    assert.equal(reqPayload.version, 1);
    assert.equal(reqPayload.requestId, newChatJson.requestId);
    assert.ok(Math.abs(reqPayload.expiresAt - reqPayload.createdAt - 45) < 0.001);
    assert.ok(reqPayload.createdAt < Date.now() / 1000 - APPLE_EPOCH_OFFSET_SEC + 5);
    assert.match(reqPayload.prompt, /Line 1 verbatim/);

    const cliLog = fs
      .readFileSync(logPath, 'utf8')
      .trim()
      .split('\n')
      .map((line) => JSON.parse(line));
    assert.deepEqual(cliLog[0], ['list', '--window', '72h', '--json']);
    assert.deepEqual(cliLog[2], ['search', 'citation', '--window', '72h', '--json']);
    assert.deepEqual(cliLog[3], ['get', 'rw-1', '--json']);
  } finally {
    await ui.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('startAntigravityPane boots cliBridge, cdpHost, actionQueue, and webUi using SIDECAR_PORT / SIDECAR_TOKEN and shuts down cleanly', async () => {
  const dir = makeTempDir();
  const dataDir = join(dir, 'data');
  const { scriptPath } = createFakeCliScript(dir, []);
  const pane = await startAntigravityPane({
    dataDir,
    cliBin: scriptPath,
    portFile: join(dir, 'DevToolsActivePort'),
    pollIntervalMs: 0,
    actionPollIntervalMs: 0,
    env: {
      ...process.env,
      SIDECAR_PORT: '0',
      SIDECAR_TOKEN: 'pane-smoke-token',
    },
  });

  try {
    assert.ok(pane.webUi.port > 0);
    const healthRes = await fetch(`${pane.webUi.url}/api/health`, {
      headers: { 'X-Sidecar-Token': 'pane-smoke-token' },
    });
    assert.equal(healthRes.status, 200);
    const healthJson = await healthRes.json();
    assert.equal(healthJson.ok, true);
    assert.equal(healthJson.cdp.connected, false);
    assert.equal(healthJson.cliAvailable, true);
  } finally {
    await pane.shutdown();
    fs.rmSync(dataDir, { recursive: true, force: true });
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('extractMessageAnchor, buildSnippetJumpTarget, and compareSnippetsByPosition handle anchors and deterministic ordering', () => {
  assert.deepEqual(
    extractMessageAnchor({
      messageAnchor: { stepIndex: 0, turnIndex: 0, role: 'User' },
    }),
    { stepIndex: 0, turnIndex: 0, role: 'user' }
  );

  assert.deepEqual(
    extractMessageAnchor({
      conversationContext: {
        messageAnchor: { stepIndex: 14, turnIndex: 3, role: 'assistant' },
      },
    }),
    { stepIndex: 14, turnIndex: 3, role: 'assistant' }
  );

  assert.deepEqual(
    extractMessageAnchor({
      messageAnchor: { stepIndex: -2, turnIndex: 1.5, role: 'system' },
      conversationContext: {
        messageAnchor: { stepIndex: 8, turnIndex: 2, role: 'assistant' },
      },
    }),
    { stepIndex: 8, turnIndex: 2, role: 'assistant' }
  );

  const anchoredTarget = buildSnippetJumpTarget({
    id: 'rw-anchored',
    sourceURL: 'conversation://conv-anchor',
    verbatimText: 'Anchor text body',
    messageAnchor: { stepIndex: 12, turnIndex: 4, role: 'assistant' },
  });
  assert.deepEqual(anchoredTarget, {
    snippetId: 'rw-anchored',
    sessionId: 'conv-anchor',
    fingerprint: 'Anchor text body',
    stepIndex: 12,
    turnIndex: 4,
    role: 'assistant',
    text: 'Anchor text body',
  });

  const plainTarget = buildSnippetJumpTarget({
    id: 'rw-plain',
    sourceURL: 'conversation://conv-plain',
    verbatimText: 'Plain text',
  });
  assert.deepEqual(plainTarget, {
    snippetId: 'rw-plain',
    sessionId: 'conv-plain',
    fingerprint: 'Plain text',
    text: 'Plain text',
  });
  assert.equal(Object.hasOwn(plainTarget, 'stepIndex'), false);
  assert.equal(Object.hasOwn(plainTarget, 'turnIndex'), false);
  assert.equal(Object.hasOwn(plainTarget, 'role'), false);

  const items = [
    { id: 'unanchored-late', createdAt: '2026-11-30T12:00:00Z' },
    { id: 'step-10-t2', createdAt: '2026-11-30T09:00:00Z', messageAnchor: { stepIndex: 10, turnIndex: 2 } },
    { id: 'turn-only-1', createdAt: '2026-11-30T11:00:00Z', messageAnchor: { turnIndex: 1 } },
    { id: 'step-2', createdAt: '2026-11-30T10:30:00Z', conversationContext: { messageAnchor: { stepIndex: 2, turnIndex: 0 } } },
    { id: 'unanchored-early', createdAt: '2026-11-30T08:00:00Z' },
    { id: 'step-10-t1', createdAt: '2026-11-30T09:30:00Z', messageAnchor: { stepIndex: 10, turnIndex: 1 } },
    { id: 'step-10-t2-earlier', createdAt: '2026-11-30T08:30:00Z', messageAnchor: { stepIndex: 10, turnIndex: 2 } },
  ];

  const expectedIds = [
    'step-2',
    'step-10-t1',
    'step-10-t2-earlier',
    'step-10-t2',
    'turn-only-1',
    'unanchored-early',
    'unanchored-late',
  ];
  assert.deepEqual([...items].sort(compareSnippetsByPosition).map((s) => s.id), expectedIds);
  assert.deepEqual([...items].reverse().sort(compareSnippetsByPosition).map((s) => s.id), expectedIds);
});

test('startWebUi maps malformed URI 400, non-object JSON 400, missing snippet 404, CLI failures 502, and forwards role in /api/jump', async () => {
  let failList = false;
  let getBehavior = 'ok';
  const jumpCalls = [];
  const quoteCalls = [];

  const snippets = [
    {
      id: 'rw-late-step',
      sourceURL: 'conversation://conv-1',
      verbatimText: 'Later message in chat',
      createdAt: '2026-11-30T10:00:00Z',
      messageAnchor: { stepIndex: 18, turnIndex: 4, role: 'assistant' },
    },
    {
      id: 'rw-early-step',
      sourceURL: 'conversation://conv-1',
      verbatimText: 'Earlier message in chat',
      createdAt: '2026-11-30T12:00:00Z',
      messageAnchor: { stepIndex: 3, turnIndex: 1, role: 'user' },
    },
  ];

  const cliBridge = {
    isAvailable: () => true,
    async listSnippets() {
      if (failList) throw new Error('CLI list crashed');
      return { snippets, resolution: { online: {} }, pendingOutboxCount: 0 };
    },
    async searchSnippets() {
      if (failList) throw new Error('CLI search crashed');
      return { snippets, resolution: { online: {} }, pendingOutboxCount: 0 };
    },
    async getSnippet(id) {
      if (getBehavior === 'null') return null;
      if (getBehavior === 'notFoundErr') throw new Error(`Snippet not found: ${id}`);
      if (getBehavior === 'crash') throw new Error('coding-rewind exited with status 2');
      return snippets.find((s) => s.id === id) || null;
    },
    async launchNewConversation(prompt) {
      return { ok: true, requestId: 'REQ-1', prompt };
    },
  };

  const host = {
    async health() {
      return { connected: true, healthy: true, windowCount: 1, activeConversationId: 'conv-1' };
    },
    async getActiveConversation() {
      return { conversationId: 'conv-1', conversationTitle: 'Conv 1' };
    },
    async jumpToSnippet(target) {
      jumpCalls.push(target);
      return { ok: true, jumped: true, strategy: 'stepIndex' };
    },
    async insertQuote(text) {
      quoteCalls.push(text);
      return { ok: true, inserted: true, strategy: 'paste' };
    },
  };

  const token = 'err-map-token';
  const ui = await startWebUi({ port: 0, token, cliBridge, host });
  const headers = { 'X-Sidecar-Token': token, 'Content-Type': 'application/json' };

  try {
    const badUriRes = await fetch(`${ui.url}/api/snippets/%E0%A4%A`, { headers });
    assert.equal(badUriRes.status, 400);
    assert.deepEqual(await badUriRes.json(), { ok: false, error: 'Invalid snippet id encoding' });

    for (const endpoint of ['/api/jump', '/api/quote', '/api/insert-quote', '/api/new-conversation']) {
      for (const rawBody of ['[]', 'null', '"primitive"', '42']) {
        const res = await fetch(`${ui.url}${endpoint}`, {
          method: 'POST',
          headers,
          body: rawBody,
        });
        assert.equal(res.status, 400, `${endpoint} with ${rawBody} should return 400`);
        assert.deepEqual(await res.json(), { ok: false, error: 'Request body must be a JSON object' });
      }
    }

    getBehavior = 'null';
    const nullRes = await fetch(`${ui.url}/api/snippets/missing-null`, { headers });
    assert.equal(nullRes.status, 404);
    assert.equal((await nullRes.json()).ok, false);

    getBehavior = 'notFoundErr';
    const nfRes = await fetch(`${ui.url}/api/snippets/missing-err`, { headers });
    assert.equal(nfRes.status, 404);
    assert.equal((await nfRes.json()).ok, false);

    getBehavior = 'crash';
    const crashGetRes = await fetch(`${ui.url}/api/snippets/rw-early-step`, { headers });
    assert.equal(crashGetRes.status, 502);
    assert.equal((await crashGetRes.json()).ok, false);

    failList = true;
    const crashListRes = await fetch(`${ui.url}/api/snippets`, { headers });
    assert.equal(crashListRes.status, 502);
    assert.equal((await crashListRes.json()).ok, false);

    failList = false;
    getBehavior = 'ok';

    const curRes = await fetch(`${ui.url}/api/snippets?scope=current`, { headers });
    assert.equal(curRes.status, 200);
    const curJson = await curRes.json();
    assert.deepEqual(
      curJson.snippets.map((s) => s.id),
      ['rw-early-step', 'rw-late-step']
    );

    const directJump = await fetch(`${ui.url}/api/jump`, {
      method: 'POST',
      headers,
      body: JSON.stringify({
        sessionId: 'conv-1',
        stepIndex: 18,
        turnIndex: 4,
        role: 'assistant',
        fingerprint: 'Later message in chat',
      }),
    });
    assert.equal(directJump.status, 200);
    assert.deepEqual(jumpCalls[0], {
      sessionId: 'conv-1',
      fingerprint: 'Later message in chat',
      stepIndex: 18,
      turnIndex: 4,
      role: 'assistant',
    });

    const idJump = await fetch(`${ui.url}/api/jump`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ id: 'rw-early-step' }),
    });
    assert.equal(idJump.status, 200);
    assert.deepEqual(jumpCalls[1], {
      snippetId: 'rw-early-step',
      sessionId: 'conv-1',
      fingerprint: 'Earlier message in chat',
      stepIndex: 3,
      turnIndex: 1,
      role: 'user',
      text: 'Earlier message in chat',
    });

    const badRoleJump = await fetch(`${ui.url}/api/jump`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ sessionId: 'conv-1', stepIndex: 1, role: 'system' }),
    });
    assert.equal(badRoleJump.status, 400);

    const quoteAliasRes = await fetch(`${ui.url}/api/quote`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ text: '> Quote via /api/quote' }),
    });
    assert.equal(quoteAliasRes.status, 200);
    assert.equal((await quoteAliasRes.json()).ok, true);
    assert.deepEqual(quoteCalls, ['> Quote via /api/quote']);
  } finally {
    await ui.close();
  }
});

test('renderAuxPaneHtml UI supports collapsed setup disclosure, agy-powertools guidance, localStorage language, role pills, jump anchors, and scope sorting', async () => {
  const html = renderAuxPaneHtml({ version: '0.8.0', language: 'zh-CN' });
  assert.equal(html.includes('coding-rewind-pane-lang'), true);
  assert.equal(html.includes('agy-powertools'), true);
  assert.equal(html.includes('▸ 如何开启精准跳转与插入输入框？'), true);
  assert.equal(html.includes('▸ Enable jump & quote via debug port?'), true);

  const scriptMatch = html.match(/<script>\s*([\s\S]*?)<\/script>/);
  assert.ok(scriptMatch);
  const inlineScript = scriptMatch[1];
  assert.doesNotThrow(() => new vm.Script(inlineScript, { filename: 'web-ui-inline.js' }));

  function makeMiniEl(tag, id = '') {
    const classes = new Set();
    const attrs = new Map();
    const listeners = new Map();
    const children = [];
    const el = {
      tagName: tag.toUpperCase(),
      id,
      value: '',
      placeholder: '',
      style: {},
      children,
      _text: '',
      get textContent() {
        return children.length ? children.map((c) => c.textContent).join('') : this._text;
      },
      set textContent(v) {
        children.length = 0;
        this._text = String(v ?? '');
      },
      get className() {
        return [...classes].join(' ');
      },
      set className(v) {
        classes.clear();
        for (const cls of String(v || '').split(/\s+/).filter(Boolean)) classes.add(cls);
      },
      classList: {
        add: (...cls) => cls.forEach((c) => classes.add(c)),
        remove: (...cls) => cls.forEach((c) => classes.delete(c)),
        toggle: (c, force) => {
          if (force === undefined) {
            if (classes.has(c)) classes.delete(c);
            else classes.add(c);
          } else if (force) {
            classes.add(c);
          } else {
            classes.delete(c);
          }
        },
        contains: (c) => classes.has(c),
      },
      setAttribute(k, v) {
        attrs.set(k, String(v));
      },
      getAttribute(k) {
        return attrs.has(k) ? attrs.get(k) : null;
      },
      appendChild(child) {
        children.push(child);
        return child;
      },
      remove() {},
      addEventListener(type, fn) {
        if (!listeners.has(type)) listeners.set(type, []);
        listeners.get(type).push(fn);
      },
      click() {
        for (const fn of listeners.get('click') || []) fn();
      },
    };
    return el;
  }

  function runPaneDom({ storageStore, throwOnStorage = false, healthPayload, snippetsPayload }) {
    const byId = new Map();
    for (const id of [
      'statusBadge',
      'statusText',
      'langBtn',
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
      'snippetList',
      'toast',
    ]) {
      byId.set(id, makeMiniEl('div', id));
    }

    const fetchCalls = [];
    let currentHealth = healthPayload;
    let currentSnippets = snippetsPayload;

    const localStorage = {
      getItem(key) {
        if (throwOnStorage) throw new Error('Storage blocked');
        return storageStore.has(key) ? storageStore.get(key) : null;
      },
      setItem(key, val) {
        if (throwOnStorage) throw new Error('Storage blocked');
        storageStore.set(key, String(val));
      },
    };

    const doc = {
      documentElement: { lang: 'zh-CN' },
      body: makeMiniEl('body'),
      getElementById: (id) => byId.get(id) || null,
      createElement: (tag) => makeMiniEl(tag),
      execCommand: () => true,
    };

    const sandbox = {
      document: doc,
      localStorage,
      location: { search: '' },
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
        fetchCalls.push({ url, opts });
        if (url === '/api/health') {
          return { ok: true, status: 200, json: async () => currentHealth };
        }
        if (url.startsWith('/api/snippets')) {
          return { ok: true, status: 200, json: async () => ({ ok: true, snippets: currentSnippets }) };
        }
        if (url === '/api/jump') {
          return { ok: true, status: 200, json: async () => ({ ok: true, jumped: true }) };
        }
        return { ok: true, status: 200, json: async () => ({ ok: true }) };
      },
    };
    sandbox.window = sandbox;
    vm.runInNewContext(inlineScript, sandbox, { filename: 'web-ui-inline.js' });

    return {
      byId,
      doc,
      fetchCalls,
      setHealth(next) {
        currentHealth = next;
      },
      setSnippets(next) {
        currentSnippets = next;
      },
    };
  }

  const flush = () => new Promise((r) => setTimeout(r, 20));
  const sharedStorage = new Map();

  const paneSnippets = [
    {
      id: 'card-step-12',
      status: 'ready',
      sourcePlatform: 'antigravity',
      sourceURL: 'conversation://conv-ui',
      title: 'Step 12 AI',
      verbatimText: 'AI answer at step 12',
      createdAt: '2026-11-30T12:00:00Z',
      messageAnchor: { stepIndex: 12, turnIndex: 3, role: 'assistant' },
    },
    {
      id: 'card-step-2',
      status: 'ready',
      sourcePlatform: 'antigravity',
      sourceURL: 'conversation://conv-ui',
      title: 'Step 2 User',
      verbatimText: 'User prompt at step 2',
      createdAt: '2026-11-30T09:00:00Z',
      conversationContext: {
        sessionID: 'conv-ui',
        messageAnchor: { stepIndex: 2, turnIndex: 0, role: 'user' },
      },
    },
  ];

  const env1 = runPaneDom({
    storageStore: sharedStorage,
    healthPayload: {
      ok: true,
      cdp: { connected: false },
      activeConversationId: '',
      manualCommand: 'open -a Antigravity --args --remote-debugging-port=0',
    },
    snippetsPayload: paneSnippets,
  });
  await flush();

  const setupCard = env1.byId.get('setupCard');
  const setupToggle = env1.byId.get('setupToggle');
  const setupDesc = env1.byId.get('setupDesc');
  assert.equal(setupCard.classList.contains('hidden'), false);
  assert.equal(setupCard.classList.contains('open'), false);
  assert.equal(setupToggle.textContent, '▸ 如何开启精准跳转与插入输入框？');

  setupToggle.click();
  assert.equal(setupCard.classList.contains('open'), true);
  assert.equal(setupToggle.getAttribute('aria-expanded'), 'true');
  assert.match(setupDesc.textContent, /agy-powertools/);
  assert.match(env1.byId.get('manualCmd').textContent, /--remote-debugging-port=0/);

  const allCards = env1.byId.get('snippetList').children;
  assert.deepEqual(
    allCards.map((c) => c.getAttribute('data-snippet-id')),
    ['card-step-12', 'card-step-2']
  );

  env1.setHealth({
    ok: true,
    cdp: { connected: true },
    activeConversationId: 'conv-ui',
    activeConversationTitle: 'UI Chat',
  });
  env1.byId.get('tabCurrent').click();
  await flush();

  assert.equal(setupCard.classList.contains('hidden'), true);
  const currentCards = env1.byId.get('snippetList').children;
  assert.deepEqual(
    currentCards.map((c) => c.getAttribute('data-snippet-id')),
    ['card-step-2', 'card-step-12']
  );
  const firstMetaPills = currentCards[0].children[0].children;
  const secondMetaPills = currentCards[1].children[0].children;
  assert.equal(firstMetaPills.some((p) => p.textContent === '我'), true);
  assert.equal(secondMetaPills.some((p) => p.textContent === 'AI'), true);

  const secondActions = currentCards[1].children[3].children;
  const jumpButton = secondActions[0];
  jumpButton.click();
  await flush();
  const jumpCall = env1.fetchCalls.find((c) => c.url === '/api/jump');
  assert.ok(jumpCall);
  assert.deepEqual(JSON.parse(jumpCall.opts.body), {
    id: 'card-step-12',
    stepIndex: 12,
    turnIndex: 3,
    role: 'assistant',
  });

  env1.byId.get('langBtn').click();
  assert.equal(sharedStorage.get('coding-rewind-pane-lang'), 'en');
  assert.equal(env1.doc.documentElement.lang, 'en');
  const enCards = env1.byId.get('snippetList').children;
  assert.equal(enCards[0].children[0].children.some((p) => p.textContent === 'You'), true);
  assert.equal(enCards[1].children[0].children.some((p) => p.textContent === 'AI'), true);

  const env2 = runPaneDom({
    storageStore: sharedStorage,
    healthPayload: { ok: true, cdp: { connected: false }, activeConversationId: '' },
    snippetsPayload: [],
  });
  await flush();
  assert.equal(env2.doc.documentElement.lang, 'en');
  assert.equal(env2.byId.get('setupToggle').textContent, '▸ Enable jump & quote via debug port?');

  const envBlocked = runPaneDom({
    storageStore: new Map(),
    throwOnStorage: true,
    healthPayload: { ok: true, cdp: { connected: false }, activeConversationId: '' },
    snippetsPayload: [],
  });
  await flush();
  assert.doesNotThrow(() => envBlocked.byId.get('langBtn').click());
});
