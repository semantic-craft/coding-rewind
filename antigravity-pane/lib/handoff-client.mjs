// SPDX-License-Identifier: MIT

import crypto from 'node:crypto';
import fs from 'node:fs';
import { join, resolve } from 'node:path';
import {
  ensurePrivateDir, ensureRootDataDir, getCurrentUid, readPrivateJsonFile,
  validatePrivateDir, writePrivateJsonAtomic,
} from './private-fs.mjs';

export const APPLE_EPOCH_OFFSET_SEC = 978307200;
export const HANDOFF_LIFETIME_SEC = 45;
export const MAX_PROMPT_BYTES = 262144;
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function unixMsToAppleSec(unixMs) {
  return unixMs / 1000 - APPLE_EPOCH_OFFSET_SEC;
}

export async function launchNewConversation(dataDir, prompt, { requestId, nowMs = Date.now() } = {}) {
  const promptText = String(prompt ?? '');
  if (!promptText.trim()) {
    throw new Error('Prompt must be non-empty');
  }
  if (promptText.includes('\0')) {
    throw new Error('Prompt must not contain NUL bytes');
  }
  if (Buffer.byteLength(promptText, 'utf8') > MAX_PROMPT_BYTES) {
    throw new Error('Prompt exceeds 256 KiB');
  }

  const reqId = (requestId || crypto.randomUUID()).toUpperCase();
  if (!UUID_RE.test(reqId)) {
    throw new Error('Invalid requestId UUID');
  }

  const rootDir = ensureRootDataDir(dataDir);
  const handoffDir = join(rootDir, 'handoff');
  const requestsDir = join(handoffDir, 'requests');
  const receiptsDir = join(handoffDir, 'receipts');
  ensurePrivateDir(handoffDir);
  ensurePrivateDir(requestsDir);
  ensurePrivateDir(receiptsDir);

  const createdAt = unixMsToAppleSec(nowMs);
  const expiresAt = unixMsToAppleSec(nowMs + HANDOFF_LIFETIME_SEC * 1000);
  const payload = {
    version: 1,
    requestId: reqId,
    createdAt,
    expiresAt,
    prompt: promptText,
  };
  const requestPath = join(requestsDir, `${reqId}.json`);
  writePrivateJsonAtomic(requestPath, payload, {
    maxBytes: MAX_PROMPT_BYTES * 2,
    sizeError: 'Handoff payload exceeds size limit',
  });
  return {
    ok: true,
    requestId: reqId,
    requestPath,
  };
}

function invalidReceipt(message) {
  return Object.assign(new Error(message), { statusCode: 502 });
}

export function readHandoffReceiptFile(baseDataDir, rawRequestId) {
  if (!UUID_RE.test(rawRequestId)) {
    throw Object.assign(new Error('Invalid handoff requestId UUID'), { statusCode: 400 });
  }
  if (!baseDataDir) {
    throw Object.assign(new Error('Handoff data directory unavailable'), { statusCode: 503 });
  }
  const resolvedRoot = resolve(baseDataDir);
  let rootStat;
  try {
    rootStat = fs.lstatSync(resolvedRoot);
  } catch (error) {
    if (error?.code === 'ENOENT') return { ok: true, pending: true };
    throw new Error(error?.message || 'Failed to inspect data directory');
  }
  if (rootStat.isSymbolicLink() || !rootStat.isDirectory() || rootStat.uid !== getCurrentUid()) {
    throw new Error('Unsafe data directory');
  }
  const rootReal = fs.realpathSync(resolvedRoot);
  const handoffDir = join(rootReal, 'handoff');
  const receiptsDir = join(handoffDir, 'receipts');
  try {
    validatePrivateDir(handoffDir, 'Unsafe directory');
    validatePrivateDir(receiptsDir, 'Unsafe directory');
  } catch (error) {
    if (error?.code === 'ENOENT') return { ok: true, pending: true };
    throw error;
  }

  const upper = rawRequestId.toUpperCase();
  for (const stem of new Set([upper, rawRequestId, rawRequestId.toLowerCase()])) {
    const filePath = join(receiptsDir, `${stem}.json`);
    const readRes = readPrivateJsonFile(filePath);
    if (readRes.status === 'missing') continue;
    if (readRes.status !== 'ok') {
      throw invalidReceipt(readRes.error || 'Invalid handoff receipt');
    }
    if (!readRes.value || typeof readRes.value !== 'object' || Array.isArray(readRes.value)) {
      throw invalidReceipt('Invalid handoff receipt payload');
    }
    if (
      typeof readRes.value.requestId !== 'string' ||
      readRes.value.requestId.trim().toUpperCase() !== upper
    ) {
      throw invalidReceipt('Handoff receipt requestId mismatch');
    }
    return { ok: true, receipt: readRes.value };
  }
  return { ok: true, pending: true };
}
