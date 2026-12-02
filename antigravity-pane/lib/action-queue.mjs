// SPDX-License-Identifier: MIT

import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { normalizeMessageRole } from './cli-bridge.mjs';

export const MAX_ACTION_FILE_BYTES = 262144;
export const TEMP_FILE_CLEANUP_AGE_MS = 120_000;
export const RECEIPT_RETENTION_MS = 7 * 86_400_000;

const SAFE_ID_RE = /^[A-Za-z0-9._-]{1,128}$/;
const ALLOWED_ACTIONS = new Set(['jumpToSnippet', 'insertQuote']);

function getCurrentUid() {
  return typeof process.getuid === 'function' ? process.getuid() : 0;
}

function isPrivateMode(mode) {
  return (mode & 0o077) === 0;
}

export function isSafeRequestId(value) {
  return typeof value === 'string' && SAFE_ID_RE.test(value) && value !== '.' && value !== '..';
}

function ensurePrivateDir(dirPath) {
  try {
    fs.mkdirSync(dirPath, { mode: 0o700 });
  } catch (error) {
    if (error?.code !== 'EEXIST') throw error;
  }
  return validatePrivateDir(dirPath);
}

function validatePrivateDir(dirPath) {
  const st = fs.lstatSync(dirPath);
  if (st.isSymbolicLink() || !st.isDirectory()) {
    throw new Error(`Expected private directory: ${dirPath}`);
  }
  if (st.uid !== getCurrentUid()) {
    throw new Error(`Directory owner mismatch: ${dirPath}`);
  }
  if (!isPrivateMode(st.mode)) {
    throw new Error(`Directory permissions too open: ${dirPath}`);
  }
  return st;
}

function ensureRootDataDir(dataDir) {
  const resolved = path.resolve(dataDir);
  try {
    const existing = fs.lstatSync(resolved);
    if (existing.isSymbolicLink() || !existing.isDirectory()) {
      throw new Error(`Unsafe data directory: ${resolved}`);
    }
    if (existing.uid !== getCurrentUid()) {
      throw new Error(`Data directory owner mismatch: ${resolved}`);
    }
    return fs.realpathSync(resolved);
  } catch (error) {
    if (error?.code !== 'ENOENT') throw error;
  }

  fs.mkdirSync(resolved, { recursive: true, mode: 0o700 });
  const created = fs.lstatSync(resolved);
  if (created.isSymbolicLink() || !created.isDirectory()) {
    throw new Error(`Unsafe data directory: ${resolved}`);
  }
  if (created.uid !== getCurrentUid()) {
    throw new Error(`Data directory owner mismatch: ${resolved}`);
  }
  return fs.realpathSync(resolved);
}

function fsyncDirectoryBestEffort(dirPath) {
  let fd;
  try {
    const flags =
      fs.constants.O_RDONLY |
      (fs.constants.O_DIRECTORY || 0) |
      (fs.constants.O_NOFOLLOW || 0);
    fd = fs.openSync(dirPath, flags);
    fs.fsyncSync(fd);
  } catch {
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
      }
    }
  }
}

export function readPrivateActionFile(filePath, { maxBytes = MAX_ACTION_FILE_BYTES } = {}) {
  let st;
  try {
    st = fs.lstatSync(filePath);
  } catch (error) {
    if (error?.code === 'ENOENT') return { status: 'missing' };
    return { status: 'unsafe', error: error?.message || 'lstat failed' };
  }

  const uid = getCurrentUid();
  if (
    st.isSymbolicLink() ||
    !st.isFile() ||
    st.uid !== uid ||
    !isPrivateMode(st.mode) ||
    st.nlink > 1
  ) {
    return { status: 'unsafe', error: `Unsafe private file: ${filePath}` };
  }

  if (st.size > maxBytes) {
    return { status: 'oversize', error: `Request file exceeds ${maxBytes} bytes` };
  }

  let fd;
  try {
    const flags =
      fs.constants.O_RDONLY |
      (fs.constants.O_NOFOLLOW || 0) |
      (fs.constants.O_NONBLOCK || 0);
    fd = fs.openSync(filePath, flags);
    const fst = fs.fstatSync(fd);
    if (
      !fst.isFile() ||
      fst.uid !== uid ||
      !isPrivateMode(fst.mode) ||
      fst.nlink > 1
    ) {
      return { status: 'unsafe', error: `Unsafe private descriptor: ${filePath}` };
    }
    if (fst.size > maxBytes) {
      return { status: 'oversize', error: `Request file exceeds ${maxBytes} bytes` };
    }

    const buf = Buffer.alloc(fst.size);
    let offset = 0;
    while (offset < fst.size) {
      const n = fs.readSync(fd, buf, offset, fst.size - offset, offset);
      if (n <= 0) break;
      offset += n;
    }
    const text = buf.subarray(0, offset).toString('utf8');
    try {
      return { status: 'ok', value: JSON.parse(text), size: fst.size };
    } catch (parseErr) {
      return { status: 'malformed', error: parseErr?.message || 'Invalid JSON' };
    }
  } catch (error) {
    if (error?.code === 'ENOENT') return { status: 'missing' };
    return { status: 'unsafe', error: error?.message || 'Read failed' };
  } finally {
    if (fd !== undefined) {
      try {
        fs.closeSync(fd);
      } catch {
      }
    }
  }
}

export function writePrivateJsonAtomic(filePath, value, { maxBytes = MAX_ACTION_FILE_BYTES } = {}) {
  const dir = path.dirname(filePath);
  const uid = getCurrentUid();
  try {
    const existing = fs.lstatSync(filePath);
    if (
      existing.isSymbolicLink() ||
      !existing.isFile() ||
      existing.uid !== uid ||
      existing.nlink > 1
    ) {
      throw new Error(`Refusing to overwrite unsafe target: ${filePath}`);
    }
  } catch (error) {
    if (error?.code !== 'ENOENT') throw error;
  }

  const tempPath = path.join(dir, `.write-${crypto.randomUUID()}.tmp`);
  const flags =
    fs.constants.O_WRONLY |
    fs.constants.O_CREAT |
    fs.constants.O_EXCL |
    (fs.constants.O_NOFOLLOW || 0);
  const payload = Buffer.from(JSON.stringify(value), 'utf8');
  if (payload.length > maxBytes) {
    throw new Error(`Payload exceeds ${maxBytes} bytes`);
  }

  let fd;
  let renamed = false;
  try {
    fd = fs.openSync(tempPath, flags, 0o600);
    let written = 0;
    while (written < payload.length) {
      written += fs.writeSync(fd, payload, written, payload.length - written);
    }
    fs.fsyncSync(fd);
    fs.closeSync(fd);
    fd = undefined;
    fs.renameSync(tempPath, filePath);
    renamed = true;
    fsyncDirectoryBestEffort(dir);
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

function removePrivateFile(filePath) {
  try {
    const st = fs.lstatSync(filePath);
    if (st.isSymbolicLink() || !st.isFile() || st.uid !== getCurrentUid()) {
      return false;
    }
    fs.unlinkSync(filePath);
    fsyncDirectoryBestEffort(path.dirname(filePath));
    return true;
  } catch (error) {
    if (error?.code === 'ENOENT') return false;
    throw error;
  }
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
    ensurePrivateDir(requestsDir);
    ensurePrivateDir(receiptsDir);
  };
  ensureQueueDirs();

  let stopped = false;
  let processing = false;
  let rerunRequested = false;
  let watcher = null;
  let timer = null;
  let activePass = null;

  const writeReceipt = (requestId, { state, strategy, error, updatedAtMs }) => {
    validatePrivateDir(receiptsDir);
    const receipt = {
      requestId,
      state,
      ...(strategy ? { strategy } : {}),
      ...(error ? { error } : {}),
      updatedAtMs: Math.round(updatedAtMs),
    };
    writePrivateJsonAtomic(path.join(receiptsDir, `${requestId}.json`), receipt);
    return receipt;
  };

  const cleanupStaleFiles = (nowMs) => {
    const uid = getCurrentUid();
    for (const dir of [requestsDir, receiptsDir]) {
      let entries = [];
      try {
        validatePrivateDir(dir);
        entries = fs.readdirSync(dir);
      } catch {
        continue;
      }
      for (const entry of entries) {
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

  const runPass = async () => {
    if (stopped) return [];
    ensureQueueDirs();
    cleanupStaleFiles(now());

    let entries = [];
    try {
      entries = fs.readdirSync(requestsDir);
    } catch {
      return [];
    }

    const candidates = [];
    const results = [];

    for (const entry of entries) {
      if (stopped) break;
      if (!entry.endsWith('.json') || entry.startsWith('.write-')) continue;
      const stem = entry.slice(0, -5);
      if (!isSafeRequestId(stem)) continue;

      const reqPath = path.join(requestsDir, entry);
      const existingReceipt = readPrivateActionFile(path.join(receiptsDir, `${stem}.json`));
      if (existingReceipt.status === 'ok') {
        try {
          removePrivateFile(reqPath);
        } catch {
        }
        continue;
      }
      if (existingReceipt.status === 'unsafe') {
        continue;
      }

      const readRes = readPrivateActionFile(reqPath, { maxBytes: MAX_ACTION_FILE_BYTES });
      if (readRes.status === 'missing' || readRes.status === 'unsafe') {
        continue;
      }
      if (readRes.status === 'oversize' || readRes.status === 'malformed') {
        const receipt = writeReceipt(stem, {
          state: 'failed',
          error: readRes.error,
          updatedAtMs: now(),
        });
        removePrivateFile(reqPath);
        results.push(receipt);
        continue;
      }

      const validated = validateAntigravityActionRequest(readRes.value, stem);
      if (!validated.valid) {
        const receipt = writeReceipt(stem, {
          state: 'failed',
          error: validated.error,
          updatedAtMs: now(),
        });
        removePrivateFile(reqPath);
        results.push(receipt);
        continue;
      }

      candidates.push({ reqPath, request: validated.request });
    }

    candidates.sort((a, b) => {
      if (a.request.createdAtMs !== b.request.createdAtMs) {
        return a.request.createdAtMs - b.request.createdAtMs;
      }
      return a.request.requestId.localeCompare(b.request.requestId);
    });

    for (const item of candidates) {
      if (stopped) break;
      const nowMs = now();
      if (item.request.expiresAtMs < nowMs) {
        const receipt = writeReceipt(item.request.requestId, {
          state: 'expired',
          error: 'Action request expired',
          updatedAtMs: nowMs,
        });
        removePrivateFile(item.reqPath);
        results.push(receipt);
        continue;
      }

      const outcome = await dispatchRequest(item.request);
      const receipt = writeReceipt(item.request.requestId, {
        state: outcome.state,
        strategy: outcome.strategy,
        error: outcome.error,
        updatedAtMs: now(),
      });
      removePrivateFile(item.reqPath);
      results.push(receipt);
    }

    return results;
  };

  const processOnce = async () => {
    if (stopped) return [];
    if (processing) {
      rerunRequested = true;
      return activePass;
    }
    processing = true;
    const allResults = [];
    activePass = (async () => {
      try {
        do {
          rerunRequested = false;
          const batch = await runPass();
          allResults.push(...batch);
        } while (rerunRequested && !stopped);
        return allResults;
      } finally {
        processing = false;
        activePass = null;
      }
    })();
    return activePass;
  };

  if (watch) {
    try {
      watcher = fs.watch(requestsDir, () => {
        if (!stopped) void processOnce();
      });
      watcher.on('error', () => {});
    } catch {
      watcher = null;
    }
  }

  if (pollIntervalMs > 0) {
    timer = setInterval(() => {
      if (!stopped) void processOnce();
    }, pollIntervalMs);
    if (typeof timer.unref === 'function') {
      timer.unref();
    }
  }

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
