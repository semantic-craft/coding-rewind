// SPDX-License-Identifier: MIT

import fs from 'node:fs';
import path from 'node:path';
import { normalizeMessageRole } from './cli-bridge.mjs';
import {
  ensurePrivateDir, ensureRootDataDir, getCurrentUid, readPrivateJsonFile, removePrivateFile,
  validatePrivateDir, writePrivateJsonAtomic,
} from './private-fs.mjs';

export { writePrivateJsonAtomic };

export const MAX_ACTION_FILE_BYTES = 262144;
export const TEMP_FILE_CLEANUP_AGE_MS = 120_000;
export const RECEIPT_RETENTION_MS = 7 * 86_400_000;

const SAFE_ID_RE = /^[A-Za-z0-9._-]{1,128}$/;
const ALLOWED_ACTIONS = new Set(['jumpToSnippet', 'insertQuote']);

export function isSafeRequestId(value) {
  return typeof value === 'string' && SAFE_ID_RE.test(value) && value !== '.' && value !== '..';
}

export function readPrivateActionFile(filePath, { maxBytes = MAX_ACTION_FILE_BYTES } = {}) {
  return readPrivateJsonFile(filePath, { maxBytes });
}

function isOptionalNonNegInt(value) {
  return value === undefined || value === null || (Number.isInteger(value) && value >= 0);
}

function isOptionalRole(value) {
  if (value === undefined || value === null) return true;
  if (typeof value !== 'string') return false;
  if (!value.trim()) return true;
  return normalizeMessageRole(value) !== undefined;
}

export function buildTargetFromRequest(req) {
  if (!req || typeof req !== 'object') return {};
  const target = {};
  if (typeof req.sessionId === 'string' && req.sessionId.trim() && !req.sessionId.includes('\0')) {
    target.sessionId = req.sessionId.trim();
  }
  if (
    typeof req.fingerprint === 'string' &&
    req.fingerprint.trim() &&
    !req.fingerprint.includes('\0')
  ) {
    target.fingerprint = req.fingerprint.trim();
  }
  if (typeof req.stepIndex === 'number' && Number.isInteger(req.stepIndex) && req.stepIndex >= 0) {
    target.stepIndex = req.stepIndex;
  }
  if (typeof req.turnIndex === 'number' && Number.isInteger(req.turnIndex) && req.turnIndex >= 0) {
    target.turnIndex = req.turnIndex;
  }
  const role = normalizeMessageRole(req.role);
  if (role !== undefined) {
    target.role = role;
  }
  if (typeof req.text === 'string' && !req.text.includes('\0')) {
    target.text = req.text;
  }
  return target;
}

export function validateAntigravityActionRequest(raw, fileStem) {
  if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
    return { valid: false, error: 'Request must be a JSON object' };
  }
  if (raw.version !== 1) {
    return { valid: false, error: 'Unsupported action request version' };
  }
  if (
    typeof raw.requestId !== 'string' ||
    !isSafeRequestId(raw.requestId) ||
    raw.requestId !== fileStem
  ) {
    return { valid: false, error: 'Request ID mismatch' };
  }
  if (!ALLOWED_ACTIONS.has(raw.action)) {
    return { valid: false, error: `Unsupported action: ${String(raw.action)}` };
  }
  if (typeof raw.createdAtMs !== 'number' || !Number.isFinite(raw.createdAtMs)) {
    return { valid: false, error: 'Invalid createdAtMs' };
  }
  if (typeof raw.expiresAtMs !== 'number' || !Number.isFinite(raw.expiresAtMs)) {
    return { valid: false, error: 'Invalid expiresAtMs' };
  }
  if (raw.expiresAtMs < raw.createdAtMs) {
    return { valid: false, error: 'expiresAtMs must be >= createdAtMs' };
  }

  if (raw.action === 'jumpToSnippet') {
    const sessionId = typeof raw.sessionId === 'string' ? raw.sessionId.trim() : '';
    const fingerprint = typeof raw.fingerprint === 'string' ? raw.fingerprint.trim() : '';
    if (
      (typeof raw.sessionId === 'string' && raw.sessionId.includes('\0')) ||
      (typeof raw.fingerprint === 'string' && raw.fingerprint.includes('\0'))
    ) {
      return { valid: false, error: 'Invalid NUL byte in jump target' };
    }
    if (!isOptionalNonNegInt(raw.stepIndex) || !isOptionalNonNegInt(raw.turnIndex)) {
      return { valid: false, error: 'Invalid stepIndex or turnIndex' };
    }
    if (!isOptionalRole(raw.role)) {
      return { valid: false, error: 'Invalid role' };
    }
    const role = normalizeMessageRole(raw.role);
    if (!sessionId && !fingerprint && raw.stepIndex == null && raw.turnIndex == null) {
      return { valid: false, error: 'Missing jump target' };
    }
    return {
      valid: true,
      request: {
        version: 1,
        requestId: raw.requestId,
        action: 'jumpToSnippet',
        sessionId: sessionId || undefined,
        fingerprint: fingerprint || undefined,
        stepIndex: raw.stepIndex ?? undefined,
        turnIndex: raw.turnIndex ?? undefined,
        role,
        text: typeof raw.text === 'string' && !raw.text.includes('\0') ? raw.text : undefined,
        createdAtMs: raw.createdAtMs,
        expiresAtMs: raw.expiresAtMs,
      },
    };
  }

  const text = typeof raw.text === 'string' ? raw.text : '';
  if (!text.trim() || text.includes('\0') || Buffer.byteLength(text, 'utf8') > MAX_ACTION_FILE_BYTES) {
    return { valid: false, error: 'Invalid insertQuote text' };
  }

  return {
    valid: true,
    request: {
      version: 1,
      requestId: raw.requestId,
      action: 'insertQuote',
      text,
      createdAtMs: raw.createdAtMs,
      expiresAtMs: raw.expiresAtMs,
    },
  };
}

export function startActionQueue({
  dataDir,
  cdpHost = null,
  fallbackDispatcher = null,
  pollIntervalMs = 200,
  now = () => Date.now(),
  watch = true,
} = {}) {
  if (!dataDir || typeof dataDir !== 'string') {
    throw new Error('startActionQueue requires dataDir');
  }

  const rootDir = ensureRootDataDir(dataDir);
  const actionsDir = path.join(rootDir, 'antigravity-actions');
  const requestsDir = path.join(actionsDir, 'requests');
  const receiptsDir = path.join(actionsDir, 'receipts');

  const ensureQueueDirs = () => {
    ensurePrivateDir(actionsDir);
    const requests = ensurePrivateDir(requestsDir);
    ensurePrivateDir(receiptsDir);
    return requests;
  };
  const initialRequests = ensureQueueDirs();

  let stopped = false;
  let processing = false;
  let rerunRequested = false;
  let watcher = null;
  let timer = null;
  let intervalMs = 0;
  let lastCleanup = -Infinity;
  let retryUntil;
  const pendingReceipts = new Map();
  let activePass = null;
  const legacyPolling = () => process.env.CODING_REWIND_NO_ACTION_QUEUE_EVENT_DRIVE === '1';

  const trigger = () => {
    // Background passes must tolerate an unsafe directory until it is repaired.
    void processOnce().catch(() => {});
  };
  const updatePolling = (fast = legacyPolling()) => {
    if (stopped || pollIntervalMs <= 0) return;
    const delay = watcher && !fast && pollIntervalMs === 200 ? 10_000 : pollIntervalMs;
    if (intervalMs === delay) return;
    intervalMs = delay;
    clearInterval(timer);
    timer = setInterval(trigger, delay);
    timer.unref?.();
  };
  const retrySoon = () => {
    // Cover AntigravityActionClient.defaultTimeout without polling indefinitely.
    const time = now();
    retryUntil ??= time + 2500;
    if (time < retryUntil) updatePolling(true);
  };
  const dropWatcher = () => {
    const old = watcher;
    watcher = null;
    old?.close();
    updatePolling();
  };

  const cleanupStaleFiles = (nowMs, requestEntries) => {
    lastCleanup = nowMs;
    const uid = getCurrentUid();
    let needsFastPoll = false;
    for (const dir of [requestsDir, receiptsDir]) {
      let entries = [];
      try {
        validatePrivateDir(dir);
        entries = dir === requestsDir && requestEntries ? requestEntries : fs.readdirSync(dir);
      } catch {
        if (dir === requestsDir) needsFastPoll = true;
        continue;
      }
      for (const entry of entries) {
        if (dir === requestsDir && entry.endsWith('.json')) needsFastPoll = true;
        const full = path.join(dir, entry);
        try {
          const st = fs.lstatSync(full);
          if (st.isSymbolicLink() || !st.isFile() || st.uid !== uid) continue;
          if (entry.startsWith('.write-') && nowMs - st.mtimeMs > TEMP_FILE_CLEANUP_AGE_MS) {
            removePrivateFile(full);
          } else if (dir === receiptsDir && entry.endsWith('.json') && nowMs - st.mtimeMs > RECEIPT_RETENTION_MS) {
            removePrivateFile(full);
          }
        } catch {
        }
      }
    }
    return needsFastPoll;
  };

  const runFallback = async (req, primaryError) => {
    if (typeof fallbackDispatcher !== 'function') {
      return { state: 'unavailable', error: primaryError };
    }
    try {
      const res = await fallbackDispatcher(req);
      if (res && res.ok === true) {
        return {
          state: 'succeeded',
          strategy: typeof res.strategy === 'string' && res.strategy
            ? res.strategy
            : (typeof res.method === 'string' && res.method ? res.method : undefined),
        };
      }
      const errMsg = String(res?.error || res?.reason || primaryError || 'Action failed');
      if (res?.unavailable === true || /No connected/i.test(errMsg)) {
        return { state: 'unavailable', error: errMsg };
      }
      return { state: 'failed', error: errMsg };
    } catch (err) {
      return { state: 'failed', error: err?.message || String(err) };
    }
  };

  const dispatchRequest = async (req) => {
    if (!cdpHost) {
      return runFallback(req, 'No connected Antigravity window');
    }
    try {
      const res =
        req.action === 'jumpToSnippet'
          ? await cdpHost.jumpToSnippet(buildTargetFromRequest(req))
          : await cdpHost.insertQuote(req.text);

      if (res && res.ok === true) {
        return {
          state: 'succeeded',
          strategy: typeof res.strategy === 'string' && res.strategy
            ? res.strategy
            : (typeof res.method === 'string' && res.method ? res.method : undefined),
        };
      }
      const errMsg = String(res?.error || res?.reason || 'Action failed');
      if (res?.unavailable === true || /No connected/i.test(errMsg)) {
        return runFallback(req, errMsg);
      }
      return { state: 'failed', error: errMsg };
    } catch (err) {
      return { state: 'failed', error: err?.message || String(err) };
    }
  };

  const runPass = async (results) => {
    if (stopped) return;
    const legacy = legacyPolling();
    updatePolling(legacy);
    let entries;
    if (legacy) {
      ensureQueueDirs();
      cleanupStaleFiles(now());
      try {
        entries = fs.readdirSync(requestsDir);
      } catch {
        return;
      }
    } else {
      try {
        validatePrivateDir(actionsDir);
        const current = validatePrivateDir(requestsDir);
        validatePrivateDir(receiptsDir);
        // A watch may remain attached to the old inode after a directory swap.
        if (watcher && (current.dev !== initialRequests.dev || current.ino !== initialRequests.ino)) {
          dropWatcher();
        }
        entries = fs.readdirSync(requestsDir);
      } catch (error) {
        if (error.code !== 'ENOENT') {
          if (error.code) retrySoon();
          throw error;
        }
        if (error.path !== receiptsDir) dropWatcher();
        ensureQueueDirs();
        entries = fs.readdirSync(requestsDir);
      }
      const time = now();
      if (time - lastCleanup >= 60_000) cleanupStaleFiles(time, entries);
    }

    if (pendingReceipts.size) {
      const present = new Set(entries);
      for (const id of pendingReceipts.keys()) {
        if (!present.has(`${id}.json`)) pendingReceipts.delete(id);
      }
    }

    let needsRetry = false;
    let writeError;
    const removeRequest = (requestId) => {
      pendingReceipts.delete(requestId);
      try {
        removePrivateFile(path.join(requestsDir, `${requestId}.json`));
      } catch {
        needsRetry = true;
      }
    };
    const finishReceipt = (requestId, { state, strategy, error, updatedAtMs }) => {
      const receipt = {
        requestId, state,
        ...(strategy ? { strategy } : {}),
        ...(error ? { error } : {}),
        updatedAtMs: Math.round(updatedAtMs),
      };
      try {
        validatePrivateDir(receiptsDir);
        writePrivateJsonAtomic(path.join(receiptsDir, `${requestId}.json`), receipt);
      } catch (err) {
        pendingReceipts.set(requestId, receipt);
        writeError ??= err;
        return;
      }
      results.push(receipt);
      removeRequest(requestId);
    };

    const candidates = [];
    for (const entry of entries) {
      if (stopped) break;
      if (!entry.endsWith('.json') || entry.startsWith('.write-')) continue;
      const stem = entry.slice(0, -5);
      if (!isSafeRequestId(stem)) continue;

      const reqPath = path.join(requestsDir, entry);
      const existingReceipt = readPrivateActionFile(path.join(receiptsDir, `${stem}.json`));
      if (existingReceipt.status === 'ok') {
        removeRequest(stem);
        continue;
      }
      if (existingReceipt.status === 'unsafe') {
        needsRetry = true;
        continue;
      }

      const readRes = readPrivateActionFile(reqPath);
      if (readRes.status === 'missing') {
        pendingReceipts.delete(stem);
        continue;
      }
      if (readRes.status === 'unsafe') {
        needsRetry = true;
        continue;
      }
      const pending = pendingReceipts.get(stem);
      if (pending) {
        finishReceipt(stem, pending);
        continue;
      }

      const validated = readRes.status === 'ok'
        ? validateAntigravityActionRequest(readRes.value, stem)
        : readRes;
      if (validated.valid) candidates.push(validated.request);
      else finishReceipt(stem, { state: 'failed', error: validated.error, updatedAtMs: now() });
    }

    candidates.sort((a, b) => a.createdAtMs - b.createdAtMs || a.requestId.localeCompare(b.requestId));

    for (const request of candidates) {
      if (stopped) break;
      const { requestId } = request;
      const nowMs = now();
      finishReceipt(requestId, request.expiresAtMs < nowMs
        ? { state: 'expired', error: 'Action request expired', updatedAtMs: nowMs }
        : { ...await dispatchRequest(request), updatedAtMs: now() });
    }

    if (needsRetry || writeError) retrySoon();
    else retryUntil = undefined;
    if (writeError) throw writeError;
  };

  const processOnce = async () => {
    if (stopped) return [];
    if (processing) {
      rerunRequested = true;
      return activePass;
    }
    processing = true;
    const results = [];
    activePass = (async () => {
      try {
        do {
          rerunRequested = false;
          await runPass(results);
        } while (rerunRequested && !stopped);
        return results;
      } finally {
        processing = false;
        activePass = null;
        if (rerunRequested && !stopped) trigger();
      }
    })();
    return activePass;
  };

  if (watch) {
    try {
      watcher = fs.watch(requestsDir, () => {
        retryUntil = undefined;
        trigger();
      });
      watcher.on('error', dropWatcher);
      watcher.on('close', dropWatcher);
    } catch {
      watcher = null;
    }
  }

  updatePolling(legacyPolling() || cleanupStaleFiles(now()));

  const stop = async () => {
    stopped = true;
    if (timer) {
      clearInterval(timer);
      timer = null;
    }
    if (watcher) {
      try {
        watcher.close();
      } catch {
      }
      watcher = null;
    }
    if (activePass) {
      try {
        await activePass;
      } catch {
      }
    }
  };

  return {
    directory: actionsDir,
    requestsDir,
    receiptsDir,
    processOnce,
    stop,
  };
}
