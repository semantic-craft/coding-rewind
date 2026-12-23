// SPDX-License-Identifier: MIT

import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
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
  const scopeFlag = args.indexOf('--conversation-id');
  const matches = scopeFlag < 0 ? items : items.filter((snippet) =>
    snippet.sourceURL === 'conversation://' + args[scopeFlag + 1]
  );
  console.log(JSON.stringify({ snippets: matches, resolution: { online: {} }, pendingOutboxCount: 0 }));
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
  const html = renderAuxPaneHtml({ version: '0.12.0', language: 'zh-CN' });
  assert.match(html, /<!doctype html>/i);
  assert.match(html, /<link rel="icon" type="image\/svg\+xml" href="\/logo\.svg" \/>/);
  assert.match(html, /<img class="brand-icon" src="\/logo\.svg"/);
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
    version: '0.12.0',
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

    const logoRes = await fetch(`${ui.url}/logo.svg`);
    assert.equal(logoRes.status, 200);
    assert.match(logoRes.headers.get('content-type') || '', /image\/svg\+xml/);
    assert.match(await logoRes.text(), /<svg[^>]+viewBox="0 0 128 128"/);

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
    assert.deepEqual(cliLog.slice(0, 5), [
      ['mcp'],
      ['list', '--window', '72h', '--json'],
      ['list', '--window', '72h', '--json'],
      ['search', 'citation', '--window', 'all', '--json'],
      ['get', 'rw-1', '--json'],
    ]);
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
  const html = renderAuxPaneHtml({ version: '0.12.0', language: 'zh-CN' });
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

function createPaneClientHarness({ fetchImpl, language = 'zh-CN' } = {}) {
  const html = renderAuxPaneHtml({ version: '0.12.0', language });
  const scriptMatch = html.match(/<script>\s*([\s\S]*?)<\/script>/);
  assert.ok(scriptMatch);
  const inlineScript = scriptMatch[1];

  function makeElement(tag, id = '') {
    const classes = new Set();
    const attrs = new Map();
    const listeners = new Map();
    const children = [];
    const el = {
      tagName: tag.toUpperCase(),
      id,
      value: '',
      checked: false,
      disabled: false,
      selected: false,
      placeholder: '',
      style: {},
      children,
      parentNode: null,
      _text: '',
      get textContent() {
        if (children.length === 0) return this._text;
        let out = '';
        for (let i = 0; i < children.length; i += 1) {
          out += children[i].textContent;
        }
        return out;
      },
      set textContent(v) {
        for (let i = 0; i < children.length; i += 1) {
          children[i].parentNode = null;
        }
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
        child.parentNode = el;
        children.push(child);
        return child;
      },
      remove() {
        if (el.parentNode) {
          const idx = el.parentNode.children.indexOf(el);
          if (idx >= 0) el.parentNode.children.splice(idx, 1);
          el.parentNode = null;
        }
      },
      addEventListener(type, fn) {
        if (!listeners.has(type)) listeners.set(type, []);
        listeners.get(type).push(fn);
      },
      dispatchEvent(ev) {
        const list = listeners.get(ev.type) || [];
        for (const fn of [...list]) fn(ev);
        return !ev.defaultPrevented;
      },
      click() {
        el.dispatchEvent({ type: 'click', target: el, currentTarget: el });
      },
    };
    return el;
  }

  const byId = new Map();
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
  for (const id of ids) {
    const tag = id.endsWith('Filter')
      ? 'select'
      : id === 'searchInput' || id === 'importFileInput' || id === 'settingCanvasEnabled' || id === 'settingShowUser' || id === 'settingShowAssistant'
        ? 'input'
        : 'div';
    byId.set(id, makeElement(tag, id));
  }

  const doc = {
    documentElement: { lang: language },
    body: makeElement('body'),
    activeElement: null,
    getElementById: (id) => byId.get(id) || null,
    createElement: (tag) => makeElement(tag),
    execCommand: () => true,
  };

  const fetchCalls = [];
  const intervalCallbacks = [];
  const activeTimeouts = new Set();

  const sandbox = {
    document: doc,
    localStorage: { getItem: () => null, setItem: () => {} },
    location: { search: '?token=vm-test-token' },
    navigator: { clipboard: { writeText: async () => {} } },
    URLSearchParams,
    AbortController,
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
    setTimeout: (fn, ms) => {
      const id = setTimeout(() => {
        activeTimeouts.delete(id);
        fn();
      }, ms);
      activeTimeouts.add(id);
      return id;
    },
    clearTimeout: (id) => {
      activeTimeouts.delete(id);
      clearTimeout(id);
    },
    setInterval: (fn, ms) => {
      const entry = { fn, ms, cleared: false };
      intervalCallbacks.push(entry);
      return intervalCallbacks.length;
    },
    clearInterval: (id) => {
      const entry = intervalCallbacks[id - 1];
      if (entry) entry.cleared = true;
    },
    fetch: async (url, opts) => {
      fetchCalls.push({ url, opts, at: Date.now() });
      return fetchImpl(url, opts);
    },
  };
  sandbox.window = sandbox;
  vm.runInNewContext(inlineScript, sandbox, { filename: 'pane-client-vm.js' });

  return {
    byId,
    doc,
    fetchCalls,
    intervalCallbacks,
    dispose() {
      for (const id of activeTimeouts) {
        clearTimeout(id);
      }
      activeTimeouts.clear();
    },
  };
}

function waitMs(ms = 30) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function waitUntil(predicate, timeoutMs = 1000, stepMs = 15) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return true;
    await waitMs(stepMs);
  }
  return Boolean(predicate());
}

test('pane-client background poll preserves <option> DOM identity when focused <select id="placeFilter"> already has options', async () => {
  const placesPayload = [
    { ref: { kind: 'project', slug: 'alpha' }, title: 'Alpha', archived: false },
  ];
  const snippetsPayload = [
    {
      id: 'sn-poll-1',
      status: 'ready',
      sourcePlatform: 'antigravity',
      title: 'Poll Stability Card',
      verbatimText: 'Keep select dropdown open during poll',
      createdAt: '2026-12-01T12:00:00Z',
    },
  ];

  const env = createPaneClientHarness({
    fetchImpl: async (url) => {
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            readOnly: false,
            cdp: { connected: true },
            activeConversationId: 'conv-poll',
          }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: placesPayload }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      if (url.startsWith('/api/snippets')) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            snippets: snippetsPayload,
            counts: { current: 1, all: 1 },
          }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  try {
    await waitMs(40);
    const placeFilter = env.byId.get('placeFilter');
    const optionsBefore = Array.from(placeFilter.children);
    assert.equal(optionsBefore.length, 3);
    assert.equal(optionsBefore[2].value, 'project/alpha');

    env.doc.activeElement = placeFilter;
    const fetchesBefore = env.fetchCalls.length;
    assert.ok(env.intervalCallbacks.length >= 1);
    for (const entry of env.intervalCallbacks) {
      if (!entry.cleared) entry.fn();
    }
    await waitMs(40);
    assert.ok(env.fetchCalls.length > fetchesBefore);

    const optionsAfter = Array.from(placeFilter.children);
    assert.equal(optionsAfter.length, optionsBefore.length);
    for (let i = 0; i < optionsBefore.length; i += 1) {
      assert.equal(
        optionsAfter[i] === optionsBefore[i],
        true,
        `placeFilter option[${i}] DOM node must preserve identity while focused`
      );
    }
  } finally {
    env.dispose();
  }
});

test('pane-client debounces rapid searchInput typing and avoids refetching health, places, and settings', async () => {
  const env = createPaneClientHarness({
    fetchImpl: async (url) => {
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            readOnly: false,
            cdp: { connected: true },
            activeConversationId: 'conv-search',
          }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: [] }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      if (url.startsWith('/api/snippets')) {
        return {
          ok: true,
          status: 200,
          json: async () => ({ ok: true, snippets: [], counts: { current: 0, all: 0 } }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  try {
    await waitMs(40);
    env.fetchCalls.length = 0;

    const searchInput = env.byId.get('searchInput');
    searchInput.value = 'a';
    searchInput.dispatchEvent({ type: 'input', target: searchInput });
    await waitMs(3);
    searchInput.value = 'ab';
    searchInput.dispatchEvent({ type: 'input', target: searchInput });
    await waitMs(3);
    searchInput.value = 'abc';
    searchInput.dispatchEvent({ type: 'input', target: searchInput });

    const immediateSnippetCalls = env.fetchCalls.filter((c) => c.url.startsWith('/api/snippets')).length;
    await waitMs(450);

    const snippetCalls = env.fetchCalls.filter((c) => c.url.startsWith('/api/snippets'));
    const queries = snippetCalls.map((c) => new URL(c.url, 'http://127.0.0.1').searchParams.get('q'));
    assert.deepEqual(
      {
        immediateSnippetCalls,
        debouncedSnippetCalls: snippetCalls.length,
        queries,
        healthCalls: env.fetchCalls.filter((c) => c.url === '/api/health').length,
        placesCalls: env.fetchCalls.filter((c) => c.url === '/api/places').length,
        settingsCalls: env.fetchCalls.filter((c) => c.url === '/api/settings').length,
      },
      {
        immediateSnippetCalls: 0,
        debouncedSnippetCalls: 1,
        queries: ['abc'],
        healthCalls: 0,
        placesCalls: 0,
        settingsCalls: 0,
      }
    );
  } finally {
    env.dispose();
  }
});

test('pane-client discards stale out-of-order /api/snippets responses and keeps newest query results', async () => {
  let oldRequestStarted = false;
  let resolveOldResponse = null;

  const env = createPaneClientHarness({
    fetchImpl: async (url) => {
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            readOnly: false,
            cdp: { connected: false },
            activeConversationId: '',
          }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: [] }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      if (url.startsWith('/api/snippets')) {
        const q = new URL(url, 'http://127.0.0.1').searchParams.get('q') || '';
        if (q === 'old') {
          oldRequestStarted = true;
          return new Promise((resolve) => {
            resolveOldResponse = resolve;
          });
        }
        if (q === 'new') {
          return {
            ok: true,
            status: 200,
            json: async () => ({
              ok: true,
              snippets: [
                {
                  id: 'sn-new',
                  status: 'ready',
                  sourcePlatform: 'antigravity',
                  title: 'Fresh New Result',
                  verbatimText: 'Fresh result for new query',
                  createdAt: '2026-12-01T12:00:00Z',
                },
              ],
              counts: { current: 0, all: 1 },
            }),
          };
        }
        return {
          ok: true,
          status: 200,
          json: async () => ({ ok: true, snippets: [], counts: { current: 0, all: 0 } }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  const getRenderedIds = () => {
    const out = [];
    const cards = env.byId.get('snippetList').children;
    for (let i = 0; i < cards.length; i += 1) {
      const id = cards[i].getAttribute('data-snippet-id');
      if (id) out.push(id);
    }
    return out;
  };

  try {
    await waitMs(40);
    const searchInput = env.byId.get('searchInput');

    searchInput.value = 'old';
    searchInput.dispatchEvent({ type: 'input', target: searchInput });
    assert.equal(await waitUntil(() => oldRequestStarted, 700), true);

    searchInput.value = 'new';
    searchInput.dispatchEvent({ type: 'input', target: searchInput });
    assert.equal(await waitUntil(() => getRenderedIds().includes('sn-new'), 700), true);
    assert.deepEqual(getRenderedIds(), ['sn-new']);

    resolveOldResponse({
      ok: true,
      status: 200,
      json: async () => ({
        ok: true,
        snippets: [
          {
            id: 'sn-old',
            status: 'ready',
            sourcePlatform: 'antigravity',
            title: 'Stale Old Result',
            verbatimText: 'Stale result for old query',
            createdAt: '2026-12-01T11:00:00Z',
          },
        ],
        counts: { current: 0, all: 1 },
      }),
    });
    await waitMs(40);

    assert.deepEqual(getRenderedIds(), ['sn-new']);
  } finally {
    env.dispose();
  }
});

test('pane-client keeps tabCurrent and rendered snippets in sync when windowBtn is clicked before initial /api/health resolves', async () => {
  let resolveInitialHealth = null;
  let healthCalls = 0;

  const snInConv1 = {
    id: 'sn-in-conv-1',
    status: 'ready',
    sourcePlatform: 'antigravity',
    sourceURL: 'conversation://conv-1',
    title: 'Conv 1 Snippet',
    verbatimText: 'Belongs to active conversation conv-1',
    createdAt: '2026-12-01T12:00:00Z',
  };
  const snFromOtherConv = {
    id: 'sn-from-other-conv',
    status: 'ready',
    sourcePlatform: 'antigravity',
    sourceURL: 'conversation://conv-other',
    title: 'Other Conv Snippet',
    verbatimText: 'Belongs to unrelated conversation',
    createdAt: '2026-12-01T13:00:00Z',
  };

  const env = createPaneClientHarness({
    fetchImpl: async (url) => {
      if (url === '/api/health') {
        healthCalls += 1;
        if (healthCalls === 1) {
          return new Promise((resolve) => {
            resolveInitialHealth = resolve;
          });
        }
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            readOnly: false,
            cdp: { connected: true },
            activeConversationId: 'conv-1',
          }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: [] }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      if (url.startsWith('/api/snippets')) {
        const parsed = new URL(url, 'http://127.0.0.1');
        const scope = parsed.searchParams.get('scope') || 'all';
        const snippets = scope === 'current' ? [snInConv1] : [snInConv1, snFromOtherConv];
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            snippets,
            counts: { current: 1, all: 2 },
          }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  const getRenderedIds = () => {
    const out = [];
    const cards = env.byId.get('snippetList').children;
    for (let i = 0; i < cards.length; i += 1) {
      const id = cards[i].getAttribute('data-snippet-id');
      if (id) out.push(id);
    }
    return out;
  };

  try {
    assert.equal(await waitUntil(() => typeof resolveInitialHealth === 'function', 500), true);

    env.byId.get('windowBtn').click();
    assert.equal(await waitUntil(() => getRenderedIds().includes('sn-from-other-conv'), 500), true);

    resolveInitialHealth({
      ok: true,
      status: 200,
      json: async () => ({
        ok: true,
        readOnly: false,
        cdp: { connected: true },
        activeConversationId: 'conv-1',
      }),
    });

    assert.equal(
      await waitUntil(() => {
        const ids = getRenderedIds();
        return ids.length === 1 && ids[0] === 'sn-in-conv-1';
      }, 700),
      true
    );
    await waitMs(40);

    assert.equal(env.byId.get('tabCurrent').classList.contains('active'), true);
    assert.equal(env.byId.get('tabAll').classList.contains('active'), false);
    assert.deepEqual(getRenderedIds(), ['sn-in-conv-1']);
    const snippetFetches = env.fetchCalls.filter((c) => c.url.startsWith('/api/snippets'));
    const lastUrl = new URL(snippetFetches[snippetFetches.length - 1].url, 'http://127.0.0.1');
    assert.equal(lastUrl.searchParams.get('scope'), 'current');
    assert.equal(lastUrl.searchParams.get('window'), 'all');
  } finally {
    env.dispose();
  }
});

test('pane-client still updates #placeFilter when windowBtn supersedes refreshBtn while /api/places is in flight', async () => {
  let placesCalls = 0;
  let resolveSecondPlaces = null;

  const alphaPlace = { ref: { kind: 'project', slug: 'alpha' }, title: 'Alpha', archived: false };
  const betaPlace = { ref: { kind: 'project', slug: 'beta' }, title: 'Beta', archived: false };

  const env = createPaneClientHarness({
    fetchImpl: async (url) => {
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            readOnly: false,
            cdp: { connected: true },
            activeConversationId: 'conv-places',
          }),
        };
      }
      if (url === '/api/places') {
        placesCalls += 1;
        if (placesCalls === 1) {
          return { ok: true, status: 200, json: async () => ({ ok: true, places: [alphaPlace] }) };
        }
        if (placesCalls === 2) {
          return new Promise((resolve) => {
            resolveSecondPlaces = resolve;
          });
        }
        return { ok: true, status: 200, json: async () => ({ ok: true, places: [alphaPlace, betaPlace] }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      if (url.startsWith('/api/snippets')) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            snippets: [
              {
                id: 'sn-place-1',
                status: 'ready',
                sourcePlatform: 'antigravity',
                sourceURL: 'conversation://conv-places',
                title: 'Place Card',
                verbatimText: 'Place card body',
                createdAt: '2026-12-01T12:00:00Z',
              },
            ],
            counts: { current: 1, all: 1 },
          }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  const getPlaceOptionValues = () => {
    const out = [];
    const opts = env.byId.get('placeFilter').children;
    for (let i = 0; i < opts.length; i += 1) {
      out.push(opts[i].value);
    }
    return out;
  };

  try {
    assert.equal(await waitUntil(() => getPlaceOptionValues().includes('project/alpha'), 500), true);
    assert.deepEqual(getPlaceOptionValues(), ['', '__unplaced__', 'project/alpha']);

    env.byId.get('refreshBtn').click();
    assert.equal(await waitUntil(() => typeof resolveSecondPlaces === 'function', 500), true);

    const snippetCountBeforeToggle = env.fetchCalls.filter((c) => c.url.startsWith('/api/snippets')).length;
    env.byId.get('windowBtn').click();
    assert.equal(
      await waitUntil(
        () => env.fetchCalls.filter((c) => c.url.startsWith('/api/snippets')).length > snippetCountBeforeToggle,
        500
      ),
      true
    );
    await waitMs(30);

    resolveSecondPlaces({
      ok: true,
      status: 200,
      json: async () => ({ ok: true, places: [alphaPlace, betaPlace] }),
    });

    assert.equal(await waitUntil(() => getPlaceOptionValues().includes('project/beta'), 500), true);
    assert.deepEqual(getPlaceOptionValues(), ['', '__unplaced__', 'project/alpha', 'project/beta']);
  } finally {
    env.dispose();
  }
});

function createStatefulSseCli(dir) {
  const scriptPath = join(dir, 'fake-coding-rewind-sse');
  const statePath = join(dir, 'sse-state.json');
  fs.writeFileSync(statePath, JSON.stringify({ snippets: [], nextId: 100 }), 'utf8');
  const script = `#!/usr/bin/env node
import fs from 'node:fs';
const args = process.argv.slice(2);
const stdinText = args.includes('--stdin') ? fs.readFileSync(0, 'utf8') : '';
const state = JSON.parse(fs.readFileSync(${JSON.stringify(statePath)}, 'utf8'));
const save = () => fs.writeFileSync(${JSON.stringify(statePath)}, JSON.stringify(state), 'utf8');
const cmd = args[0];
function getFlag(name) {
  const prefix = name + '=';
  for (let i = 0; i < args.length; i += 1) {
    if (args[i].startsWith(prefix)) return args[i].slice(prefix.length);
    if (args[i] === name && i + 1 < args.length) return args[i + 1];
  }
  return undefined;
}
if (cmd === 'list' || cmd === 'search') {
  console.log(JSON.stringify({ snippets: state.snippets, resolution: { online: {} }, pendingOutboxCount: 0 }));
} else if (cmd === 'create') {
  state.nextId += 1;
  const color = getFlag('--color') || null;
  const created = {
    id: 'rw-sse-' + state.nextId,
    status: 'ready',
    sourcePlatform: getFlag('--source') || 'antigravity',
    title: getFlag('--title') || null,
    color,
    tags: ['rewind/ready', 'source/antigravity', ...(color ? ['color/' + color] : [])],
    places: [],
    sourceTitle: getFlag('--source-title') || 'SSE Chat',
    sourceURL: getFlag('--source-url') || null,
    verbatimText: stdinText,
    createdAt: '2026-12-01T14:00:00Z',
    messageAnchor: { stepIndex: Number(getFlag('--step-index') || 0), role: getFlag('--role') || 'assistant' },
    notes: [],
  };
  state.snippets.push(created);
  save();
  console.log(JSON.stringify(created));
} else if (cmd === 'update') {
  const found = state.snippets.find((s) => s.id === args[1]);
  if (!found) {
    console.error('Snippet not found: ' + args[1]);
    process.exit(1);
  }
  const color = getFlag('--color');
  if (color !== undefined) found.color = color;
  save();
  console.log(JSON.stringify(found));
} else {
  process.exit(2);
}
`;
  fs.writeFileSync(scriptPath, script, { mode: 0o755 });
  fs.chmodSync(scriptPath, 0o755);
  return scriptPath;
}

async function startMinimalRpcCdpServer({ conversationId = 'conv-sse', conversationTitle = 'SSE Chat' } = {}) {
  const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
  const sockets = new Set();
  const replies = [];
  let activeSocket = null;
  let actualPort = 0;

  const sendJson = (socket, obj) => {
    if (!socket || socket.destroyed || !socket.writable) return;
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
      const body = JSON.stringify([
        {
          id: 'sse-target-1',
          type: 'page',
          title: `${conversationTitle} - Antigravity`,
          url: `https://127.0.0.1:44444/c/${conversationId}`,
          webSocketDebuggerUrl: `ws://127.0.0.1:${actualPort}/devtools/page/sse-target-1`,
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
    const key = req.headers['sec-websocket-key'];
    const accept = crypto.createHash('sha1').update(key + WS_GUID).digest('base64');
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
            const msg = JSON.parse(Buffer.concat(fragments).toString('utf8'));
            fragments = [];
            const { id, method, params = {} } = msg;
            if (method === 'Page.getFrameTree') {
              sendJson(socket, { id, result: { frameTree: { frame: { id: 'frame-main' } } } });
            } else if (method === 'Runtime.enable') {
              sendJson(socket, {
                method: 'Runtime.executionContextCreated',
                params: {
                  context: {
                    id: 101,
                    origin: 'https://127.0.0.1:44444',
                    auxData: { isDefault: true, frameId: 'frame-main' },
                  },
                },
              });
              sendJson(socket, { id, result: {} });
            } else if (method === 'Page.addScriptToEvaluateOnNewDocument') {
              sendJson(socket, { id, result: { identifier: 'sse-script-1' } });
            } else if (method === 'Runtime.evaluate') {
              const expr = String(params.expression || '');
              if (expr.includes('__codingRewindOnReply')) {
                const m = expr.match(/__codingRewindOnReply\?\.\((.*)\)$/);
                if (m) {
                  const parsed = JSON.parse(`[${m[1]}]`);
                  replies.push({ id: parsed[0], ok: parsed[1], payload: parsed[2] });
                }
              }
              sendJson(socket, { id, result: { result: { value: undefined } } });
            } else {
              sendJson(socket, { id, result: {} });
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

  let seq = 0;
  return {
    port: actualPort,
    async invokeBinding(method, params = {}) {
      const id = String(++seq);
      const before = replies.length;
      sendJson(activeSocket, {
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
        await waitMs(15);
      }
      throw new Error(`Timed out waiting for RPC reply to ${method}`);
    },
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

function openSseConnection(urlString, headers = {}) {
  return new Promise((resolve, reject) => {
    const req = http.get(urlString, { headers }, (res) => {
      const frames = [];
      let buf = '';
      res.on('error', () => {});
      res.setEncoding('utf8');
      res.on('data', (chunk) => {
        buf += chunk;
        const parts = buf.split(/\r?\n\r?\n/);
        buf = parts.pop() || '';
        for (const block of parts) {
          const lines = block.split(/\r?\n/);
          let event = 'message';
          const dataLines = [];
          for (const line of lines) {
            if (!line || line.startsWith(':')) continue;
            if (line.startsWith('event:')) event = line.slice(6).trim();
            else if (line.startsWith('data:')) dataLines.push(line.slice(5).trimStart());
          }
          if (dataLines.length > 0 || event !== 'message') {
            frames.push({ event, data: dataLines.join('\n') });
          }
        }
      });
      resolve({
        statusCode: res.statusCode,
        headers: res.headers,
        frames,
        close() {
          req.destroy();
          res.destroy();
        },
      });
    });
    req.on('error', reject);
  });
}

function isSnippetsChangedFrame(frame, matchNeedle) {
  let parsed = null;
  try {
    parsed = frame.data ? JSON.parse(frame.data) : null;
  } catch {
  }
  const isChanged =
    frame.event === 'snippets.changed' ||
    parsed?.event === 'snippets.changed' ||
    parsed?.type === 'snippets.changed';
  if (!isChanged) return false;
  if (!matchNeedle) return true;
  return String(frame.data || '').includes(matchNeedle);
}

test('GET /api/events enforces token auth, streams immediate snippets.changed SSE frames on canvas RPC mutations, and closes cleanly on shutdown', async () => {
  const dir = makeTempDir();
  const dataDir = join(dir, 'data');
  fs.mkdirSync(dataDir, { recursive: true });
  const portFile = join(dir, 'DevToolsActivePort');
  const cliBin = createStatefulSseCli(dir);
  const mockCdp = await startMinimalRpcCdpServer({
    conversationId: 'conv-sse',
    conversationTitle: 'SSE Chat',
  });
  fs.writeFileSync(portFile, `${mockCdp.port}\n/devtools/browser/sse\n`, 'utf8');

  const token = 'sse-secret-token';
  const app = await startAntigravityPane({
    dataDir,
    cliBin,
    portFile,
    webPort: 0,
    webToken: token,
    version: '0.12.0',
    pollIntervalMs: 0,
    actionPollIntervalMs: 0,
  });

  const openClients = [];
  let shutDown = false;
  try {
    await app.cdpHost.ready;
    await app.cdpHost.check();

    assert.equal((await fetch(`${app.webUi.url}/api/events`)).status, 401);
    assert.equal(
      (await fetch(`${app.webUi.url}/api/events`, { headers: { 'X-Sidecar-Token': 'wrong' } })).status,
      401
    );

    const headerClient = await openSseConnection(`${app.webUi.url}/api/events`, {
      'X-Sidecar-Token': token,
    });
    openClients.push(headerClient);
    assert.equal(headerClient.statusCode, 200);
    assert.match(String(headerClient.headers['content-type'] || ''), /text\/event-stream/i);
    headerClient.close();

    const sseClient = await openSseConnection(
      `${app.webUi.url}/api/events?token=${encodeURIComponent(token)}`
    );
    openClients.push(sseClient);
    assert.equal(sseClient.statusCode, 200);
    assert.match(String(sseClient.headers['content-type'] || ''), /text\/event-stream/i);

    const stashReply = await mockCdp.invokeBinding('snippets.stash', {
      conversationId: 'conv-sse',
      conversationTitle: 'SSE Chat',
      text: 'Immediate SSE push snippet',
      stepIndex: 5,
      role: 'assistant',
    });
    assert.equal(stashReply.ok, true);
    const createdId = stashReply.payload.snippet.id;
    assert.ok(createdId);

    const gotStashEvent = await waitUntil(
      () => sseClient.frames.some((f) => isSnippetsChangedFrame(f, 'conv-sse')),
      1500
    );
    assert.equal(gotStashEvent, true);

    const framesBeforeColor = sseClient.frames.length;
    const colorReply = await mockCdp.invokeBinding('snippets.setColor', {
      id: createdId,
      color: 'purple',
    });
    assert.equal(colorReply.ok, true);

    const gotColorEvent = await waitUntil(
      () => sseClient.frames.slice(framesBeforeColor).some((f) => isSnippetsChangedFrame(f, createdId)),
      1500
    );
    assert.equal(gotColorEvent, true);

    let closeTimer;
    const closedResult = await Promise.race([
      app.shutdown().then(() => {
        shutDown = true;
        return 'closed';
      }),
      new Promise((resolve) => {
        closeTimer = setTimeout(() => resolve('timeout'), 2000);
      }),
    ]);
    clearTimeout(closeTimer);
    assert.equal(closedResult, 'closed');
  } finally {
    for (const c of openClients) {
      try {
        c.close();
      } catch {
      }
    }
    if (!shutDown) {
      await app.shutdown();
    }
    await mockCdp.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('pane-client assigns localized aria-label to filters, searchInput, and inline edit fields and updates on language switch', async () => {
  const snippet = {
    id: 'sn-a11y-1',
    status: 'ready',
    sourcePlatform: 'antigravity',
    title: 'A11y Snippet',
    sessionTopic: 'Accessibility Labels',
    contextSummary: 'Verify localized aria-label attributes',
    keywords: ['a11y', 'aria'],
    tags: ['rewind/ready', 'source/antigravity', 'custom-tag'],
    verbatimText: 'Keep verbatim body exact',
    createdAt: '2026-12-01T12:00:00Z',
  };

  const env = createPaneClientHarness({
    language: 'zh-CN',
    fetchImpl: async (url) => {
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            readOnly: false,
            cdp: { connected: false },
            activeConversationId: '',
          }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: [] }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      if (url.startsWith('/api/snippets')) {
        return {
          ok: true,
          status: 200,
          json: async () => ({ ok: true, snippets: [snippet], counts: { current: 0, all: 1 } }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  function collectElements(root, predicate, acc = []) {
    if (!root) return acc;
    if (predicate(root)) acc.push(root);
    const kids = Array.from(root.children || []);
    for (let i = 0; i < kids.length; i += 1) {
      collectElements(kids[i], predicate, acc);
    }
    return acc;
  }

  function readEditFieldAriaLabels() {
    const fields = collectElements(
      env.byId.get('snippetList'),
      (node) => typeof node.getAttribute === 'function' && node.getAttribute('data-edit-field') !== null
    );
    const map = {};
    for (let i = 0; i < fields.length; i += 1) {
      const key = fields[i].getAttribute('data-edit-field');
      map[key] = fields[i].getAttribute('aria-label');
    }
    return map;
  }

  const controlIds = ['placeFilter', 'sourceFilter', 'statusFilter', 'searchInput'];
  const editFieldKeys = ['title', 'sessionTopic', 'contextSummary', 'keywords', 'customTagsText'];

  try {
    assert.equal(
      await waitUntil(() => env.byId.get('snippetList').children.length === 1, 500),
      true
    );

    const zhControls = {};
    for (const id of controlIds) {
      const label = env.byId.get(id).getAttribute('aria-label');
      assert.equal(typeof label, 'string', `${id} must have aria-label in zh-CN`);
      assert.ok(label.trim().length > 0, `${id} aria-label must be non-empty in zh-CN`);
      zhControls[id] = label;
    }

    const editBtns = collectElements(
      env.byId.get('snippetList'),
      (node) => typeof node.getAttribute === 'function' && node.getAttribute('data-action') === 'edit'
    );
    assert.equal(editBtns.length, 1);
    editBtns[0].click();

    const zhEditFields = readEditFieldAriaLabels();
    assert.deepEqual(Object.keys(zhEditFields).sort(), [...editFieldKeys].sort());
    for (const key of editFieldKeys) {
      assert.equal(typeof zhEditFields[key], 'string', `${key} must have aria-label in zh-CN`);
      assert.ok(zhEditFields[key].trim().length > 0, `${key} aria-label must be non-empty in zh-CN`);
    }

    env.byId.get('langBtn').click();
    assert.equal(env.doc.documentElement.lang, 'en');

    for (const id of controlIds) {
      const enLabel = env.byId.get(id).getAttribute('aria-label');
      assert.equal(typeof enLabel, 'string', `${id} must have aria-label in en`);
      assert.ok(enLabel.trim().length > 0, `${id} aria-label must be non-empty in en`);
      assert.notEqual(enLabel, zhControls[id], `${id} aria-label must switch on language change`);
    }

    const enEditFields = readEditFieldAriaLabels();
    assert.deepEqual(Object.keys(enEditFields).sort(), [...editFieldKeys].sort());
    for (const key of editFieldKeys) {
      assert.equal(typeof enEditFields[key], 'string', `${key} must have aria-label in en`);
      assert.ok(enEditFields[key].trim().length > 0, `${key} aria-label must be non-empty in en`);
      assert.notEqual(enEditFields[key], zhEditFields[key], `${key} aria-label must switch on language change`);
    }

    env.byId.get('langBtn').click();
    assert.equal(env.doc.documentElement.lang, 'zh-CN');
    for (const id of controlIds) {
      assert.equal(env.byId.get(id).getAttribute('aria-label'), zhControls[id]);
    }
    assert.deepEqual(readEditFieldAriaLabels(), zhEditFields);
  } finally {
    env.dispose();
  }
});

test('GET /api/snippets?scope=current computes counts.all and filtered current items from a single listSnippets call when under limit', async () => {
  const calls = [];
  const snippets = [
    {
      id: 'sn-cur-2',
      status: 'ready',
      sourcePlatform: 'antigravity',
      sourceURL: 'conversation://conv-single',
      verbatimText: 'Step 20',
      createdAt: '2026-12-01T12:00:00Z',
      messageAnchor: { stepIndex: 20, role: 'assistant' },
    },
    {
      id: 'sn-other-1',
      status: 'ready',
      sourcePlatform: 'web',
      sourceURL: 'https://example.com',
      verbatimText: 'Other page',
      createdAt: '2026-12-01T11:00:00Z',
    },
    {
      id: 'sn-cur-1',
      status: 'ready',
      sourcePlatform: 'antigravity',
      sourceURL: 'conversation://conv-single',
      verbatimText: 'Step 5',
      createdAt: '2026-12-01T10:00:00Z',
      messageAnchor: { stepIndex: 5, role: 'user' },
    },
  ];
  const ui = await startWebUi({
    port: 0,
    allowUnauthenticated: true,
    host: { getActiveConversation: async () => ({ conversationId: 'conv-single' }) },
    cliBridge: {
      listSnippets: async (options) => {
        calls.push(options);
        return { snippets, resolution: { online: {} }, pendingOutboxCount: 0 };
      },
      searchSnippets: async () => ({ snippets: [] }),
    },
  });
  try {
    const res = await fetch(`${ui.url}/api/snippets?scope=current`);
    assert.equal(res.status, 200);
    const json = await res.json();
    assert.equal(calls.length, 1, 'scope=current under limit must make exactly ONE listSnippets call');
    assert.deepEqual(json.counts, { current: 2, all: 3 });
    assert.deepEqual(json.snippets.map((s) => s.id), ['sn-cur-1', 'sn-cur-2']);
  } finally {
    await ui.close();
  }
});

test('GET /api/snippets defaults to window=all for place, search query, or conversationId while keeping 72h unfiltered and honoring explicit window', async () => {
  const calls = [];
  const ui = await startWebUi({
    port: 0,
    allowUnauthenticated: true,
    cliBridge: {
      listSnippets: async (options) => {
        calls.push({ op: 'list', options });
        return { snippets: [], resolution: { online: {} }, pendingOutboxCount: 0 };
      },
      searchSnippets: async (q, options) => {
        calls.push({ op: 'search', q, options });
        return { snippets: [], resolution: { online: {} }, pendingOutboxCount: 0 };
      },
    },
  });
  try {
    await fetch(`${ui.url}/api/snippets?scope=all`);
    await fetch(`${ui.url}/api/snippets?place=project/paper-02`);
    await fetch(`${ui.url}/api/snippets?q=embodiment`);
    await fetch(`${ui.url}/api/snippets?conversationId=conv-legacy`);
    await fetch(`${ui.url}/api/snippets?place=project/paper-02&window=72h`);
    await fetch(`${ui.url}/api/snippets?q=embodiment&window=24h`);

    assert.deepEqual(
      calls.map((c) => ({ op: c.op, q: c.q ?? null, window: c.options.window, place: c.options.place ?? null })),
      [
        { op: 'list', q: null, window: '72h', place: null },
        { op: 'list', q: null, window: 'all', place: 'project/paper-02' },
        { op: 'search', q: 'embodiment', window: 'all', place: null },
        { op: 'list', q: null, window: 'all', place: null },
        { op: 'list', q: null, window: '72h', place: 'project/paper-02' },
        { op: 'search', q: 'embodiment', window: '24h', place: null },
      ]
    );
  } finally {
    await ui.close();
  }
});
