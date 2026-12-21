// SPDX-License-Identifier: MIT

import assert from 'node:assert/strict';
import fs from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import * as privateFs from '../lib/private-fs.mjs';
import {
  MAX_ACTION_FILE_BYTES,
  buildTargetFromRequest,
  startActionQueue,
  validateAntigravityActionRequest,
  writePrivateJsonAtomic,
} from '../lib/action-queue.mjs';

function makeTempDir() {
  return fs.mkdtempSync(join(tmpdir(), 'coding-rewind-aq-test-'));
}

function writeRequest(requestsDir, payload, mode = 0o600) {
  const filePath = join(requestsDir, `${payload.requestId}.json`);
  writePrivateJsonAtomic(filePath, payload);
  if (mode !== 0o600) {
    fs.chmodSync(filePath, mode);
  }
  return filePath;
}

test('private JSON reads enforce byte caps and neither read nor removal follows symlinks', (t) => {
  const dir = makeTempDir();
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = join(dir, 'data.json');
  const link = join(dir, 'link.json');
  fs.writeFileSync(file, '"好"', { mode: 0o600 });
  fs.symlinkSync(file, link);
  assert.equal(privateFs.readPrivateJsonFile(link).status, 'unsafe');
  assert.equal(privateFs.removePrivateFile(link), false);
  assert.ok(fs.lstatSync(link).isSymbolicLink());
  assert.equal(privateFs.readPrivateJsonFile(file, { maxBytes: 4 }).status, 'oversize');
  assert.equal(privateFs.readPrivateJsonFile(file, { maxBytes: 5 }).value, '好');
  assert.equal(privateFs.removePrivateFile(file), true);
  assert.equal(privateFs.readPrivateJsonFile(file).status, 'missing');
  assert.equal(privateFs.removePrivateFile(file), false);
});

test('actionQueue processes jumpToSnippet and insertQuote, writes atomic 0600 receipts, and removes processed requests', async () => {
  const dataDir = makeTempDir();
  let currentNow = 1_700_000_000_000;
  const jumpCalls = [];
  const quoteCalls = [];

  const cdpHost = {
    async jumpToSnippet(target) {
      jumpCalls.push(target);
      return { ok: true, jumped: true, strategy: 'fingerprint' };
    },
    async insertQuote(text) {
      quoteCalls.push(text);
      return { ok: true, inserted: true, method: 'paste', strategy: 'paste' };
    },
  };

  const queue = startActionQueue({
    dataDir,
    cdpHost,
    pollIntervalMs: 0,
    watch: false,
    now: () => currentNow,
  });

  try {
    assert.equal(fs.statSync(queue.directory).mode & 0o777, 0o700);
    assert.equal(fs.statSync(queue.requestsDir).mode & 0o777, 0o700);
    assert.equal(fs.statSync(queue.receiptsDir).mode & 0o777, 0o700);

    const req1 = {
      version: 1,
      requestId: 'req-jump-1',
      action: 'jumpToSnippet',
      sessionId: 'conv-100',
      fingerprint: 'exact match prefix',
      stepIndex: 12,
      turnIndex: 3,
      createdAtMs: currentNow - 100,
      expiresAtMs: currentNow + 5000,
    };
    const req1Path = writeRequest(queue.requestsDir, req1);

    const req2 = {
      version: 1,
      requestId: 'req-quote-1',
      action: 'insertQuote',
      text: '> Quoted snippet body',
      createdAtMs: currentNow,
      expiresAtMs: currentNow + 5000,
    };
    const req2Path = writeRequest(queue.requestsDir, req2);

    const results = await queue.processOnce();
    assert.equal(results.length, 2);
    assert.equal(fs.existsSync(req1Path), false);
    assert.equal(fs.existsSync(req2Path), false);

    assert.equal(jumpCalls.length, 1);
    assert.deepEqual(jumpCalls[0], {
      sessionId: 'conv-100',
      fingerprint: 'exact match prefix',
      stepIndex: 12,
      turnIndex: 3,
    });
    assert.deepEqual(quoteCalls, ['> Quoted snippet body']);

    const r1Path = join(queue.receiptsDir, 'req-jump-1.json');
    const r2Path = join(queue.receiptsDir, 'req-quote-1.json');
    assert.equal(fs.statSync(r1Path).mode & 0o777, 0o600);
    assert.equal(fs.statSync(r2Path).mode & 0o777, 0o600);

    const r1 = JSON.parse(fs.readFileSync(r1Path, 'utf8'));
    assert.deepEqual(r1, {
      requestId: 'req-jump-1',
      state: 'succeeded',
      strategy: 'fingerprint',
      updatedAtMs: currentNow,
    });

    const r2 = JSON.parse(fs.readFileSync(r2Path, 'utf8'));
    assert.deepEqual(r2, {
      requestId: 'req-quote-1',
      state: 'succeeded',
      strategy: 'paste',
      updatedAtMs: currentNow,
    });
  } finally {
    await queue.stop();
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test('actionQueue returns unavailable when cdpHost is disconnected and expires stale requests', async () => {
  const dataDir = makeTempDir();
  const currentNow = 1_700_000_000_000;
  let dispatchedWhenExpired = false;

  const disconnectedCdpHost = {
    async jumpToSnippet() {
      dispatchedWhenExpired = true;
      return { ok: false, unavailable: true, error: 'No connected Antigravity window' };
    },
    async insertQuote() {
      return { ok: false, unavailable: true, error: 'No connected Antigravity window' };
    },
  };

  const queue = startActionQueue({
    dataDir,
    cdpHost: disconnectedCdpHost,
    pollIntervalMs: 0,
    watch: false,
    now: () => currentNow,
  });

  try {
    writeRequest(queue.requestsDir, {
      version: 1,
      requestId: 'req-expired',
      action: 'jumpToSnippet',
      sessionId: 'conv-1',
      createdAtMs: currentNow - 10_000,
      expiresAtMs: currentNow - 1,
    });
    const expiredRes = await queue.processOnce();
    assert.equal(expiredRes.length, 1);
    assert.equal(expiredRes[0].state, 'expired');
    assert.equal(dispatchedWhenExpired, false);

    writeRequest(queue.requestsDir, {
      version: 1,
      requestId: 'req-unavail',
      action: 'insertQuote',
      text: '> offline quote',
      createdAtMs: currentNow,
      expiresAtMs: currentNow + 5000,
    });
    const unavailRes = await queue.processOnce();
    assert.equal(unavailRes.length, 1);
    assert.equal(unavailRes[0].state, 'unavailable');
  } finally {
    await queue.stop();
    fs.rmSync(dataDir, { recursive: true, force: true });
  }

  const noCdpDataDir = makeTempDir();
  const queueNoCdp = startActionQueue({
    dataDir: noCdpDataDir,
    cdpHost: null,
    pollIntervalMs: 0,
    watch: false,
    now: () => currentNow,
  });
  try {
    writeRequest(queueNoCdp.requestsDir, {
      version: 1,
      requestId: 'req-null-cdp',
      action: 'jumpToSnippet',
      sessionId: 'conv-2',
      createdAtMs: currentNow,
      expiresAtMs: currentNow + 5000,
    });
    const res = await queueNoCdp.processOnce();
    assert.equal(res[0].state, 'unavailable');
  } finally {
    await queueNoCdp.stop();
    fs.rmSync(noCdpDataDir, { recursive: true, force: true });
  }
});

test('actionQueue enforces <= 256 KiB cap, validates schema, and skips symlinks / open-mode files', async () => {
  const dataDir = makeTempDir();
  const currentNow = 1_700_000_000_000;
  let cdpCalls = 0;

  const queue = startActionQueue({
    dataDir,
    cdpHost: {
      async jumpToSnippet() {
        cdpCalls += 1;
        return { ok: true, jumped: true };
      },
      async insertQuote() {
        cdpCalls += 1;
        return { ok: true, inserted: true };
      },
    },
    pollIntervalMs: 0,
    watch: false,
    now: () => currentNow,
  });

  try {
    const oversizePath = join(queue.requestsDir, 'req-oversize.json');
    fs.writeFileSync(oversizePath, 'x'.repeat(MAX_ACTION_FILE_BYTES + 1), { mode: 0o600 });

    const malformedPath = join(queue.requestsDir, 'req-malformed.json');
    fs.writeFileSync(malformedPath, '{not valid json', { mode: 0o600 });

    const invalidSchemaPath = join(queue.requestsDir, 'req-bad-schema.json');
    fs.writeFileSync(
      invalidSchemaPath,
      JSON.stringify({
        version: 1,
        requestId: 'different-id',
        action: 'jumpToSnippet',
        sessionId: 'conv-1',
        createdAtMs: currentNow,
        expiresAtMs: currentNow + 5000,
      }),
      { mode: 0o600 }
    );

    const openModePath = join(queue.requestsDir, 'req-open-mode.json');
    fs.writeFileSync(
      openModePath,
      JSON.stringify({
        version: 1,
        requestId: 'req-open-mode',
        action: 'jumpToSnippet',
        sessionId: 'conv-1',
        createdAtMs: currentNow,
        expiresAtMs: currentNow + 5000,
      }),
      { mode: 0o644 }
    );
    fs.chmodSync(openModePath, 0o644);

    const victimPath = join(dataDir, 'victim.json');
    fs.writeFileSync(victimPath, JSON.stringify({ secret: true }), { mode: 0o600 });
    fs.symlinkSync(victimPath, join(queue.requestsDir, 'req-symlink.json'));

    const results = await queue.processOnce();
    assert.equal(cdpCalls, 0);
    assert.equal(results.length, 3);
    assert.equal(results.every((r) => r.state === 'failed'), true);
    assert.equal(fs.existsSync(oversizePath), false);
    assert.equal(fs.existsSync(malformedPath), false);
    assert.equal(fs.existsSync(invalidSchemaPath), false);
    assert.equal(fs.existsSync(openModePath), true);
    assert.equal(fs.existsSync(join(queue.receiptsDir, 'req-open-mode.json')), false);
    assert.equal(fs.existsSync(join(queue.receiptsDir, 'req-symlink.json')), false);
    assert.equal(JSON.parse(fs.readFileSync(victimPath, 'utf8')).secret, true);
  } finally {
    await queue.stop();
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test('actionQueue serializes concurrent watch/processOnce triggers without duplicate execution', async () => {
  const dataDir = makeTempDir();
  const currentNow = 1_700_000_000_000;
  let dispatchCount = 0;

  const queue = startActionQueue({
    dataDir,
    cdpHost: {
      async jumpToSnippet() {
        dispatchCount += 1;
        await new Promise((r) => setTimeout(r, 40));
        return { ok: true, jumped: true, strategy: 'stepIndex' };
      },
      async insertQuote() {
        return { ok: true };
      },
    },
    pollIntervalMs: 0,
    watch: true,
    now: () => currentNow,
  });

  try {
    writeRequest(queue.requestsDir, {
      version: 1,
      requestId: 'req-serial-1',
      action: 'jumpToSnippet',
      sessionId: 'conv-serial',
      stepIndex: 4,
      createdAtMs: currentNow,
      expiresAtMs: currentNow + 5000,
    });

    await Promise.all([queue.processOnce(), queue.processOnce(), queue.processOnce()]);
    assert.equal(dispatchCount, 1);
    const receipt = JSON.parse(fs.readFileSync(join(queue.receiptsDir, 'req-serial-1.json'), 'utf8'));
    assert.equal(receipt.state, 'succeeded');
  } finally {
    await queue.stop();
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});

test('buildTargetFromRequest and actionQueue forward stepIndex, turnIndex, and role while rejecting invalid roles', async () => {
  assert.deepEqual(
    buildTargetFromRequest({
      sessionId: ' conv-role ',
      fingerprint: ' anchor text ',
      stepIndex: 0,
      turnIndex: 0,
      role: 'Assistant',
      text: 'full text',
    }),
    {
      sessionId: 'conv-role',
      fingerprint: 'anchor text',
      stepIndex: 0,
      turnIndex: 0,
      role: 'assistant',
      text: 'full text',
    }
  );
  assert.deepEqual(
    buildTargetFromRequest({
      sessionId: 'conv-min',
      stepIndex: -1,
      turnIndex: 2.5,
      role: 'system',
    }),
    {
      sessionId: 'conv-min',
    }
  );

  const badValidation = validateAntigravityActionRequest(
    {
      version: 1,
      requestId: 'req-bad-role',
      action: 'jumpToSnippet',
      sessionId: 'conv-1',
      role: 'system',
      createdAtMs: 1000,
      expiresAtMs: 2000,
    },
    'req-bad-role'
  );
  assert.equal(badValidation.valid, false);

  const dataDir = makeTempDir();
  const currentNow = 1_700_000_000_000;
  const jumpCalls = [];

  const queue = startActionQueue({
    dataDir,
    cdpHost: {
      async jumpToSnippet(target) {
        jumpCalls.push(target);
        return { ok: true, jumped: true, strategy: 'stepIndex' };
      },
      async insertQuote() {
        return { ok: true };
      },
    },
    pollIntervalMs: 0,
    watch: false,
    now: () => currentNow,
  });

  try {
    writeRequest(queue.requestsDir, {
      version: 1,
      requestId: 'req-role-ok',
      action: 'jumpToSnippet',
      sessionId: 'conv-role-1',
      fingerprint: 'Role jump text',
      stepIndex: 7,
      turnIndex: 2,
      role: 'user',
      createdAtMs: currentNow,
      expiresAtMs: currentNow + 5000,
    });
    writeRequest(queue.requestsDir, {
      version: 1,
      requestId: 'req-role-bad',
      action: 'jumpToSnippet',
      sessionId: 'conv-role-1',
      stepIndex: 7,
      role: 'tool',
      createdAtMs: currentNow + 1,
      expiresAtMs: currentNow + 5000,
    });

    const results = await queue.processOnce();
    assert.equal(results.length, 2);
    assert.equal(jumpCalls.length, 1);
    assert.deepEqual(jumpCalls[0], {
      sessionId: 'conv-role-1',
      fingerprint: 'Role jump text',
      stepIndex: 7,
      turnIndex: 2,
      role: 'user',
    });

    const okReceipt = JSON.parse(fs.readFileSync(join(queue.receiptsDir, 'req-role-ok.json'), 'utf8'));
    assert.equal(okReceipt.state, 'succeeded');

    const badReceipt = JSON.parse(fs.readFileSync(join(queue.receiptsDir, 'req-role-bad.json'), 'utf8'));
    assert.equal(badReceipt.state, 'failed');
    assert.match(badReceipt.error, /Invalid role/);
  } finally {
    await queue.stop();
    fs.rmSync(dataDir, { recursive: true, force: true });
  }
});
