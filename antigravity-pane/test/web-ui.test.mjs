// SPDX-License-Identifier: MIT

import assert from 'node:assert/strict';
import fs from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { APPLE_EPOCH_OFFSET_SEC, createCliBridge } from '../lib/cli-bridge.mjs';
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
