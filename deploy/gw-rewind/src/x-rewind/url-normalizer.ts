import { isIP } from "node:net";
import type { NormalizedXUrl } from "./types.js";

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

const STATUS_PATH_RE = /^\/(?:([A-Za-z0-9_]{1,15})|i|i\/web)\/status(?:es)?\/(\d{2,22})(?:\/|$)/i;
const ARTICLE_PATH_RE = /^\/(?:([A-Za-z0-9_]{1,15})|i)\/article\/(\d{2,22})(?:\/|$)/i;
const INLINE_URL_RE = /https?:\/\/[^\s<>"'`)\]]+/gi;

export class XUrlValidationError extends Error {
  constructor(message: string) {
    super(message);
    this.name = "XUrlValidationError";
  }
}

export function isPrivateOrReservedIp(ip: string): boolean {
  const normalized = ip.trim().toLowerCase().replace(/^\[|\]$/g, "");
  const version = isIP(normalized);
  if (version === 4) {
    const parts = normalized.split(".").map((p) => Number(p));
    if (parts.length !== 4 || parts.some((n) => !Number.isInteger(n) || n < 0 || n > 255)) {
      return true;
    }
    const [a, b] = parts;
    if (a === 0 || a === 10 || a === 127) return true;
    if (a === 100 && b !== undefined && b >= 64 && b <= 127) return true; // CGNAT / Tailscale
    if (a === 169 && b === 254) return true; // Link-local / cloud metadata
    if (a === 172 && b !== undefined && b >= 16 && b <= 31) return true;
    if (a === 192 && b === 168) return true;
    if (a === 198 && b !== undefined && (b === 18 || b === 19)) return true;
    if (a !== undefined && a >= 224) return true; // Multicast / reserved
    return false;
  }
  if (version === 6) {
    if (normalized === "::" || normalized === "::1") return true;
    if (normalized.startsWith("fe80:") || normalized.startsWith("fc") || normalized.startsWith("fd")) return true;
    if (normalized.startsWith("::ffff:")) {
      return isPrivateOrReservedIp(normalized.slice("::ffff:".length));
    }
    return false;
  }
  return false;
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
  const host = parsed.hostname.toLowerCase();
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

export function extractFirstXUrlFromText(input: string): string | null {
  const trimmed = input.trim();
  if (!trimmed) return null;
  if (/^\d{2,22}$/.test(trimmed)) {
    return `https://x.com/i/status/${trimmed}`;
  }
  const matches = trimmed.match(INLINE_URL_RE) ?? [];
  for (const raw of matches) {
    const cleaned = raw.replace(/[),.;:!?]+$/, "");
    try {
      const parsed = new URL(cleaned);
      const host = parsed.hostname.toLowerCase();
      if (X_HOSTNAMES.has(host) || SHORT_X_HOSTS.has(host)) {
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
): Promise<string> {
  let current = assertSafePublicUrl(startUrl).toString();
  for (let hop = 0; hop < maxHops; hop++) {
    const res = await fetchFn(current, {
      method: "HEAD",
      redirect: "manual",
      headers: { "User-Agent": "CodingRewindXBridge/1.0" },
      signal: AbortSignal.timeout(8_000),
    });
    if (res.status >= 300 && res.status < 400) {
      const loc = res.headers.get("location");
      if (!loc) break;
      const nextUrl = new URL(loc, current).toString();
      current = assertSafePublicUrl(nextUrl).toString();
      continue;
    }
    if (res.status === 405) {
      const getRes = await fetchFn(current, {
        method: "GET",
        redirect: "manual",
        headers: { "User-Agent": "CodingRewindXBridge/1.0" },
        signal: AbortSignal.timeout(8_000),
      });
      if (getRes.status >= 300 && getRes.status < 400) {
        const loc = getRes.headers.get("location");
        if (loc) {
          current = assertSafePublicUrl(new URL(loc, current).toString()).toString();
          continue;
        }
      }
    }
    break;
  }
  return current;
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
