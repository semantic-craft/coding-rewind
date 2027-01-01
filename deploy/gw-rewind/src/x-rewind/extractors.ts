import { execFile as nodeExecFile } from "node:child_process";
import { promisify } from "node:util";
import type {
  ExtractedXArticle,
  ExtractedXPost,
  ExtractedXThreadItem,
  ExtractorBackend,
  NormalizedXUrl,
  PreferredBackend,
  QuotedXPost,
  XMediaItem,
} from "./types.js";
import { resolveXUrl } from "./url-normalizer.js";

const execFileAsync = promisify(nodeExecFile);

export type ExecFileFn = (
  file: string,
  args: readonly string[],
  options: { timeout: number; maxBuffer: number; env?: NodeJS.ProcessEnv },
) => Promise<{ stdout: string; stderr: string }>;

export interface ExtractorDeps {
  fetchFn?: typeof fetch;
  execFileFn?: ExecFileFn;
  fxtwitterBaseUrl?: string;
  firecrawlBaseUrl?: string;
  firecrawlApiKey?: string;
  xurlBin?: string;
  twitterCliBin?: string;
  opencliBin?: string;
}

export interface ExtractPostOptions {
  includeThread?: boolean;
  includeReplies?: boolean;
  preferBackend?: PreferredBackend;
}

export interface FetchBookmarksOptions {
  limit?: number;
  folder?: string;
  preferBackend?: PreferredBackend;
  knownTweetIds?: ReadonlySet<string>;
}

export interface BookmarkFetchBatch {
  posts: ExtractedXPost[];
  backendUsed: ExtractorBackend;
  estimatedCostUsd: number;
  warnings: string[];
}

const FORBIDDEN_WRITE_VERBS = new Set([
  "post",
  "post-thread",
  "reply",
  "reply-dm",
  "quote",
  "retweet",
  "unretweet",
  "like",
  "unlike",
  "bookmark",
  "unbookmark",
  "follow",
  "unfollow",
  "follow-batch",
  "block",
  "unblock",
  "delete",
  "mute",
  "mute-word",
  "hide-reply",
  "accept",
  "list-create",
  "list-delete",
  "list-add",
  "list-add-batch",
  "list-remove",
  "list-remove-batch",
]);

const ALLOWED_LOCAL_CLI_READ_VERBS = new Set([
  "tweet",
  "thread",
  "article",
  "bookmarks",
  "bookmark-folders",
  "bookmark-folder",
  "show",
  "whoami",
]);

export function assertReadOnlyLocalCliArgs(args: readonly string[]): void {
  const nonFlagTokens = args.filter((token) => !token.startsWith("-"));
  for (const token of nonFlagTokens) {
    const lowered = token.toLowerCase();
    if (FORBIDDEN_WRITE_VERBS.has(lowered)) {
      throw new Error(`Refused forbidden write X CLI subcommand: ${token}`);
    }
  }
  const verb = nonFlagTokens[0]?.toLowerCase() === "twitter"
    ? nonFlagTokens[1]?.toLowerCase()
    : nonFlagTokens[0]?.toLowerCase();
  if (!verb || !ALLOWED_LOCAL_CLI_READ_VERBS.has(verb)) {
    throw new Error(`Refused non-allowlisted X CLI read subcommand: ${verb ?? "(empty)"}`);
  }
}

export function assertReadOnlyXurlArgs(args: readonly string[]): void {
  for (let i = 0; i < args.length; i++) {
    const arg = args[i]!;
    if (arg === "-X" || arg === "--request" || arg === "--method") {
      const method = (args[i + 1] ?? "").toUpperCase();
      if (method !== "GET") {
        throw new Error(`Refused non-GET xurl HTTP method: ${method}`);
      }
    }
    if (FORBIDDEN_WRITE_VERBS.has(arg.toLowerCase())) {
      throw new Error(`Refused forbidden write xurl subcommand: ${arg}`);
    }
  }
  const endpointArg = args.find((a) => a.startsWith("/2/"));
  if (!endpointArg) {
    throw new Error("xurl invocations must explicitly target a read-only /2/ endpoint");
  }
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value && typeof value === "object" && !Array.isArray(value));
}

function asString(value: unknown): string {
  return typeof value === "string" ? value : "";
}

function asNumber(value: unknown): number | undefined {
  if (typeof value === "number" && Number.isFinite(value)) return value;
  if (typeof value === "string" && value.trim() !== "" && Number.isFinite(Number(value))) {
    return Number(value);
  }
  return undefined;
}

const URL_IN_TEXT_RE = /https?:\/\/[^\s<>"'`)\]]+/gi;

export function extractExternalUrlsFromText(text: string): string[] {
  const out: string[] = [];
  const seen = new Set<string>();
  const matches = text.match(URL_IN_TEXT_RE) ?? [];
  for (const raw of matches) {
    const cleaned = raw.replace(/[),.;:!?]+$/, "");
    try {
      const u = new URL(cleaned);
      const h = u.hostname.toLowerCase();
      if (h === "x.com" || h === "twitter.com" || h === "pic.twitter.com" || h === "pic.x.com") {
        continue;
      }
      if (!seen.has(cleaned)) {
        seen.add(cleaned);
        out.push(cleaned);
      }
    } catch {
      // ignore invalid
    }
  }
  return out;
}

/**
 * Convert FxTwitter/X Draft.js article content object into readable Markdown.
 */
export function renderDraftJsArticleToMarkdown(rawArticle: unknown): ExtractedXArticle | undefined {
  if (!isRecord(rawArticle)) return undefined;
  const title = asString(rawArticle.title).trim();
  const previewText = asString(rawArticle.preview_text).trim();
  const content = isRecord(rawArticle.content) ? rawArticle.content : undefined;
  const blocks = Array.isArray(content?.blocks) ? content.blocks : [];
  const rawEntityMap = content?.entityMap;
  const entityLookup = new Map<string, Record<string, unknown>>();

  if (Array.isArray(rawEntityMap)) {
    for (const entry of rawEntityMap) {
      if (isRecord(entry) && (typeof entry.key === "string" || typeof entry.key === "number") && isRecord(entry.value)) {
        entityLookup.set(String(entry.key), entry.value);
      }
    }
  } else if (isRecord(rawEntityMap)) {
    for (const [k, v] of Object.entries(rawEntityMap)) {
      if (isRecord(v)) entityLookup.set(k, v);
    }
  }

  const mediaUrlById = new Map<string, string>();
  const mediaEntities = Array.isArray(rawArticle.media_entities) ? rawArticle.media_entities : [];
  for (const item of mediaEntities) {
    if (!isRecord(item)) continue;
    const mediaId = asString(item.media_id);
    const info = isRecord(item.media_info) ? item.media_info : undefined;
    const orig = asString(info?.original_img_url) || asString(item.url);
    if (mediaId && orig) mediaUrlById.set(mediaId, orig);
  }

  let coverImageUrl: string | undefined;
  if (isRecord(rawArticle.cover_media)) {
    const info = isRecord(rawArticle.cover_media.media_info) ? rawArticle.cover_media.media_info : undefined;
    coverImageUrl = asString(info?.original_img_url) || asString(rawArticle.cover_media.url) || undefined;
  }

  const mdLines: string[] = [];
  for (const rawBlock of blocks) {
    if (!isRecord(rawBlock)) continue;
    const blockType = asString(rawBlock.type) || "unstyled";
    let text = asString(rawBlock.text);

    const entityRanges = Array.isArray(rawBlock.entityRanges) ? rawBlock.entityRanges : [];
    if (blockType === "atomic") {
      for (const range of entityRanges) {
        if (!isRecord(range)) continue;
        const key = String(range.key ?? "");
        const entity = entityLookup.get(key);
        if (!entity) continue;
        const entityType = asString(entity.type).toUpperCase();
        const data = isRecord(entity.data) ? entity.data : undefined;
        if (entityType === "MARKDOWN" && data) {
          const md = asString(data.markdown).trim();
          if (md) mdLines.push(md);
        } else if (entityType === "DIVIDER") {
          mdLines.push("---");
        } else if (entityType === "MEDIA" && data) {
          const mediaItems = Array.isArray(data.mediaItems) ? data.mediaItems : [];
          for (const mi of mediaItems) {
            if (!isRecord(mi)) continue;
            const mediaId = asString(mi.mediaId);
            const url = mediaUrlById.get(mediaId);
            if (url) mdLines.push(`![Image](${url})`);
          }
        } else if (entityType === "LINK" && data) {
          const url = asString(data.url);
          if (url) mdLines.push(url);
        }
      }
      continue;
    }

    const linkEdits: Array<{ start: number; end: number; url: string }> = [];
    for (const range of entityRanges) {
      if (!isRecord(range)) continue;
      const offset = asNumber(range.offset);
      const length = asNumber(range.length);
      const key = String(range.key ?? "");
      const entity = entityLookup.get(key);
      if (offset === undefined || length === undefined || !entity) continue;
      if (asString(entity.type).toUpperCase() === "LINK" && isRecord(entity.data)) {
        const url = asString(entity.data.url);
        if (url) linkEdits.push({ start: offset, end: offset + length, url });
      }
    }
    linkEdits.sort((a, b) => b.start - a.start);
    for (const edit of linkEdits) {
      if (edit.start >= 0 && edit.end <= text.length && edit.end > edit.start) {
        const label = text.slice(edit.start, edit.end);
        text = `${text.slice(0, edit.start)}[${label}](${edit.url})${text.slice(edit.end)}`;
      }
    }

    const trimmed = text.trim();
    if (!trimmed) continue;
    switch (blockType) {
      case "header-one":
        mdLines.push(`# ${trimmed}`);
        break;
      case "header-two":
        mdLines.push(`## ${trimmed}`);
        break;
      case "header-three":
        mdLines.push(`### ${trimmed}`);
        break;
      case "blockquote":
        mdLines.push(`> ${trimmed}`);
        break;
      case "unordered-list-item":
        mdLines.push(`- ${trimmed}`);
        break;
      case "ordered-list-item":
        mdLines.push(`1. ${trimmed}`);
        break;
      case "code-block":
        mdLines.push(`\`\`\`\n${text}\n\`\`\``);
        break;
      default:
        mdLines.push(trimmed);
        break;
    }
  }

  const body = mdLines.join("\n\n").trim() || previewText;
  if (!title && !body) return undefined;
  return {
    title: title || "(X Article)",
    markdown: body,
    coverImageUrl,
  };
}

function parseFxMedia(rawStatus: Record<string, unknown>): XMediaItem[] {
  const mediaObj = isRecord(rawStatus.media) ? rawStatus.media : undefined;
  if (!mediaObj) return [];
  const items: XMediaItem[] = [];
  const all = Array.isArray(mediaObj.all) ? mediaObj.all : [];
  const photos = Array.isArray(mediaObj.photos) ? mediaObj.photos : [];
  const videos = Array.isArray(mediaObj.videos) ? mediaObj.videos : [];
  const source = all.length > 0 ? all : [...photos, ...videos];
  for (const item of source) {
    if (!isRecord(item)) continue;
    const url = asString(item.url);
    if (!url) continue;
    const rawType = asString(item.type).toLowerCase();
    const type: XMediaItem["type"] =
      rawType === "photo" ? "photo" : rawType === "video" ? "video" : rawType === "gif" ? "gif" : "unknown";
    items.push({
      type,
      url,
      thumbnailUrl: asString(item.thumbnail_url) || undefined,
      altText: asString(item.altText) || undefined,
    });
  }
  return items;
}

function parseFxQuote(rawQuote: unknown): QuotedXPost | undefined {
  if (!isRecord(rawQuote)) return undefined;
  if (asString(rawQuote.type) === "tombstone") return undefined;
  const id = asString(rawQuote.id);
  const text = asString(rawQuote.text);
  const author = isRecord(rawQuote.author) ? rawQuote.author : undefined;
  const authorHandle = asString(author?.screen_name) || "unknown";
  const authorName = asString(author?.name) || authorHandle;
  if (!id && !text) return undefined;
  return {
    id: id || "unknown",
    url: asString(rawQuote.url) || `https://x.com/${authorHandle}/status/${id}`,
    authorHandle,
    authorName,
    text,
    createdAt: asString(rawQuote.created_at) || undefined,
  };
}

function parseFxThreadArray(rawItems: unknown): ExtractedXThreadItem[] {
  if (!Array.isArray(rawItems)) return [];
  const out: ExtractedXThreadItem[] = [];
  for (const item of rawItems) {
    if (!isRecord(item) || asString(item.type) === "tombstone") continue;
    const id = asString(item.id);
    const text = asString(item.text).trim();
    if (!id || !text) continue;
    const author = isRecord(item.author) ? item.author : undefined;
    const authorHandle = asString(author?.screen_name) || "unknown";
    const authorName = asString(author?.name) || authorHandle;
    out.push({
      id,
      authorHandle,
      authorName,
      text,
      createdAt: asString(item.created_at) || undefined,
      url: asString(item.url) || `https://x.com/${authorHandle}/status/${id}`,
    });
  }
  return out;
}

export async function extractViaFxTwitter(
  normalized: NormalizedXUrl,
  options: ExtractPostOptions,
  deps: ExtractorDeps,
): Promise<ExtractedXPost> {
  if (normalized.kind !== "status" || !normalized.tweetId) {
    throw new Error("FxTwitter requires a tweet status ID (bare /i/article/ links must use authenticated fallback)");
  }
  const fetchFn = deps.fetchFn ?? fetch;
  const base = (deps.fxtwitterBaseUrl ?? "https://api.fxtwitter.com").replace(/\/+$/, "");
  const tweetId = normalized.tweetId;
  const warnings: string[] = [];

  const v1Url = `${base}/i/status/${tweetId}`;
  const v1Res = await fetchFn(v1Url, {
    headers: { Accept: "application/json", "User-Agent": "CodingRewindXBridge/1.0" },
    signal: AbortSignal.timeout(15_000),
  });
  if (!v1Res.ok) {
    throw new Error(`FxTwitter v1 HTTP ${v1Res.status}`);
  }
  const v1Json = await v1Res.json();
  if (!isRecord(v1Json) || !isRecord(v1Json.tweet)) {
    throw new Error("FxTwitter v1 returned empty or malformed tweet object");
  }
  const tweet = v1Json.tweet;
  const author = isRecord(tweet.author) ? tweet.author : {};
  const authorHandle = asString(author.screen_name) || normalized.screenName || "unknown";
  const authorName = asString(author.name) || authorHandle;
  const text = asString(tweet.text).trim();
  const article = renderDraftJsArticleToMarkdown(tweet.article);
  const quotedPost = parseFxQuote(tweet.quote);
  const media = parseFxMedia(tweet);

  let thread: ExtractedXThreadItem[] = [];
  let replies: ExtractedXThreadItem[] = [];

  if (options.includeThread !== false || options.includeReplies) {
    const v2Endpoint = options.includeReplies
      ? `${base}/2/conversation/${tweetId}?ranking_mode=likes`
      : `${base}/2/thread/${tweetId}`;
    try {
      const v2Res = await fetchFn(v2Endpoint, {
        headers: { Accept: "application/json", "User-Agent": "CodingRewindXBridge/1.0" },
        signal: AbortSignal.timeout(15_000),
      });
      if (v2Res.ok) {
        const v2Json = await v2Res.json();
        if (isRecord(v2Json)) {
          thread = parseFxThreadArray(v2Json.thread);
          if (options.includeReplies) {
            replies = parseFxThreadArray(v2Json.replies).slice(0, 15);
          }
        }
      } else {
        warnings.push(`FxTwitter v2 thread endpoint returned HTTP ${v2Res.status}; returning focal post only`);
      }
    } catch (err) {
      warnings.push(`FxTwitter v2 thread fetch failed: ${err instanceof Error ? err.message : String(err)}`);
    }
  }

  const allTextForUrls = [
    text,
    article?.markdown ?? "",
    quotedPost?.text ?? "",
    ...thread.map((t) => t.text),
  ].join("\n");

  const canonicalUrl = asString(tweet.url) || `https://x.com/${authorHandle}/status/${tweetId}`;

  return {
    id: asString(tweet.id) || tweetId,
    url: canonicalUrl.replace("https://twitter.com/", "https://x.com/"),
    authorHandle,
    authorName,
    authorBio: asString(author.description) || undefined,
    createdAt: asString(tweet.created_at) || undefined,
    text,
    isNoteTweet: Boolean(tweet.is_note_tweet),
    article,
    thread,
    replies,
    quotedPost,
    media,
    externalUrls: extractExternalUrlsFromText(allTextForUrls),
    expandedLinks: [],
    metrics: {
      likes: asNumber(tweet.likes),
      reposts: asNumber(tweet.retweets ?? tweet.reposts),
      replies: asNumber(tweet.replies),
      bookmarks: asNumber(tweet.bookmarks),
      views: asNumber(tweet.views),
    },
    backendUsed: "fxtwitter",
    completeness: "full",
    warnings,
  };
}

interface FirecrawlParsedTweetSection {
  fields: Map<string, string>;
  metrics: Map<string, number>;
}

function parseFirecrawlTweetSection(sectionText: string): FirecrawlParsedTweetSection {
  const fields = new Map<string, string>();
  const metrics = new Map<string, number>();
  let inMetrics = false;
  let currentKey: string | null = null;
  let currentLines: string[] = [];

  const flushCurrent = (): void => {
    if (!currentKey) return;
    const value = currentLines.join("\n").trim();
    if (inMetrics) {
      const n = asNumber(value.replace(/,/g, ""));
      if (n !== undefined) metrics.set(currentKey, n);
    } else if (value) {
      fields.set(currentKey, value);
    }
    currentKey = null;
    currentLines = [];
  };

  for (const rawLine of sectionText.split(/\r?\n/)) {
    const headingMatch = rawLine.match(/^###\s+(.+?)\s*$/);
    if (headingMatch) {
      flushCurrent();
      inMetrics = headingMatch[1]!.toLowerCase().includes("metric");
      continue;
    }
    const fieldMatch = rawLine.match(/^-\s+\*\*([A-Za-z0-9_]+)\*\*:\s*(.*)$/);
    if (fieldMatch) {
      flushCurrent();
      currentKey = fieldMatch[1]!.toLowerCase();
      currentLines = [fieldMatch[2] ?? ""];
      continue;
    }
    if (currentKey) {
      currentLines.push(rawLine);
    }
  }
  flushCurrent();
  return { fields, metrics };
}

function extractMarkdownImages(markdown: string): XMediaItem[] {
  const out: XMediaItem[] = [];
  const seen = new Set<string>();
  for (const match of markdown.matchAll(/!\[([^\]]*)\]\((https?:\/\/[^\s)]+)\)/g)) {
    const altText = match[1]?.trim() || undefined;
    const url = match[2]?.trim() ?? "";
    if (!url || seen.has(url)) continue;
    seen.add(url);
    out.push({ type: "photo", url, altText });
  }
  return out;
}

export function parseFirecrawlXMarkdown(
  markdown: string,
  metadata: Record<string, unknown> | undefined,
  normalized: NormalizedXUrl,
): ExtractedXPost {
  const trimmed = markdown.trim();
  if (!trimmed) {
    throw new Error("Firecrawl returned empty markdown");
  }
  if (
    trimmed.length < 400
    && /log in to x|don['’]t miss what['’]s happening|something went wrong\. try reloading/i.test(trimmed)
    && !/^-\s+\*\*text\*\*:/im.test(trimmed)
  ) {
    throw new Error("Firecrawl hit an X login wall or unavailable shell page");
  }

  const sectionSplits = trimmed.split(/^##\s+\d+\s*$/m);
  const parsedSections: FirecrawlParsedTweetSection[] = [];
  if (sectionSplits.length > 1) {
    for (const chunk of sectionSplits.slice(1)) {
      const parsed = parseFirecrawlTweetSection(chunk);
      if (parsed.fields.has("text") || parsed.fields.has("id")) {
        parsedSections.push(parsed);
      }
    }
  } else if (/^-\s+\*\*text\*\*:/im.test(trimmed)) {
    const parsed = parseFirecrawlTweetSection(trimmed);
    if (parsed.fields.has("text") || parsed.fields.has("id")) {
      parsedSections.push(parsed);
    }
  }

  const h1Match = trimmed.match(/^#\s+(.+)$/m);
  const fallbackTitle = asString(metadata?.title).trim() || h1Match?.[1]?.trim() || "";

  if (parsedSections.length > 0) {
    const primary =
      (normalized.tweetId
        ? parsedSections.find((s) => s.fields.get("id") === normalized.tweetId)
        : undefined)
      ?? parsedSections[0]!;
    const f = primary.fields;
    const m = primary.metrics;
    const id = f.get("id") || normalized.tweetId || normalized.articleId || "unknown";
    const authorHandle = (f.get("username") || normalized.screenName || "unknown").replace(/^@/, "");
    const authorName = f.get("name") || fallbackTitle || authorHandle;
    const url = (f.get("url") || normalized.canonicalUrl).replace("https://twitter.com/", "https://x.com/");
    const text = f.get("text") || "";

    const thread: ExtractedXThreadItem[] = [];
    if (parsedSections.length > 1) {
      for (const sec of parsedSections) {
        const sId = sec.fields.get("id") || "";
        const sText = sec.fields.get("text") || "";
        if (!sText) continue;
        const sHandle = (sec.fields.get("username") || authorHandle).replace(/^@/, "");
        thread.push({
          id: sId || id,
          authorHandle: sHandle,
          authorName: sec.fields.get("name") || sHandle,
          text: sText,
          createdAt: sec.fields.get("created_at") || undefined,
          url: (sec.fields.get("url") || `https://x.com/${sHandle}/status/${sId || id}`).replace(
            "https://twitter.com/",
            "https://x.com/",
          ),
        });
      }
    }

    const combinedText = [text, ...thread.map((t) => t.text)].join("\n");
    const metricsObj = {
      likes: m.get("like_count") ?? m.get("likes"),
      reposts: m.get("repost_count") ?? m.get("retweet_count") ?? m.get("reposts"),
      replies: m.get("reply_count") ?? m.get("replies"),
      bookmarks: m.get("bookmark_count") ?? m.get("bookmarks"),
      views: m.get("impression_count") ?? m.get("view_count") ?? m.get("views"),
    };
    const hasMetrics = Object.values(metricsObj).some((v) => v !== undefined);

    return {
      id,
      url,
      authorHandle,
      authorName,
      authorBio: f.get("description") || undefined,
      createdAt: f.get("created_at") || undefined,
      text,
      isNoteTweet: text.length > 280,
      thread,
      replies: [],
      media: extractMarkdownImages(trimmed),
      externalUrls: extractExternalUrlsFromText(combinedText),
      expandedLinks: [],
      metrics: hasMetrics ? metricsObj : undefined,
      backendUsed: "firecrawl",
      completeness: "full",
      warnings: [],
    };
  }

  const id = normalized.tweetId ?? normalized.articleId ?? "unknown";
  const authorHandle = (normalized.screenName || "unknown").replace(/^@/, "");
  const isArticle = normalized.kind === "article";
  const article: ExtractedXArticle | undefined = isArticle
    ? {
        title: fallbackTitle || "(X Article)",
        markdown: trimmed,
      }
    : undefined;
  const text = isArticle ? (fallbackTitle || trimmed.slice(0, 200)) : trimmed;

  return {
    id,
    url: normalized.canonicalUrl,
    authorHandle,
    authorName: fallbackTitle || authorHandle,
    text,
    article,
    thread: [],
    replies: [],
    media: extractMarkdownImages(trimmed),
    externalUrls: extractExternalUrlsFromText(trimmed),
    expandedLinks: [],
    backendUsed: "firecrawl",
    completeness: "full",
    warnings: [],
  };
}

export async function extractViaFirecrawl(
  normalized: NormalizedXUrl,
  deps: ExtractorDeps,
): Promise<ExtractedXPost> {
  const apiKey = (deps.firecrawlApiKey ?? "").trim();
  if (!apiKey) {
    throw new Error("Firecrawl API key is not configured");
  }
  const fetchFn = deps.fetchFn ?? fetch;
  const base = (deps.firecrawlBaseUrl ?? "https://api.firecrawl.dev").replace(/\/+$/, "");
  const res = await fetchFn(`${base}/v2/scrape`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${apiKey}`,
      "Content-Type": "application/json",
      "User-Agent": "CodingRewindXBridge/1.0",
    },
    body: JSON.stringify({
      url: normalized.canonicalUrl,
      formats: ["markdown"],
      onlyMainContent: true,
    }),
    signal: AbortSignal.timeout(25_000),
  });
  if (!res.ok) {
    throw new Error(`Firecrawl HTTP ${res.status}`);
  }
  const parsed = await res.json();
  if (!isRecord(parsed) || parsed.success !== true || !isRecord(parsed.data)) {
    const errMsg = isRecord(parsed) ? asString(parsed.error) : "";
    throw new Error(`Firecrawl scrape unsuccessful${errMsg ? `: ${errMsg}` : ""}`);
  }
  const markdown = asString(parsed.data.markdown);
  const metadata = isRecord(parsed.data.metadata) ? parsed.data.metadata : undefined;
  return parseFirecrawlXMarkdown(markdown, metadata, normalized);
}

async function runXurlJson(
  endpointPath: string,
  deps: ExtractorDeps,
): Promise<Record<string, unknown>> {
  const execFn: ExecFileFn = deps.execFileFn ?? execFileAsync;
  const bin = deps.xurlBin ?? "xurl";
  const args = [endpointPath];
  assertReadOnlyXurlArgs(args);
  const { stdout } = await execFn(bin, args, {
    timeout: 25_000,
    maxBuffer: 8 * 1024 * 1024,
  });
  const parsed = JSON.parse(stdout);
  if (!isRecord(parsed)) {
    throw new Error("xurl returned non-object JSON");
  }
  if (Array.isArray(parsed.errors) && parsed.errors.length > 0 && !parsed.data) {
    throw new Error(`X API v2 error: ${JSON.stringify(parsed.errors).slice(0, 300)}`);
  }
  return parsed;
}

function parseXApiTweetObject(
  tweet: Record<string, unknown>,
  usersById: Map<string, Record<string, unknown>>,
  tweetsById: Map<string, Record<string, unknown>>,
  mediaByKey: Map<string, Record<string, unknown>>,
  articlePlainText?: { title?: string; plainText?: string },
): ExtractedXPost {
  const id = asString(tweet.id);
  const authorId = asString(tweet.author_id);
  const user = usersById.get(authorId);
  const authorHandle = asString(user?.username) || "unknown";
  const authorName = asString(user?.name) || authorHandle;
  const noteTweet = isRecord(tweet.note_tweet) ? tweet.note_tweet : undefined;
  const fullText = asString(noteTweet?.text) || asString(tweet.text);
  const metrics = isRecord(tweet.public_metrics) ? tweet.public_metrics : undefined;

  let quotedPost: QuotedXPost | undefined;
  const refTweets = Array.isArray(tweet.referenced_tweets) ? tweet.referenced_tweets : [];
  for (const ref of refTweets) {
    if (!isRecord(ref) || asString(ref.type) !== "quoted") continue;
    const refId = asString(ref.id);
    const refObj = tweetsById.get(refId);
    if (refObj) {
      const refUser = usersById.get(asString(refObj.author_id));
      const refHandle = asString(refUser?.username) || "unknown";
      const refNote = isRecord(refObj.note_tweet) ? refObj.note_tweet : undefined;
      quotedPost = {
        id: refId,
        url: `https://x.com/${refHandle}/status/${refId}`,
        authorHandle: refHandle,
        authorName: asString(refUser?.name) || refHandle,
        text: asString(refNote?.text) || asString(refObj.text),
        createdAt: asString(refObj.created_at) || undefined,
      };
    }
  }

  const media: XMediaItem[] = [];
  const attachments = isRecord(tweet.attachments) ? tweet.attachments : undefined;
  const mediaKeys = Array.isArray(attachments?.media_keys) ? attachments.media_keys : [];
  for (const key of mediaKeys) {
    const m = mediaByKey.get(String(key));
    if (!m) continue;
    const url = asString(m.url) || asString(m.preview_image_url);
    if (!url) continue;
    const rawType = asString(m.type).toLowerCase();
    media.push({
      type: rawType === "photo" ? "photo" : rawType === "video" ? "video" : rawType === "animated_gif" ? "gif" : "unknown",
      url,
      altText: asString(m.alt_text) || undefined,
    });
  }

  const entityUrls: string[] = [];
  const entities = isRecord(tweet.entities) ? tweet.entities : undefined;
  const rawUrls = Array.isArray(entities?.urls) ? entities.urls : [];
  for (const u of rawUrls) {
    if (!isRecord(u)) continue;
    const expanded = asString(u.unwound_url) || asString(u.expanded_url) || asString(u.url);
    if (expanded) entityUrls.push(expanded);
  }
  const externalUrls = Array.from(
    new Set([...entityUrls.filter((u) => !/^https?:\/\/(www\.)?(x|twitter)\.com\//i.test(u)), ...extractExternalUrlsFromText(fullText)]),
  );

  const article: ExtractedXArticle | undefined =
    articlePlainText?.plainText
      ? {
          title: articlePlainText.title || "(X Article)",
          markdown: articlePlainText.plainText,
        }
      : undefined;

  return {
    id,
    url: `https://x.com/${authorHandle}/status/${id}`,
    authorHandle,
    authorName,
    createdAt: asString(tweet.created_at) || undefined,
    text: fullText,
    isNoteTweet: Boolean(noteTweet?.text),
    article,
    thread: [],
    replies: [],
    quotedPost,
    media,
    externalUrls,
    expandedLinks: [],
    metrics: metrics
      ? {
          likes: asNumber(metrics.like_count),
          reposts: asNumber(metrics.retweet_count),
          replies: asNumber(metrics.reply_count),
          bookmarks: asNumber(metrics.bookmark_count),
          views: asNumber(metrics.impression_count),
        }
      : undefined,
    backendUsed: "x_api_v2",
    completeness: "full",
    warnings: [],
  };
}

function buildXApiIncludesMaps(includes: unknown): {
  usersById: Map<string, Record<string, unknown>>;
  tweetsById: Map<string, Record<string, unknown>>;
  mediaByKey: Map<string, Record<string, unknown>>;
} {
  const usersById = new Map<string, Record<string, unknown>>();
  const tweetsById = new Map<string, Record<string, unknown>>();
  const mediaByKey = new Map<string, Record<string, unknown>>();
  if (!isRecord(includes)) return { usersById, tweetsById, mediaByKey };
  for (const u of Array.isArray(includes.users) ? includes.users : []) {
    if (isRecord(u) && asString(u.id)) usersById.set(asString(u.id), u);
  }
  for (const t of Array.isArray(includes.tweets) ? includes.tweets : []) {
    if (isRecord(t) && asString(t.id)) tweetsById.set(asString(t.id), t);
  }
  for (const m of Array.isArray(includes.media) ? includes.media : []) {
    if (isRecord(m) && asString(m.media_key)) mediaByKey.set(asString(m.media_key), m);
  }
  return { usersById, tweetsById, mediaByKey };
}

function mightContainXArticle(tweet: Record<string, unknown>): boolean {
  const entities = isRecord(tweet.entities) ? tweet.entities : undefined;
  const urls = Array.isArray(entities?.urls) ? entities.urls : [];
  for (const u of urls) {
    if (!isRecord(u)) continue;
    const expanded = asString(u.expanded_url) || asString(u.url);
    if (/x\.com\/i\/article\//i.test(expanded)) return true;
  }
  return /https?:\/\/(?:t\.co|x\.com\/i\/article)\//i.test(asString(tweet.text)) && asString(tweet.text).length < 180;
}

export async function extractViaXApiV2(
  normalized: NormalizedXUrl,
  deps: ExtractorDeps,
): Promise<ExtractedXPost> {
  if (normalized.kind !== "status" || !normalized.tweetId) {
    throw new Error("X API v2 requires a numeric status ID (bare /i/article/ links must use local CLI)");
  }
  const tweetId = normalized.tweetId;
  // IMPORTANT: Never mix `note_tweet` and `article` in the same `tweet.fields` query.
  const mainEndpoint =
    `/2/tweets/${tweetId}?tweet.fields=created_at,author_id,conversation_id,entities,referenced_tweets,attachments,public_metrics,note_tweet`
    + `&expansions=author_id,referenced_tweets.id,attachments.media_keys`
    + `&user.fields=username,name`
    + `&media.fields=url,preview_image_url,alt_text,type`;

  const mainResp = await runXurlJson(mainEndpoint, deps);
  if (!isRecord(mainResp.data)) {
    throw new Error(`X API v2 did not return tweet ${tweetId}`);
  }
  const maps = buildXApiIncludesMaps(mainResp.includes);

  let articleData: { title?: string; plainText?: string } | undefined;
  if (mightContainXArticle(mainResp.data)) {
    try {
      const articleResp = await runXurlJson(`/2/tweets/${tweetId}?tweet.fields=article`, deps);
      const dataObj = isRecord(articleResp.data) ? articleResp.data : undefined;
      const art = isRecord(dataObj?.article) ? dataObj.article : undefined;
      const plainText = asString(art?.plain_text).trim();
      if (plainText) {
        articleData = { title: asString(art?.title).trim() || undefined, plainText };
      }
    } catch {
      // Article probe is best-effort for short link tweets.
    }
  }

  return parseXApiTweetObject(mainResp.data, maps.usersById, maps.tweetsById, maps.mediaByKey, articleData);
}

export async function fetchBookmarksViaXApiV2(
  options: FetchBookmarksOptions,
  deps: ExtractorDeps,
): Promise<BookmarkFetchBatch> {
  const limit = Math.max(1, Math.min(options.limit ?? 20, 50));
  const known = options.knownTweetIds ?? new Set<string>();
  const meResp = await runXurlJson("/2/users/me", deps);
  const meId = isRecord(meResp.data) ? asString(meResp.data.id) : "";
  if (!meId) {
    throw new Error("X API v2 /2/users/me did not return authenticated user id");
  }

  const posts: ExtractedXPost[] = [];
  const warnings: string[] = [];
  let paginationToken: string | undefined;
  let consecutiveKnown = 0;
  let fetchedObjects = 0;

  while (posts.length < limit) {
    const pageSize = Math.min(20, limit - posts.length + 5);
    let endpoint =
      `/2/users/${meId}/bookmarks?max_results=${Math.max(10, Math.min(100, pageSize))}`
      + `&tweet.fields=created_at,author_id,conversation_id,entities,referenced_tweets,attachments,public_metrics,note_tweet`
      + `&expansions=author_id,referenced_tweets.id,attachments.media_keys`
      + `&user.fields=username,name`
      + `&media.fields=url,preview_image_url,alt_text,type`;
    if (paginationToken) {
      endpoint += `&pagination_token=${encodeURIComponent(paginationToken)}`;
    }
    const resp = await runXurlJson(endpoint, deps);
    const items = Array.isArray(resp.data) ? resp.data : [];
    const maps = buildXApiIncludesMaps(resp.includes);
    fetchedObjects += items.length;

    for (const item of items) {
      if (!isRecord(item)) continue;
      const id = asString(item.id);
      if (!id) continue;
      if (known.has(id)) {
        consecutiveKnown += 1;
        if (consecutiveKnown >= 5) {
          return {
            posts,
            backendUsed: "x_api_v2",
            estimatedCostUsd: Number((fetchedObjects * 0.001).toFixed(4)),
            warnings,
          };
        }
        continue;
      }
      consecutiveKnown = 0;
      let articleData: { title?: string; plainText?: string } | undefined;
      if (mightContainXArticle(item)) {
        try {
          const artResp = await runXurlJson(`/2/tweets/${id}?tweet.fields=article`, deps);
          const dataObj = isRecord(artResp.data) ? artResp.data : undefined;
          const art = isRecord(dataObj?.article) ? dataObj.article : undefined;
          const plain = asString(art?.plain_text).trim();
          if (plain) articleData = { title: asString(art?.title).trim() || undefined, plainText: plain };
        } catch {
          warnings.push(`Article fetch skipped for bookmark ${id}`);
        }
      }
      posts.push(parseXApiTweetObject(item, maps.usersById, maps.tweetsById, maps.mediaByKey, articleData));
      if (posts.length >= limit) break;
    }

    const meta = isRecord(resp.meta) ? resp.meta : undefined;
    paginationToken = asString(meta?.next_token) || undefined;
    if (!paginationToken || items.length === 0) break;
  }

  return {
    posts,
    backendUsed: "x_api_v2",
    estimatedCostUsd: Number((fetchedObjects * 0.001).toFixed(4)),
    warnings,
  };
}

function parseLocalCliPostPayload(raw: unknown, fallbackUrl: string): ExtractedXPost {
  let payload: unknown = raw;
  if (isRecord(raw) && raw.ok === true && "data" in raw) {
    payload = raw.data;
  }
  const items = Array.isArray(payload) ? payload : isRecord(payload) ? [payload] : [];
  if (items.length === 0) {
    throw new Error("Local X CLI returned empty dataset");
  }
  const first = items[0];
  if (!isRecord(first)) {
    throw new Error("Local X CLI returned malformed first item");
  }

  const isArticleShape = typeof first.content === "string" && typeof first.title === "string" && !("text" in first);
  const authorHandle = asString(first.author) || asString(first.screen_name) || "unknown";
  const url = asString(first.url) || fallbackUrl;
  const idMatch = url.match(/\/status\/(\d+)/);
  const id = asString(first.id) || idMatch?.[1] || "unknown";
  const text = isArticleShape ? asString(first.title) : asString(first.text);
  const article: ExtractedXArticle | undefined = isArticleShape
    ? { title: asString(first.title), markdown: asString(first.content) }
    : undefined;

  const thread: ExtractedXThreadItem[] = [];
  if (!isArticleShape && items.length > 1) {
    for (const row of items) {
      if (!isRecord(row)) continue;
      const rowAuthor = asString(row.author) || authorHandle;
      const rowText = asString(row.text).trim();
      const rowId = asString(row.id);
      if (rowText && rowId) {
        thread.push({
          id: rowId,
          authorHandle: rowAuthor,
          authorName: rowAuthor,
          text: rowText,
          createdAt: asString(row.created_at) || undefined,
          url: asString(row.url) || `https://x.com/${rowAuthor}/status/${rowId}`,
        });
      }
    }
  }

  const media: XMediaItem[] = [];
  const rawMediaUrls = Array.isArray(first.media_urls) ? first.media_urls : [];
  for (const mUrl of rawMediaUrls) {
    if (typeof mUrl === "string" && mUrl) {
      media.push({ type: "unknown", url: mUrl });
    }
  }

  const quotedRaw = isRecord(first.quoted_tweet) ? first.quoted_tweet : undefined;
  const quotedPost: QuotedXPost | undefined = quotedRaw
    ? {
        id: asString(quotedRaw.id) || "unknown",
        url: asString(quotedRaw.url),
        authorHandle: asString(quotedRaw.author) || "unknown",
        authorName: asString(quotedRaw.author) || "unknown",
        text: asString(quotedRaw.text),
      }
    : undefined;

  const combinedText = [text, article?.markdown ?? "", quotedPost?.text ?? "", ...thread.map((t) => t.text)].join("\n");

  return {
    id,
    url,
    authorHandle,
    authorName: authorHandle,
    authorBio: asString(first.bio) || undefined,
    createdAt: asString(first.created_at) || undefined,
    text,
    article,
    thread,
    replies: [],
    quotedPost,
    media,
    externalUrls: extractExternalUrlsFromText(combinedText),
    expandedLinks: [],
    metrics: {
      likes: asNumber(first.likes),
      reposts: asNumber(first.retweets),
      bookmarks: asNumber(first.bookmarks),
      views: asNumber(first.views),
    },
    backendUsed: "local_cli",
    completeness: "full",
    warnings: [],
  };
}

export async function extractViaLocalCli(
  normalized: NormalizedXUrl,
  deps: ExtractorDeps,
): Promise<ExtractedXPost> {
  const execFn: ExecFileFn = deps.execFileFn ?? execFileAsync;
  const twitterCliBin = deps.twitterCliBin ?? "twitter";
  const opencliBin = deps.opencliBin ?? "opencli";
  const errors: string[] = [];

  const tcArgs = normalized.kind === "article"
    ? ["article", normalized.canonicalUrl, "--json"]
    : ["tweet", normalized.canonicalUrl, "--json"];
  try {
    assertReadOnlyLocalCliArgs(tcArgs);
    const { stdout } = await execFn(twitterCliBin, tcArgs, {
      timeout: 30_000,
      maxBuffer: 8 * 1024 * 1024,
    });
    return parseLocalCliPostPayload(JSON.parse(stdout), normalized.canonicalUrl);
  } catch (err) {
    errors.push(`twitter-cli: ${err instanceof Error ? err.message : String(err)}`);
  }

  const ocArgs = normalized.kind === "article"
    ? ["twitter", "article", normalized.canonicalUrl, "-f", "json"]
    : ["twitter", "thread", normalized.canonicalUrl, "-f", "json"];
  try {
    assertReadOnlyLocalCliArgs(ocArgs);
    const { stdout } = await execFn(opencliBin, ocArgs, {
      timeout: 35_000,
      maxBuffer: 8 * 1024 * 1024,
    });
    return parseLocalCliPostPayload(JSON.parse(stdout), normalized.canonicalUrl);
  } catch (err) {
    errors.push(`opencli: ${err instanceof Error ? err.message : String(err)}`);
  }

  throw new Error(`All local X CLI backends failed (${errors.join(" | ")})`);
}

export async function fetchBookmarksViaLocalCli(
  options: FetchBookmarksOptions,
  deps: ExtractorDeps,
): Promise<BookmarkFetchBatch> {
  const execFn: ExecFileFn = deps.execFileFn ?? execFileAsync;
  const twitterCliBin = deps.twitterCliBin ?? "twitter";
  const opencliBin = deps.opencliBin ?? "opencli";
  const limit = Math.max(1, Math.min(options.limit ?? 20, 50));
  const known = options.knownTweetIds ?? new Set<string>();
  const errors: string[] = [];

  const toBatch = (raw: unknown): BookmarkFetchBatch => {
    let payload: unknown = raw;
    if (isRecord(raw) && raw.ok === true && "data" in raw) {
      payload = raw.data;
    }
    const rows = Array.isArray(payload) ? payload : [];
    const posts: ExtractedXPost[] = [];
    for (const row of rows) {
      if (!isRecord(row)) continue;
      const id = asString(row.id);
      if (id && known.has(id)) continue;
      posts.push(parseLocalCliPostPayload([row], asString(row.url) || `https://x.com/i/status/${id}`));
      if (posts.length >= limit) break;
    }
    return {
      posts,
      backendUsed: "local_cli",
      estimatedCostUsd: 0,
      warnings: [],
    };
  };

  if (options.folder) {
    const ocArgs = ["twitter", "bookmark-folder", options.folder, "--limit", String(limit), "-f", "json"];
    assertReadOnlyLocalCliArgs(ocArgs);
    const { stdout } = await execFn(opencliBin, ocArgs, {
      timeout: 40_000,
      maxBuffer: 8 * 1024 * 1024,
    });
    return toBatch(JSON.parse(stdout));
  }

  try {
    const tcArgs = ["bookmarks", "--max", String(limit), "--json"];
    assertReadOnlyLocalCliArgs(tcArgs);
    const { stdout } = await execFn(twitterCliBin, tcArgs, {
      timeout: 35_000,
      maxBuffer: 8 * 1024 * 1024,
    });
    return toBatch(JSON.parse(stdout));
  } catch (err) {
    errors.push(`twitter-cli: ${err instanceof Error ? err.message : String(err)}`);
  }

  try {
    const ocArgs = ["twitter", "bookmarks", "--limit", String(limit), "-f", "json"];
    assertReadOnlyLocalCliArgs(ocArgs);
    const { stdout } = await execFn(opencliBin, ocArgs, {
      timeout: 40_000,
      maxBuffer: 8 * 1024 * 1024,
    });
    return toBatch(JSON.parse(stdout));
  } catch (err) {
    errors.push(`opencli: ${err instanceof Error ? err.message : String(err)}`);
  }

  throw new Error(`Local bookmark sync failed (${errors.join(" | ")})`);
}

export async function extractXPost(
  rawUrl: string,
  options: ExtractPostOptions = {},
  deps: ExtractorDeps = {},
): Promise<ExtractedXPost> {
  const normalized = await resolveXUrl(rawUrl, deps.fetchFn ?? fetch);
  const prefer = options.preferBackend ?? "auto";

  const hasFirecrawl = Boolean(deps.firecrawlApiKey?.trim());
  const order: ExtractorBackend[] =
    prefer === "fxtwitter" || prefer === "firecrawl" || prefer === "x_api_v2" || prefer === "local_cli"
      ? [prefer]
      : normalized.kind === "article"
        ? (hasFirecrawl ? ["firecrawl", "local_cli"] : ["local_cli"])
        : (hasFirecrawl
          ? ["fxtwitter", "firecrawl", "x_api_v2", "local_cli"]
          : ["fxtwitter", "x_api_v2", "local_cli"]);

  const errors: string[] = [];
  for (const backend of order) {
    try {
      if (backend === "fxtwitter") {
        return await extractViaFxTwitter(normalized, options, deps);
      }
      if (backend === "firecrawl") {
        return await extractViaFirecrawl(normalized, deps);
      }
      if (backend === "x_api_v2") {
        return await extractViaXApiV2(normalized, deps);
      }
      return await extractViaLocalCli(normalized, deps);
    } catch (err) {
      errors.push(`${backend}: ${err instanceof Error ? err.message : String(err)}`);
    }
  }

  throw new Error(`Failed to extract X post ${normalized.canonicalUrl}: ${errors.join(" ; ")}`);
}

export async function fetchXBookmarks(
  options: FetchBookmarksOptions = {},
  deps: ExtractorDeps = {},
): Promise<BookmarkFetchBatch> {
  const prefer = options.preferBackend ?? "auto";
  const order: ExtractorBackend[] =
    options.folder
      ? ["local_cli"]
      : prefer === "local_cli"
        ? ["local_cli"]
        : prefer === "x_api_v2"
          ? ["x_api_v2"]
          : ["x_api_v2", "local_cli"];

  const errors: string[] = [];
  for (const backend of order) {
    try {
      if (backend === "x_api_v2") {
        return await fetchBookmarksViaXApiV2(options, deps);
      }
      return await fetchBookmarksViaLocalCli(options, deps);
    } catch (err) {
      errors.push(`${backend}: ${err instanceof Error ? err.message : String(err)}`);
    }
  }

  throw new Error(`Failed to fetch X bookmarks: ${errors.join(" ; ")}`);
}
