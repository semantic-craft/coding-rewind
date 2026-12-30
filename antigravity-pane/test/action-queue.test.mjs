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

const rollbackKey = 'CODING_REWIND_NO_ACTION_QUEUE_EVENT_DRIVE';

function startEventQueue(t, options) {
  const dataDir = makeTempDir();
  const previous = process.env[rollbackKey];
  delete process.env[rollbackKey];
  const queue = startActionQueue({ dataDir, ...options });
  t.after(async () => {
    if (previous === undefined) delete process.env[rollbackKey];
    else process.env[rollbackKey] = previous;
    await queue.stop();
    fs.rmSync(dataDir, { recursive: true, force: true });
  });
  return queue;
}

test('idle passes reuse the request listing and throttle cleanup until the next minute', async (t) => {
  let time = 0;
  const reads = t.mock.method(fs, 'readdirSync').mock;
  const queue = startEventQueue(t, { watch: false, pollIntervalMs: 0, now: () => time });
  const mkdir = t.mock.method(fs, 'mkdirSync').mock;
  const listings = () => reads.calls.map(({ arguments: [dir] }) => dir);
  assert.deepEqual(listings(), [queue.requestsDir, queue.receiptsDir]);
  reads.resetCalls();
  await queue.processOnce();
  time = 59_999;
  await queue.processOnce();
  assert.deepEqual(listings(), [queue.requestsDir, queue.requestsDir]);
  reads.resetCalls();
  time++;
  await queue.processOnce();
  assert.deepEqual(listings(), [queue.requestsDir, queue.receiptsDir]);
  assert.equal(mkdir.callCount(), 0);

  fs.rmdirSync(queue.requestsDir);
  await queue.processOnce();
  assert.equal(fs.statSync(queue.requestsDir).mode & 0o777, 0o700);
  fs.rmdirSync(queue.requestsDir);
  fs.symlinkSync(queue.receiptsDir, queue.requestsDir);
  await assert.rejects(queue.processOnce(), /Expected private directory/);
});

test('fs.watch dispatches an atomic request in under 100 ms with polling disabled', { timeout: 2000 }, async (t) => {
  const watch = t.mock.method(fs, 'watch').mock;
  const dispatched = Promise.withResolvers();
  const insertQuote = t.mock.fn(() => {
    dispatched.resolve(performance.now());
    return { ok: true };
  });
  const queue = startEventQueue(t, { pollIntervalMs: 0, cdpHost: { insertQuote } });
  watch.calls[0].result.once('error', dispatched.reject);
  const start = performance.now();
  writeQuote(queue.requestsDir, 'watched');
  const elapsed = (await dispatched.promise) - start;
  await queue.stop();
  assert.ok(elapsed < 100, `Dispatch took ${elapsed} ms`);
  assert.deepEqual(insertQuote.mock.calls.map((call) => call.arguments), [['watched']]);
  assert.equal(privateFs.readPrivateJsonFile(join(queue.receiptsDir, 'watched.json')).value.state, 'succeeded');
});

function writeQuote(dir, requestId) {
  return writeRequest(dir, {
    version: 1, requestId, action: 'insertQuote', text: requestId,
    createdAtMs: Date.now(), expiresAtMs: Date.now() + 2500,
  });
}

function watchedQueue(t, backlog = true, dispatch) {
  t.mock.timers.enable({ apis: ['Date', 'setInterval'] });
  let notify;
  t.mock.method(fs, 'watch', (dir, callback) => {
    notify = callback;
    if (backlog) writeQuote(dir, 'first');
    return { on() {}, close() {} };
  });
  const calls = [];
  const queue = startEventQueue(t, {
    fallbackDispatcher({ requestId }) {
      calls.push(requestId);
      return dispatch?.(requestId) ?? { ok: true, strategy: 'paste' };
    },
  });
  const receipt = (id) => privateFs.readPrivateJsonFile(join(queue.receiptsDir, `${id}.json`)).value;
  return { queue, calls, receipt, notify };
}

function failIO() {
  throw Object.assign(new Error('I/O failed'), { code: 'EIO' });
}

for (const failStartup of [false, true]) {
  test(`startup backlog gets a fast poll after ${failStartup ? 'a failed' : 'a successful'} scan`, async (t) => {
    if (failStartup) t.mock.method(fs, 'readdirSync', failIO, { times: 1 });
    const { queue, calls, receipt } = watchedQueue(t);
    t.mock.timers.tick(200);
    await queue.stop();
    assert.deepEqual(calls, ['first']);
    assert.equal(receipt('first').updatedAtMs, 200);
    assert.equal(receipt('first').state, 'succeeded');
  });
}

async function advance(t, ms) {
  t.mock.timers.tick(ms);
  await new Promise(setImmediate);
}

for (const method of ['readdirSync', 'openSync', 'renameSync']) {
  test(`one notification recovers from 500 ms of ${method} EIO and resumes the 10 s poll`, async (t) => {
    const { queue, calls, receipt, notify } = watchedQueue(t, false);
    writeQuote(queue.requestsDir, 'first');
    const fault = t.mock.method(fs, method, failIO).mock;
    notify();
    await new Promise(setImmediate);
    await advance(t, 200);
    await advance(t, 200);
    await advance(t, 100);
    fault.restore();
    assert.equal(receipt('first'), undefined);
    await advance(t, 100);
    assert.deepEqual(calls, ['first']);
    assert.equal(receipt('first').state, 'succeeded');
    assert.equal(receipt('first').updatedAtMs, method === 'renameSync' ? 0 : 600);
    const reads = t.mock.method(fs, 'readdirSync').mock;
    await advance(t, 9999);
    assert.equal(reads.callCount(), 0);
    await advance(t, 1);
    assert.equal(reads.callCount(), 1);
  });
}

test('one unlink EIO leaves both actions receipted in the same pass and retries only cleanup', async (t) => {
  const { queue, calls, receipt, notify } = watchedQueue(t, false);
  writeQuote(queue.requestsDir, 'first');
  writeQuote(queue.requestsDir, 'second');
  t.mock.method(fs, 'unlinkSync', failIO, { times: 1 });
  notify();
  await new Promise(setImmediate);
  assert.equal(receipt('first').state, 'succeeded');
  assert.equal(receipt('second').state, 'succeeded');
  assert.deepEqual(fs.readdirSync(queue.requestsDir), ['first.json']);
  await advance(t, 200);
  assert.deepEqual(fs.readdirSync(queue.requestsDir), []);
  assert.deepEqual(calls, ['first', 'second']);
});

test('concurrent wake retries both failed receipts without repeating either action', async (t) => {
  const { queue, calls, receipt, notify } = watchedQueue(t);
  notify();
  writeQuote(queue.requestsDir, 'second');
  t.mock.method(fs, 'renameSync', failIO, { times: 2 });
  notify();
  await new Promise(setImmediate);
  await advance(t, 200);
  assert.deepEqual(calls, ['first', 'second']);
  assert.equal(receipt('first').strategy, 'paste');
  assert.equal(receipt('second').state, 'succeeded');
  assert.deepEqual(fs.readdirSync(queue.requestsDir), []);
});

test('persistent receipt EIO stops fast retries after the client wait without redispatch', async (t) => {
  const { calls, notify } = watchedQueue(t);
  const writes = t.mock.method(fs, 'renameSync', failIO).mock;
  notify();
  await new Promise(setImmediate);
  for (let i = 0; i < 13; i++) await advance(t, 200);
  assert.equal(writes.callCount(), 14);
  await advance(t, 1000);
  assert.equal(writes.callCount(), 14);
  assert.deepEqual(calls, ['first']);
});

test('valid receipt fields round-trip intact with rollback enabled', async (t) => {
  const field = 'x'.repeat(4097);
  const { queue, receipt } = watchedQueue(t, true, (id) =>
    id === 'first' ? { error: field } : { ok: true, strategy: field });
  process.env[rollbackKey] = '1';
  writeQuote(queue.requestsDir, 'second');
  await queue.processOnce();
  assert.equal(receipt('first').error, field);
  assert.equal(receipt('second').strategy, field);
});

test('rollback ignores request listing errors but rejects unsafe directories', async (t) => {
  const queue = startEventQueue(t, { watch: false, pollIntervalMs: 0 });
  process.env[rollbackKey] = '1';
  t.mock.method(fs, 'readdirSync', failIO);
  assert.deepEqual(await queue.processOnce(), []);
  fs.chmodSync(queue.requestsDir, 0o755);
  await assert.rejects(queue.processOnce(), /Directory permissions too open/);
});

test('watch uses a 10 s safety poll, live rollback restores 200 ms full passes and close falls back', async (t) => {
  t.mock.timers.enable({ apis: ['setInterval'] });
  const watch = t.mock.method(fs, 'watch').mock;
  const queue = startEventQueue(t);
  const mkdir = t.mock.method(fs, 'mkdirSync').mock;
  const reads = t.mock.method(fs, 'readdirSync').mock;
  t.mock.timers.tick(9999);
  assert.equal(reads.callCount(), 0);
  t.mock.timers.tick(1);
  assert.equal(reads.callCount(), 1);
  process.env[rollbackKey] = '1';
  await queue.processOnce();
  mkdir.resetCalls();
  reads.resetCalls();
  t.mock.timers.tick(199);
  assert.equal(reads.callCount(), 0);
  t.mock.timers.tick(1);
  assert.equal(mkdir.callCount(), 3);
  assert.deepEqual(reads.calls.map((call) => call.arguments[0]),
    [queue.requestsDir, queue.receiptsDir, queue.requestsDir]);
  delete process.env[rollbackKey];
  await queue.processOnce();
  reads.resetCalls();
  t.mock.timers.tick(200);
  assert.equal(reads.callCount(), 0);
  const watcher = watch.calls[0].result;
  await new Promise((resolve) => { watcher.once('close', resolve); watcher.close(); });
  t.mock.timers.tick(200);
  assert.equal(reads.callCount(), 1);
});

test('watch errors immediately restore the fast fallback without restoring mkdir', async (t) => {
  t.mock.timers.enable({ apis: ['setInterval'] });
  const watch = t.mock.method(fs, 'watch').mock;
  const queue = startEventQueue(t);
  await queue.processOnce();
  const reads = t.mock.method(fs, 'readdirSync').mock;
  const mkdir = t.mock.method(fs, 'mkdirSync').mock;
  watch.calls[0].result.emit('error', new Error('watch lost'));
  t.mock.timers.tick(200);
  assert.equal(reads.callCount(), 1);
  assert.equal(mkdir.callCount(), 0);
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
