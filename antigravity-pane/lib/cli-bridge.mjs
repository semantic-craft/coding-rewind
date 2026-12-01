// SPDX-License-Identifier: MIT

import { execFile } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { promisify } from 'node:util';
import { resolveCliBin, resolveDataDir } from './paths.mjs';

const execFileAsync = promisify(execFile);

export const APPLE_EPOCH_OFFSET_SEC = 978307200;
export const HANDOFF_LIFETIME_SEC = 45;
export const MAX_PROMPT_BYTES = 262144;
export const DEFAULT_TIMEOUT_MS = 15000;
export const DEFAULT_MAX_BUFFER_BYTES = 4 * 1024 * 1024;

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function getCurrentUid() {
  return typeof process.getuid === 'function' ? process.getuid() : 0;
}

function isPrivateMode(mode) {
  return (mode & 0o077) === 0;
}

function unixMsToAppleSec(unixMs) {
  return unixMs / 1000 - APPLE_EPOCH_OFFSET_SEC;
}

function ensurePrivateDir(dirPath) {
  try {
    fs.mkdirSync(dirPath, { mode: 0o700 });
  } catch (error) {
    if (error?.code !== 'EEXIST') throw error;
  }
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

function writePrivateJsonAtomic(filePath, value) {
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
  if (payload.length > MAX_PROMPT_BYTES * 2) {
    throw new Error('Handoff payload exceeds size limit');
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

export function parseAntigravitySessionId(sourceURL) {
  if (typeof sourceURL !== 'string') return '';
  const cleaned = sourceURL.replace(/\0/g, '').trim();
  if (!cleaned.toLowerCase().startsWith('conversation://')) return '';
  return cleaned.slice('conversation://'.length).replace(/^\/+|\/+$/g, '').trim();
}

export function sanitizeMarkdownLinkUrl(rawUrl) {
  if (typeof rawUrl !== 'string') return '';
  const cleaned = rawUrl.replace(/[\0\r\n]/g, '').trim();
  if (!cleaned) return '';
  try {
    const parsed = new URL(cleaned);
    const proto = parsed.protocol.toLowerCase();
    if (proto === 'http:' || proto === 'https:' || proto === 'conversation:' || proto === 'dsh-session:') {
      return cleaned.replace(/[()]/g, encodeURIComponent);
    }
  } catch {
  }
  return '';
}

export function buildQuoteForSnippet(snippet) {
  if (!snippet || typeof snippet !== 'object') return '';
  const lines = [];
  const heading = (snippet.title || snippet.sourceTitle || '').trim();
  if (heading) {
    lines.push(`> **${heading}**`);
  }
  const safeUrl = sanitizeMarkdownLinkUrl(snippet.sourceURL);
  if (safeUrl) {
    const label = (snippet.sourceTitle || 'Source').trim();
    lines.push(`> [${label}](${safeUrl})`);
  }
  const verbatim = String(snippet.verbatimText || '').replace(/\r\n/g, '\n');
  if (verbatim) {
    for (const line of verbatim.split('\n')) {
      lines.push(`> ${line}`);
    }
  }
  return lines.length > 0 ? `${lines.join('\n')}\n` : '';
}

export function buildPromptForSnippet(snippet, { language = 'zh-CN' } = {}) {
  if (!snippet || typeof snippet !== 'object') return '';
  const isEn = String(language).toLowerCase().startsWith('en');
  const heading = (snippet.title || snippet.sourceTitle || snippet.id || 'Snippet').trim();
  const lines = isEn
    ? [
        'Analyze and synthesize the following highlights I stashed in Coding Rewind, preserving key verbatim arguments and citing original provenance links:',
        '',
        `### Clip 1: ${heading}`,
        `- Clip ID: \`${snippet.id || ''}\``,
      ]
    : [
        '请围绕以下我在 Coding Rewind 暂存的灵感卡片展开分析与写作推演，保留关键原文论据并在引用处附上出处链接：',
        '',
        `### 卡片 1：${heading}`,
        `- 卡片 ID：\`${snippet.id || ''}\``,
      ];

  if (snippet.sessionTopic) {
    lines.push(isEn ? `- Session Topic: ${snippet.sessionTopic}` : `- 会话主题：${snippet.sessionTopic}`);
  }
  if (snippet.contextSummary) {
    lines.push(isEn ? `- Context: ${snippet.contextSummary}` : `- 上下文脉络：${snippet.contextSummary}`);
  }
  const safeUrl = sanitizeMarkdownLinkUrl(snippet.sourceURL);
  const sourceTitle = (snippet.sourceTitle || 'Coding Rewind').trim();
  if (safeUrl) {
    lines.push(
      isEn
        ? `- Source: [Source](${safeUrl}) (${sourceTitle})`
        : `- 原文出处：[出处](${safeUrl})（${sourceTitle}）`
    );
  } else {
    lines.push(isEn ? `- Source: ${sourceTitle}` : `- 原文出处：${sourceTitle}`);
  }

  lines.push('');
  const verbatim = String(snippet.verbatimText || '').replace(/\r\n/g, '\n');
  for (const line of verbatim.split('\n')) {
    lines.push(`> ${line}`);
  }
  return lines.join('\n');
}

export function normalizeMessageRole(value) {
  if (typeof value !== 'string') return undefined;
  const normalized = value.trim().toLowerCase();
  return normalized === 'user' || normalized === 'assistant' ? normalized : undefined;
}

function normalizeNonNegativeInt(value) {
  return typeof value === 'number' && Number.isInteger(value) && value >= 0 ? value : undefined;
}

export function extractMessageAnchor(snippet) {
  if (!snippet || typeof snippet !== 'object') {
    return { stepIndex: undefined, turnIndex: undefined, role: undefined };
  }
  const primary =
    snippet.messageAnchor && typeof snippet.messageAnchor === 'object'
      ? snippet.messageAnchor
      : null;
  const fallback =
    snippet.conversationContext?.messageAnchor &&
    typeof snippet.conversationContext.messageAnchor === 'object'
      ? snippet.conversationContext.messageAnchor
      : null;
  const stepIndex =
    normalizeNonNegativeInt(primary?.stepIndex) ??
    normalizeNonNegativeInt(fallback?.stepIndex);
  const turnIndex =
    normalizeNonNegativeInt(primary?.turnIndex) ??
    normalizeNonNegativeInt(fallback?.turnIndex);
  const role =
    normalizeMessageRole(primary?.role) ??
    normalizeMessageRole(fallback?.role);
  return { stepIndex, turnIndex, role };
}

function snippetPositionKey(snippet) {
  const anchor = extractMessageAnchor(snippet);
  const hasStep = anchor.stepIndex !== undefined;
  const hasTurn = anchor.turnIndex !== undefined;
  const group = hasStep ? 0 : (hasTurn ? 1 : 2);
  const step = hasStep ? anchor.stepIndex : Number.MAX_SAFE_INTEGER;
  const turn = hasTurn ? anchor.turnIndex : Number.MAX_SAFE_INTEGER;
  const parsedTs = typeof snippet?.createdAt === 'string' ? Date.parse(snippet.createdAt) : Number.NaN;
  const createdAt = Number.isFinite(parsedTs) ? parsedTs : Number.MAX_SAFE_INTEGER;
  const id = typeof snippet?.id === 'string' ? snippet.id : '';
  return { group, step, turn, createdAt, id };
}

export function compareSnippetsByPosition(a, b) {
  const ka = snippetPositionKey(a);
  const kb = snippetPositionKey(b);
  if (ka.group !== kb.group) return ka.group - kb.group;
  if (ka.step !== kb.step) return ka.step - kb.step;
  if (ka.turn !== kb.turn) return ka.turn - kb.turn;
  if (ka.createdAt !== kb.createdAt) return ka.createdAt - kb.createdAt;
  if (ka.id < kb.id) return -1;
  if (ka.id > kb.id) return 1;
  return 0;
}

export function buildSnippetJumpTarget(snippet) {
  if (!snippet || typeof snippet !== 'object') return null;
  const sessionId =
    parseAntigravitySessionId(snippet.sourceURL) ||
    (typeof snippet.conversationContext?.sessionID === 'string'
      ? snippet.conversationContext.sessionID.trim()
      : '');
  const verbatim = String(snippet.verbatimText || '');
  const fingerprint = verbatim.replace(/\s+/g, ' ').trim().slice(0, 120);
  const anchor = extractMessageAnchor(snippet);
  const target = {};
  if (typeof snippet.id === 'string' && snippet.id) target.snippetId = snippet.id;
  if (sessionId) target.sessionId = sessionId;
  if (fingerprint) target.fingerprint = fingerprint;
  if (anchor.stepIndex !== undefined) target.stepIndex = anchor.stepIndex;
  if (anchor.turnIndex !== undefined) target.turnIndex = anchor.turnIndex;
  if (anchor.role !== undefined) target.role = anchor.role;
  if (verbatim) target.text = verbatim;
  return target;
}

function normalizeQueryResult(parsed) {
  if (Array.isArray(parsed)) {
    return {
      snippets: parsed,
      resolution: { localOnly: {} },
      pendingOutboxCount: 0,
    };
  }
  if (parsed && typeof parsed === 'object') {
    return {
      snippets: Array.isArray(parsed.snippets) ? parsed.snippets : [],
      resolution: parsed.resolution ?? null,
      pendingOutboxCount: Number(parsed.pendingOutboxCount || 0),
    };
  }
  throw new Error('Invalid JSON payload from coding-rewind CLI');
}

export function createCliBridge({
  dataDir,
  cliBin,
  env = process.env,
  timeoutMs = DEFAULT_TIMEOUT_MS,
  maxBuffer = DEFAULT_MAX_BUFFER_BYTES,
  execFileImpl = execFileAsync,
  now = () => Date.now(),
} = {}) {
  const resolvedDataDir = resolveDataDir({ cliDataDir: dataDir, env });
  const resolvedCliBin = resolveCliBin({ cliBin, dataDir: resolvedDataDir, env });

  const buildChildEnv = () => ({
    ...env,
    CODING_REWIND_DATA_DIR: resolvedDataDir,
  });

  const runCliJson = async (args) => {
    const { stdout } = await execFileImpl(resolvedCliBin, args, {
      timeout: timeoutMs,
      maxBuffer,
      encoding: 'utf8',
      env: buildChildEnv(),
    });
    const text = String(stdout || '').trim();
    if (!text) {
      throw new Error('Empty output from coding-rewind CLI');
    }
    return JSON.parse(text);
  };

  const listSnippets = async ({ window = '72h' } = {}) => {
    const winArg = typeof window === 'string' && window.trim() ? window.trim() : '72h';
    const parsed = await runCliJson(['list', '--window', winArg, '--json']);
    return normalizeQueryResult(parsed);
  };

  const searchSnippets = async (query, { window } = {}) => {
    const q = String(query ?? '').trim();
    if (!q) {
      return listSnippets({ window });
    }
    const args = q.startsWith('-')
      ? ['search', '--json', '--', q]
      : ['search', q, '--json'];
    if (typeof window === 'string' && window.trim() && !q.startsWith('-')) {
      args.splice(2, 0, '--window', window.trim());
    }
    const parsed = await runCliJson(args);
    return normalizeQueryResult(parsed);
  };

  const getSnippet = async (id, { includeContext = true } = {}) => {
    const trimmedId = String(id ?? '').trim();
    if (!trimmedId) {
      throw new Error('Snippet id is required');
    }
    const args = includeContext === false
      ? ['get', trimmedId, '--no-context', '--json']
      : ['get', trimmedId, '--json'];
    return runCliJson(args);
  };

  const launchNewConversation = async (prompt, { requestId, nowMs = now() } = {}) => {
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

    const rootDir = ensureRootDataDir(resolvedDataDir);
    const handoffDir = path.join(rootDir, 'handoff');
    const requestsDir = path.join(handoffDir, 'requests');
    const receiptsDir = path.join(handoffDir, 'receipts');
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
    const requestPath = path.join(requestsDir, `${reqId}.json`);
    writePrivateJsonAtomic(requestPath, payload);
    return {
      ok: true,
      requestId: reqId,
      requestPath,
    };
  };

  const isAvailable = () => {
    try {
      fs.accessSync(resolvedCliBin, fs.constants.X_OK);
      return true;
    } catch {
      return false;
    }
  };

  return {
    dataDir: resolvedDataDir,
    cliBin: resolvedCliBin,
    isAvailable,
    listSnippets,
    searchSnippets,
    getSnippet,
    launchNewConversation,
  };
}
