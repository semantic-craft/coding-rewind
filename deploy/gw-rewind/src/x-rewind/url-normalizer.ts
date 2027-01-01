import { createHash } from "node:crypto";
import { lookup } from "node:dns/promises";
import { BlockList, isIP } from "node:net";
import type { NormalizedWebUrl, NormalizedXUrl } from "./types.js";

const X_HOSTNAMES = new Set([
  "x.com",
  "www.x.com",
  "mobile.x.com",
  "twitter.com",
  "www.twitter.com",
  "mobile.twitter.com",
  "fxtwitter.com",
  "www.fxtwitter.com",
  "vxtwitter.com",
  "www.vxtwitter.com",
  "fixupx.com",
  "www.fixupx.com",
  "fixvx.com",
]);

const SHORT_X_HOSTS = new Set(["t.co"]);
const WECHAT_ARTICLE_HOSTS = new Set(["mp.weixin.qq.com", "mp.weixinbridge.com"]);

const WECHAT_TRACKING_PARAMS = new Set([
  "chksm",
  "mpshare",
  "scene",
  "srcid",
  "sharer_shareinfo",
  "sharer_shareinfo_first",
  "poc_token",
  "exportkey",
  "pass_ticket",
  "wx_header",
  "from",
  "isappinstalled",
  "subscene",
  "clicktime",
  "enterid",
  "sessionid",
  "ascene",
  "fasttmpl_type",
  "fasttmpl_fullversion",
  "fasttmpl_flag",
  "realreporttime",
  "devicetype",
  "version",
  "nettype",
  "abtest_cookie",
  "lang",
  "countrycode",
  "exportkey_n_stat",
  "key",
]);

const GENERIC_TRACKING_PARAMS = new Set([
  "fbclid",
  "gclid",
  "dclid",
  "mc_cid",
  "mc_eid",
  "igshid",
  "spm",
  "from",
  "isappinstalled",
]);

const STATUS_PATH_RE = /^\/(?:([A-Za-z0-9_]{1,15})|i|i\/web)\/status(?:es)?\/(\d{2,22})(?:\/|$)/i;
const ARTICLE_PATH_RE = /^\/(?:([A-Za-z0-9_]{1,15})|i)\/article\/(\d{2,22})(?:\/|$)/i;
const INLINE_URL_RE = /https?:\/\/[^\s<>"'`\]]+/gi;

export class XUrlValidationError extends Error {
  constructor(message: string, readonly reason?: "credentials") {
    super(message);
    this.name = "XUrlValidationError";
  }
}

// BlockList also checks IPv4-mapped IPv6 (both dotted and hex) against IPv4 subnets.
const blockedIps = new BlockList();
blockedIps.addSubnet("0.0.0.0", 8);
blockedIps.addSubnet("10.0.0.0", 8);
blockedIps.addSubnet("100.64.0.0", 10); // CGNAT / Tailscale
blockedIps.addSubnet("127.0.0.0", 8);
blockedIps.addSubnet("169.254.0.0", 16); // Link-local / cloud metadata
blockedIps.addSubnet("172.16.0.0", 12);
blockedIps.addSubnet("192.0.0.0", 24);
blockedIps.addSubnet("192.0.2.0", 24);
blockedIps.addSubnet("192.168.0.0", 16);
blockedIps.addSubnet("198.18.0.0", 15);
blockedIps.addSubnet("198.51.100.0", 24);
blockedIps.addSubnet("203.0.113.0", 24);
blockedIps.addSubnet("224.0.0.0", 3); // Multicast / reserved
blockedIps.addAddress("::", "ipv6");
blockedIps.addAddress("::1", "ipv6");
blockedIps.addSubnet("2001:db8::", 32, "ipv6");
blockedIps.addSubnet("fc00::", 7, "ipv6");
blockedIps.addSubnet("fe80::", 10, "ipv6");
blockedIps.addSubnet("ff00::", 8, "ipv6");

export function isPrivateOrReservedIp(ip: string): boolean {
  const address = ip.trim().replace(/\.+$/, "").replace(/^\[|\]$/g, "");
  const version = isIP(address);
  return version !== 0 && blockedIps.check(address, version === 6 ? "ipv6" : "ipv4");
}

export type ResolveHostIps = (host: string) => Promise<readonly string[]>;

async function lookupHostIps(host: string): Promise<string[]> {
  return (await lookup(host, { all: true })).map(({ address }) => address);
}

export async function assertSafePublicHostIps(
  url: URL,
  fetchFn: typeof fetch,
  resolveHostIps?: ResolveHostIps,
): Promise<void> {
  // Literal addresses were validated by assertSafePublicUrl. Mock transports stay offline.
  if (!resolveHostIps && fetchFn !== fetch) return;
  const host = url.hostname.replace(/^\[|\]$/g, "");
  if (isIP(host)) return;
  let addresses: readonly string[];
  try {
    addresses = await (resolveHostIps ?? lookupHostIps)(host);
  } catch {
    throw new XUrlValidationError(`Could not resolve host: ${host}`);
  }
  if (!addresses.length || addresses.some(ip => !isIP(ip) || isPrivateOrReservedIp(ip))) {
    throw new XUrlValidationError(`Blocked private or internal host: ${host}`);
  }
}

export function assertSafePublicUrl(rawUrl: string): URL {
  let parsed: URL;
  try {
    parsed = new URL(rawUrl.trim());
  } catch {
    throw new XUrlValidationError(`Invalid URL: ${rawUrl}`);
  }
  if (parsed.protocol !== "https:" && parsed.protocol !== "http:") {
    throw new XUrlValidationError(`Unsupported URL protocol: ${parsed.protocol}`);
  }
  if (parsed.username || parsed.password) {
    throw new XUrlValidationError("URL credentials are not allowed", "credentials");
  }
  const host = parsed.hostname.toLowerCase().replace(/\.+$/, "");
  if (
    !host
    || host === "localhost"
    || host.endsWith(".localhost")
    || host.endsWith(".local")
    || host.endsWith(".internal")
    || host.endsWith(".ts.net")
    || isPrivateOrReservedIp(host)
  ) {
    throw new XUrlValidationError(`Blocked private or internal host: ${host}`);
  }
  return parsed;
}

// Keep parentheses in article paths, stopping at an enclosing Markdown link delimiter.
function cleanInlineUrl(raw: string): string {
  let depth = 0;
  for (let i = 0; i < raw.length; i++) {
    if (raw[i] === "(") depth++;
    if (raw[i] === ")") {
      if (depth === 0) return raw.slice(0, i);
      depth--;
    }
  }
  return raw.replace(/[,.;:!?]+$/, "");
}

export function extractFirstXUrlFromText(input: string): string | null {
  const trimmed = input.trim();
  if (!trimmed) return null;
  if (/^\d{2,22}$/.test(trimmed)) {
    return `https://x.com/i/status/${trimmed}`;
  }
  const matches = trimmed.match(INLINE_URL_RE) ?? [];
  for (const raw of matches) {
    const cleaned = cleanInlineUrl(raw);
    try {
      const parsed = new URL(cleaned);
      const host = parsed.hostname.toLowerCase();
      if (SHORT_X_HOSTS.has(host)
        || (X_HOSTNAMES.has(host) && (STATUS_PATH_RE.test(parsed.pathname) || ARTICLE_PATH_RE.test(parsed.pathname)))) {
        return cleaned;
      }
    } catch {
      // Ignore malformed candidate
    }
  }
  return null;
}

export function parseXUrl(rawInput: string): NormalizedXUrl {
  const candidate = extractFirstXUrlFromText(rawInput) ?? rawInput.trim();
  if (/^\d{2,22}$/.test(candidate)) {
    return {
      originalUrl: rawInput.trim(),
      canonicalUrl: `https://x.com/i/status/${candidate}`,
      kind: "status",
      tweetId: candidate,
    };
  }
  const parsed = assertSafePublicUrl(candidate);
  const host = parsed.hostname.toLowerCase();
  if (!X_HOSTNAMES.has(host)) {
    throw new XUrlValidationError(`URL is not an X/Twitter post URL: ${candidate}`);
  }
  const statusMatch = parsed.pathname.match(STATUS_PATH_RE);
  if (statusMatch) {
    const rawUser = statusMatch[1];
    const tweetId = statusMatch[2]!;
    const screenName = rawUser && rawUser.toLowerCase() !== "i" ? rawUser : undefined;
    return {
      originalUrl: candidate,
      canonicalUrl: screenName
        ? `https://x.com/${screenName}/status/${tweetId}`
        : `https://x.com/i/status/${tweetId}`,
      kind: "status",
      tweetId,
      screenName,
    };
  }
  const articleMatch = parsed.pathname.match(ARTICLE_PATH_RE);
  if (articleMatch) {
    const rawUser = articleMatch[1];
    const articleId = articleMatch[2]!;
    const screenName = rawUser && rawUser.toLowerCase() !== "i" ? rawUser : undefined;
    return {
      originalUrl: candidate,
      canonicalUrl: `https://x.com/i/article/${articleId}`,
      kind: "article",
      articleId,
      screenName,
    };
  }
  throw new XUrlValidationError(`Unsupported X URL path (expected /status/<id> or /article/<id>): ${candidate}`);
}

export async function resolveXUrl(
  rawInput: string,
  fetchFn: typeof fetch = fetch,
): Promise<NormalizedXUrl> {
  const candidate = extractFirstXUrlFromText(rawInput) ?? rawInput.trim();
  if (/^\d{2,22}$/.test(candidate)) {
    return parseXUrl(candidate);
  }
  const parsed = assertSafePublicUrl(candidate);
  if (SHORT_X_HOSTS.has(parsed.hostname.toLowerCase())) {
    const resolved = await followRedirectsSafely(parsed.toString(), fetchFn, 5);
    return parseXUrl(resolved);
  }
  return parseXUrl(candidate);
}

export async function followRedirectsSafely(
  startUrl: string,
  fetchFn: typeof fetch = fetch,
  maxHops = 5,
  resolveHostIps?: ResolveHostIps,
): Promise<string> {
  let current = assertSafePublicUrl(startUrl);
  const request = async (method: "HEAD" | "GET") => {
    await assertSafePublicHostIps(current, fetchFn, resolveHostIps);
    const res = await fetchFn(current.href, {
      method,
      redirect: "manual",
      headers: { "User-Agent": "CodingRewindXBridge/1.0" },
      signal: AbortSignal.timeout(8_000),
    });
    await res.body?.cancel().catch(() => {});
    return res;
  };
  for (let hop = 0; hop <= maxHops; hop++) {
    let res = await request("HEAD");
    if (res.status === 405) res = await request("GET");
    if (res.status < 300 || res.status >= 400) return current.href;
    const loc = res.headers.get("location");
    if (!loc) throw new XUrlValidationError(`Redirect without Location header from ${current}`);
    if (hop === maxHops) break;
    current = assertSafePublicUrl(new URL(loc, current).href);
  }
  throw new XUrlValidationError(`Too many redirects fetching ${startUrl}`);
}

export function deriveMemoIdForXPost(normalized: Pick<NormalizedXUrl, "kind" | "tweetId" | "articleId">): string {
  if (normalized.tweetId && /^\d{1,32}$/.test(normalized.tweetId)) {
    return `x-${normalized.tweetId}`;
  }
  if (normalized.articleId && /^\d{1,28}$/.test(normalized.articleId)) {
    return `x-art-${normalized.articleId}`;
  }
  throw new XUrlValidationError("Cannot derive deterministic memoId without tweetId or articleId");
}

export function isWeChatArticleHost(host: string): boolean {
  return WECHAT_ARTICLE_HOSTS.has(host.trim().toLowerCase());
}

export function extractFirstPublicUrlFromText(input: string): string | null {
  const xFirst = extractFirstXUrlFromText(input);
  if (xFirst) return xFirst;
  const trimmed = input.trim();
  if (!trimmed) return null;
  const matches = trimmed.match(INLINE_URL_RE) ?? [];
  for (const raw of matches) {
    const cleaned = cleanInlineUrl(raw);
    try {
      const parsed = assertSafePublicUrl(cleaned);
      if (!X_HOSTNAMES.has(parsed.hostname)) return cleaned;
    } catch {
      // ignore malformed or unsafe candidate
    }
  }
  return null;
}

export function normalizeWebOrWeChatUrl(rawInput: string): NormalizedWebUrl {
  const candidate = extractFirstPublicUrlFromText(rawInput) ?? rawInput.trim();
  const parsed = assertSafePublicUrl(candidate);
  const host = parsed.hostname.toLowerCase().replace(/\.+$/, "");
  if (X_HOSTNAMES.has(host) || SHORT_X_HOSTS.has(host)) {
    throw new XUrlValidationError(`Unsupported X URL path: ${candidate}`);
  }
  const isWeChat = isWeChatArticleHost(host);

  const normalized = new URL(parsed.toString());
  normalized.hash = "";
  if (isWeChat) {
    normalized.protocol = "https:";
    // Short WeChat links `/s/<id>` identify the article purely by path segment.
    if (/^\/s\/[A-Za-z0-9_-]{8,}$/.test(normalized.pathname)) {
      normalized.search = "";
    } else if (normalized.pathname === "/s" || normalized.pathname === "/s/") {
      normalized.pathname = "/s";
      const keep = ["__biz", "mid", "idx", "sn"];
      const next = new URLSearchParams();
      for (const k of keep) {
        const v = normalized.searchParams.get(k);
        if (v) next.set(k, v);
      }
      if (Array.from(next.keys()).length > 0) {
        normalized.search = next.toString();
      } else {
        for (const key of Array.from(normalized.searchParams.keys())) {
          if (WECHAT_TRACKING_PARAMS.has(key.toLowerCase())) {
            normalized.searchParams.delete(key);
          }
        }
      }
    } else {
      for (const key of Array.from(normalized.searchParams.keys())) {
        if (WECHAT_TRACKING_PARAMS.has(key.toLowerCase())) {
          normalized.searchParams.delete(key);
        }
      }
    }
  } else {
    for (const key of Array.from(normalized.searchParams.keys())) {
      const lower = key.toLowerCase();
      if (lower.startsWith("utm_") || GENERIC_TRACKING_PARAMS.has(lower)) {
        normalized.searchParams.delete(key);
      }
    }
  }

  const canonicalUrl = normalized.toString();
  const digest = createHash("sha256").update(canonicalUrl).digest("hex").slice(0, 16);
  const sourcePlatform: "wechat" | "web" = isWeChat ? "wechat" : "web";
  const memoId = isWeChat ? `wx-${digest}` : `web-${digest}`;

  return {
    originalUrl: candidate,
    canonicalUrl,
    sourcePlatform,
    memoId,
    host,
  };
}

export type ResolvedIngestTarget =
  | {
      sourcePlatform: "x";
      normalized: NormalizedXUrl;
      canonicalUrl: string;
      memoId: string;
    }
  | {
      sourcePlatform: "wechat" | "web";
      normalized: NormalizedWebUrl;
      canonicalUrl: string;
      memoId: string;
    };

export async function resolveIngestTarget(
  rawInput: string,
  fetchFn: typeof fetch = fetch,
): Promise<ResolvedIngestTarget> {
  const trimmed = rawInput.trim();
  if (/^\d{2,22}$/.test(trimmed)) {
    const normalized = parseXUrl(trimmed);
    return {
      sourcePlatform: "x",
      normalized,
      canonicalUrl: normalized.canonicalUrl,
      memoId: deriveMemoIdForXPost(normalized),
    };
  }

  const xCandidate = extractFirstXUrlFromText(trimmed);
  if (xCandidate) {
    const parsedXCandidate = assertSafePublicUrl(xCandidate);
    if (SHORT_X_HOSTS.has(parsedXCandidate.hostname.toLowerCase())) {
      const resolved = await followRedirectsSafely(parsedXCandidate.toString(), fetchFn, 5);
      const resolvedUrl = assertSafePublicUrl(resolved);
      if (X_HOSTNAMES.has(resolvedUrl.hostname.toLowerCase())) {
        const normalized = parseXUrl(resolved);
        return {
          sourcePlatform: "x",
          normalized,
          canonicalUrl: normalized.canonicalUrl,
          memoId: deriveMemoIdForXPost(normalized),
        };
      }
      const webNorm = normalizeWebOrWeChatUrl(resolved);
      return {
        sourcePlatform: webNorm.sourcePlatform,
        normalized: webNorm,
        canonicalUrl: webNorm.canonicalUrl,
        memoId: webNorm.memoId,
      };
    }
    const normalized = parseXUrl(xCandidate);
    return {
      sourcePlatform: "x",
      normalized,
      canonicalUrl: normalized.canonicalUrl,
      memoId: deriveMemoIdForXPost(normalized),
    };
  }

  const webNorm = normalizeWebOrWeChatUrl(trimmed);
  return {
    sourcePlatform: webNorm.sourcePlatform,
    normalized: webNorm,
    canonicalUrl: webNorm.canonicalUrl,
    memoId: webNorm.memoId,
  };
}

export function validateIngestInputSync(rawInput: string): { ok: true; sourceHint: "x" | "wechat" | "web" } | { ok: false; error: string } {
  const trimmed = rawInput.trim();
  if (!trimmed) {
    return { ok: false, error: "url is required." };
  }
  if (/^\d{2,22}$/.test(trimmed)) {
    return { ok: true, sourceHint: "x" };
  }
  try {
    const xCandidate = extractFirstXUrlFromText(trimmed);
    if (xCandidate) {
      const parsed = assertSafePublicUrl(xCandidate);
      if (SHORT_X_HOSTS.has(parsed.hostname.toLowerCase())) {
        return { ok: true, sourceHint: "x" };
      }
      parseXUrl(xCandidate);
      return { ok: true, sourceHint: "x" };
    }
    const webNorm = normalizeWebOrWeChatUrl(trimmed);
    return { ok: true, sourceHint: webNorm.sourcePlatform };
  } catch (err) {
    return { ok: false, error: err instanceof Error ? err.message : String(err) };
  }
}
