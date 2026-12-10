// SPDX-License-Identifier: MIT

import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { startActionQueue, writePrivateJsonAtomic } from '../lib/action-queue.mjs';
import { startCdpHost } from '../lib/cdp-host.mjs';
import { startWebUi } from '../lib/web-ui.mjs';

const WS_MAGIC_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';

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

function extractCallArg(expr, prefix) {
  if (!expr.startsWith(prefix) || !expr.endsWith(')')) return null;
  const rawArg = expr.slice(prefix.length, -1);
  return JSON.parse(rawArg);
}

async function startMockCdpServer({
  origin = 'https://127.0.0.1:44444',
  conversationId = 'conv-e2e-42',
  conversationTitle = 'E2E Integration Chat',
  version = '0.10.0',
} = {}) {
  const sockets = new Set();
  const receivedJumps = [];
  const receivedQuotes = [];
  const receivedMethods = [];
  let injectedScriptSize = 0;
  let disposed = false;
  let actualPort = 0;

  const server = http.createServer((req, res) => {
    if (req.method === 'GET' && req.url === '/json/list') {
      const targets = [
        {
          id: 'e2e-target-1',
          type: 'page',
          title: `${conversationTitle} - Antigravity`,
          url: `${origin}/c/${conversationId}`,
          webSocketDebuggerUrl: `ws://127.0.0.1:${actualPort}/devtools/page/e2e-target-1`,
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

  const handleCdpCommand = (socket, msg) => {
    const { id, method, params = {} } = msg;
    receivedMethods.push(method);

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
      sendWsJson(socket, { id, result: { identifier: 'e2e-script-1' } });
      return;
    }
    if (method === 'Page.removeScriptToEvaluateOnNewDocument') {
      sendWsJson(socket, { id, result: {} });
      return;
    }
    if (method === 'Runtime.evaluate') {
      const expr = String(params.expression || '');
      if (expr.includes('__CODING_REWIND_BOOTSTRAP__')) {
        injectedScriptSize = expr.length;
        sendWsJson(socket, { id, result: { result: { value: undefined } } });
        return;
      }
      if (expr.includes('__codingRewind?.dispose?.()')) {
        disposed = true;
        sendWsJson(socket, { id, result: { result: { value: undefined } } });
        return;
      }
      const jumpArg = extractCallArg(expr, 'globalThis.__codingRewind?.jumpToSnippet?.(');
      if (jumpArg !== null) {
        receivedJumps.push(jumpArg);
        sendWsJson(socket, {
          id,
          result: { result: { value: { ok: true, jumped: true, strategy: 'stepIndex' } } },
        });
        return;
      }
      const quoteArg = extractCallArg(expr, 'globalThis.__codingRewind?.insertQuote?.(');
      if (quoteArg !== null) {
        receivedQuotes.push(quoteArg);
        sendWsJson(socket, {
          id,
          result: { result: { value: { ok: true, inserted: true, method: 'paste', strategy: 'paste' } } },
        });
        return;
      }
      if (expr.includes('__codingRewindBootPending') && params.returnByValue) {
        sendWsJson(socket, { id, result: { result: { value: false } } });
        return;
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
    if (typeof key !== 'string' || !key) {
      socket.destroy();
      return;
    }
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
    socket.on('close', () => sockets.delete(socket));
    socket.on('error', () => sockets.delete(socket));

    let buffer = Buffer.alloc(0);
    let fragments = [];

    const consumeBuffer = () => {
      while (buffer.length >= 2) {
        const firstByte = buffer[0];
        const secondByte = buffer[1];
        const fin = (firstByte & 0x80) !== 0;
        const opcode = firstByte & 0x0f;
        const masked = (secondByte & 0x80) !== 0;
        let payloadLen = secondByte & 0x7f;
        let offset = 2;

        if (payloadLen === 126) {
          if (buffer.length < offset + 2) return;
          payloadLen = buffer.readUInt16BE(offset);
          offset += 2;
        } else if (payloadLen === 127) {
          if (buffer.length < offset + 8) return;
          payloadLen = Number(buffer.readBigUInt64BE(offset));
          offset += 8;
        }

        let maskKey = null;
        if (masked) {
          if (buffer.length < offset + 4) return;
          maskKey = buffer.subarray(offset, offset + 4);
          offset += 4;
        }

        if (buffer.length < offset + payloadLen) return;
        const rawPayload = Buffer.from(buffer.subarray(offset, offset + payloadLen));
        buffer = buffer.subarray(offset + payloadLen);

        if (maskKey) {
          for (let i = 0; i < rawPayload.length; i += 1) {
            rawPayload[i] ^= maskKey[i & 3];
          }
        }

        if (opcode === 0x8) {
          if (!socket.destroyed && socket.writable) {
            socket.write(encodeWsFrame(0x8, Buffer.alloc(0)));
          }
          socket.end();
          return;
        }
        if (opcode === 0x9) {
          if (!socket.destroyed && socket.writable) {
            socket.write(encodeWsFrame(0xa, rawPayload));
          }
          continue;
        }
        if (opcode === 0x1 || opcode === 0x0) {
          fragments.push(rawPayload);
          if (fin) {
            const fullText = Buffer.concat(fragments).toString('utf8');
            fragments = [];
            try {
              const parsed = JSON.parse(fullText);
              handleCdpCommand(socket, parsed);
            } catch {
            }
          }
        }
      }
    };

    if (head && head.length > 0) {
      buffer = Buffer.concat([buffer, head]);
      consumeBuffer();
    }

    socket.on('data', (chunk) => {
      buffer = Buffer.concat([buffer, chunk]);
      consumeBuffer();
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

  return {
    port: actualPort,
    receivedJumps,
    receivedQuotes,
    receivedMethods,
    get injectedScriptSize() {
      return injectedScriptSize;
    },
    get disposed() {
      return disposed;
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

async function waitForFile(filePath, timeoutMs = 3000) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (fs.existsSync(filePath)) return true;
    await new Promise((r) => setTimeout(r, 25));
  }
  return fs.existsSync(filePath);
}

test('full-stack E2E wires real cdp-host, web-ui, and action-queue over RFC 6455 WebSocket and DevToolsActivePort', async () => {
  const dir = fs.mkdtempSync(join(tmpdir(), 'coding-rewind-e2e-'));
  const dataDir = join(dir, 'data');
  const portFile = join(dir, 'DevToolsActivePort');
  const token = 'e2e-sidecar-secret';

  const mockCdp = await startMockCdpServer({
    conversationId: 'conv-e2e-42',
    conversationTitle: 'E2E Integration Chat',
    version: '0.10.0',
  });
  fs.writeFileSync(portFile, `${mockCdp.port}\n/devtools/browser/e2e\n`, 'utf8');

  const cdpHost = startCdpHost({
    version: '0.10.0',
    portFile,
    pollIntervalMs: 0,
  });

  const actionQueue = startActionQueue({
    dataDir,
    cdpHost,
    pollIntervalMs: 50,
    watch: true,
  });

  const cliBridge = {
    isAvailable: () => true,
    async listSnippets() {
      return { snippets: [], resolution: { online: {} }, pendingOutboxCount: 0 };
    },
    async searchSnippets() {
      return { snippets: [], resolution: { online: {} }, pendingOutboxCount: 0 };
    },
    async getSnippet() {
      return null;
    },
  };

  const webUi = await startWebUi({
    port: 0,
    token,
    version: '0.10.0',
    cliBridge,
    host: cdpHost,
  });

  const headers = {
    'X-Sidecar-Token': token,
    'Content-Type': 'application/json',
  };

  try {
    await cdpHost.ready;
    assert.ok(mockCdp.injectedScriptSize > 10_000);

    const healthRes = await fetch(`${webUi.url}/api/health`, { headers });
    assert.equal(healthRes.status, 200);
    const healthJson = await healthRes.json();
    assert.equal(healthJson.ok, true);
    assert.equal(healthJson.cdp.connected, true);
    assert.equal(healthJson.cdp.healthy, true);
    assert.equal(healthJson.activeConversationId, 'conv-e2e-42');

    const jumpRes = await fetch(`${webUi.url}/api/jump`, {
      method: 'POST',
      headers,
      body: JSON.stringify({
        sessionId: 'conv-e2e-42',
        stepIndex: 14,
        turnIndex: 3,
        role: 'assistant',
        fingerprint: 'E2E jump target message',
      }),
    });
    assert.equal(jumpRes.status, 200);
    const jumpJson = await jumpRes.json();
    assert.equal(jumpJson.ok, true);
    assert.equal(jumpJson.jumped, true);
    assert.equal(jumpJson.state, 'succeeded');
    assert.equal(jumpJson.strategy, 'stepIndex');
    assert.deepEqual(mockCdp.receivedJumps[0], {
      sessionId: 'conv-e2e-42',
      fingerprint: 'E2E jump target message',
      stepIndex: 14,
      turnIndex: 3,
      role: 'assistant',
    });

    const quoteRes = await fetch(`${webUi.url}/api/quote`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ text: '> E2E full-stack quote' }),
    });
    assert.equal(quoteRes.status, 200);
    const quoteJson = await quoteRes.json();
    assert.equal(quoteJson.ok, true);
    assert.equal(quoteJson.inserted, true);
    assert.equal(quoteJson.state, 'succeeded');
    assert.deepEqual(mockCdp.receivedQuotes, ['> E2E full-stack quote']);

    const reqId = 'req-e2e-action';
    const nowMs = Date.now();
    const requestPath = join(actionQueue.requestsDir, `${reqId}.json`);
    const receiptPath = join(actionQueue.receiptsDir, `${reqId}.json`);
    writePrivateJsonAtomic(requestPath, {
      version: 1,
      requestId: reqId,
      action: 'jumpToSnippet',
      sessionId: 'conv-e2e-42',
      fingerprint: 'Queue full-stack jump',
      stepIndex: 28,
      turnIndex: 6,
      role: 'user',
      createdAtMs: nowMs,
      expiresAtMs: nowMs + 10_000,
    });

    const receiptReady = await waitForFile(receiptPath, 3000);
    assert.equal(receiptReady, true);
    assert.equal(fs.existsSync(requestPath), false);

    const receipt = JSON.parse(fs.readFileSync(receiptPath, 'utf8'));
    assert.equal(receipt.requestId, reqId);
    assert.equal(receipt.state, 'succeeded');
    assert.equal(receipt.strategy, 'stepIndex');
    assert.deepEqual(mockCdp.receivedJumps[1], {
      sessionId: 'conv-e2e-42',
      fingerprint: 'Queue full-stack jump',
      stepIndex: 28,
      turnIndex: 6,
      role: 'user',
    });
  } finally {
    await actionQueue.stop();
    await cdpHost.stop();
    await webUi.close();
    await mockCdp.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
