// SPDX-License-Identifier: MIT

import "./i18n.js";
import { closeUnbalancedCodeFence } from "./extractors.mjs";

export const CLIP_ID_PATTERN = /^[a-zA-Z0-9]([a-zA-Z0-9-]{0,34}[a-zA-Z0-9])?$/;
export const MAX_OUTBOX_ITEMS = 50;
export const MAX_DEAD_LETTER_ITEMS = 50;
export const MAX_CONTEXT_COMMENT_BYTES = 7680;
export const VALID_COLORS = Object.freeze(["amber", "blue", "green", "purple", "rose"]);
export const VALID_ROLES = Object.freeze(["question", "claim", "evidence", "decision"]);

const COLOR_TAG_PREFIX = "color/";
const ROLE_TAG_PREFIX = "role/";
const VALID_COLOR_SET = new Set(VALID_COLORS);
const VALID_ROLE_SET = new Set(VALID_ROLES);
const UTF8_ENCODER = new TextEncoder();

const CAPTURE_TAG_EDGE_SPACE = /^[\p{White_Space}\u200B]+|[\p{White_Space}\u200B]+$/gu;
const RESERVED_CAPTURE_TAG = /^(?:rewind|source|project|topic|person|color|role)(?:\/|$)/i;
const DEFAULT_CAPTURE_PREFERENCES = normalizeCapturePreferences();

export function normalizeSnippetColor(value) {
  if (typeof value !== "string") return "";
  const cleaned = value.replace(/\0/g, "").trim().replace(/^#+/, "").toLowerCase();
  const candidate = cleaned.startsWith(COLOR_TAG_PREFIX)
    ? cleaned.slice(COLOR_TAG_PREFIX.length)
    : cleaned;
  return VALID_COLOR_SET.has(candidate) ? candidate : "";
}

export function normalizeSnippetRole(value) {
  if (typeof value !== "string") return "";
  const cleaned = value.replace(/\0/g, "").trim().replace(/^#+/, "").toLowerCase();
  const candidate = cleaned.startsWith(ROLE_TAG_PREFIX)
    ? cleaned.slice(ROLE_TAG_PREFIX.length)
    : cleaned;
  return VALID_ROLE_SET.has(candidate) ? candidate : "";
}

export function parseCaptureTags(input) {
  const tokens = typeof input === "string" ? input.split(/[,\r\n]+/) : input;
  const tags = [];
  const seen = new Set();
  let hasInvalidTag = false;
  for (const token of Array.isArray(tokens) ? tokens : []) {
    if (typeof token !== "string") {
      hasInvalidTag = true;
      continue;
    }
    const trimmed = token.replace(/\0/g, "").replace(CAPTURE_TAG_EDGE_SPACE, "");
    if (!trimmed) continue;
    const tag = trimmed.replace(/^#+/, "");
    if (!tag || /[\p{White_Space}\p{Cc}\p{Cf}]/u.test(tag) || RESERVED_CAPTURE_TAG.test(tag)) {
      hasInvalidTag = true;
      continue;
    }
    const key = tag.toLowerCase();
    if (!seen.has(key)) {
      seen.add(key);
      tags.push(tag);
    }
  }
  return { tags, hasInvalidTag };
}

export function normalizeCapturePreferences(raw) {
  return Object.freeze({
    defaultTags: Object.freeze(parseCaptureTags(raw?.defaultTags).tags),
    includeContext: raw?.includeContext === undefined || raw.includeContext === true,
    enrichWithAI: raw?.enrichWithAI === undefined || raw.enrichWithAI === true
  });
}

export function getToastMessages(locale = "auto") {
  const i18n = globalThis.CodingRewindI18n;
  const resolved = i18n.resolveLocale(locale);
  return Object.freeze({
    SAVED: i18n.t(resolved, "toastSaved"),
    QUEUED: i18n.t(resolved, "toastQueued"),
    UNCONFIGURED: i18n.t(resolved, "toastUnconfigured")
  });
}

const ALPHANUM = "abcdefghijklmnopqrstuvwxyz0123456789";

export function generateClipId(nowMs = Date.now(), randomFn = Math.random) {
  const ts = Math.max(0, Math.floor(Number(nowMs) || Date.now())).toString(10);
  let suffix = "";
  for (let i = 0; i < 8; i += 1) {
    const idx = Math.floor(randomFn() * ALPHANUM.length) % ALPHANUM.length;
    suffix += ALPHANUM[idx];
  }
  const clipId = `rw-${ts}-${suffix}`.slice(0, 32);
  if (!CLIP_ID_PATTERN.test(clipId)) {
    throw new Error(`Invalid generated clipId: ${clipId}`);
  }
  return clipId;
}

function isLoopbackMemosHostname(hostname) {
  const h = String(hostname || "").toLowerCase();
  if (!h) return false;
  if (h === "localhost" || h === "localhost." || h.endsWith(".localhost") || h.endsWith(".localhost.")) {
    return true;
  }
  if (h === "[::1]") {
    return true;
  }
  return /^127(?:\.(?:25[0-5]|2[0-4]\d|1?\d?\d)){3}$/.test(h);
}

export function normalizeMemosBaseUrl(rawUrl) {
  if (!rawUrl || typeof rawUrl !== "string") return "";
  const trimmed = rawUrl.trim();
  if (!trimmed) return "";
  try {
    const parsed = new URL(trimmed);
    if (parsed.username || parsed.password) {
      return "";
    }
    if (parsed.protocol === "https:") {
      if (!parsed.hostname) return "";
    } else if (parsed.protocol === "http:") {
      if (!isLoopbackMemosHostname(parsed.hostname)) {
        return "";
      }
    } else {
      return "";
    }
    const cleanPath = parsed.pathname
      .replace(/\/+$/, "")
      .replace(/\/api(?:\/v1)?(?:\/memos)?$/i, "");
    return `${parsed.origin}${cleanPath}`;
  } catch {
    return "";
  }
}

export function normalizePlatform(rawPlatform) {
  const p = String(rawPlatform || "").trim().toLowerCase();
  if (p === "chatgpt" || p === "claude" || p === "gemini" || p === "web") {
    return p;
  }
  return "web";
}

export function hasClipContext(clip = {}) {
  const hasExplicitPlatform =
    clip && clip.sourcePlatform !== undefined && clip.sourcePlatform !== null && String(clip.sourcePlatform).trim() !== "";
  const platform = hasExplicitPlatform ? normalizePlatform(clip.sourcePlatform) : null;
  const allowSessionOpening = platform === null || platform !== "web";
  const allowPageLead = platform === null || platform === "web";
  return Boolean(
    (clip.sessionId && String(clip.sessionId).trim()) ||
    (allowSessionOpening && clip.sessionOpening && String(clip.sessionOpening).trim()) ||
    (allowPageLead && clip.pageLead && String(clip.pageLead).trim()) ||
    (clip.prompt && String(clip.prompt).trim()) ||
    (clip.recentTurns && String(clip.recentTurns).trim())
  );
}

function cleanSingleLine(value) {
  return String(value || "").replace(/\s+/g, " ").trim();
}

function escapeMarkdownLinkLabel(label) {
  return cleanSingleLine(label)
    .replace(/\\/g, "\\\\")
    .replace(/\[/g, "\\[")
    .replace(/\]/g, "\\]");
}

const ALLOWED_SOURCE_PROTOCOLS = new Set(["http:", "https:", "file:", "conversation:"]);

function sanitizeMarkdownUrl(rawUrl) {
  const cleaned = String(rawUrl || "")
    .replace(/[\u0000-\u001f\u007f-\u009f]+/g, "")
    .trim();
  if (!cleaned) return "";
  try {
    const parsed = new URL(cleaned);
    const protocol = parsed.protocol.toLowerCase();
    if (!ALLOWED_SOURCE_PROTOCOLS.has(protocol)) {
      return "";
    }
    if (protocol === "file:") {
      const host = parsed.hostname.toLowerCase();
      const lower = cleaned.toLowerCase();
      if (
        (host && host !== "localhost") ||
        (!lower.startsWith("file:///") && !lower.startsWith("file://localhost/")) ||
        !parsed.pathname
      ) {
        return "";
      }
    } else if (protocol === "conversation:") {
      const rest = cleaned.slice("conversation:".length).replace(/^\/+|\/+$/g, "");
      if (!rest) return "";
    } else if (!parsed.hostname) {
      return "";
    }
  } catch {
    return "";
  }
  return cleaned
    .replace(/\s+/g, "%20")
    .replace(/\(/g, "%28")
    .replace(/\)/g, "%29");
}

function formatUtcIso(createdAt) {
  const date = createdAt instanceof Date
    ? createdAt
    : createdAt
      ? new Date(createdAt)
      : new Date();
  const validDate = Number.isNaN(date.getTime()) ? new Date() : date;
  return validDate.toISOString().replace(/\.\d{3}Z$/, "Z");
}

function utf8ByteLength(text) {
  return UTF8_ENCODER.encode(String(text ?? "")).byteLength;
}

function snapToCodePointBoundary(str, idx) {
  let end = Math.max(0, Math.min(idx, str.length));
  if (end > 0 && end < str.length) {
    const prev = str.charCodeAt(end - 1);
    const next = str.charCodeAt(end);
    if (prev >= 0xd800 && prev <= 0xdbff && next >= 0xdc00 && next <= 0xdfff) {
      end -= 1;
    }
  }
  return end;
}

function closeUnbalancedTurnCodeFence(text) {
  if (!text || typeof text !== "string") return "";
  let active = null;
  for (const rawLine of text.replace(/\r\n?/g, "\n").split("\n")) {
    const line = !active ? rawLine.replace(/^(?:User|Assistant):[ \t]*/i, "") : rawLine;
    const match = line.match(/^ {0,3}(`{3,}|~{3,})(.*)$/);
    if (!match) continue;
    const char = match[1][0];
    const length = match[1].length;
    const remainder = match[2];
    if (!active) {
      if (char === "`" && remainder.includes("`")) continue;
      active = { char, length };
    } else if (char === active.char && length >= active.length && /^[ \t]*$/.test(remainder)) {
      active = null;
    }
  }
  return active ? `${text}\n${active.char.repeat(active.length)}` : text;
}

function truncateUtf8ToByteBudget(text, maxBytes, { suffix = "…", closeFence = false } = {}) {
  const input = String(text ?? "");
  if (!input || maxBytes <= 0) return "";
  const applyFenceClose = (val) => {
    if (closeFence === "turns") return closeUnbalancedTurnCodeFence(val);
    if (closeFence) return closeUnbalancedCodeFence(val);
    return val;
  };
  const full = applyFenceClose(input);
  if (utf8ByteLength(full) <= maxBytes) return full;

  const formatCandidate = (endIdx, activeSuffix) => {
    const safeEnd = snapToCodePointBoundary(input, endIdx);
    const base = input.slice(0, safeEnd).trimEnd();
    if (!base) return "";
    const withSuffix = activeSuffix ? `${base}${activeSuffix}` : base;
    return applyFenceClose(withSuffix);
  };

  for (const activeSuffix of suffix ? [suffix, ""] : [""]) {
    let low = 1;
    let high = input.length;
    let best = "";
    while (low <= high) {
      const mid = Math.floor((low + high) / 2);
      const candidate = formatCandidate(mid, activeSuffix);
      if (!candidate) {
        low = mid + 1;
        continue;
      }
      if (utf8ByteLength(candidate) <= maxBytes) {
        best = candidate;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    if (best) return best;
  }
  return "";
}

function assembleContextComment({ sessionTitle, sessionId, prompt, leadKind, leadText, recentTurns }) {
  const headerLines = ["<!-- rewind-context-v1 -->"];
  if (sessionTitle) headerLines.push(`Session Title: ${sessionTitle}`);
  if (sessionId) headerLines.push(`Session ID: ${sessionId}`);
  if (prompt) headerLines.push(`Prompt: ${prompt}`);
  const sections = [headerLines.join("\n")];
  if (leadKind && leadText) sections.push(`${leadKind}\n${leadText}`);
  if (recentTurns) sections.push(`### Recent Turns\n${recentTurns}`);
  return sections.join("\n\n");
}

function formatContextComment(clip, platform, sessionTitle, maxBytes = MAX_CONTEXT_COMMENT_BYTES) {
  let title = cleanSingleLine(sessionTitle);
  let sessionId = cleanSingleLine(clip?.sessionId);
  let prompt = closeUnbalancedCodeFence(String(clip?.prompt || "").trim());
  const pageLead = platform === "web" ? closeUnbalancedCodeFence(String(clip?.pageLead || "").trim()) : "";
  const sessionOpening = platform === "web" ? "" : closeUnbalancedCodeFence(String(clip?.sessionOpening || "").trim());
  const leadKind = sessionOpening ? "### Session Opening" : (pageLead ? "### Page Lead" : "");
  let leadText = sessionOpening || pageLead;
  let recentTurns = String(clip?.recentTurns || "").trim();
  if (!hasClipContext({ sessionId, sessionOpening, pageLead, prompt, recentTurns })) return null;

  let content = assembleContextComment({ sessionTitle: title, sessionId, prompt, leadKind, leadText, recentTurns });
  if (utf8ByteLength(content) <= maxBytes) {
    return { content, visibility: "PRIVATE" };
  }

  // 1. Truncate Recent Turns first while keeping header, Prompt, and Session Opening / Page Lead intact.
  if (recentTurns) {
    const withoutTurns = assembleContextComment({
      sessionTitle: title,
      sessionId,
      prompt,
      leadKind,
      leadText,
      recentTurns: ""
    });
    const avail = maxBytes - utf8ByteLength(withoutTurns) - utf8ByteLength("\n\n### Recent Turns\n");
    recentTurns = avail >= 16 ? truncateUtf8ToByteBudget(recentTurns, avail, { closeFence: "turns" }) : "";
    content = assembleContextComment({ sessionTitle: title, sessionId, prompt, leadKind, leadText, recentTurns });
    if (utf8ByteLength(content) <= maxBytes) {
      return { content, visibility: "PRIVATE" };
    }
    recentTurns = "";
  }

  // 2. Truncate Session Opening / Page Lead if still over budget.
  if (leadKind && leadText) {
    const withoutLead = assembleContextComment({
      sessionTitle: title,
      sessionId,
      prompt,
      leadKind: "",
      leadText: "",
      recentTurns: ""
    });
    const avail = maxBytes - utf8ByteLength(withoutLead) - utf8ByteLength(`\n\n${leadKind}\n`);
    leadText = avail >= 16 ? truncateUtf8ToByteBudget(leadText, avail, { closeFence: true }) : "";
    content = assembleContextComment({ sessionTitle: title, sessionId, prompt, leadKind, leadText, recentTurns: "" });
    if (utf8ByteLength(content) <= maxBytes) {
      return { content, visibility: "PRIVATE" };
    }
    leadText = "";
  }

  // 3. Truncate Prompt if still over budget.
  if (prompt) {
    const withoutPrompt = assembleContextComment({
      sessionTitle: title,
      sessionId,
      prompt: "",
      leadKind: "",
      leadText: "",
      recentTurns: ""
    });
    const avail = maxBytes - utf8ByteLength(withoutPrompt) - utf8ByteLength("\nPrompt: ");
    prompt = avail >= 16 ? truncateUtf8ToByteBudget(prompt, avail, { closeFence: true }) : "";
    content = assembleContextComment({
      sessionTitle: title,
      sessionId,
      prompt,
      leadKind: "",
      leadText: "",
      recentTurns: ""
    });
    if (utf8ByteLength(content) <= maxBytes) {
      return { content, visibility: "PRIVATE" };
    }
    prompt = "";
  }

  // 4. Truncate Session Title if still over budget.
  if (title) {
    const withoutTitle = assembleContextComment({
      sessionTitle: "",
      sessionId,
      prompt: "",
      leadKind: "",
      leadText: "",
      recentTurns: ""
    });
    const avail = maxBytes - utf8ByteLength(withoutTitle) - utf8ByteLength("\nSession Title: ");
    title = avail >= 8 ? truncateUtf8ToByteBudget(title, avail) : "";
    content = assembleContextComment({
      sessionTitle: title,
      sessionId,
      prompt: "",
      leadKind: "",
      leadText: "",
      recentTurns: ""
    });
    if (utf8ByteLength(content) <= maxBytes) {
      return { content, visibility: "PRIVATE" };
    }
    title = "";
  }

  // 5. Defensive cap on Session ID and final hard UTF-8 byte ceiling.
  if (sessionId) {
    const avail = maxBytes - utf8ByteLength("<!-- rewind-context-v1 -->\nSession ID: ");
    sessionId = avail >= 4 ? truncateUtf8ToByteBudget(sessionId, avail, { suffix: "" }) : "";
  }
  content = assembleContextComment({
    sessionTitle: title,
    sessionId,
    prompt,
    leadKind: "",
    leadText: "",
    recentTurns: ""
  });
  if (utf8ByteLength(content) > maxBytes) {
    content = truncateUtf8ToByteBudget(content, maxBytes, { suffix: "" });
  }
  return { content, visibility: "PRIVATE" };
}

export function buildMemosWirePayloads(clip, options = {}) {
  const selectedMarkdown = String(clip?.selectedMarkdown ?? "");
  if (!selectedMarkdown.trim()) {
    throw new Error("selectedMarkdown must not be empty");
  }

  const clipId = options.clipId || clip?.clipId || generateClipId(options.nowMs, options.randomFn);
  if (!CLIP_ID_PATTERN.test(clipId)) {
    throw new Error(`clipId violates Memos resource ID format: ${clipId}`);
  }
  const commentId = `${clipId}-ctx`;
  if (!CLIP_ID_PATTERN.test(commentId)) {
    throw new Error(`commentId violates Memos resource ID format: ${commentId}`);
  }

  const platform = normalizePlatform(clip?.sourcePlatform);
  const sessionTitle = cleanSingleLine(clip?.sessionTitle);
  const sourceUrl = sanitizeMarkdownUrl(clip?.sourceUrl);
  const createdAtIso = formatUtcIso(options.createdAt ?? clip?.createdAt);

  const { defaultTags, includeContext, enrichWithAI } = options.capturePreferences
    ? normalizeCapturePreferences(options.capturePreferences)
    : DEFAULT_CAPTURE_PREFERENCES;
  const commentBody = includeContext ? formatContextComment(clip, platform, sessionTitle) : null;
  const color = normalizeSnippetColor(options.color ?? clip?.color);
  const snippetRole = normalizeSnippetRole(options.snippetRole ?? clip?.snippetRole ?? clip?.role);
  const tags = [enrichWithAI ? "#rewind/pending" : "#rewind/ready"];
  if (commentBody && enrichWithAI) tags.push("#rewind/has-ctx");
  tags.push(`#source/${platform}`);
  if (color) tags.push(`#${COLOR_TAG_PREFIX}${color}`);
  if (snippetRole) tags.push(`#${ROLE_TAG_PREFIX}${snippetRole}`);
  tags.push(...defaultTags.map((tag) => `#${tag}`));

  const i18n = globalThis.CodingRewindI18n;
  const resolvedLocale = i18n.resolveLocale(options.locale ?? "auto");
  const fallbackTitle = i18n.t(resolvedLocale, "untitledSession");
  const linkLabel = escapeMarkdownLinkLabel(sessionTitle || fallbackTitle);
  const sourceLine = sourceUrl
    ? `> **Source:** [${linkLabel}](${sourceUrl}) · ${createdAtIso}`
    : `> **Source:** ${linkLabel} · ${createdAtIso}`;

  const memoBody = {
    content: `${tags.join(" ")}\n\n${sourceLine}\n\n${selectedMarkdown}`,
    visibility: "PRIVATE"
  };

  return {
    clipId,
    commentId,
    hasContext: commentBody !== null,
    createdAt: createdAtIso,
    memoPath: `/api/memos?memoId=${encodeURIComponent(clipId)}`,
    memoBody,
    commentBody,
    commentPathForServerId(serverId) {
      if (!serverId) throw new Error("serverId is required for comment path");
      return `/api/memos/${encodeURIComponent(serverId)}/comments?commentId=${encodeURIComponent(commentId)}`;
    }
  };
}

export function parseServerMemoId(memoResponse) {
  const name = memoResponse && typeof memoResponse.name === "string" ? memoResponse.name : "";
  const parts = name.split("/");
  if (parts.length < 2 || parts[0] !== "memos" || !parts[1]) {
    throw new Error(`Unexpected Memos response name: ${name}`);
  }
  return parts[1];
}

export function createOutboxEnvelope(clip, options = {}) {
  const built = buildMemosWirePayloads(clip, options);
  return {
    clipId: built.clipId,
    commentId: built.commentId,
    hasContext: built.hasContext,
    createdAt: built.createdAt,
    memoBody: built.memoBody,
    commentBody: built.commentBody,
    serverId: clip?.serverId || null
  };
}

export function enqueueOutboxItem(existingOutbox, envelope, maxItems = MAX_OUTBOX_ITEMS) {
  const list = Array.isArray(existingOutbox) ? existingOutbox.slice() : [];
  const existingIdx = list.findIndex((item) => item && item.clipId === envelope.clipId);
  if (existingIdx >= 0) {
    list[existingIdx] = envelope;
  } else {
    list.push(envelope);
  }
  if (list.length > maxItems) {
    return list.slice(list.length - maxItems);
  }
  return list;
}

const RESOURCE_EXHAUSTED_RE =
  /resource_exhausted|content\s+(?:is\s+)?too\s+long|content\s+length|exceeds?\s+(?:the\s+)?(?:max(?:imum)?|limit)|max(?:imum)?\s+(?:content\s+)?length/i;

export function isDeterministicQuarantineFailure(status, body = "") {
  if (typeof status !== "number" || status < 400 || status >= 500) return false;
  if (status === 401 || status === 403 || status === 408 || status === 409) return false;
  if (status === 429) {
    return RESOURCE_EXHAUSTED_RE.test(String(body || ""));
  }
  return true;
}

function isRetryableStatus(status, body = "") {
  if (status >= 500 || status === 408) return true;
  if (status === 429) {
    return !RESOURCE_EXHAUSTED_RE.test(String(body || ""));
  }
  return false;
}

async function readResponseErrorBody(resp) {
  if (!resp) return "";
  try {
    if (typeof resp.text === "function") {
      return String(await resp.text());
    }
    if (typeof resp.json === "function") {
      const data = await resp.json();
      return typeof data === "string" ? data : JSON.stringify(data ?? "");
    }
  } catch {}
  return "";
}

function makeDeadLetterRecord(item, result, failedAtIso) {
  const rawReason = String(result?.error || `HTTP ${result?.status ?? "error"}`).trim();
  return {
    ...item,
    serverId: result?.serverId || item?.serverId || null,
    deadLetter: {
      status: typeof result?.status === "number" ? result.status : null,
      reason: rawReason.slice(0, 500),
      failedAt: failedAtIso
    }
  };
}

async function persistDeadLetterItems(storage, records) {
  if (!Array.isArray(records) || records.length === 0) return;
  if (typeof storage?.getDeadLetter !== "function" || typeof storage?.setDeadLetter !== "function") return;
  let merged = await storage.getDeadLetter();
  for (const record of records) {
    merged = enqueueOutboxItem(merged, record, MAX_DEAD_LETTER_ITEMS);
  }
  await storage.setDeadLetter(merged);
}

export function buildAuthHeaders(token, { includeJsonContentType = true } = {}) {
  const headers = includeJsonContentType ? { "Content-Type": "application/json" } : {};
  const cleanToken = String(token || "").trim();
  if (cleanToken) {
    headers.Authorization = `Bearer ${cleanToken}`;
  }
  return headers;
}

export async function deliverEnvelopeToMemos({
  baseUrl,
  token = "",
  envelope,
  fetchImpl = globalThis.fetch
}) {
  const normalizedUrl = normalizeMemosBaseUrl(baseUrl);
  if (!normalizedUrl) {
    return { ok: false, retryable: false, unconfigured: true, serverId: envelope?.serverId || null };
  }

  const headers = buildAuthHeaders(token);
  let serverId = envelope.serverId || null;

  if (!serverId) {
    let memoResp;
    try {
      memoResp = await fetchImpl(
        `${normalizedUrl}/api/memos?memoId=${encodeURIComponent(envelope.clipId)}`,
        {
          method: "POST",
          headers,
          body: JSON.stringify(envelope.memoBody)
        }
      );
    } catch (err) {
      return { ok: false, retryable: true, serverId: null, error: String(err) };
    }

    if (memoResp.status === 409) {
      try {
        const getResp = await fetchImpl(
          `${normalizedUrl}/api/memos/${encodeURIComponent(envelope.clipId)}`,
          { method: "GET", headers }
        );
        if (getResp.ok) {
          try {
            const existingJson = await getResp.json();
            serverId = parseServerMemoId(existingJson);
          } catch (err) {
            return { ok: false, retryable: true, serverId: null, error: String(err) };
          }
        } else {
          serverId = envelope.clipId;
        }
      } catch {
        serverId = envelope.clipId;
      }
    } else if (!memoResp.ok) {
      const errorBody = await readResponseErrorBody(memoResp);
      return {
        ok: false,
        retryable: isRetryableStatus(memoResp.status, errorBody),
        quarantine: isDeterministicQuarantineFailure(memoResp.status, errorBody),
        status: memoResp.status,
        error: errorBody || `HTTP ${memoResp.status}`,
        serverId: null
      };
    } else {
      try {
        const memoJson = await memoResp.json();
        serverId = parseServerMemoId(memoJson);
      } catch (err) {
        return { ok: false, retryable: true, serverId: null, error: String(err) };
      }
    }
  }

  if (envelope.hasContext && envelope.commentBody) {
    let commentResp;
    try {
      commentResp = await fetchImpl(
        `${normalizedUrl}/api/memos/${encodeURIComponent(serverId)}/comments?commentId=${encodeURIComponent(envelope.commentId)}`,
        {
          method: "POST",
          headers,
          body: JSON.stringify(envelope.commentBody)
        }
      );
    } catch (err) {
      return { ok: false, retryable: true, serverId, error: String(err) };
    }

    if (!commentResp.ok && commentResp.status !== 409) {
      const errorBody = await readResponseErrorBody(commentResp);
      return {
        ok: false,
        retryable: isRetryableStatus(commentResp.status, errorBody),
        quarantine: isDeterministicQuarantineFailure(commentResp.status, errorBody),
        status: commentResp.status,
        error: errorBody || `HTTP ${commentResp.status}`,
        serverId
      };
    }
  }

  return { ok: true, retryable: false, serverId, clipId: envelope.clipId };
}

export async function flushOutbox({
  baseUrl,
  token = "",
  storage,
  fetchImpl = globalThis.fetch,
  nowMs
}) {
  const normalizedUrl = normalizeMemosBaseUrl(baseUrl);
  const current = await storage.getOutbox();
  if (!normalizedUrl || !Array.isArray(current) || current.length === 0) {
    return { flushed: 0, remaining: Array.isArray(current) ? current.length : 0 };
  }

  const remaining = [];
  const deadLetters = [];
  let flushed = 0;
  let quarantined = 0;
  let haltFlush = false;

  for (const item of current) {
    if (haltFlush) {
      remaining.push(item);
      continue;
    }
    const result = await deliverEnvelopeToMemos({
      baseUrl: normalizedUrl,
      token,
      envelope: item,
      fetchImpl
    });
    if (result.ok) {
      flushed += 1;
    } else if (result.quarantine) {
      deadLetters.push(makeDeadLetterRecord(item, result, formatUtcIso(nowMs)));
      quarantined += 1;
    } else {
      remaining.push({ ...item, serverId: result.serverId || item.serverId || null });
      haltFlush = true;
    }
  }

  if (deadLetters.length > 0) {
    await persistDeadLetterItems(storage, deadLetters);
  }
  await storage.setOutbox(remaining.slice(-MAX_OUTBOX_ITEMS));
  const summary = { flushed, remaining: Math.min(remaining.length, MAX_OUTBOX_ITEMS) };
  if (quarantined > 0) {
    summary.quarantined = quarantined;
  }
  return summary;
}

export async function saveClipWithOutbox({
  clip,
  baseUrl,
  token = "",
  storage,
  fetchImpl = globalThis.fetch,
  nowMs,
  randomFn,
  locale = "auto",
  capturePreferences,
  maximumMemoBytes
}) {
  const toasts = getToastMessages(locale);
  const envelope = createOutboxEnvelope(clip, { nowMs, randomFn, locale, capturePreferences });
  if (maximumMemoBytes !== undefined && new TextEncoder().encode(envelope.memoBody.content).byteLength > maximumMemoBytes) {
    const i18n = globalThis.CodingRewindI18n;
    return { status: "error", queued: false, toast: i18n.t(i18n.resolveLocale(locale), "toastPageReadingTooLarge") };
  }
  const normalizedUrl = normalizeMemosBaseUrl(baseUrl);

  if (!normalizedUrl) {
    const updated = enqueueOutboxItem(await storage.getOutbox(), envelope);
    await storage.setOutbox(updated);
    return {
      status: "unconfigured",
      toast: toasts.UNCONFIGURED,
      clipId: envelope.clipId,
      queued: true,
      outboxSize: updated.length
    };
  }

  await flushOutbox({ baseUrl: normalizedUrl, token, storage, fetchImpl, nowMs });

  const delivery = await deliverEnvelopeToMemos({
    baseUrl: normalizedUrl,
    token,
    envelope,
    fetchImpl
  });

  if (delivery.ok) {
    return {
      status: "saved",
      toast: toasts.SAVED,
      clipId: envelope.clipId,
      serverId: delivery.serverId,
      queued: false
    };
  }

  if (delivery.quarantine) {
    await persistDeadLetterItems(storage, [makeDeadLetterRecord(envelope, delivery, formatUtcIso(nowMs))]);
    const i18n = globalThis.CodingRewindI18n;
    const resolvedLocale = i18n.resolveLocale(locale);
    const toastKey = delivery.status === 413 || delivery.status === 429
      ? "toastPageReadingTooLarge"
      : "toastSaveUnconfirmedError";
    return {
      status: "error",
      queued: false,
      quarantined: true,
      clipId: envelope.clipId,
      statusCode: delivery.status,
      toast: i18n.t(resolvedLocale, toastKey)
    };
  }

  const updatedEnvelope = { ...envelope, serverId: delivery.serverId || null };
  const updated = enqueueOutboxItem(await storage.getOutbox(), updatedEnvelope);
  await storage.setOutbox(updated);

  if (!delivery.retryable && (delivery.status === 401 || delivery.status === 403)) {
    return {
      status: "unconfigured",
      toast: toasts.UNCONFIGURED,
      clipId: envelope.clipId,
      queued: true,
      outboxSize: updated.length
    };
  }

  return {
    status: "queued",
    toast: toasts.QUEUED,
    clipId: envelope.clipId,
    queued: true,
    outboxSize: updated.length
  };
}
