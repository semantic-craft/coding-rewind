import { createHash } from "node:crypto";
import type {
  ExtractedWebArticle,
  ExtractedXPost,
  IngestSourcePlatform,
  ProjectCatalogEntry,
  RewindClip,
  RewindNote,
} from "./types.js";

const MAX_MEMOS_PAGES = 10_000;
const MAX_COMMENT_PAGES = 1_000;
const PLACE_TAG = "#rewind/place";
const NOTE_MARKER = "<!-- rewind-note-v1 -->";
const CONTEXT_MARKER = "<!-- rewind-context-v1 -->";
const MAX_PLACE_SLUG_LENGTH = 28;
const PLACE_REF_RE = /^(?:project|topic|person)\/[a-z0-9]+(?:-[a-z0-9]+)*$/;
export const MEMO_ID_PATTERN = /^[a-zA-Z0-9]([a-zA-Z0-9-]{0,34}[a-zA-Z0-9])?$/;
export const VALID_COLORS = Object.freeze(["amber", "blue", "green", "purple", "rose"] as const);
const VALID_COLOR_SET = new Set<string>(VALID_COLORS);
const COLOR_TAG_PREFIX = "color/";
const ROLE_TAG_PREFIX = "role/";
const LINK_LINE_RE = /^> \*\*Link:\*\*[ \t]+(?:supports|contradicts|answers|supersedes|derives-from)[ \t]+`[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,34}[a-zA-Z0-9])?`(?:[ \t]+·.*)?$/;

export interface MemosBridgeOptions {
  baseUrl: string;
  token: string;
  fetchFn?: typeof fetch;
}

export interface SaveXClipInput {
  memoId: string;
  sourcePlatform?: IngestSourcePlatform;
  verbatimBody: string;
  sourceTitle: string;
  sourceUrl: string;
  title?: string;
  sessionTopic?: string;
  contextSummary?: string;
  keywords?: string[];
  places?: string[];
  tags?: string[];
  color?: string | null;
  analysisNote?: string;
  /** Only a journalled mobile ingest supplies these. Ordinary comments stay independent. */
  beforeWrite?: () => void;
  receipt?: { noteId: string; claim: (memoId: string) => void };
  analysisAuthor?: string;
  ready?: boolean;
}

export interface UpdateClipInput {
  addPlaces?: string[];
  removePlaces?: string[];
  addTags?: string[];
  removeTags?: string[];
  color?: string | null;
  clearColor?: boolean;
  archive?: boolean;
  unarchive?: boolean;
  title?: string;
  contextSummary?: string;
  keywords?: string[];
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value && typeof value === "object" && !Array.isArray(value));
}

function asString(value: unknown): string {
  return typeof value === "string" ? value : "";
}

function sanitizeHeaderLine(raw: string, fallback: string, maxLen: number): string {
  const cleaned = raw
    .replace(/[\x00-\x1f\x7f]/g, " ")
    .replace(/<!--|-->/g, "")
    .replace(/\s+/g, " ")
    .trim();
  const sliced = cleaned.slice(0, maxLen).trim();
  return sliced || fallback;
}

function normalizeTagToken(raw: string): string | null {
  const cleaned = raw.trim().replace(/^#+/, "").toLowerCase();
  if (!cleaned || /[\s/]$/.test(cleaned) || /[\x00-\x1f\x7f\s]/.test(cleaned)) return null;
  return `#${cleaned}`;
}

export function normalizePlaceRef(raw: string): string | null {
  const cleaned = raw.trim().replace(/^#+/, "").toLowerCase();
  if (!PLACE_REF_RE.test(cleaned)) return null;
  const slug = cleaned.split("/", 2)[1] ?? "";
  if (slug.length > MAX_PLACE_SLUG_LENGTH) return null;
  return cleaned;
}

export function formatExtractedPostAsVerbatimMarkdown(post: ExtractedXPost): string {
  const sections: string[] = [];

  if (post.article) {
    sections.push(`# ${post.article.title}\n\n${post.article.markdown}`.trim());
    if (post.text && !post.article.markdown.includes(post.text.slice(0, 60))) {
      sections.push(`> **Post Intro (@${post.authorHandle}):**\n> ${post.text.replace(/\n/g, "\n> ")}`);
    }
  } else if (post.thread.length > 1) {
    const threadLines = post.thread.map((item, idx) => `### ${idx + 1}. @${item.authorHandle}\n\n${item.text}`);
    sections.push(threadLines.join("\n\n---\n\n"));
  } else {
    sections.push(post.text || "(Empty post text)");
  }

  if (post.quotedPost) {
    const q = post.quotedPost;
    sections.push(
      `> **Quoted @${q.authorHandle}** ([link](${q.url})):\n> ${q.text.replace(/\n/g, "\n> ")}`,
    );
  }

  if (post.replies.length > 0) {
    const replyMd = post.replies
      .slice(0, 10)
      .map((r) => `- **@${r.authorHandle}**: ${r.text.replace(/\n+/g, " ")}`)
      .join("\n");
    sections.push(`### Notable Replies\n\n${replyMd}`);
  }

  if (post.media.length > 0) {
    const mediaMd = post.media
      .map((m, i) => `- Media ${i + 1} (${m.type}): ${m.url}${m.altText ? ` — ${m.altText}` : ""}`)
      .join("\n");
    sections.push(`### Media\n\n${mediaMd}`);
  }

  if (post.expandedLinks.length > 0) {
    const linkBlocks: string[] = [];
    for (const link of post.expandedLinks) {
      if (link.github) {
        const gh = link.github;
        const header = `- **GitHub: [${gh.fullName}](${link.resolvedUrl})** (★ ${gh.stars}${gh.language ? ` · ${gh.language}` : ""})`;
        const desc = gh.description ? `\n  ${gh.description}` : "";
        const readme = gh.readmeExcerpt
          ? `\n\n  <details><summary>README excerpt</summary>\n\n  ${gh.readmeExcerpt.slice(0, 1200).replace(/\n/g, "\n  ")}\n\n  </details>`
          : "";
        linkBlocks.push(`${header}${desc}${readme}`);
      } else if (link.summary) {
        linkBlocks.push(`- **[${link.title || link.resolvedUrl}](${link.resolvedUrl})**\n  ${link.summary.slice(0, 800).replace(/\n+/g, " ")}`);
      } else {
        linkBlocks.push(`- ${link.resolvedUrl}`);
      }
    }
    sections.push(`### Expanded Links\n\n${linkBlocks.join("\n\n")}`);
  }

  return sections.join("\n\n").trim();
}

export function formatExtractedWebArticleAsVerbatimMarkdown(article: ExtractedWebArticle): string {
  const sections: string[] = [];
  const heading = `# ${article.title.trim() || article.url}`;
  const metaParts: string[] = [];
  if (article.sourcePlatform === "wechat" && article.accountName) {
    metaParts.push(`公众号：${article.accountName}`);
  } else if (article.siteName) {
    metaParts.push(`来源：${article.siteName}`);
  }
  if (article.authorName) metaParts.push(`作者：${article.authorName}`);
  if (article.publishedAt) metaParts.push(`发布时间：${article.publishedAt}`);

  const body = article.markdown.trim();
  const bodyStartsWithHeading = /^#\s+/.test(body);
  const metaLine = metaParts.length > 0 ? `> ${metaParts.join(" · ")}` : "";
  if (bodyStartsWithHeading) {
    sections.push(metaLine ? `${metaLine}\n\n${body}` : body);
  } else {
    sections.push([heading, metaLine, body].filter(Boolean).join("\n\n"));
  }

  const missingMedia = article.media.filter((m) => !body.includes(m.url));
  if (missingMedia.length > 0) {
    const mediaMd = missingMedia
      .map((m, i) => `- Media ${i + 1} (${m.type}): ${m.url}${m.altText ? ` — ${m.altText}` : ""}`)
      .join("\n");
    sections.push(`### Media\n\n${mediaMd}`);
  }

  return sections.join("\n\n").trim();
}

export function buildClipMemoContent(input: SaveXClipInput, nowIso = new Date().toISOString()): string {
  const hasStructuredHeader = Boolean(
    input.ready
    || input.title?.trim()
    || input.sessionTopic?.trim()
    || input.contextSummary?.trim()
    || (input.keywords && input.keywords.length > 0),
  );

  const sourcePlatform: IngestSourcePlatform = input.sourcePlatform ?? "x";
  const tagTokens: string[] = [hasStructuredHeader ? "#rewind/ready" : "#rewind/pending", `#source/${sourcePlatform}`];
  const seen = new Set(tagTokens.map((t) => t.toLowerCase()));

  const addTag = (raw: string) => {
    const norm = normalizeTagToken(raw);
    if (!norm) return;
    if (norm.startsWith("#rewind/") || norm.startsWith("#source/") || norm.startsWith(`#${COLOR_TAG_PREFIX}`)) return;
    if (!seen.has(norm)) {
      seen.add(norm);
      tagTokens.push(norm);
    }
  };

  if (input.color && VALID_COLOR_SET.has(input.color.toLowerCase())) {
    const colorTok = `#${COLOR_TAG_PREFIX}${input.color.toLowerCase()}`;
    seen.add(colorTok);
    tagTokens.push(colorTok);
  }

  const defaultInboxTag =
    sourcePlatform === "wechat" ? "wechat-inbox" : sourcePlatform === "web" ? "web-inbox" : "x-inbox";
  addTag(defaultInboxTag);
  for (const place of input.places ?? []) {
    const normPlace = normalizePlaceRef(place);
    if (normPlace) addTag(normPlace);
  }
  for (const tag of input.tags ?? []) {
    addTag(tag);
  }

  const fallbackSourceTitle =
    sourcePlatform === "wechat" ? "微信公众号文章" : sourcePlatform === "web" ? "网页文章" : "X Post";
  const fallbackContext =
    sourcePlatform === "wechat"
      ? "微信公众号文章转存片段。"
      : sourcePlatform === "web"
        ? "网页文章转存片段。"
        : "X 灵感转存片段。";
  const fallbackKeywords =
    sourcePlatform === "wechat"
      ? "wechat, article"
      : sourcePlatform === "web"
        ? "web, article"
        : "x, inspiration";

  const safeTitle = sanitizeHeaderLine(input.sourceTitle, fallbackSourceTitle, 120);
  const safeUrl = input.sourceUrl.trim();
  const sourceLine = `> **Source:** [${safeTitle}](${safeUrl}) · ${nowIso}`;

  const headerLines: string[] = [];
  if (hasStructuredHeader) {
    headerLines.push(`> **Title:** ${sanitizeHeaderLine(input.title ?? "", safeTitle, 120)}`);
    headerLines.push(`> **Session:** ${sanitizeHeaderLine(input.sessionTopic ?? "", safeTitle, 160)}`);
    headerLines.push(`> **Context:** ${sanitizeHeaderLine(input.contextSummary ?? "", fallbackContext, 400)}`);
    const kw = (input.keywords ?? [])
      .map((k) => sanitizeHeaderLine(k, "", 40))
      .filter(Boolean)
      .join(", ")
      .slice(0, 120)
      .replace(/,\s*$/, "");
    headerLines.push(`> **Keywords:** ${kw || fallbackKeywords}`);
  }
  headerLines.push(sourceLine);

  return `${tagTokens.join(" ")}\n\n${headerLines.join("\n")}\n\n${input.verbatimBody}`;
}

export function buildNoteCommentContent(noteMarkdown: string, author: string, nowIso = new Date().toISOString()): string {
  const safeAuthor = sanitizeHeaderLine(author, "X-Rewind", 60);
  return `${NOTE_MARKER}\nCreated At: ${nowIso}\nAuthor: ${safeAuthor}\n\n${noteMarkdown.trim()}`;
}

export function parseNoteComment(rawComment: Record<string, unknown>): RewindNote | null {
  const content = asString(rawComment.content);
  if (!content.trimStart().startsWith(NOTE_MARKER)) return null;
  if (content.trimStart().startsWith(CONTEXT_MARKER)) return null;
  const afterMarker = content.trimStart().slice(NOTE_MARKER.length).replace(/^\r?\n/, "");
  const lines = afterMarker.split(/\r?\n/);
  let createdAt = asString(rawComment.createTime) || new Date().toISOString();
  let author = "AI";
  let idx = 0;
  while (idx < lines.length) {
    const line = lines[idx]!;
    if (line.startsWith("Created At:")) {
      createdAt = line.slice("Created At:".length).trim() || createdAt;
      idx += 1;
      continue;
    }
    if (line.startsWith("Author:")) {
      author = line.slice("Author:".length).trim() || author;
      idx += 1;
      continue;
    }
    if (line.trim() === "") {
      idx += 1;
      break;
    }
    break;
  }
  const body = lines.slice(idx).join("\n").trim();
  const name = asString(rawComment.name);
  const id = name.includes("/") ? name.split("/").pop()! : name || "note";
  return { id, author, content: body, createdAt };
}

export interface ParsedClipStructure {
  status: "pending" | "ready" | "synthesized";
  tagTokens: string[];
  sourcePlatform: string;
  color: string | null;
  places: string[];
  customTags: string[];
  title: string;
  sessionTopic: string;
  contextSummary: string;
  keywords: string[];
  linkLines: string[];
  sourceLine: string;
  sourceTitle: string;
  sourceUrl: string;
  verbatimBody: string;
}

export function parseClipMemoContent(content: string): ParsedClipStructure | null {
  const nlIdx = content.indexOf("\n");
  const firstLine = (nlIdx === -1 ? content : content.slice(0, nlIdx)).replace(/\r$/, "");
  const rest = nlIdx === -1 ? "" : content.slice(nlIdx + 1);
  const tokens = firstLine.split(/\s+/).filter(Boolean);
  if (tokens.includes(PLACE_TAG)) return null;

  let status: "pending" | "ready" | "synthesized" | null = null;
  if (tokens.includes("#rewind/synthesized")) status = "synthesized";
  else if (tokens.includes("#rewind/ready")) status = "ready";
  else if (tokens.includes("#rewind/pending")) status = "pending";
  if (!status) return null;

  let sourcePlatform = "web";
  let color: string | null = null;
  const places: string[] = [];
  const customTags: string[] = [];
  for (const tok of tokens) {
    const lower = tok.toLowerCase();
    if (lower.startsWith("#source/")) {
      sourcePlatform = tok.slice("#source/".length);
    } else if (lower.startsWith(`#${COLOR_TAG_PREFIX}`)) {
      const c = lower.slice(`#${COLOR_TAG_PREFIX}`.length);
      if (VALID_COLOR_SET.has(c)) color = c;
    } else if (lower.startsWith("#rewind/")) {
      continue;
    } else if (tok.startsWith("#")) {
      const place = normalizePlaceRef(tok);
      if (place) {
        if (!places.includes(place)) places.push(place);
      } else {
        const clean = tok.slice(1);
        if (clean && !customTags.includes(clean)) customTags.push(clean);
      }
    }
  }

  let cursor = rest.replace(/^(?:[ \t]*\r?\n)+/, "");
  let title = "";
  let sessionTopic = "";
  let contextSummary = "";
  let keywords: string[] = [];
  const linkLines: string[] = [];
  let sourceLine = "";
  let matchedHeader = false;

  while (cursor.length > 0) {
    const lineEnd = cursor.indexOf("\n");
    const rawLine = lineEnd === -1 ? cursor : cursor.slice(0, lineEnd);
    const line = rawLine.replace(/\r$/, "");
    const nextCursor = lineEnd === -1 ? "" : cursor.slice(lineEnd + 1);

    if (line.startsWith("> **Title:**")) {
      title = line.slice("> **Title:**".length).trim();
      matchedHeader = true;
      cursor = nextCursor;
    } else if (line.startsWith("> **Session:**")) {
      sessionTopic = line.slice("> **Session:**".length).trim();
      matchedHeader = true;
      cursor = nextCursor;
    } else if (line.startsWith("> **Context:**")) {
      contextSummary = line.slice("> **Context:**".length).trim();
      matchedHeader = true;
      cursor = nextCursor;
    } else if (line.startsWith("> **Keywords:**")) {
      keywords = line
        .slice("> **Keywords:**".length)
        .split(",")
        .map((k) => k.trim())
        .filter(Boolean);
      matchedHeader = true;
      cursor = nextCursor;
    } else if (LINK_LINE_RE.test(line)) {
      linkLines.push(line);
      matchedHeader = true;
      cursor = nextCursor;
    } else if (line.startsWith("> **Source:**")) {
      sourceLine = line;
      matchedHeader = true;
      cursor = nextCursor;
    } else {
      break;
    }
  }

  const verbatimBody = matchedHeader
    ? cursor.replace(/^\r?\n/, "")
    : rest.replace(/^\r?\n/, "");

  let sourceTitle = "";
  let sourceUrl = "";
  const srcMatch = sourceLine.match(/^> \*\*Source:\*\*\s*\[([^\]]+)\]\(([^)]+)\)/);
  if (srcMatch) {
    sourceTitle = srcMatch[1]!.trim();
    sourceUrl = srcMatch[2]!.trim();
  }

  return {
    status,
    tagTokens: tokens,
    sourcePlatform,
    color,
    places,
    customTags,
    title: title || sourceTitle || "(Untitled)",
    sessionTopic,
    contextSummary,
    keywords,
    linkLines,
    sourceLine,
    sourceTitle,
    sourceUrl,
    verbatimBody,
  };
}

/**
 * Rewrites ONLY the first-line tags and header block while preserving `verbatimBody` byte-for-byte.
 */
export function rewriteClipMetadataPreservingBody(
  originalContent: string,
  patch: UpdateClipInput,
): string {
  const parsed = parseClipMemoContent(originalContent);
  if (!parsed) {
    throw new Error("Target memo is not a valid Coding Rewind clip");
  }

  let nextStatus = parsed.status;
  if (patch.archive) nextStatus = "synthesized";
  else if (patch.unarchive && nextStatus === "synthesized") nextStatus = "ready";

  const nextColor = patch.clearColor
    ? null
    : patch.color !== undefined
      ? (patch.color && VALID_COLOR_SET.has(patch.color.toLowerCase()) ? patch.color.toLowerCase() : null)
      : parsed.color;

  const placeSet = new Set(parsed.places);
  for (const p of patch.removePlaces ?? []) {
    const norm = normalizePlaceRef(p);
    if (norm) placeSet.delete(norm);
  }
  for (const p of patch.addPlaces ?? []) {
    const norm = normalizePlaceRef(p);
    if (norm) placeSet.add(norm);
  }

  const tagSet = new Set(parsed.customTags);
  for (const t of patch.removeTags ?? []) {
    const clean = t.trim().replace(/^#+/, "").toLowerCase();
    if (clean) tagSet.delete(clean);
  }
  for (const t of patch.addTags ?? []) {
    const norm = normalizeTagToken(t);
    if (
      norm
      && !norm.startsWith("#rewind/")
      && !norm.startsWith("#source/")
      && !norm.startsWith(`#${COLOR_TAG_PREFIX}`)
      && !normalizePlaceRef(norm)
    ) {
      tagSet.add(norm.slice(1));
    }
  }

  const outTokens: string[] = [`#rewind/${nextStatus}`, `#source/${parsed.sourcePlatform}`];
  for (const tok of parsed.tagTokens) {
    const lower = tok.toLowerCase();
    if (lower === "#rewind/original" || lower === "#rewind/has-ctx" || lower.startsWith(`#${ROLE_TAG_PREFIX}`)) {
      if (!outTokens.includes(tok)) outTokens.push(tok);
    }
  }
  if (nextColor) outTokens.push(`#${COLOR_TAG_PREFIX}${nextColor}`);
  for (const p of Array.from(placeSet).sort()) outTokens.push(`#${p}`);
  for (const t of Array.from(tagSet)) outTokens.push(`#${t}`);

  const nextTitle = patch.title !== undefined ? sanitizeHeaderLine(patch.title, parsed.title, 120) : parsed.title;
  const nextContext = patch.contextSummary !== undefined
    ? sanitizeHeaderLine(patch.contextSummary, parsed.contextSummary, 400)
    : parsed.contextSummary;
  const nextKeywords = patch.keywords !== undefined
    ? patch.keywords.map((k) => sanitizeHeaderLine(k, "", 40)).filter(Boolean)
    : parsed.keywords;

  const headerLines: string[] = [];
  if (nextStatus !== "pending" || parsed.sessionTopic || parsed.contextSummary || patch.title || patch.contextSummary) {
    headerLines.push(`> **Title:** ${nextTitle}`);
    headerLines.push(`> **Session:** ${parsed.sessionTopic || parsed.sourceTitle || "X"}`);
    headerLines.push(`> **Context:** ${nextContext || "已保留原始片段供后续串联分析。"}`);
    headerLines.push(`> **Keywords:** ${nextKeywords.join(", ") || "rewind"}`);
  }
  for (const link of parsed.linkLines) headerLines.push(link);
  if (parsed.sourceLine) headerLines.push(parsed.sourceLine);

  return `${outTokens.join(" ")}\n\n${headerLines.join("\n")}\n\n${parsed.verbatimBody}`;
}

export function parsePlaceMemo(content: string): ProjectCatalogEntry | null {
  const nlIdx = content.indexOf("\n");
  const firstLine = (nlIdx === -1 ? content : content.slice(0, nlIdx)).replace(/\r$/, "");
  const rest = nlIdx === -1 ? "" : content.slice(nlIdx + 1);
  const tokens = firstLine.split(/\s+/).filter(Boolean);
  if (!tokens.includes(PLACE_TAG)) return null;

  const refs = tokens
    .filter((tok) => tok.startsWith("#"))
    .map((tok) => normalizePlaceRef(tok))
    .filter((ref): ref is string => ref !== null);
  if (refs.length !== 1) return null;

  const place = refs[0]!;
  const [kindRaw, slug] = place.split("/", 2);
  if (kindRaw !== "project" && kindRaw !== "topic" && kindRaw !== "person") return null;

  const headers: Record<string, string> = {};
  for (const line of rest.split(/\r?\n/)) {
    if (!line.trim() && Object.keys(headers).length === 0) continue;
    const m = line.match(/^> \*\*(Title|Aliases|Ref|Status):\*\*[ \t]*(.*?)[ \t]*$/);
    if (!m) break;
    headers[m[1]!] = m[2]!;
  }
  if ((headers.Status ?? "active").toLowerCase() === "archived") return null;

  return {
    place,
    kind: kindRaw,
    slug: slug!,
    title: headers.Title || slug!,
    aliases: (headers.Aliases ?? "")
      .split(",")
      .map((a) => a.trim())
      .filter(Boolean),
    ref: headers.Ref || undefined,
  };
}

export class TemporaryMemosReadError extends Error {
  constructor() { super("Memos read temporarily unavailable."); }
}

export class MemosBridge {
  private readonly pendingSaves = new Map<string, Promise<void>>();
  private readonly baseUrl: string;
  private readonly token: string;
  private readonly fetchFn: typeof fetch;

  constructor(options: MemosBridgeOptions) {
    this.baseUrl = options.baseUrl.trim().replace(/\/+$/, "").replace(/\/api(?:\/v1)?(?:\/memos)?$/i, "");
    this.token = options.token.trim();
    this.fetchFn = options.fetchFn ?? fetch;
  }

  isConfigured(): boolean {
    return Boolean(this.baseUrl && this.token);
  }

  private async requestRawJson(
    method: string,
    pathWithQuery: string,
    body?: Record<string, unknown>,
  ): Promise<unknown> {
    if (!this.isConfigured()) {
      throw new Error("Memos bridge is not configured (missing memosBaseUrl or memosToken)");
    }
    const url = `${this.baseUrl}${pathWithQuery}`;
    const res = await this.fetchFn(url, {
      method,
      headers: {
        Authorization: `Bearer ${this.token}`,
        Accept: "application/json",
        ...(body ? { "Content-Type": "application/json" } : {}),
      },
      body: body ? JSON.stringify(body) : undefined,
      redirect: "error",
      signal: AbortSignal.timeout(20_000),
    }).catch((error: unknown) => {
      if (method === "GET") throw new TemporaryMemosReadError();
      throw error;
    });
    if (!res.ok) {
      if (method === "GET" && (res.status === 408 || res.status === 429 || res.status >= 500)) {
        await res.body?.cancel().catch(() => {});
        throw new TemporaryMemosReadError();
      }
      const text = await res.text().catch(() => "");
      throw new Error(`Memos HTTP ${res.status} on ${method} ${pathWithQuery}: ${text.slice(0, 240)}`);
    }
    return res.json().catch((error: unknown) => {
      if (method === "GET") throw new TemporaryMemosReadError();
      throw error;
    });
  }

  private async requestJson(
    method: string,
    pathWithQuery: string,
    body?: Record<string, unknown>,
  ): Promise<Record<string, unknown>> {
    const json = await this.requestRawJson(method, pathWithQuery, body);
    return isRecord(json) ? json : {};
  }

  private async *listPages(commentParent?: string) {
    const path = commentParent === undefined
      ? "/api/memos?pageSize=100"
      : `/api/memos/${encodeURIComponent(commentParent)}/comments?pageSize=50`;
    const seenTokens = new Set<string>();
    let pageToken = "";
    const maxPages = commentParent === undefined ? MAX_MEMOS_PAGES : MAX_COMMENT_PAGES;
    for (let page = 0; page < maxPages; page++) {
      const query = pageToken ? `${path}&pageToken=${encodeURIComponent(pageToken)}` : path;
      const resp = await this.requestRawJson("GET", query);
      if (!isRecord(resp)) throw new Error("Invalid Memos page");
      const items = commentParent !== undefined && !Array.isArray(resp.memos)
        ? resp.comments ?? resp.memos
        : resp.memos;
      if (items != null && !Array.isArray(items)) throw new Error("Invalid Memos page");
      yield (items ?? []).filter(isRecord);

      const next = resp.nextPageToken;
      if (next == null || next === "") return;
      if (typeof next !== "string") throw new Error("Invalid Memos nextPageToken");
      if (seenTokens.has(next)) throw new Error("Repeated Memos nextPageToken");
      seenTokens.add(next);
      pageToken = next;
    }
    // A peer can keep issuing fresh cursors forever. Never publish a partial scan.
    throw new Error("Memos pagination limit exceeded");
  }

  async listActivePlaces(): Promise<ProjectCatalogEntry[]> {
    const byPlace = new Map<string, ProjectCatalogEntry>();
    for await (const page of this.listPages()) {
      for (const memo of page) {
        const parsed = parsePlaceMemo(asString(memo.content));
        if (parsed && !byPlace.has(parsed.place)) {
          byPlace.set(parsed.place, parsed);
        }
      }
    }
    return Array.from(byPlace.values()).sort((a, b) => a.place.localeCompare(b.place));
  }

  async listNotes(serverId: string): Promise<RewindNote[]> {
    const notes: RewindNote[] = [];
    const seenIds = new Set<string>();
    for await (const page of this.listPages(serverId)) {
      for (const comment of page) {
        const note = parseNoteComment(comment);
        if (!note) continue;
        if (asString(comment.name)) {
          if (seenIds.has(note.id)) continue;
          seenIds.add(note.id);
        }
        notes.push(note);
      }
    }
    notes.sort((a, b) => a.createdAt.localeCompare(b.createdAt));
    return notes;
  }

  private toClip(memo: Record<string, unknown>, notes: RewindNote[] = []): RewindClip | null {
    const parsed = parseClipMemoContent(asString(memo.content));
    if (!parsed) return null;
    const name = asString(memo.name);
    const serverId = name.includes("/") ? name.split("/").pop()! : name;
    return {
      id: serverId,
      serverId,
      status: parsed.status,
      sourcePlatform: parsed.sourcePlatform,
      title: parsed.title,
      sessionTopic: parsed.sessionTopic,
      contextSummary: parsed.contextSummary,
      keywords: parsed.keywords,
      places: parsed.places,
      tags: parsed.customTags,
      color: parsed.color,
      sourceTitle: parsed.sourceTitle,
      sourceUrl: parsed.sourceUrl,
      verbatimBody: parsed.verbatimBody,
      createdAt: asString(memo.createTime),
      updatedAt: asString(memo.updateTime) || asString(memo.createTime),
      notes,
    };
  }

  async listClips(filters: {
    source?: string;
    place?: string;
    unplaced?: boolean;
    status?: "active" | "pending" | "ready" | "synthesized" | "all";
    query?: string;
    limit?: number;
  } = {}): Promise<RewindClip[]> {
    const wantStatus = filters.status ?? "active";
    const wantPlace = filters.place ? normalizePlaceRef(filters.place) : null;
    const wantSource = filters.source?.trim().toLowerCase();
    const wantQuery = filters.query?.trim().toLowerCase();
    const limit = Math.max(1, Math.min(filters.limit ?? 50, 200));

    const clips: RewindClip[] = [];
    const seenIds = new Set<string>();
    for await (const page of this.listPages()) {
      for (const memo of page) {
        const clip = this.toClip(memo);
        if (!clip) continue;
        if (wantStatus === "active" && clip.status === "synthesized") continue;
        if (wantStatus !== "active" && wantStatus !== "all" && clip.status !== wantStatus) continue;
        if (wantSource && clip.sourcePlatform.toLowerCase() !== wantSource) continue;
        if (wantPlace && !clip.places.includes(wantPlace)) continue;
        if (filters.unplaced && clip.places.length > 0) continue;
        if (wantQuery) {
          const hay = `${clip.title}\n${clip.contextSummary}\n${clip.keywords.join(" ")}\n${clip.verbatimBody}`.toLowerCase();
          if (!hay.includes(wantQuery)) continue;
        }
        if (clip.serverId) {
          if (seenIds.has(clip.serverId)) continue;
          seenIds.add(clip.serverId);
        }
        clips.push(clip);
      }
      // Later pages can be newer. Stable sort keeps encounter order for ties.
      clips.sort((a, b) => b.createdAt.localeCompare(a.createdAt));
      clips.splice(limit);
    }
    return clips;
  }

  async getClip(clipId: string): Promise<RewindClip> {
    const cleanId = clipId.replace(/^memos\//, "").trim();
    if (!MEMO_ID_PATTERN.test(cleanId)) {
      throw new Error(`Invalid clip id: ${clipId}`);
    }
    const memo = await this.requestJson("GET", `/api/memos/${encodeURIComponent(cleanId)}`);
    const notes = await this.listNotes(cleanId);
    const clip = this.toClip(memo, notes);
    if (!clip) {
      throw new Error(`Memo ${cleanId} is not a Coding Rewind clip`);
    }
    return clip;
  }

  async saveXClip(input: SaveXClipInput): Promise<{ clip: RewindClip; created: boolean }> {
    const memoId = input.memoId.trim();
    if (!MEMO_ID_PATTERN.test(memoId)) {
      throw new Error(`Invalid Coding Rewind memoId: ${memoId}`);
    }
    // Serialize create/merge for one post only. Separate intentional shares
    // still have separate notes, even when both first arrive before creation.
    const previous = this.pendingSaves.get(memoId);
    let release!: () => void;
    const current = new Promise<void>(resolve => { release = resolve; });
    this.pendingSaves.set(memoId, current);
    try {
      await previous;
      return await this.saveOneClip(input, memoId);
    } finally {
      release();
      if (this.pendingSaves.get(memoId) === current) this.pendingSaves.delete(memoId);
    }
  }

  private async saveOneClip(input: SaveXClipInput, memoId: string): Promise<{ clip: RewindClip; created: boolean }> {
    const nowIso = new Date().toISOString();
    const content = buildClipMemoContent(input, nowIso);

    let created = false;
    let serverId = memoId;

    const path = `/api/memos/${encodeURIComponent(memoId)}`;
    const existing = await this.requestJson("GET", path).catch((err: unknown) => {
      if (err instanceof Error && err.message.startsWith("Memos HTTP 404 on GET ")) return null;
      throw err;
    });
    if (existing) {
      const existingName = asString(existing.name);
      serverId = existingName.includes("/") ? existingName.split("/").pop()! : memoId;
      if (input.places && input.places.length > 0) {
        await this.updateClip(serverId, { addPlaces: input.places }, input.beforeWrite);
      }
    } else {
      input.beforeWrite?.();
      const createdMemo = await this.requestJson(
        "POST",
        `/api/memos?memoId=${encodeURIComponent(memoId)}`,
        { content, visibility: "PRIVATE" },
      ).catch(async (err: unknown) => {
        if (!input.receipt) throw err;
        // A committed create may have lost only its reply. Never issue a second POST.
        const observed = await this.requestJson("GET", path);
        if (observed.name !== `memos/${memoId}` || observed.content !== content) throw err;
        return observed;
      });
      const createdName = asString(createdMemo.name);
      serverId = createdName.includes("/") ? createdName.split("/").pop()! : memoId;
      created = true;
    }

    if (input.analysisNote?.trim()) {
      const receipt = input.receipt;
      input.beforeWrite?.();
      receipt?.claim(serverId);
      try {
        await this.appendNote(serverId, input.analysisNote.trim(), input.analysisAuthor ?? "X-Rewind AI", receipt?.noteId);
      } catch (error) {
        if (!receipt) throw error;
        // A lost response is not permission to POST a second comment.
        const observed = await this.getClip(serverId);
        if (!observed.notes.some(note => note.id === receipt.noteId)) throw error;
        return { clip: observed, created };
      }
    }

    const clip = await this.getClip(serverId);
    if (input.receipt && !clip.notes.some(note => note.id === input.receipt?.noteId)) {
      throw new Error("Ingest comment could not be confirmed. Check the saved clip before retrying.");
    }
    return { clip, created };
  }

  async updateClip(clipId: string, patch: UpdateClipInput, beforeWrite?: () => void): Promise<RewindClip> {
    const cleanId = clipId.replace(/^memos\//, "").trim();
    if (!MEMO_ID_PATTERN.test(cleanId)) {
      throw new Error(`Invalid clip id: ${clipId}`);
    }
    const current = await this.requestJson("GET", `/api/memos/${encodeURIComponent(cleanId)}`);
    const nextContent = rewriteClipMetadataPreservingBody(asString(current.content), patch);
    beforeWrite?.();
    await this.requestJson(
      "PATCH",
      `/api/memos/${encodeURIComponent(cleanId)}?updateMask=content`,
      { content: nextContent },
    );
    return this.getClip(cleanId);
  }

  async appendNote(clipId: string, noteMarkdown: string, author = "X-Rewind", receiptId?: string): Promise<RewindNote> {
    const cleanId = clipId.replace(/^memos\//, "").trim();
    if (!MEMO_ID_PATTERN.test(cleanId)) {
      throw new Error(`Invalid clip id: ${clipId}`);
    }
    const trimmed = noteMarkdown.trim();
    if (!trimmed) {
      throw new Error("Note content must not be empty");
    }
    const nowIso = new Date().toISOString();
    const digest = createHash("sha256").update(`${cleanId}\n${author}\n${trimmed}`).digest("hex").slice(0, 10);
    const commentId = receiptId ?? `n-${digest}-${Date.now().toString(36).slice(-6)}`;
    const content = buildNoteCommentContent(trimmed, author, nowIso);
    const created = await this.requestJson(
      "POST",
      `/api/memos/${encodeURIComponent(cleanId)}/comments?commentId=${encodeURIComponent(commentId)}`,
      { content, visibility: "PRIVATE" },
    );
    return parseNoteComment(created) ?? {
      id: commentId,
      author,
      content: trimmed,
      createdAt: nowIso,
    };
  }
}
