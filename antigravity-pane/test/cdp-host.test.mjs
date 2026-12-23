// SPDX-License-Identifier: MIT

import assert from 'node:assert/strict';
import { mkdtempSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { isHubTarget, isLoopbackHttpsPage, startCdpHost } from '../lib/cdp-host.mjs';
import { devToolsPortFile } from '../lib/paths.mjs';

function makeTempDir() {
  return mkdtempSync(join(tmpdir(), 'coding-rewind-cdp-test-'));
}

function createMockCdpClient({
  mainFrameId = 'frame-main',
  origin = 'https://127.0.0.1:44444',
  version = '0.13.0',
  healthy = true,
  conversationId = 'conv-42',
  conversationTitle = 'Test Session',
  hasFocus = true,
  jumpResult = { ok: true, jumped: true, strategy: 'stepIndex' },
  insertResult = { ok: true, inserted: true, method: 'paste', strategy: 'paste' },
  onJump = null,
  onInsert = null,
} = {}) {
  const listeners = new Set();
  const closeListeners = new Set();
  const sent = [];
  const replies = [];
  let closed = false;
  let needsReinject = false;
  let disposed = false;

  const emit = (event) => {
    for (const fn of listeners) {
      fn(event);
    }
  };

  const client = {
    sent,
    replies,
    emit,
    get closed() {
      return closed;
    },
    get disposed() {
      return disposed;
    },
    setNeedsReinject(val) {
      needsReinject = val;
    },
    socket: {
      readyState: 1,
      addEventListener(type, fn) {
        if (type === 'close') closeListeners.add(fn);
      },
      close() {
        if (closed) return;
        closed = true;
        for (const fn of closeListeners) fn();
      },
    },
    onEvent(fn) {
      listeners.add(fn);
      return () => listeners.delete(fn);
    },
    async send(method, params = {}) {
      sent.push({ method, params });

      if (method === 'Page.getFrameTree') {
        return { frameTree: { frame: { id: mainFrameId } } };
      }
      if (method === 'Runtime.enable') {
        emit({
          method: 'Runtime.executionContextCreated',
          params: {
            context: {
              id: 101,
              origin,
              auxData: { isDefault: true, frameId: mainFrameId },
            },
          },
        });
        return {};
      }
      if (method === 'Page.addScriptToEvaluateOnNewDocument') {
        return { identifier: 'script-id-1' };
      }
      if (method === 'Runtime.evaluate') {
        const expr = String(params.expression || '');
        if (expr.includes('__codingRewindOnReply')) {
          const m = expr.match(/__codingRewindOnReply\?\.\((.*)\)$/);
          if (m) {
            const parsed = JSON.parse(`[${m[1]}]`);
            replies.push({
              id: parsed[0],
              ok: parsed[1],
              payload: parsed[2],
              contextId: params.contextId,
            });
          }
          return { result: { value: undefined } };
        }
        if (expr.includes('__codingRewind?.dispose?.()')) {
          disposed = true;
          return { result: { value: undefined } };
        }
        if (expr.includes('__codingRewind?.jumpToSnippet?.')) {
          onJump?.();
          return { result: { value: jumpResult } };
        }
        if (expr.includes('__codingRewind?.insertQuote?.')) {
          onInsert?.();
          return { result: { value: insertResult } };
        }
        if (expr.includes('__codingRewindBootPending') && params.returnByValue) {
          return { result: { value: needsReinject } };
        }
        if (expr.includes('hasFocus') && !expr.includes('conversationTitle') && params.returnByValue) {
          return {
            result: {
              value: {
                conversationId,
                hasFocus,
              },
            },
          };
        }
        if (expr.includes('conversationTitle') && params.returnByValue) {
          return {
            result: {
              value: {
                version,
                healthy,
                conversationId,
                conversationTitle,
                focused: hasFocus,
                error: '',
              },
            },
          };
        }
        return { result: { value: undefined } };
      }
      return {};
    },
    close() {
      client.socket.close();
    },
  };

  return client;
}

async function flushMicrotasks() {
  await new Promise((resolve) => setTimeout(resolve, 15));
}

test('devToolsPortFile resolves env overrides and platform default cleanly', () => {
  assert.equal(
    devToolsPortFile({
      portFile: '/custom/port-file',
      env: { ANTIGRAVITY_CDP_PORT_FILE: '/env/a', AGY_BROWSER_ACTIVE_PORT_FILE: '/env/b' },
    }),
    '/custom/port-file'
  );
  assert.equal(
    devToolsPortFile({
      env: { ANTIGRAVITY_CDP_PORT_FILE: '/env/a', AGY_BROWSER_ACTIVE_PORT_FILE: '/env/b' },
    }),
    '/env/a'
  );
  assert.equal(
    devToolsPortFile({
      env: { AGY_BROWSER_ACTIVE_PORT_FILE: '/env/b' },
    }),
    '/env/b'
  );
  assert.equal(
    devToolsPortFile({ platform: 'darwin', env: {}, home: '/Users/demo' }),
    '/Users/demo/Library/Application Support/Antigravity/DevToolsActivePort'
  );
});

test('isLoopbackHttpsPage and isHubTarget enforce loopback HTTPS main-frame allowlist', () => {
  assert.equal(
    isLoopbackHttpsPage({ type: 'page', url: 'https://127.0.0.1:44321/c/abc_123', title: 'Antigravity' }),
    true
  );
  assert.equal(
    isLoopbackHttpsPage({ type: 'page', url: 'https://localhost:8443/', title: 'Antigravity' }),
    true
  );
  assert.equal(
    isLoopbackHttpsPage({ type: 'page', url: 'https://[::1]:8443/powertools', title: 'Hub' }),
    true
  );
  assert.equal(
    isLoopbackHttpsPage({ type: 'iframe', url: 'https://127.0.0.1:44321/c/abc', title: 'Antigravity' }),
    false
  );
  assert.equal(
    isLoopbackHttpsPage({ type: 'background_page', url: 'https://127.0.0.1:44321/', title: 'Antigravity' }),
    false
  );
  assert.equal(
    isLoopbackHttpsPage({ type: 'page', url: 'http://127.0.0.1:44321/c/abc', title: 'Antigravity' }),
    false
  );
  assert.equal(
    isLoopbackHttpsPage({ type: 'page', url: 'https://example.com/c/abc', title: 'Antigravity' }),
    false
  );
  assert.equal(
    isLoopbackHttpsPage({ type: 'page', url: 'https://127.0.0.1:44321/devtools', title: 'DevTools - Antigravity' }),
    false
  );

  assert.equal(isHubTarget({ type: 'page', url: 'https://127.0.0.1:44321/c/conv_123', title: 'Chat' }), true);
  assert.equal(isHubTarget({ type: 'page', url: 'https://127.0.0.1:44321/customizations', title: 'Settings' }), true);
  assert.equal(isHubTarget({ type: 'page', url: 'https://127.0.0.1:44321/automations', title: 'Auto' }), true);
  assert.equal(isHubTarget({ type: 'page', url: 'https://127.0.0.1:44321/powertools', title: 'Tools' }), true);
  assert.equal(isHubTarget({ type: 'page', url: 'https://127.0.0.1:44321/other', title: 'My Antigravity Window' }), true);
  assert.equal(isHubTarget({ type: 'page', url: 'https://127.0.0.1:44321/other', title: 'Other App' }), false);
});

test('startCdpHost stays idle without DevToolsActivePort and exposes unavailable state cleanly', async () => {
  const dir = makeTempDir();
  const missingPortFile = join(dir, 'DevToolsActivePort');
  const host = startCdpHost({
    version: '0.13.0',
    portFile: missingPortFile,
    pollIntervalMs: 0,
  });

  try {
    const h = await host.health();
    assert.equal(h.connected, false);
    assert.equal(h.healthy, false);
    assert.equal(h.debugPortFound, false);
    assert.equal(h.windowCount, 0);

    const jumpRes = await host.jumpToSnippet({ sessionId: 'conv-1', fingerprint: 'hello' });
    assert.equal(jumpRes.ok, false);
    assert.equal(jumpRes.unavailable, true);

    const quoteRes = await host.insertQuote('quote');
    assert.equal(quoteRes.ok, false);
    assert.equal(quoteRes.unavailable, true);
  } finally {
    await host.stop();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('startCdpHost attaches, enforces binding context & 256 KiB cap, dispatches jump/quote, reinjects, and cleans up on stop', async () => {
  const dir = makeTempDir();
  const portFile = join(dir, 'DevToolsActivePort');
  const injectScriptPath = join(dir, 'inject-client.js');
  writeFileSync(portFile, '9222\n/devtools/browser/test\n', 'utf8');
  writeFileSync(injectScriptPath, 'globalThis.__codingRewindFixtureLoaded = true;', 'utf8');

  const origin = 'https://127.0.0.1:44444';
  const mockClient = createMockCdpClient({ origin, version: '0.13.0' });
  const targets = [
    {
      id: 'target-1',
      type: 'page',
      title: 'Antigravity',
      url: `${origin}/c/conv-42`,
      webSocketDebuggerUrl: 'ws://127.0.0.1:9222/devtools/page/target-1',
    },
    {
      id: 'devtools-1',
      type: 'page',
      title: 'DevTools',
      url: 'devtools://devtools/bundled/inspector.html',
      webSocketDebuggerUrl: 'ws://127.0.0.1:9222/devtools/page/devtools-1',
    },
  ];

  const host = startCdpHost({
    version: '0.13.0',
    portFile,
    injectScriptPath,
    pollIntervalMs: 0,
    connect: async () => mockClient,
    fetchImpl: async () => ({ ok: true, json: async () => targets }),
  });

  try {
    await host.ready;

    const methods = mockClient.sent.map((c) => c.method);
    assert.deepEqual(methods.slice(0, 6), [
      'Page.enable',
      'Page.getFrameTree',
      'Runtime.enable',
      'Runtime.addBinding',
      'Page.addScriptToEvaluateOnNewDocument',
      'Runtime.evaluate',
    ]);
    assert.equal(mockClient.sent[3].params.name, '__codingRewindHost');
    const injectedSource = mockClient.sent[4].params.source;
    assert.match(injectedSource, /location\.origin!==/);
    assert.match(injectedSource, /window!==window\.top/);
    assert.match(injectedSource, /__CODING_REWIND_BOOTSTRAP__/);
    assert.match(injectedSource, /__codingRewindFixtureLoaded/);

    mockClient.emit({
      method: 'Runtime.executionContextCreated',
      params: { context: { id: 202, origin, auxData: { isDefault: true, frameId: 'frame-iframe' } } },
    });
    mockClient.emit({
      method: 'Runtime.executionContextCreated',
      params: { context: { id: 203, origin: 'https://127.0.0.1:9999', auxData: { isDefault: true, frameId: 'frame-main' } } },
    });
    mockClient.emit({
      method: 'Runtime.executionContextCreated',
      params: { context: { id: 204, origin, auxData: { isDefault: false, frameId: 'frame-main' } } },
    });

    for (const badCtx of [999, 202, 203, 204]) {
      mockClient.emit({
        method: 'Runtime.bindingCalled',
        params: {
          name: '__codingRewindHost',
          executionContextId: badCtx,
          payload: JSON.stringify({ id: 1, method: 'ping' }),
        },
      });
    }
    await flushMicrotasks();
    assert.equal(mockClient.replies.length, 0);

    mockClient.emit({
      method: 'Runtime.bindingCalled',
      params: {
        name: '__codingRewindHost',
        executionContextId: 101,
        payload: JSON.stringify({ id: 2, method: 'ping', pad: 'a'.repeat(270000) }),
      },
    });
    await flushMicrotasks();
    assert.equal(mockClient.replies.length, 0);

    const sendRpc = async (id, method, params) => {
      const before = mockClient.replies.length;
      mockClient.emit({
        method: 'Runtime.bindingCalled',
        params: {
          name: '__codingRewindHost',
          executionContextId: 101,
          payload: JSON.stringify({ id, method, params }),
        },
      });
      await flushMicrotasks();
      assert.equal(mockClient.replies.length, before + 1);
      const reply = mockClient.replies[mockClient.replies.length - 1];
      assert.equal(reply.contextId, 101);
      return reply;
    };

    const pingReply = await sendRpc(10, 'ping');
    assert.equal(pingReply.ok, true);
    assert.deepEqual(pingReply.payload, { ok: true, version: '0.13.0' });

    const unknownReply = await sendRpc(11, 'unknown.rpc');
    assert.equal(unknownReply.ok, false);
    assert.match(unknownReply.payload.message, /Unknown RPC method/);

    mockClient.emit({
      method: 'Runtime.executionContextDestroyed',
      params: { executionContextId: 101 },
    });
    const beforeDestroyed = mockClient.replies.length;
    mockClient.emit({
      method: 'Runtime.bindingCalled',
      params: {
        name: '__codingRewindHost',
        executionContextId: 101,
        payload: JSON.stringify({ id: 12, method: 'ping' }),
      },
    });
    await flushMicrotasks();
    assert.equal(mockClient.replies.length, beforeDestroyed);

    const jumpRes = await host.jumpToSnippet({ sessionId: 'conv-42', stepIndex: 5 });
    assert.deepEqual(jumpRes, { ok: true, jumped: true, strategy: 'stepIndex' });

    const quoteRes = await host.insertQuote('> quoted text');
    assert.deepEqual(quoteRes, { ok: true, inserted: true, method: 'paste', strategy: 'paste' });

    const activeConv = await host.getActiveConversation();
    assert.deepEqual(activeConv, { conversationId: 'conv-42', conversationTitle: 'Test Session' });

    const health = await host.health();
    assert.equal(health.connected, true);
    assert.equal(health.healthy, true);
    assert.equal(health.windowCount, 1);
    assert.equal(health.activeConversationId, 'conv-42');
    assert.equal(health.debugPortFound, true);

    mockClient.setNeedsReinject(true);
    const evalsBefore = mockClient.sent.filter(
      (c) => c.method === 'Runtime.evaluate' && String(c.params.expression).includes('__codingRewindFixtureLoaded')
    ).length;
    await host.check();
    const evalsAfter = mockClient.sent.filter(
      (c) => c.method === 'Runtime.evaluate' && String(c.params.expression).includes('__codingRewindFixtureLoaded')
    ).length;
    assert.equal(evalsAfter, evalsBefore + 1);

    await host.stop();
    assert.equal(mockClient.disposed, true);
    assert.equal(mockClient.closed, true);
    assert.ok(
      mockClient.sent.some(
        (c) =>
          c.method === 'Page.removeScriptToEvaluateOnNewDocument' &&
          c.params.identifier === 'script-id-1'
      )
    );

    const afterStop = await host.jumpToSnippet({ sessionId: 'conv-42' });
    assert.equal(afterStop.ok, false);
    assert.equal(afterStop.unavailable, true);
  } finally {
    await host.stop();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('multi-window routing prioritizes matching sessionId over focus, and focus for insertQuote', async () => {
  const dir = makeTempDir();
  const portFile = join(dir, 'DevToolsActivePort');
  const injectScriptPath = join(dir, 'inject-client.js');
  writeFileSync(portFile, '9222\n/devtools/browser/test\n', 'utf8');
  writeFileSync(injectScriptPath, 'globalThis.__codingRewindFixtureLoaded = true;', 'utf8');

  const origin = 'https://127.0.0.1:44444';
  const callOrder = [];

  const clientsByUrl = {
    'ws://127.0.0.1:9222/w1': createMockCdpClient({
      origin,
      conversationId: 'conv-1',
      hasFocus: false,
      jumpResult: { ok: true, win: 'w1' },
      insertResult: { ok: true, win: 'w1' },
      onJump: () => callOrder.push('jump:w1'),
      onInsert: () => callOrder.push('insert:w1'),
    }),
    'ws://127.0.0.1:9222/w2': createMockCdpClient({
      origin,
      conversationId: 'conv-2',
      hasFocus: true,
      jumpResult: { ok: true, win: 'w2' },
      insertResult: { ok: true, win: 'w2' },
      onJump: () => callOrder.push('jump:w2'),
      onInsert: () => callOrder.push('insert:w2'),
    }),
    'ws://127.0.0.1:9222/w3': createMockCdpClient({
      origin,
      conversationId: 'conv-3',
      hasFocus: false,
      jumpResult: { ok: true, win: 'w3' },
      insertResult: { ok: true, win: 'w3' },
      onJump: () => callOrder.push('jump:w3'),
      onInsert: () => callOrder.push('insert:w3'),
    }),
  };

  const targets = [
    { id: 'w1', type: 'page', title: 'Antigravity', url: `${origin}/c/conv-1`, webSocketDebuggerUrl: 'ws://127.0.0.1:9222/w1' },
    { id: 'w2', type: 'page', title: 'Antigravity', url: `${origin}/c/conv-2`, webSocketDebuggerUrl: 'ws://127.0.0.1:9222/w2' },
    { id: 'w3', type: 'page', title: 'Antigravity', url: `${origin}/c/conv-3`, webSocketDebuggerUrl: 'ws://127.0.0.1:9222/w3' },
  ];

  const host = startCdpHost({
    version: '0.13.0',
    portFile,
    injectScriptPath,
    pollIntervalMs: 0,
    connect: async (wsUrl) => clientsByUrl[wsUrl],
    fetchImpl: async () => ({ ok: true, json: async () => targets }),
  });

  try {
    await host.ready;

    const res1 = await host.jumpToSnippet({ sessionId: 'conv-3', fingerprint: 'hello' });
    assert.deepEqual(res1, { ok: true, win: 'w3' });
    assert.deepEqual(callOrder, ['jump:w3']);

    callOrder.length = 0;
    const res2 = await host.jumpToSnippet({ sessionId: 'conv-other', fingerprint: 'hello' });
    assert.deepEqual(res2, { ok: true, win: 'w2' });
    assert.deepEqual(callOrder, ['jump:w2']);

    callOrder.length = 0;
    const res3 = await host.insertQuote('quote text');
    assert.deepEqual(res3, { ok: true, win: 'w2' });
    assert.deepEqual(callOrder, ['insert:w2']);
  } finally {
    await host.stop();
    rmSync(dir, { recursive: true, force: true });
  }
});

test('startCdpHost with autoStart: false performs zero idle polling and probes lazily on jump, quote, check, or setPollingEnabled', async () => {
  const dir = makeTempDir();
  const portFile = join(dir, 'DevToolsActivePort');
  const injectScriptPath = join(dir, 'inject-client.js');
  writeFileSync(portFile, '9222\n/devtools/browser/lazy\n', 'utf8');
  writeFileSync(injectScriptPath, 'globalThis.__codingRewindFixtureLoaded = true;', 'utf8');

  const origin = 'https://127.0.0.1:44444';
  const mockClient = createMockCdpClient({ origin, version: '0.13.0' });
  let listFetchCount = 0;
  let connectCount = 0;

  const host = startCdpHost({
    version: '0.13.0',
    portFile,
    injectScriptPath,
    pollIntervalMs: 25,
    autoStart: false,
    connect: async () => {
      connectCount += 1;
      return mockClient;
    },
    fetchImpl: async () => {
      listFetchCount += 1;
      return {
        ok: true,
        json: async () => [
          {
            id: 'lazy-1',
            type: 'page',
            title: 'Antigravity',
            url: `${origin}/c/conv-42`,
            webSocketDebuggerUrl: 'ws://127.0.0.1:9222/devtools/page/lazy-1',
          },
        ],
      };
    },
  });

  try {
    await host.ready;
    await new Promise((r) => setTimeout(r, 90));
    assert.equal(listFetchCount, 0, 'idle autoStart:false host must do ZERO /json/list polling');
    assert.equal(connectCount, 0, 'idle autoStart:false host must not open CDP websockets');

    const idleHealth = await host.health();
    assert.equal(idleHealth.connected, false);
    assert.equal(listFetchCount, 0, 'passive health() must not trigger /json/list probe when idle');

    const idleConv = await host.getActiveConversation();
    assert.deepEqual(idleConv, { conversationId: '', conversationTitle: '' });
    assert.equal(listFetchCount, 0, 'getActiveConversation() must not trigger /json/list probe when idle');

    // Explicit jumpToSnippet lazily connects and dispatches without starting periodic polling
    const jumpRes = await host.jumpToSnippet({ sessionId: 'conv-42', stepIndex: 2 });
    assert.equal(jumpRes.ok, true);
    assert.equal(listFetchCount, 1);
    assert.equal(connectCount, 1);

    const evalsAfterJump = mockClient.sent.filter((c) => c.method === 'Runtime.evaluate').length;
    await new Promise((r) => setTimeout(r, 90));
    assert.equal(listFetchCount, 1, 'on-demand jump must not start periodic /json/list polling');
    assert.equal(
      mockClient.sent.filter((c) => c.method === 'Runtime.evaluate').length,
      evalsAfterJump,
      'on-demand jump must not start periodic Runtime.evaluate polling'
    );

    // Enabling polling starts periodic probes; disabling stops them again
    await host.setPollingEnabled(true);
    const fetchesAtEnable = listFetchCount;
    assert.ok(fetchesAtEnable >= 2);
    await new Promise((r) => setTimeout(r, 85));
    assert.ok(listFetchCount > fetchesAtEnable, 'setPollingEnabled(true) must run periodic polling');

    await host.setPollingEnabled(false);
    const fetchesAfterDisable = listFetchCount;
    await new Promise((r) => setTimeout(r, 90));
    assert.equal(listFetchCount, fetchesAfterDisable, 'setPollingEnabled(false) must stop periodic polling');
  } finally {
    await host.stop();
    rmSync(dir, { recursive: true, force: true });
  }
});
