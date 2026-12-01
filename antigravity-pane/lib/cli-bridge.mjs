// SPDX-License-Identifier: MIT

import { execFile, spawn } from 'node:child_process';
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
export const MAX_IMPORT_ITEMS = 500;

export const VALID_COLORS = Object.freeze(['amber', 'blue', 'green', 'purple', 'rose']);

const VALID_COLOR_SET = new Set(VALID_COLORS);
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const ALLOWED_STATUS_FILTERS = new Set(['active', 'ready', 'pending', 'synthesized', 'all']);
const ALLOWED_UPDATE_KEYS = new Set([
  'title',
  'sessionTopic',
  'contextSummary',
  'keywords',
  'addTags',
  'removeTags',
  'archived',
  'color',
]);
const PLACE_TAG_RE = /^#?(project|topic|person)\/([a-z0-9](?:[a-z0-9]|-(?=[a-z0-9])){0,27})$/i;
const SIDECAR_SECRET_ENV_KEYS = ['SIDECAR_TOKEN', 'ANTIGRAVITY_SIDECAR_UI_TOKEN'];

function makeValidationError(message) {
  const err = new Error(message);
  err.statusCode = 400;
  return err;
}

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

function parseAIAccessModeValue(raw) {
  if (typeof raw !== 'string') return null;
  const normalized = raw.trim().toLowerCase();
  if (normalized === 'read_write' || normalized === 'readwrite' || normalized === 'read-write') {
    return 'read_write';
  }
  if (normalized === 'read_only' || normalized === 'readonly' || normalized === 'read-only') {
    return 'read_only';
  }
  return null;
}

export function resolveAIAccessMode(dataDir, env = process.env) {
  const rawEnv = env && typeof env.CODING_REWIND_AI_ACCESS === 'string'
    ? env.CODING_REWIND_AI_ACCESS.trim()
    : '';
  if (rawEnv.length > 0) {
    return parseAIAccessModeValue(rawEnv) ?? 'read_only';
  }

  if (typeof dataDir !== 'string' || !dataDir.trim()) {
    return 'read_write';
  }

  const configPath = path.join(path.resolve(dataDir), 'config.json');
  let st;
  try {
    st = fs.lstatSync(configPath);
  } catch (error) {
    if (error?.code === 'ENOENT') {
      return 'read_write';
    }
    return 'read_only';
  }

  if (st.isSymbolicLink() || !st.isFile()) {
    return 'read_only';
  }

  let parsed;
  try {
    const rawText = fs.readFileSync(configPath, 'utf8');
    parsed = JSON.parse(rawText);
  } catch {
    return 'read_only';
  }

  if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
    return 'read_only';
  }
  if (parsed.ai_access_mode === undefined || parsed.ai_access_mode === null) {
    return 'read_write';
  }
  if (typeof parsed.ai_access_mode !== 'string') {
    return 'read_only';
  }
  const diskRaw = parsed.ai_access_mode.trim();
  if (!diskRaw) {
    return 'read_write';
  }
  return parseAIAccessModeValue(diskRaw) ?? 'read_only';
}

export function isReadOnlyError(err) {
  if (!err) return false;
  if (err.statusCode === 403 || err.code === 'AI_WRITE_DISABLED') return true;
  const text = `${err.message || ''}\n${err.stderr || ''}`;
  return /read[_-\s]?only|aiWriteDisabled|ai write access is disabled|只读|写入已禁用/i.test(text);
}

export function isPlaceTag(raw) {
  if (typeof raw !== 'string') return false;
  const cleaned = raw.trim().replace(/^#+/, '').toLowerCase();
  return (
    cleaned.startsWith('project/') ||
    cleaned.startsWith('topic/') ||
    cleaned.startsWith('person/')
  );
}

export function normalizePlaceTag(raw) {
  if (typeof raw !== 'string') return '';
  const match = PLACE_TAG_RE.exec(raw.trim());
  if (!match) return '';
  return `${match[1].toLowerCase()}/${match[2].toLowerCase()}`;
}

export function isColorTag(raw) {
  if (typeof raw !== 'string') return false;
  const cleaned = raw.replace(/\0/g, '').trim().replace(/^#+/, '').toLowerCase();
  return cleaned === 'color' || cleaned.startsWith('color/');
}

export function normalizeSnippetColor(value) {
  if (typeof value !== 'string') return '';
  const cleaned = value.replace(/\0/g, '').trim().replace(/^#+/, '').toLowerCase();
  const candidate = cleaned.startsWith('color/') ? cleaned.slice('color/'.length) : cleaned;
  return VALID_COLOR_SET.has(candidate) ? candidate : '';
}

export function extractSnippetColor(snippet) {
  if (!snippet || typeof snippet !== 'object') return '';
  const direct = normalizeSnippetColor(snippet.color);
  if (direct) return direct;
  if (Array.isArray(snippet.tags)) {
    for (const tag of snippet.tags) {
      if (isColorTag(tag)) {
        const fromTag = normalizeSnippetColor(tag);
        if (fromTag) return fromTag;
      }
    }
  }
  return '';
}

export function normalizeCustomTag(raw) {
  if (typeof raw !== 'string') return '';
  const cleaned = raw.replace(/\0/g, '').trim().replace(/^#+/, '');
  if (!cleaned || /[\s\x00-\x1f\x7f]/.test(cleaned)) return '';
  const lowered = cleaned.toLowerCase();
  if (
    lowered === 'rewind' ||
    lowered.startsWith('rewind/') ||
    lowered === 'source' ||
    lowered.startsWith('source/') ||
    lowered === 'color' ||
    lowered.startsWith('color/')
  ) {
    return '';
  }
  return cleaned;
}

function normalizeStatusFilter(raw) {
  if (raw === undefined || raw === null) return '';
  const normalized = String(raw).trim().toLowerCase();
  if (!normalized) return '';
  if (!ALLOWED_STATUS_FILTERS.has(normalized)) {
    throw makeValidationError(
      `Invalid status '${raw}'. Expected one of: active, ready, pending, synthesized, all.`
    );
  }
  return normalized;
}

function normalizeSourceFilter(raw) {
  if (raw === undefined || raw === null) return '';
  const cleaned = String(raw)
    .replace(/\0/g, '')
    .trim()
    .replace(/^#?source\//i, '')
    .replace(/^#+/, '');
  if (!cleaned) return '';
  if (cleaned.includes('/') || /[\s\x00-\x1f\x7f]/.test(cleaned)) {
    throw makeValidationError(`Invalid source '${raw}'.`);
  }
  return cleaned;
}

function normalizeSnippetId(raw) {
  const trimmed = String(raw ?? '').trim();
  if (!trimmed || trimmed.includes('\0') || trimmed.startsWith('-') || /\s/.test(trimmed)) {
    throw makeValidationError('Invalid snippet id');
  }
  return trimmed;
}

function normalizeOptionalSingleLine(raw, fieldName) {
  if (typeof raw !== 'string') {
    throw makeValidationError(`Invalid ${fieldName}`);
  }
  if (raw.includes('\0')) {
    throw makeValidationError(`${fieldName} must not contain NUL bytes`);
  }
  return raw.replace(/\r\n|\r|\n/g, ' ').trim();
}

function normalizeKeywordsInput(raw, fieldName = 'keywords') {
  if (raw === null) return [];
  if (typeof raw === 'string') {
    if (raw.includes('\0')) {
      throw makeValidationError(`${fieldName} must not contain NUL bytes`);
    }
    return raw
      .split(',')
      .map((item) => item.trim())
      .filter(Boolean);
  }
  if (Array.isArray(raw)) {
    const out = [];
    for (const item of raw) {
      if (typeof item !== 'string') {
        throw makeValidationError(`Invalid ${fieldName} entry`);
      }
      if (item.includes('\0')) {
        throw makeValidationError(`${fieldName} must not contain NUL bytes`);
      }
      const trimmed = item.trim();
      if (trimmed) out.push(trimmed);
    }
    return out;
  }
  throw makeValidationError(`Invalid ${fieldName}`);
}

function normalizeTagArray(raw, fieldName) {
  if (!Array.isArray(raw)) {
    throw makeValidationError(`${fieldName} must be an array`);
  }
  const seen = new Set();
  const out = [];
  for (const item of raw) {
    if (typeof item !== 'string') {
      throw makeValidationError(`Invalid tag in ${fieldName}`);
    }
    const cleaned = normalizeCustomTag(item);
    if (!cleaned) {
      throw makeValidationError(`Invalid tag '${item}' in ${fieldName}`);
    }
    const key = cleaned.toLowerCase();
    if (!seen.has(key)) {
      seen.add(key);
      out.push(cleaned);
    }
  }
  return out;
}

function buildQueryFilterArgs({ window, status, source, place, unplaced = false, color, limit } = {}) {
  const args = [];
  if (typeof window === 'string' && window.trim()) {
    args.push('--window', window.trim());
  }
  const normStatus = normalizeStatusFilter(status);
  if (normStatus) {
    args.push(`--status=${normStatus}`);
  }
  const normSource = normalizeSourceFilter(source);
  if (normSource) {
    args.push(`--source=${normSource}`);
  }
  const rawPlace = typeof place === 'string' ? place.trim() : '';
  const wantUnplaced = unplaced === true;
  if (rawPlace && wantUnplaced) {
    throw makeValidationError('Specify either place or unplaced, not both');
  }
  if (rawPlace) {
    const normPlace = normalizePlaceTag(rawPlace);
    if (!normPlace) {
      throw makeValidationError(`Invalid place '${place}'`);
    }
    args.push(`--place=${normPlace}`);
  } else if (wantUnplaced) {
    args.push('--unplaced');
  }
  if (color !== undefined && color !== null && String(color).trim()) {
    const normColor = normalizeSnippetColor(String(color));
    if (!normColor) {
      throw makeValidationError(
        `Invalid color '${color}'. Expected one of: ${VALID_COLORS.join(', ')}.`
      );
    }
    args.push(`--color=${normColor}`);
  }
  if (limit !== undefined && limit !== null && limit !== '') {
    const num = Number(limit);
    if (!Number.isInteger(num) || num < 1 || num > 500) {
      throw makeValidationError(`Invalid limit '${limit}'`);
    }
    args.push(`--limit=${num}`);
  }
  return args;
}

export function buildUpdateArgs(id, patch) {
  const normId = normalizeSnippetId(id);
  if (!patch || typeof patch !== 'object' || Array.isArray(patch)) {
    throw makeValidationError('Update patch must be an object');
  }
  for (const key of Object.keys(patch)) {
    if (!ALLOWED_UPDATE_KEYS.has(key)) {
      throw makeValidationError(`Unknown update field '${key}'`);
    }
  }
  const flags = [];
  if (Object.hasOwn(patch, 'title') && patch.title !== undefined) {
    const val = patch.title === null ? '' : normalizeOptionalSingleLine(patch.title, 'title');
    flags.push(`--title=${val}`);
  }
  if (Object.hasOwn(patch, 'sessionTopic') && patch.sessionTopic !== undefined) {
    const val =
      patch.sessionTopic === null
        ? ''
        : normalizeOptionalSingleLine(patch.sessionTopic, 'sessionTopic');
    flags.push(`--session=${val}`);
  }
  if (Object.hasOwn(patch, 'contextSummary') && patch.contextSummary !== undefined) {
    const val =
      patch.contextSummary === null
        ? ''
        : normalizeOptionalSingleLine(patch.contextSummary, 'contextSummary');
    flags.push(`--context=${val}`);
  }
  if (Object.hasOwn(patch, 'keywords') && patch.keywords !== undefined) {
    const keywords = normalizeKeywordsInput(patch.keywords, 'keywords');
    flags.push(`--keywords=${keywords.join(',')}`);
  }
  if (Object.hasOwn(patch, 'addTags') && patch.addTags !== undefined) {
    for (const tag of normalizeTagArray(patch.addTags, 'addTags')) {
      flags.push(`--add-tag=${tag}`);
    }
  }
  if (Object.hasOwn(patch, 'removeTags') && patch.removeTags !== undefined) {
    for (const tag of normalizeTagArray(patch.removeTags, 'removeTags')) {
      flags.push(`--remove-tag=${tag}`);
    }
  }
  if (Object.hasOwn(patch, 'archived') && patch.archived !== undefined) {
    if (typeof patch.archived !== 'boolean') {
      throw makeValidationError('archived must be a boolean');
    }
    flags.push(patch.archived ? '--archive' : '--unarchive');
  }
  if (Object.hasOwn(patch, 'color') && patch.color !== undefined) {
    if (patch.color === null || (typeof patch.color === 'string' && patch.color.trim() === '')) {
      flags.push('--clear-color');
    } else if (typeof patch.color === 'string') {
      const normColor = normalizeSnippetColor(patch.color);
      if (!normColor) {
        throw makeValidationError(
          `Invalid color '${patch.color}'. Expected one of: ${VALID_COLORS.join(', ')}.`
        );
      }
      flags.push(`--color=${normColor}`);
    } else {
      throw makeValidationError('Invalid color');
    }
  }
  if (flags.length === 0) {
    throw makeValidationError('At least one update field is required');
  }
  return ['update', normId, ...flags, '--json'];
}

export function buildCreateArgs(input) {
  if (!input || typeof input !== 'object' || Array.isArray(input)) {
    throw makeValidationError('Create input must be an object');
  }
  const rawText =
    typeof input.text === 'string'
      ? input.text
      : typeof input.verbatimText === 'string'
        ? input.verbatimText
        : '';
  if (!rawText.trim()) {
    throw makeValidationError('Snippet text is required');
  }
  if (rawText.includes('\0')) {
    throw makeValidationError('Snippet text must not contain NUL bytes');
  }

  const args = ['create', '--stdin'];
  if (typeof input.title === 'string') {
    const val = normalizeOptionalSingleLine(input.title, 'title');
    if (val) args.push(`--title=${val}`);
  }
  if (typeof input.sessionTopic === 'string') {
    const val = normalizeOptionalSingleLine(input.sessionTopic, 'sessionTopic');
    if (val) args.push(`--session=${val}`);
  }
  if (typeof input.contextSummary === 'string') {
    const val = normalizeOptionalSingleLine(input.contextSummary, 'contextSummary');
    if (val) args.push(`--context=${val}`);
  }
  if (input.keywords !== undefined && input.keywords !== null) {
    const keywords = normalizeKeywordsInput(input.keywords, 'keywords');
    if (keywords.length > 0) {
      args.push(`--keywords=${keywords.join(',')}`);
    }
  }
  if (input.tags !== undefined && input.tags !== null) {
    for (const tag of normalizeTagArray(input.tags, 'tags')) {
      args.push(`--tag=${tag}`);
    }
  }
  if (input.color !== undefined && input.color !== null && String(input.color).trim() !== '') {
    if (typeof input.color !== 'string') {
      throw makeValidationError('Invalid color');
    }
    const normColor = normalizeSnippetColor(input.color);
    if (!normColor) {
      throw makeValidationError(
        `Invalid color '${input.color}'. Expected one of: ${VALID_COLORS.join(', ')}.`
      );
    }
    args.push(`--color=${normColor}`);
  }
  const sourceRaw = input.sourcePlatform ?? input.source;
  if (sourceRaw !== undefined && sourceRaw !== null && String(sourceRaw).trim()) {
    args.push(`--source=${normalizeSourceFilter(sourceRaw)}`);
  }
  if (typeof input.sourceTitle === 'string') {
    const val = normalizeOptionalSingleLine(input.sourceTitle, 'sourceTitle');
    if (val) args.push(`--source-title=${val}`);
  }
  if (typeof input.sourceURL === 'string') {
    const val = normalizeOptionalSingleLine(input.sourceURL, 'sourceURL');
    if (val) args.push(`--source-url=${val}`);
  }
  if (input.stepIndex !== undefined && input.stepIndex !== null) {
    if (typeof input.stepIndex !== 'number' || !Number.isInteger(input.stepIndex) || input.stepIndex < 0) {
      throw makeValidationError('Invalid stepIndex');
    }
    args.push(`--step-index=${input.stepIndex}`);
  }
  if (input.turnIndex !== undefined && input.turnIndex !== null) {
    if (typeof input.turnIndex !== 'number' || !Number.isInteger(input.turnIndex) || input.turnIndex < 0) {
      throw makeValidationError('Invalid turnIndex');
    }
    args.push(`--turn-index=${input.turnIndex}`);
  }
  if (input.role !== undefined && input.role !== null && String(input.role).trim() !== '') {
    const normRole = normalizeMessageRole(input.role);
    if (!normRole) {
      throw makeValidationError('Invalid role');
    }
    args.push(`--role=${normRole}`);
  }
  args.push('--json');
  return { args, stdinText: rawText };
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

function extractPlaceTagsFromSnippet(snippet) {
  const seen = new Set();
  const out = [];
  const pushTag = (raw) => {
    const norm = normalizePlaceTag(raw);
    if (norm && !seen.has(norm)) {
      seen.add(norm);
      out.push(norm);
    }
  };
  if (Array.isArray(snippet?.places)) {
    for (const p of snippet.places) {
      if (typeof p === 'string') {
        pushTag(p);
      } else if (p && typeof p === 'object' && p.kind && p.slug) {
        pushTag(`${p.kind}/${p.slug}`);
      }
    }
  }
  if (Array.isArray(snippet?.tags)) {
    for (const t of snippet.tags) {
      if (typeof t === 'string') pushTag(t);
    }
  }
  return out;
}

function extractUserTagsFromSnippet(snippet) {
  const seen = new Set();
  const out = [];
  if (Array.isArray(snippet?.tags)) {
    for (const t of snippet.tags) {
      if (typeof t !== 'string') continue;
      const cleaned = normalizeCustomTag(t);
      if (!cleaned) continue;
      const key = cleaned.toLowerCase();
      if (!seen.has(key)) {
        seen.add(key);
        out.push(cleaned);
      }
    }
  }
  for (const placeTag of extractPlaceTagsFromSnippet(snippet)) {
    const key = placeTag.toLowerCase();
    if (!seen.has(key)) {
      seen.add(key);
      out.push(placeTag);
    }
  }
  return out;
}

function resolveSessionGroup(snippet, isEn) {
  const convId =
    parseAntigravitySessionId(snippet?.sourceURL) ||
    (typeof snippet?.conversationContext?.sessionID === 'string'
      ? snippet.conversationContext.sessionID.trim()
      : '');
  const sourceURL = typeof snippet?.sourceURL === 'string' ? snippet.sourceURL.trim() : '';
  const sessionTopic = typeof snippet?.sessionTopic === 'string' ? snippet.sessionTopic.trim() : '';
  const sessionTitle =
    typeof snippet?.conversationContext?.sessionTitle === 'string'
      ? snippet.conversationContext.sessionTitle.trim()
      : '';
  const sourceTitle = typeof snippet?.sourceTitle === 'string' ? snippet.sourceTitle.trim() : '';

  let key = 'ungrouped';
  if (convId) key = `conv:${convId}`;
  else if (sourceURL) key = `url:${sourceURL}`;
  else if (sessionTopic) key = `topic:${sessionTopic}`;
  else if (sourceTitle) key = `title:${sourceTitle}`;

  const heading =
    sessionTopic ||
    sessionTitle ||
    sourceTitle ||
    convId ||
    (isEn ? 'Ungrouped Session' : '未分组会话');
  return { key, heading };
}

export function exportSnippetsMarkdown(snippets, { language = 'zh-CN' } = {}) {
  const isEn = String(language || 'zh-CN').toLowerCase().startsWith('en');
  const list = Array.isArray(snippets) ? snippets.filter((s) => s && typeof s === 'object') : [];
  const header = isEn ? '# Coding Rewind Export' : '# Coding Rewind 片段导出';
  if (list.length === 0) {
    return `${header}\n\n${isEn ? '_No snippets matched the current filter._' : '_当前筛选条件下暂无片段。_'}\n`;
  }

  const groupsMap = new Map();
  for (const snippet of list) {
    const { key, heading } = resolveSessionGroup(snippet, isEn);
    const parsedTs = typeof snippet.createdAt === 'string' ? Date.parse(snippet.createdAt) : Number.NaN;
    const ts = Number.isFinite(parsedTs) ? parsedTs : -Infinity;
    let group = groupsMap.get(key);
    if (!group) {
      group = { key, heading, latestTs: ts, items: [] };
      groupsMap.set(key, group);
    } else if (ts > group.latestTs) {
      group.latestTs = ts;
    }
    group.items.push(snippet);
  }

  const groups = [...groupsMap.values()].sort((a, b) => {
    if (a.latestTs !== b.latestTs) return b.latestTs - a.latestTs;
    if (a.key < b.key) return -1;
    if (a.key > b.key) return 1;
    return 0;
  });

  const lines = [header, ''];
  for (const group of groups) {
    lines.push(`## ${group.heading}`, '');
    const ordered = group.items.slice().sort(compareSnippetsByPosition);
    for (const s of ordered) {
      const title = (s.title || s.sourceTitle || s.id || (isEn ? 'Snippet' : '片段')).trim();
      lines.push(`### ${title}`);
      const anchor = extractMessageAnchor(s);
      if (anchor.role) {
        const roleLabel =
          anchor.role === 'user' ? (isEn ? 'You' : '我') : 'AI';
        lines.push(isEn ? `- Speaker: ${roleLabel}` : `- 说话人：${roleLabel}`);
      }
      const snippetColor = extractSnippetColor(s);
      if (snippetColor) {
        lines.push(isEn ? `- Color: ${snippetColor}` : `- 色标：${snippetColor}`);
      }
      if (s.contextSummary) {
        lines.push(isEn ? `- Context: ${s.contextSummary}` : `- 上下文：${s.contextSummary}`);
      }
      const userTags = extractUserTagsFromSnippet(s);
      if (userTags.length > 0) {
        const formatted = userTags.map((t) => `#${t}`).join(' ');
        lines.push(isEn ? `- Tags: ${formatted}` : `- 标签与位置：${formatted}`);
      }
      const safeUrl = sanitizeMarkdownLinkUrl(s.sourceURL);
      const sourceLabel = (s.sourceTitle || s.sourcePlatform || 'Source').trim();
      if (safeUrl) {
        lines.push(
          isEn
            ? `- Provenance: [${sourceLabel}](${safeUrl})`
            : `- 出处：[${sourceLabel}](${safeUrl})`
        );
      } else if (sourceLabel) {
        lines.push(isEn ? `- Provenance: ${sourceLabel}` : `- 出处：${sourceLabel}`);
      }
      if (typeof s.createdAt === 'string' && s.createdAt.trim()) {
        lines.push(isEn ? `- Created: ${s.createdAt.trim()}` : `- 时间：${s.createdAt.trim()}`);
      }
      lines.push('');
      const verbatim = String(s.verbatimText || '').replace(/\r\n/g, '\n');
      for (const vLine of verbatim.split('\n')) {
        lines.push(`> ${vLine}`);
      }
      if (Array.isArray(s.notes) && s.notes.length > 0) {
        lines.push('');
        lines.push(isEn ? '#### Notes' : '#### 笔记');
        for (const note of s.notes) {
          if (!note || typeof note !== 'object') continue;
          const author = (note.author || (isEn ? 'Note' : '笔记')).trim();
          const content = String(note.content || '').replace(/\r\n/g, '\n').trim();
          if (content) {
            lines.push(`- **${author}**: ${content}`);
          }
        }
      }
      lines.push('');
    }
  }
  return `${lines.join('\n').trimEnd()}\n`;
}

export function exportSnippetsJson(snippets) {
  return {
    schemaVersion: 1,
    exportedAt: new Date().toISOString(),
    snippets: Array.isArray(snippets) ? snippets : [],
  };
}

export function parseImportPayload(raw) {
  let parsed = raw;
  if (typeof raw === 'string') {
    const trimmed = raw.trim();
    if (!trimmed) {
      throw makeValidationError('Import payload is empty');
    }
    try {
      parsed = JSON.parse(trimmed);
    } catch {
      throw makeValidationError('Import payload must be valid JSON');
    }
  }

  let items = null;
  if (Array.isArray(parsed)) {
    items = parsed;
  } else if (parsed && typeof parsed === 'object' && Array.isArray(parsed.snippets)) {
    items = parsed.snippets;
  }

  if (!items) {
    throw makeValidationError('Import payload must be a JSON array or an object with a snippets array');
  }
  if (items.length > MAX_IMPORT_ITEMS) {
    throw makeValidationError(`Import payload exceeds maximum of ${MAX_IMPORT_ITEMS} items`);
  }

  const normalized = [];
  for (let i = 0; i < items.length; i += 1) {
    const item = items[i];
    if (!item || typeof item !== 'object' || Array.isArray(item)) {
      throw makeValidationError(`Import item at index ${i} must be an object`);
    }
    const candidate =
      typeof item.verbatimText === 'string' && item.verbatimText.trim()
        ? item.verbatimText
        : typeof item.text === 'string' && item.text.trim()
          ? item.text
          : typeof item.excerpt === 'string' && item.excerpt.trim()
            ? item.excerpt
            : '';
    if (!candidate.trim()) {
      throw makeValidationError(`Import item at index ${i} must include non-empty text`);
    }
    if (candidate.includes('\0')) {
      throw makeValidationError(`Import item at index ${i} contains invalid NUL bytes`);
    }
    normalized.push({
      ...item,
      verbatimText: candidate,
    });
  }
  return normalized;
}

function makeSnippetDedupKey(snippet) {
  const url = typeof snippet?.sourceURL === 'string' ? snippet.sourceURL.trim() : '';
  const text = typeof snippet?.verbatimText === 'string' ? snippet.verbatimText.trim() : '';
  return `${url}\0${text}`;
}

export async function importSnippets(rawPayload, { existingSnippets = [], createSnippet } = {}) {
  if (typeof createSnippet !== 'function') {
    throw new Error('createSnippet handler is required');
  }
  const items = parseImportPayload(rawPayload);
  const seenIds = new Set();
  const seenKeys = new Set();

  for (const existing of Array.isArray(existingSnippets) ? existingSnippets : []) {
    if (!existing || typeof existing !== 'object') continue;
    if (typeof existing.id === 'string' && existing.id.trim()) {
      seenIds.add(existing.id.trim());
    }
    const key = makeSnippetDedupKey(existing);
    if (key.length > 1) {
      seenKeys.add(key);
    }
  }

  let imported = 0;
  let skipped = 0;
  const createdIds = [];
  const errors = [];

  for (let i = 0; i < items.length; i += 1) {
    const item = items[i];
    const itemId = typeof item.id === 'string' ? item.id.trim() : '';
    const dedupKey = makeSnippetDedupKey(item);
    if ((itemId && seenIds.has(itemId)) || seenKeys.has(dedupKey)) {
      skipped += 1;
      continue;
    }

    const tags = extractUserTagsFromSnippet(item);
    const keywords = Array.isArray(item.keywords)
      ? item.keywords.filter((k) => typeof k === 'string' && k.trim()).map((k) => k.trim())
      : typeof item.keywords === 'string'
        ? item.keywords.split(',').map((k) => k.trim()).filter(Boolean)
        : [];

    const createInput = {
      text: item.verbatimText,
    };
    if (typeof item.title === 'string' && item.title.trim()) createInput.title = item.title;
    if (typeof item.sessionTopic === 'string' && item.sessionTopic.trim()) {
      createInput.sessionTopic = item.sessionTopic;
    }
    if (typeof item.contextSummary === 'string' && item.contextSummary.trim()) {
      createInput.contextSummary = item.contextSummary;
    }
    if (keywords.length > 0) createInput.keywords = keywords;
    if (tags.length > 0) createInput.tags = tags;
    const itemColor = extractSnippetColor(item);
    if (itemColor) createInput.color = itemColor;
    if (typeof item.sourcePlatform === 'string' && item.sourcePlatform.trim()) {
      createInput.sourcePlatform = item.sourcePlatform;
    }
    if (typeof item.sourceTitle === 'string' && item.sourceTitle.trim()) {
      createInput.sourceTitle = item.sourceTitle;
    }
    if (typeof item.sourceURL === 'string' && item.sourceURL.trim()) {
      createInput.sourceURL = item.sourceURL;
    }
    const anchor = extractMessageAnchor(item);
    const stepIndex = anchor.stepIndex ?? normalizeNonNegativeInt(item.stepIndex);
    const turnIndex = anchor.turnIndex ?? normalizeNonNegativeInt(item.turnIndex);
    const role = anchor.role ?? normalizeMessageRole(item.role);
    if (stepIndex !== undefined) createInput.stepIndex = stepIndex;
    if (turnIndex !== undefined) createInput.turnIndex = turnIndex;
    if (role !== undefined) createInput.role = role;

    try {
      const created = await createSnippet(createInput);
      imported += 1;
      if (created && typeof created.id === 'string' && created.id.trim()) {
        const createdId = created.id.trim();
        createdIds.push(createdId);
        seenIds.add(createdId);
      }
      if (itemId) seenIds.add(itemId);
      seenKeys.add(dedupKey);
    } catch (err) {
      if (isReadOnlyError(err)) {
        throw err;
      }
      errors.push({
        index: i,
        ...(itemId ? { id: itemId } : {}),
        error: err?.message || 'Failed to import snippet',
      });
    }
  }

  return { imported, skipped, createdIds, errors };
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

function normalizePlacesResult(parsed) {
  if (Array.isArray(parsed)) {
    return {
      places: parsed,
      resolution: { localOnly: {} },
    };
  }
  if (parsed && typeof parsed === 'object') {
    return {
      places: Array.isArray(parsed.places) ? parsed.places : [],
      resolution: parsed.resolution ?? null,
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
  spawnImpl = spawn,
  now = () => Date.now(),
} = {}) {
  const resolvedDataDir = resolveDataDir({ cliDataDir: dataDir, env });
  const resolvedCliBin = resolveCliBin({ cliBin, dataDir: resolvedDataDir, env });

  const buildChildEnv = () => {
    const childEnv = {
      ...env,
      CODING_REWIND_DATA_DIR: resolvedDataDir,
    };
    for (const secretKey of SIDECAR_SECRET_ENV_KEYS) {
      delete childEnv[secretKey];
    }
    return childEnv;
  };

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

  const runCliWithStdin = (args, stdinText) =>
    new Promise((resolve, reject) => {
      const child = spawnImpl(resolvedCliBin, args, {
        env: buildChildEnv(),
        stdio: ['pipe', 'pipe', 'pipe'],
      });

      const stdoutChunks = [];
      const stderrChunks = [];
      let stdoutBytes = 0;
      let stderrBytes = 0;
      let settled = false;

      const finishError = (err) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        reject(err);
      };

      const finishOk = (value) => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        resolve(value);
      };

      const timer = setTimeout(() => {
        try {
          child.kill('SIGTERM');
        } catch {
        }
        const err = new Error(`coding-rewind CLI timed out after ${timeoutMs}ms`);
        err.code = 'ETIMEDOUT';
        finishError(err);
      }, timeoutMs);
      if (typeof timer.unref === 'function') timer.unref();

      child.on('error', (err) => {
        finishError(err);
      });

      if (child.stdout) {
        child.stdout.on('data', (chunk) => {
          const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), 'utf8');
          stdoutBytes += buf.length;
          if (stdoutBytes > maxBuffer) {
            try {
              child.kill('SIGTERM');
            } catch {
            }
            const err = new Error('coding-rewind CLI stdout exceeded maxBuffer');
            err.code = 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER';
            finishError(err);
            return;
          }
          stdoutChunks.push(buf);
        });
      }

      if (child.stderr) {
        child.stderr.on('data', (chunk) => {
          const buf = Buffer.isBuffer(chunk) ? chunk : Buffer.from(String(chunk), 'utf8');
          stderrBytes += buf.length;
          if (stderrBytes > maxBuffer) {
            try {
              child.kill('SIGTERM');
            } catch {
            }
            const err = new Error('coding-rewind CLI stderr exceeded maxBuffer');
            err.code = 'ERR_CHILD_PROCESS_STDIO_MAXBUFFER';
            finishError(err);
            return;
          }
          stderrChunks.push(buf);
        });
      }

      child.on('close', (code, signal) => {
        if (settled) return;
        const stdoutText = Buffer.concat(stdoutChunks).toString('utf8');
        const stderrText = Buffer.concat(stderrChunks).toString('utf8');
        if (code !== 0) {
          const msg =
            stderrText.trim() ||
            stdoutText.trim() ||
            `coding-rewind CLI exited with code ${code ?? signal}`;
          const err = new Error(msg);
          err.code = code;
          err.signal = signal;
          err.stdout = stdoutText;
          err.stderr = stderrText;
          finishError(err);
          return;
        }
        const trimmed = stdoutText.trim();
        if (!trimmed) {
          finishError(new Error('Empty output from coding-rewind CLI'));
          return;
        }
        try {
          finishOk(JSON.parse(trimmed));
        } catch {
          finishError(new Error('Invalid JSON payload from coding-rewind CLI'));
        }
      });

      if (child.stdin) {
        child.stdin.on('error', () => {});
        child.stdin.end(Buffer.from(String(stdinText ?? ''), 'utf8'));
      }
    });

  const isReadOnly = () => resolveAIAccessMode(resolvedDataDir, env) === 'read_only';

  const listSnippets = async ({ window = '72h', status, source, place, unplaced = false, color, limit } = {}) => {
    const winArg = typeof window === 'string' && window.trim() ? window.trim() : '72h';
    const filterArgs = buildQueryFilterArgs({
      window: winArg,
      status,
      source,
      place,
      unplaced,
      color,
      limit,
    });
    const parsed = await runCliJson(['list', ...filterArgs, '--json']);
    return normalizeQueryResult(parsed);
  };

  const searchSnippets = async (query, { window, status, source, place, unplaced = false, color, limit } = {}) => {
    const q = String(query ?? '').trim();
    if (!q) {
      return listSnippets({ window, status, source, place, unplaced, color, limit });
    }
    const filterArgs = buildQueryFilterArgs({
      window,
      status,
      source,
      place,
      unplaced,
      color,
      limit,
    });
    const args = q.startsWith('-')
      ? ['search', ...filterArgs, '--json', '--', q]
      : ['search', q, ...filterArgs, '--json'];
    const parsed = await runCliJson(args);
    return normalizeQueryResult(parsed);
  };

  const getSnippet = async (id, { includeContext = true } = {}) => {
    const trimmedId = normalizeSnippetId(id);
    const args = includeContext === false
      ? ['get', trimmedId, '--no-context', '--json']
      : ['get', trimmedId, '--json'];
    return runCliJson(args);
  };

  const listPlaces = async ({ includeArchived = false } = {}) => {
    const args = includeArchived ? ['place', 'list', '--all', '--json'] : ['place', 'list', '--json'];
    const parsed = await runCliJson(args);
    return normalizePlacesResult(parsed);
  };

  const updateSnippet = async (id, patch) => {
    const args = buildUpdateArgs(id, patch);
    return runCliJson(args);
  };

  const appendNote = async (id, { text, author } = {}) => {
    const normId = normalizeSnippetId(id);
    const noteText = typeof text === 'string' ? text : '';
    if (!noteText.trim()) {
      throw makeValidationError('Note text is required');
    }
    if (noteText.includes('\0')) {
      throw makeValidationError('Note text must not contain NUL bytes');
    }
    const args = ['note', normId, '--stdin'];
    if (author !== undefined && author !== null && String(author).trim()) {
      const cleanAuthor = normalizeOptionalSingleLine(String(author), 'author');
      if (cleanAuthor) {
        args.push(`--author=${cleanAuthor}`);
      }
    }
    args.push('--json');
    return runCliWithStdin(args, noteText);
  };

  const archiveSnippet = async (id) => {
    const normId = normalizeSnippetId(id);
    return runCliJson(['archive', normId, '--json']);
  };

  const deleteSnippet = async (id) => {
    const normId = normalizeSnippetId(id);
    return runCliJson(['delete', normId, '--json']);
  };

  const createSnippet = async (input) => {
    const { args, stdinText } = buildCreateArgs(input);
    return runCliWithStdin(args, stdinText);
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
    isReadOnly,
    listSnippets,
    searchSnippets,
    getSnippet,
    listPlaces,
    updateSnippet,
    appendNote,
    archiveSnippet,
    deleteSnippet,
    createSnippet,
    launchNewConversation,
  };
}
