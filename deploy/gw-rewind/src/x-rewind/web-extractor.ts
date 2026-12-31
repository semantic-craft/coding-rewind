import { Defuddle } from "defuddle/node";
import { parseHTML } from "linkedom";
import { extractExternalUrlsFromText } from "./extractors.js";
import type { ExtractedWebArticle, NormalizedWebUrl, PreferredBackend, XMediaItem } from "./types.js";
import { assertSafePublicUrl, isWeChatArticleHost } from "./url-normalizer.js";

const MAX_HTML_BYTES = 8 * 1024 * 1024;
const MAX_REDIRECT_HOPS = 5;

const WECHAT_MOBILE_UA =
  "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 MicroMessenger/8.0.50(0x1800323d) NetType/WIFI Language/zh_CN";

const GENERIC_WEB_UA =
  "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.2 Safari/605.1.15";

const WECHAT_UNAVAILABLE_PATTERNS: Array<{ re: RegExp; reason: string }> = [
  { re: /wappoc_appmsgcaptcha|secitptpage\/verify/i, reason: "WeChat article requires human verification (captcha)" },
  { re: /环境异常[\s\S]{0,80}完成验证/, reason: "WeChat article requires human verification (环境异常)" },
  { re: /该内容已被发布者删除/, reason: "WeChat article was deleted by its publisher" },
  { re: /此内容因违规无法查看/, reason: "WeChat article is unavailable due to policy violation" },
  { re: /此内容因涉嫌违反相关法律法规/, reason: "WeChat article is unavailable due to regulatory restriction" },
  { re: /该公众号已迁移|帐号已迁移/, reason: "WeChat Official Account has migrated" },
];

const JS_CHALLENGE_PATTERNS: RegExp[] = [
  /just a moment\.{3}/i,
  /attention required!\s*\|\s*cloudflare/i,
  /enable javascript and cookies to continue/i,
  /checking your browser before accessing/i,
];

export interface WebExtractorDeps {
  fetchFn?: typeof fetch;
  firecrawlBaseUrl?: string;
  firecrawlApiKey?: string;
  jinaBaseUrl?: string;
}

export interface ExtractWebOptions {
  preferBackend?: PreferredBackend;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value && typeof value === "object" && !Array.isArray(value));
}

function asString(value: unknown): string {
  return typeof value === "string" ? value : "";
}

function decodeHtmlEntities(raw: string): string {
  return raw
    .replace(/&amp;/g, "&")
    .replace(/&lt;/g, "<")
    .replace(/&gt;/g, ">")
    .replace(/&quot;/g, "\"")
    .replace(/&#39;|&apos;/g, "'")
    .replace(/&nbsp;/g, " ")
    .replace(/&#(\d+);/g, (_, num: string) => {
      const code = Number(num);
      return Number.isFinite(code) && code > 0 ? String.fromCodePoint(code) : "";
    })
    .replace(/&#x([0-9a-fA-F]+);/g, (_, hex: string) => {
      const code = Number.parseInt(hex, 16);
      return Number.isFinite(code) && code > 0 ? String.fromCodePoint(code) : "";
    })
    .trim();
}

export function detectWeChatUnavailableReason(text: string): string | null {
  for (const item of WECHAT_UNAVAILABLE_PATTERNS) {
    if (item.re.test(text)) {
      return item.reason;
    }
  }
  return null;
}

function looksLikeJsChallenge(text: string): boolean {
  const sample = text.slice(0, 4000);
  return JS_CHALLENGE_PATTERNS.some((re) => re.test(sample));
}

function safeHttpsUrl(raw: string | null | undefined, baseUrl: string): string | null {
  if (!raw) return null;
  const trimmed = raw.trim();
  if (!trimmed || trimmed.startsWith("data:") || trimmed.startsWith("javascript:")) return null;
  try {
    const resolved = new URL(trimmed, baseUrl);
    if (resolved.protocol !== "https:" && resolved.protocol !== "http:") return null;
    if (resolved.protocol === "http:" && resolved.hostname.endsWith(".qpic.cn")) {
      resolved.protocol = "https:";
    }
    return resolved.toString();
  } catch {
    return null;
  }
}

async function readResponseTextWithCap(res: Response, maxBytes: number): Promise<string> {
  const contentLength = Number(res.headers.get("content-length") ?? "0");
  if (Number.isFinite(contentLength) && contentLength > maxBytes) {
    await res.body?.cancel().catch(() => {});
    throw new Error(`Response body exceeds limit (${contentLength} > ${maxBytes} bytes)`);
  }
  if (!res.body) {
    const text = await res.text();
    if (Buffer.byteLength(text, "utf8") > maxBytes) {
      throw new Error(`Response body exceeds limit (${maxBytes} bytes)`);
    }
    return text;
  }
  const reader = res.body.getReader();
  const chunks: Uint8Array[] = [];
  let total = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      if (!value) continue;
      total += value.byteLength;
      if (total > maxBytes) {
        await reader.cancel().catch(() => {});
        throw new Error(`Response body exceeds limit (${maxBytes} bytes)`);
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  return Buffer.concat(chunks, total).toString("utf8");
}

async function fetchHtmlSafely(
  startUrl: string,
  fetchFn: typeof fetch,
  headers: Record<string, string>,
): Promise<{ finalUrl: string; html: string; contentType: string }> {
  let current = assertSafePublicUrl(startUrl).toString();
  for (let hop = 0; hop <= MAX_REDIRECT_HOPS; hop++) {
    const res = await fetchFn(current, {
      method: "GET",
      redirect: "manual",
      headers,
      signal: AbortSignal.timeout(15_000),
    });

    if (res.status >= 300 && res.status < 400) {
      const loc = res.headers.get("location");
      await res.body?.cancel().catch(() => {});
      if (!loc) {
        throw new Error(`Redirect (${res.status}) without Location header from ${current}`);
      }
      if (hop === MAX_REDIRECT_HOPS) {
        throw new Error(`Too many redirects fetching ${startUrl}`);
      }
      current = assertSafePublicUrl(new URL(loc, current).toString()).toString();
      continue;
    }

    if (!res.ok) {
      await res.body?.cancel().catch(() => {});
      throw new Error(`HTTP ${res.status} fetching ${current}`);
    }

    const contentType = (res.headers.get("content-type") ?? "text/html").toLowerCase();
    if (
      !contentType.includes("text/html")
      && !contentType.includes("application/xhtml+xml")
      && !contentType.includes("text/plain")
    ) {
      await res.body?.cancel().catch(() => {});
      throw new Error(`Unsupported Content-Type (${contentType}) from ${current}`);
    }

    const html = await readResponseTextWithCap(res, MAX_HTML_BYTES);
    return { finalUrl: current, html, contentType };
  }
  throw new Error(`Failed to fetch ${startUrl}`);
}

export interface WeChatMetadata {
  title?: string;
  accountName?: string;
  authorName?: string;
  publishedAt?: string;
  coverImageUrl?: string;
}

export function extractWeChatMetadata(html: string, document: Document, baseUrl: string): WeChatMetadata {
  const queryText = (selector: string): string | undefined => {
    const text = document.querySelector(selector)?.textContent?.replace(/\s+/g, " ").trim();
    return text || undefined;
  };
  const metaContent = (selector: string): string | undefined => {
    const val = document.querySelector(selector)?.getAttribute("content")?.trim();
    return val ? decodeHtmlEntities(val) : undefined;
  };

  const scriptTitleMatch = html.match(/var\s+msg_title\s*=\s*['"]([^'"]+)['"]/);
  const title =
    queryText("#activity-name")
    || metaContent('meta[property="og:title"]')
    || (scriptTitleMatch?.[1] ? decodeHtmlEntities(scriptTitleMatch[1]) : undefined);

  const scriptNickMatch =
    html.match(/var\s+nickname\s*=\s*htmlDecode\(\s*["']([^"']+)["']\s*\)/)
    || html.match(/var\s+nickname\s*=\s*["']([^"']+)["']/);
  const accountName =
    queryText("#js_name")
    || (scriptNickMatch?.[1] ? decodeHtmlEntities(scriptNickMatch[1]) : undefined)
    || queryText(".profile_nickname");

  const authorRaw =
    queryText("#js_author_name")
    || queryText(".rich_media_meta_text")
    || metaContent('meta[name="author"]');
  const authorName = authorRaw && authorRaw !== accountName ? authorRaw : undefined;

  let publishedAt: string | undefined;
  const ctMatch = html.match(/var\s+ct\s*=\s*["'](\d{9,11})["']/);
  if (ctMatch?.[1]) {
    const ms = Number(ctMatch[1]) * 1000;
    if (Number.isFinite(ms) && ms > 946_684_800_000) {
      publishedAt = new Date(ms).toISOString();
    }
  }
  if (!publishedAt) {
    const createTimeMatch = html.match(/var\s+createTime\s*=\s*['"]([^'"]+)['"]/);
    publishedAt = queryText("#publish_time") || createTimeMatch?.[1]?.trim() || undefined;
  }

  const cdnCoverMatch = html.match(/var\s+msg_cdn_url\s*=\s*["']([^"']+)["']/);
  const coverImageUrl =
    safeHttpsUrl(metaContent('meta[property="og:image"]'), baseUrl)
    || safeHttpsUrl(cdnCoverMatch?.[1], baseUrl)
    || undefined;

  return { title, accountName, authorName, publishedAt, coverImageUrl };
}

/**
 * Normalizes WeChat `#js_content` DOM before Defuddle conversion:
 * - Unhides `#js_content` (`visibility: hidden; opacity: 0`)
 * - Promotes `data-src` / `data-actualsrc` / `data-original` -> `src` on images
 * - Cleans `.code-snippet__fix` blocks (removes line-number gutters and joins code lines)
 * - Removes QR/toolbar boilerplate
 */
export function preprocessWeChatDocument(document: Document, baseUrl: string): {
  hasJsContent: boolean;
  media: XMediaItem[];
} {
  const jsContent = document.querySelector("#js_content");
  if (!jsContent) {
    return { hasJsContent: false, media: [] };
  }

  jsContent.removeAttribute("style");

  for (const selector of [
    "#js_pc_qr_code",
    ".qr_code_pc",
    ".rich_media_tool",
    ".code-snippet__line-index",
    ".reward_area",
    "script",
    "style",
  ]) {
    for (const el of Array.from(jsContent.querySelectorAll(selector))) {
      el.remove();
    }
  }

  // Convert WeChat code-snippet blocks into clean <pre><code> so Defuddle preserves line breaks.
  for (const snippet of Array.from(jsContent.querySelectorAll(".code-snippet__fix"))) {
    const pre = snippet.querySelector("pre");
    const lang = pre?.getAttribute("data-lang")?.trim() || "";
    const codeEls = Array.from(snippet.querySelectorAll("code"));
    const lines = codeEls.length > 0
      ? codeEls.map((el) => (el.textContent ?? "").replace(/\u00a0/g, " "))
      : [(pre?.textContent ?? snippet.textContent ?? "").replace(/\u00a0/g, " ")];
    const cleanPre = document.createElement("pre");
    const cleanCode = document.createElement("code");
    if (lang) cleanCode.setAttribute("class", `language-${lang}`);
    cleanCode.textContent = lines.join("\n").replace(/\n{3,}/g, "\n\n").trimEnd();
    cleanPre.appendChild(cleanCode);
    snippet.replaceWith(cleanPre);
  }

  const media: XMediaItem[] = [];
  const seenMedia = new Set<string>();
  for (const img of Array.from(jsContent.querySelectorAll("img"))) {
    const rawSrc =
      img.getAttribute("data-src")
      || img.getAttribute("data-actualsrc")
      || img.getAttribute("data-original")
      || img.getAttribute("src");
    const resolved = safeHttpsUrl(rawSrc, baseUrl);
    if (!resolved) {
      img.remove();
      continue;
    }
    img.setAttribute("src", resolved);
    img.removeAttribute("data-src");
    img.removeAttribute("data-actualsrc");
    img.removeAttribute("data-original");
    if (seenMedia.size < 20 && !seenMedia.has(resolved)) {
      seenMedia.add(resolved);
      const alt = img.getAttribute("alt")?.trim() || undefined;
      media.push({ type: "photo", url: resolved, ...(alt ? { altText: alt } : {}) });
    }
  }

  return { hasJsContent: true, media };
}

function collectMarkdownMedia(markdown: string, baseUrl: string, existing: XMediaItem[] = []): XMediaItem[] {
  const out = [...existing];
  const seen = new Set(existing.map((m) => m.url));
  const imgRe = /!\[([^\]]*)\]\((https?:\/\/[^\s)]+)\)/g;
  let match: RegExpExecArray | null;
  while ((match = imgRe.exec(markdown)) !== null && out.length < 20) {
    const url = safeHttpsUrl(match[2], baseUrl);
    if (!url || seen.has(url)) continue;
    seen.add(url);
    const alt = match[1]?.trim() || undefined;
    out.push({ type: "photo", url, ...(alt ? { altText: alt } : {}) });
  }
  return out;
}

function cleanExtractedMarkdown(raw: string): string {
  return raw
    .replace(/\r\n/g, "\n")
    .replace(/\n{3,}/g, "\n\n")
    .trim();
}

export async function extractWebViaDefuddle(
  target: NormalizedWebUrl,
  fetchFn: typeof fetch = fetch,
): Promise<ExtractedWebArticle> {
  const isWeChat = target.sourcePlatform === "wechat";
  const { finalUrl, html } = await fetchHtmlSafely(target.canonicalUrl, fetchFn, {
    "User-Agent": isWeChat ? WECHAT_MOBILE_UA : GENERIC_WEB_UA,
    Accept: "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
    "Accept-Language": "zh-CN,zh;q=0.9,en;q=0.8",
  });

  const finalHost = new URL(finalUrl).hostname.toLowerCase();
  const effectiveWeChat = isWeChat || isWeChatArticleHost(finalHost);

  if (effectiveWeChat) {
    const unavailable = detectWeChatUnavailableReason(html);
    if (unavailable) {
      throw new Error(unavailable);
    }
  } else if (looksLikeJsChallenge(html)) {
    throw new Error(`Target page presented a JavaScript/bot challenge (${finalHost})`);
  }

  const { document } = parseHTML(html);

  let wxMeta: WeChatMetadata = {};
  let preMedia: XMediaItem[] = [];
  if (effectiveWeChat) {
    wxMeta = extractWeChatMetadata(html, document, finalUrl);
    const prep = preprocessWeChatDocument(document, finalUrl);
    preMedia = prep.media;
    if (!prep.hasJsContent) {
      throw new Error("WeChat page did not contain #js_content article body");
    }
  } else {
    // Promote lazy-loaded images on general web articles too.
    for (const img of Array.from(document.querySelectorAll("img"))) {
      if (!img.getAttribute("src") || img.getAttribute("src")?.startsWith("data:")) {
        const lazy = img.getAttribute("data-src") || img.getAttribute("data-original");
        const resolved = safeHttpsUrl(lazy, finalUrl);
        if (resolved) img.setAttribute("src", resolved);
      }
    }
  }

  const defuddled = await Defuddle(document, finalUrl, { markdown: true });
  let markdown = cleanExtractedMarkdown(defuddled.content ?? "");

  if (effectiveWeChat && markdown.length < 40) {
    // Fallback to text extraction from #js_content if Defuddle stripped an unusual layout.
    const fallbackText = document.querySelector("#js_content")?.textContent?.replace(/\n{3,}/g, "\n\n").trim() ?? "";
    if (fallbackText.length >= 40) {
      markdown = fallbackText;
    }
  }

  if (markdown.length < 40) {
    throw new Error(`Defuddle extracted insufficient article content (${markdown.length} chars) from ${finalUrl}`);
  }

  if (effectiveWeChat) {
    const unavailableInBody = detectWeChatUnavailableReason(markdown);
    if (unavailableInBody) {
      throw new Error(unavailableInBody);
    }
  }

  const title = (effectiveWeChat ? wxMeta.title : undefined)
    || defuddled.title?.trim()
    || target.host;
  const accountName = effectiveWeChat ? wxMeta.accountName : undefined;
  const authorName = (effectiveWeChat ? wxMeta.authorName : undefined)
    || (!effectiveWeChat ? defuddled.author?.trim() || undefined : undefined);
  const siteName = effectiveWeChat
    ? (accountName || "微信公众号")
    : (defuddled.site?.trim() || target.host);
  const publishedAt = (effectiveWeChat ? wxMeta.publishedAt : undefined)
    || defuddled.published?.trim()
    || undefined;
  const coverImageUrl = (effectiveWeChat ? wxMeta.coverImageUrl : undefined)
    || safeHttpsUrl(defuddled.image, finalUrl)
    || undefined;

  const media = collectMarkdownMedia(markdown, finalUrl, preMedia);
  const externalUrls = extractExternalUrlsFromText(markdown).filter((u) => {
    try {
      const h = new URL(u).hostname.toLowerCase();
      return !h.endsWith(".qpic.cn") && h !== target.host;
    } catch {
      return false;
    }
  });

  return {
    sourcePlatform: effectiveWeChat ? "wechat" : "web",
    url: target.canonicalUrl,
    title,
    ...(authorName ? { authorName } : {}),
    ...(accountName ? { accountName } : {}),
    siteName,
    ...(publishedAt ? { publishedAt } : {}),
    markdown,
    ...(coverImageUrl ? { coverImageUrl } : {}),
    media,
    externalUrls,
    backendUsed: "defuddle",
    completeness: "full",
    warnings: [],
  };
}

export async function extractWebViaFirecrawl(
  target: NormalizedWebUrl,
  deps: WebExtractorDeps,
): Promise<ExtractedWebArticle> {
  const fetchFn = deps.fetchFn ?? fetch;
  const apiKey = (deps.firecrawlApiKey ?? "").trim();
  const base = (deps.firecrawlBaseUrl ?? "https://api.firecrawl.dev").trim().replace(/\/+$/, "");
  if (!apiKey) {
    throw new Error("Firecrawl API key is not configured");
  }

  const res = await fetchFn(`${base}/v2/scrape`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${apiKey}`,
      "Content-Type": "application/json",
      "User-Agent": "CodingRewindBridge/1.0",
    },
    body: JSON.stringify({
      url: target.canonicalUrl,
      formats: ["markdown"],
      onlyMainContent: true,
    }),
    signal: AbortSignal.timeout(30_000),
  });
  if (!res.ok) {
    const errText = await res.text().catch(() => "");
    throw new Error(`Firecrawl HTTP ${res.status}: ${errText.slice(0, 200)}`);
  }
  const parsed = await res.json();
  if (!isRecord(parsed) || parsed.success !== true || !isRecord(parsed.data)) {
    throw new Error("Firecrawl returned unsuccessful scrape payload");
  }
  const markdown = cleanExtractedMarkdown(asString(parsed.data.markdown));
  if (markdown.length < 40) {
    throw new Error("Firecrawl returned empty or minimal article markdown");
  }
  if (target.sourcePlatform === "wechat") {
    const unavailable = detectWeChatUnavailableReason(markdown);
    if (unavailable) throw new Error(unavailable);
  }
  const meta = isRecord(parsed.data.metadata) ? parsed.data.metadata : undefined;
  const title = asString(meta?.title).trim() || asString(meta?.ogTitle).trim() || target.host;
  const authorName = asString(meta?.author).trim() || undefined;
  const siteName = asString(meta?.ogSiteName).trim()
    || (target.sourcePlatform === "wechat" ? "微信公众号" : target.host);
  const coverImageUrl = safeHttpsUrl(asString(meta?.ogImage), target.canonicalUrl) || undefined;
  const media = collectMarkdownMedia(markdown, target.canonicalUrl);

  return {
    sourcePlatform: target.sourcePlatform,
    url: target.canonicalUrl,
    title,
    ...(authorName ? { authorName } : {}),
    siteName,
    markdown,
    ...(coverImageUrl ? { coverImageUrl } : {}),
    media,
    externalUrls: extractExternalUrlsFromText(markdown),
    backendUsed: "firecrawl",
    completeness: "full",
    warnings: [],
  };
}

export async function extractWebViaJina(
  target: NormalizedWebUrl,
  deps: WebExtractorDeps,
): Promise<ExtractedWebArticle> {
  const fetchFn = deps.fetchFn ?? fetch;
  const base = (deps.jinaBaseUrl ?? "").trim().replace(/\/+$/, "");
  if (!base) {
    throw new Error("Jina Reader base URL is not configured");
  }

  const res = await fetchFn(`${base}/${target.canonicalUrl}`, {
    headers: {
      Accept: "text/plain",
      "X-No-Cache": "true",
      "User-Agent": "CodingRewindBridge/1.0",
    },
    signal: AbortSignal.timeout(20_000),
  });
  if (!res.ok) {
    throw new Error(`Jina Reader HTTP ${res.status}`);
  }
  const raw = await readResponseTextWithCap(res, MAX_HTML_BYTES);
  if (target.sourcePlatform === "wechat") {
    const unavailable = detectWeChatUnavailableReason(raw);
    if (unavailable) throw new Error(unavailable);
  }
  const titleMatch = raw.match(/^Title:\s*(.+)$/m);
  const markerIdx = raw.indexOf("Markdown Content:");
  const bodyRaw = markerIdx !== -1 ? raw.slice(markerIdx + "Markdown Content:".length) : raw;
  const markdown = cleanExtractedMarkdown(bodyRaw);
  if (markdown.length < 40) {
    throw new Error("Jina Reader returned insufficient article content");
  }
  const title = titleMatch?.[1]?.trim() || target.host;
  return {
    sourcePlatform: target.sourcePlatform,
    url: target.canonicalUrl,
    title,
    siteName: target.sourcePlatform === "wechat" ? "微信公众号" : target.host,
    markdown,
    media: collectMarkdownMedia(markdown, target.canonicalUrl),
    externalUrls: extractExternalUrlsFromText(markdown),
    backendUsed: "jina",
    completeness: "full",
    warnings: [],
  };
}

export async function extractWebArticle(
  target: NormalizedWebUrl,
  options: ExtractWebOptions = {},
  deps: WebExtractorDeps = {},
): Promise<ExtractedWebArticle> {
  const prefer = options.preferBackend ?? "auto";
  const hasFirecrawl = Boolean(deps.firecrawlApiKey?.trim());
  const hasJina = Boolean(deps.jinaBaseUrl?.trim());

  let order: Array<"defuddle" | "firecrawl" | "jina">;
  if (prefer === "firecrawl") {
    order = ["firecrawl"];
  } else if (prefer === "jina") {
    order = ["jina"];
  } else if (prefer === "defuddle") {
    order = ["defuddle"];
  } else {
    order = ["defuddle"];
    if (hasFirecrawl) order.push("firecrawl");
    if (hasJina) order.push("jina");
  }

  const errors: string[] = [];
  for (const backend of order) {
    try {
      if (backend === "defuddle") {
        return await extractWebViaDefuddle(target, deps.fetchFn ?? fetch);
      }
      if (backend === "firecrawl") {
        return await extractWebViaFirecrawl(target, deps);
      }
      return await extractWebViaJina(target, deps);
    } catch (err) {
      errors.push(`${backend}: ${err instanceof Error ? err.message : String(err)}`);
    }
  }

  const label = target.sourcePlatform === "wechat" ? "WeChat article" : "web article";
  throw new Error(`Failed to extract ${label} ${target.canonicalUrl}: ${errors.join(" ; ")}`);
}
