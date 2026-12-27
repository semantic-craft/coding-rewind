import { posix } from "node:path";
import { isGwImagesEnabled } from "../flags.js";
import type { ExtractedXPost } from "./types.js";
import { assertSafePublicUrl } from "./url-normalizer.js";

const DEFAULT_MAX_IMAGES = 4;
const MAX_IMAGES_HARD_CAP = 4;
const MAX_ATTEMPTS_HARD_CAP = 8;
const DEFAULT_MAX_BYTES_PER_IMAGE = 2 * 1024 * 1024;
const DEFAULT_MAX_TOTAL_BYTES = 4 * 1024 * 1024;
const DEFAULT_TIMEOUT_MS = 8_000;
const DEFAULT_TOTAL_TIMEOUT_MS = 15_000;
const MAX_REDIRECT_HOPS = 3;

const GIF87A_MAGIC = Buffer.from([0x47, 0x49, 0x46, 0x38, 0x37, 0x61]); // "GIF87a"
const GIF89A_MAGIC = Buffer.from([0x47, 0x49, 0x46, 0x38, 0x39, 0x61]); // "GIF89a"
const RIFF_MAGIC = Buffer.from([0x52, 0x49, 0x46, 0x46]); // "RIFF"
const WEBP_MAGIC = Buffer.from([0x57, 0x45, 0x42, 0x50]); // "WEBP"

const ALLOWED_X_IMAGE_HOSTS = new Set([
  "pbs.twimg.com",
  "ton.twimg.com",
  "video.twimg.com",
]);

const REJECTED_PBS_PATH_PREFIXES = [
  "/profile_images/",
  "/profile_banners/",
  "/emoji/",
];

const REJECTED_PBS_EXACT_PATHS = new Set([
  "/profile_images",
  "/profile_banners",
  "/emoji",
]);

const ALLOWED_IMAGE_MIME_TYPES = new Set([
  "image/jpeg",
  "image/png",
  "image/webp",
  "image/gif",
]);

const VIDEO_STREAM_EXT_RE = /\.(?:mp4|m3u8|mov|webm)$/i;

export interface PostImageCandidate {
  sourceUrl: string;
  altText?: string;
}

export interface McpImageContentBlock {
  type: "image";
  data: string;
  mimeType: string;
}

export interface FetchedPostImageItem {
  sourceUrl: string;
  fetchedUrl: string;
  mimeType: string;
  bytes: number;
  altText?: string;
}

export interface SkippedPostImageItem {
  sourceUrl: string;
  reason: string;
}

export interface FetchPostImagesOptions {
  maxImages?: number;
  maxAttempts?: number;
  maxBytesPerImage?: number;
  maxTotalBytes?: number;
  timeoutMs?: number;
  totalTimeoutMs?: number;
  fetchFn?: typeof fetch;
}

export interface FetchPostImagesResult {
  images: McpImageContentBlock[];
  items: FetchedPostImageItem[];
  skipped: SkippedPostImageItem[];
  disabledByKillSwitch: boolean;
}

function isObviousVideoStreamUrl(rawUrl: string): boolean {
  try {
    const parsed = new URL(rawUrl);
    return VIDEO_STREAM_EXT_RE.test(parsed.pathname);
  } catch {
    const withoutQuery = rawUrl.split(/[?#]/, 1)[0] ?? rawUrl;
    return VIDEO_STREAM_EXT_RE.test(withoutQuery);
  }
}

const normalizePbsPath = (p: string): string => {
  const normalized = posix.normalize(p.replace(/\\/g, "/")).replace(/^\/+/, "/");
  return normalized.startsWith("/") ? normalized : `/${normalized}`;
};

const TRAVERSAL_SEGMENT_RE = /(?:^|\/)\.\.(?:\/|$)/;

function collectNormalizedPbsPaths(
  pathname: string,
): { ok: true; paths: string[]; hasTraversal: boolean } | { ok: false } {
  const paths: string[] = [];
  let current = pathname;
  let hasTraversal = TRAVERSAL_SEGMENT_RE.test(current.replace(/\\/g, "/"));
  paths.push(normalizePbsPath(current));
  for (let pass = 0; pass < 2; pass++) {
    let decoded: string;
    try {
      decoded = decodeURIComponent(current);
    } catch {
      return { ok: false };
    }
    if (decoded === current) break;
    current = decoded;
    if (TRAVERSAL_SEGMENT_RE.test(current.replace(/\\/g, "/"))) {
      hasTraversal = true;
    }
    paths.push(normalizePbsPath(current));
  }
  return { ok: true, paths, hasTraversal };
}

function isRejectedPbsPath(normalizedPath: string): boolean {
  const lower = normalizedPath.toLowerCase();
  return (
    REJECTED_PBS_EXACT_PATHS.has(lower)
    || REJECTED_PBS_PATH_PREFIXES.some((prefix) => lower.startsWith(prefix))
  );
}

export function normalizeXImageFetchUrl(rawUrl: string): string {
  const trimmed = rawUrl.trim();
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return trimmed;
  }
  if (
    parsed.protocol === "https:"
    && !parsed.username
    && !parsed.password
    && parsed.port === ""
    && parsed.hostname.toLowerCase() === "pbs.twimg.com"
  ) {
    const normalizedPaths = collectNormalizedPbsPaths(parsed.pathname);
    if (
      normalizedPaths.ok
      && !normalizedPaths.hasTraversal
      && parsed.pathname.startsWith("/media/")
      && normalizedPaths.paths.every((p) => p.startsWith("/media/"))
      && !normalizedPaths.paths.some(isRejectedPbsPath)
    ) {
      const name = parsed.searchParams.get("name")?.trim().toLowerCase();
      if (!name || name === "orig" || name === "4096x4096") {
        parsed.searchParams.set("name", "large");
        return parsed.toString();
      }
    }
  }
  return trimmed;
}

export function collectPostImageCandidates(
  post: Pick<ExtractedXPost, "media" | "article">,
): PostImageCandidate[] {
  const candidates: PostImageCandidate[] = [];
  const seenKeys = new Map<string, number>();

  const pushCandidate = (rawUrl: string | undefined, rawAltText?: string) => {
    const sourceUrl = rawUrl?.trim();
    if (!sourceUrl) return;
    const altText = rawAltText?.trim() || undefined;
    const key = normalizeXImageFetchUrl(sourceUrl);
    const existingIdx = seenKeys.get(key);
    if (existingIdx !== undefined) {
      if (altText && !candidates[existingIdx]!.altText) {
        candidates[existingIdx]!.altText = altText;
      }
      return;
    }
    seenKeys.set(key, candidates.length);
    candidates.push(altText ? { sourceUrl, altText } : { sourceUrl });
  };

  for (const item of post.media ?? []) {
    if (item.type === "photo") {
      pushCandidate(item.url, item.altText);
    } else if (item.type === "video" || item.type === "gif") {
      pushCandidate(item.thumbnailUrl, item.altText);
    } else {
      const candidateUrl = item.thumbnailUrl?.trim() || item.url?.trim();
      if (candidateUrl && !isObviousVideoStreamUrl(candidateUrl)) {
        pushCandidate(candidateUrl, item.altText);
      }
    }
  }

  if (post.article?.coverImageUrl) {
    pushCandidate(post.article.coverImageUrl);
  }

  return candidates;
}

function validateAllowedXImageUrl(rawUrl: string): { ok: true; url: URL } | { ok: false; reason: string } {
  let parsed: URL;
  try {
    parsed = assertSafePublicUrl(rawUrl);
  } catch {
    return { ok: false, reason: "blocked_unsafe_url" };
  }
  if (parsed.protocol !== "https:") {
    return { ok: false, reason: "blocked_non_https" };
  }
  if (parsed.username || parsed.password) {
    return { ok: false, reason: "blocked_url_credentials" };
  }
  if (parsed.port !== "") {
    return { ok: false, reason: "blocked_non_default_port" };
  }
  const host = parsed.hostname.toLowerCase();
  if (!ALLOWED_X_IMAGE_HOSTS.has(host)) {
    return { ok: false, reason: "blocked_non_cdn_host" };
  }
  if (host === "pbs.twimg.com") {
    const normalizedPaths = collectNormalizedPbsPaths(parsed.pathname);
    if (!normalizedPaths.ok) {
      return { ok: false, reason: "blocked_malformed_path" };
    }
    if (normalizedPaths.paths.some(isRejectedPbsPath)) {
      return { ok: false, reason: "blocked_avatar_or_emoji_path" };
    }
  }
  return { ok: true, url: parsed };
}

function normalizeImageMimeType(rawHeader: string | null): string | null {
  if (!rawHeader) return null;
  const base = rawHeader.split(";", 1)[0]?.trim().toLowerCase() ?? "";
  if (!base) return null;
  const normalized = base === "image/jpg" ? "image/jpeg" : base;
  return ALLOWED_IMAGE_MIME_TYPES.has(normalized) ? normalized : null;
}

function matchesImageMagicBytes(buffer: Buffer, mimeType: string): boolean {
  switch (mimeType) {
    case "image/jpeg":
      return buffer.length >= 3 && buffer[0] === 0xff && buffer[1] === 0xd8 && buffer[2] === 0xff;
    case "image/png":
      return (
        buffer.length >= 8
        && buffer[0] === 0x89
        && buffer[1] === 0x50
        && buffer[2] === 0x4e
        && buffer[3] === 0x47
        && buffer[4] === 0x0d
        && buffer[5] === 0x0a
        && buffer[6] === 0x1a
        && buffer[7] === 0x0a
      );
    case "image/gif": {
      if (buffer.length < 6) return false;
      const head = buffer.subarray(0, 6);
      return head.equals(GIF87A_MAGIC) || head.equals(GIF89A_MAGIC);
    }
    case "image/webp":
      return (
        buffer.length >= 12
        && buffer.subarray(0, 4).equals(RIFF_MAGIC)
        && buffer.subarray(8, 12).equals(WEBP_MAGIC)
      );
    default:
      return false;
  }
}

async function readBoundedResponseBody(
  res: Response,
  effectiveLimit: number,
  maxBytesPerImage: number,
  signal: AbortSignal,
): Promise<{ ok: true; buffer: Buffer } | { ok: false; reason: string }> {
  const oversizeReason = (bytes: number) =>
    bytes > maxBytesPerImage ? "image_too_large" : "total_byte_budget_exceeded";

  if (!res.body) {
    if (signal.aborted) {
      return { ok: false, reason: "timeout" };
    }
    const raw = await res.arrayBuffer();
    if (raw.byteLength > effectiveLimit) {
      return { ok: false, reason: oversizeReason(raw.byteLength) };
    }
    return { ok: true, buffer: Buffer.from(raw) };
  }

  const reader = res.body.getReader();
  const chunks: Uint8Array[] = [];
  let received = 0;
  try {
    while (true) {
      if (signal.aborted) {
        await reader.cancel().catch(() => {});
        return { ok: false, reason: "timeout" };
      }
      const { done, value } = await reader.read();
      if (done) break;
      if (!value || value.byteLength === 0) continue;
      received += value.byteLength;
      if (received > effectiveLimit) {
        await reader.cancel().catch(() => {});
        return { ok: false, reason: oversizeReason(received) };
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }
  return { ok: true, buffer: Buffer.concat(chunks, received) };
}

function prepareInitialImageUrl(
  sourceUrl: string,
): { ok: true; url: string } | { ok: false; reason: string } {
  const initialCheck = validateAllowedXImageUrl(sourceUrl);
  if (!initialCheck.ok) {
    return initialCheck;
  }

  const normalizedUrl = normalizeXImageFetchUrl(initialCheck.url.toString());
  const normalizedCheck = validateAllowedXImageUrl(normalizedUrl);
  if (!normalizedCheck.ok) {
    return normalizedCheck;
  }
  return { ok: true, url: normalizedCheck.url.toString() };
}

async function fetchSingleImage(
  initialUrl: string,
  fetchFn: typeof fetch,
  maxBytesPerImage: number,
  remainingTotalBytes: number,
  timeoutMs: number,
): Promise<
  | { ok: true; fetchedUrl: string; mimeType: string; buffer: Buffer }
  | { ok: false; reason: string }
> {
  let currentUrl = initialUrl;

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(new Error("timeout")), timeoutMs);
  timer.unref?.();

  try {
    let response: Response | undefined;
    for (let hop = 0; ; hop++) {
      const res = await fetchFn(currentUrl, {
        method: "GET",
        redirect: "manual",
        headers: {
          Accept: "image/jpeg,image/png,image/webp,image/gif,*/*;q=0.1",
          "User-Agent": "CodingRewindXBridge/1.0",
        },
        signal: controller.signal,
      });

      if (res.status >= 300 && res.status < 400) {
        await res.body?.cancel().catch(() => {});
        if (hop >= MAX_REDIRECT_HOPS) {
          return { ok: false, reason: "too_many_redirects" };
        }
        const location = res.headers.get("location")?.trim();
        if (!location) {
          return { ok: false, reason: "redirect_missing_location" };
        }
        let resolvedNext: string;
        try {
          resolvedNext = new URL(location, currentUrl).toString();
        } catch {
          return { ok: false, reason: "redirect_invalid_location" };
        }
        const nextCheck = validateAllowedXImageUrl(resolvedNext);
        if (!nextCheck.ok) {
          return { ok: false, reason: `redirect_${nextCheck.reason}` };
        }
        currentUrl = nextCheck.url.toString();
        continue;
      }

      response = res;
      break;
    }

    if (!response.ok) {
      await response.body?.cancel().catch(() => {});
      return { ok: false, reason: `http_${response.status}` };
    }

    const mimeType = normalizeImageMimeType(response.headers.get("content-type"));
    if (!mimeType) {
      await response.body?.cancel().catch(() => {});
      return { ok: false, reason: "unsupported_content_type" };
    }

    const effectiveLimit = Math.min(maxBytesPerImage, remainingTotalBytes);
    const contentLengthHeader = response.headers.get("content-length");
    if (contentLengthHeader !== null && contentLengthHeader.trim() !== "") {
      const declaredBytes = Number(contentLengthHeader.trim());
      if (Number.isFinite(declaredBytes) && declaredBytes > effectiveLimit) {
        await response.body?.cancel().catch(() => {});
        return {
          ok: false,
          reason: declaredBytes > maxBytesPerImage ? "image_too_large" : "total_byte_budget_exceeded",
        };
      }
    }

    const bodyResult = await readBoundedResponseBody(
      response,
      effectiveLimit,
      maxBytesPerImage,
      controller.signal,
    );
    if (!bodyResult.ok) {
      return bodyResult;
    }

    if (!matchesImageMagicBytes(bodyResult.buffer, mimeType)) {
      return { ok: false, reason: "magic_bytes_mismatch" };
    }

    return {
      ok: true,
      fetchedUrl: currentUrl,
      mimeType,
      buffer: bodyResult.buffer,
    };
  } catch (err) {
    if (controller.signal.aborted) {
      return { ok: false, reason: "timeout" };
    }
    const name = typeof err === "object" && err !== null && "name" in err ? String(err.name) : "";
    if (name === "AbortError" || name === "TimeoutError") {
      return { ok: false, reason: "timeout" };
    }
    return { ok: false, reason: "fetch_error" };
  } finally {
    clearTimeout(timer);
  }
}

export async function fetchPostImages(
  post: Pick<ExtractedXPost, "media" | "article">,
  options: FetchPostImagesOptions = {},
): Promise<FetchPostImagesResult> {
  if (!isGwImagesEnabled()) {
    return {
      images: [],
      items: [],
      skipped: [],
      disabledByKillSwitch: true,
    };
  }

  const rawMaxImages = options.maxImages ?? DEFAULT_MAX_IMAGES;
  const maxImages = Number.isFinite(rawMaxImages)
    ? Math.max(0, Math.min(MAX_IMAGES_HARD_CAP, Math.trunc(rawMaxImages)))
    : DEFAULT_MAX_IMAGES;

  if (maxImages === 0) {
    return {
      images: [],
      items: [],
      skipped: [],
      disabledByKillSwitch: false,
    };
  }

  const rawMaxPerImage = options.maxBytesPerImage ?? DEFAULT_MAX_BYTES_PER_IMAGE;
  const maxBytesPerImage = Number.isFinite(rawMaxPerImage)
    ? Math.max(0, Math.trunc(rawMaxPerImage))
    : DEFAULT_MAX_BYTES_PER_IMAGE;
  const rawMaxTotal = options.maxTotalBytes ?? DEFAULT_MAX_TOTAL_BYTES;
  const maxTotalBytes = Number.isFinite(rawMaxTotal)
    ? Math.max(0, Math.trunc(rawMaxTotal))
    : DEFAULT_MAX_TOTAL_BYTES;
  const rawTimeout = options.timeoutMs ?? DEFAULT_TIMEOUT_MS;
  const timeoutMs = Number.isFinite(rawTimeout)
    ? Math.max(1, Math.trunc(rawTimeout))
    : DEFAULT_TIMEOUT_MS;
  const defaultMaxAttempts = Math.min(MAX_ATTEMPTS_HARD_CAP, Math.max(maxImages * 2, maxImages));
  const rawMaxAttempts = options.maxAttempts ?? defaultMaxAttempts;
  const maxAttempts = Number.isFinite(rawMaxAttempts)
    ? Math.max(0, Math.min(MAX_ATTEMPTS_HARD_CAP, Math.trunc(rawMaxAttempts)))
    : defaultMaxAttempts;
  const rawTotalTimeout = options.totalTimeoutMs ?? DEFAULT_TOTAL_TIMEOUT_MS;
  const totalTimeoutMs = Number.isFinite(rawTotalTimeout)
    ? Math.max(1, Math.trunc(rawTotalTimeout))
    : DEFAULT_TOTAL_TIMEOUT_MS;
  const fetchFn = options.fetchFn ?? fetch;

  const candidates = collectPostImageCandidates(post);
  const images: McpImageContentBlock[] = [];
  const items: FetchedPostImageItem[] = [];
  const skipped: SkippedPostImageItem[] = [];
  let totalBytes = 0;
  let attempts = 0;
  const deadlineMs = performance.now() + totalTimeoutMs;
  let totalTimeoutExhausted = false;

  for (const candidate of candidates) {
    if (images.length >= maxImages) {
      skipped.push({ sourceUrl: candidate.sourceUrl, reason: "max_images_limit" });
      continue;
    }

    const remainingTotalBytes = maxTotalBytes - totalBytes;
    if (remainingTotalBytes <= 0) {
      skipped.push({ sourceUrl: candidate.sourceUrl, reason: "total_byte_budget_exceeded" });
      continue;
    }

    const prepared = prepareInitialImageUrl(candidate.sourceUrl);
    if (!prepared.ok) {
      skipped.push({ sourceUrl: candidate.sourceUrl, reason: prepared.reason });
      continue;
    }

    if (attempts >= maxAttempts) {
      skipped.push({ sourceUrl: candidate.sourceUrl, reason: "max_attempts_limit" });
      continue;
    }

    const remainingBudgetMs = Math.floor(deadlineMs - performance.now());
    if (totalTimeoutExhausted || remainingBudgetMs <= 0) {
      skipped.push({ sourceUrl: candidate.sourceUrl, reason: "total_timeout_exceeded" });
      continue;
    }

    attempts += 1;
    const boundedByTotalBudget = remainingBudgetMs <= timeoutMs;
    const effectiveTimeoutMs = Math.min(timeoutMs, remainingBudgetMs);
    const result = await fetchSingleImage(
      prepared.url,
      fetchFn,
      maxBytesPerImage,
      remainingTotalBytes,
      effectiveTimeoutMs,
    );
    if (!result.ok) {
      if (boundedByTotalBudget && result.reason === "timeout") {
        totalTimeoutExhausted = true;
      }
      skipped.push({ sourceUrl: candidate.sourceUrl, reason: result.reason });
      continue;
    }

    images.push({
      type: "image",
      data: result.buffer.toString("base64"),
      mimeType: result.mimeType,
    });
    items.push({
      sourceUrl: candidate.sourceUrl,
      fetchedUrl: result.fetchedUrl,
      mimeType: result.mimeType,
      bytes: result.buffer.byteLength,
      ...(candidate.altText ? { altText: candidate.altText } : {}),
    });
    totalBytes += result.buffer.byteLength;
  }

  return {
    images,
    items,
    skipped,
    disabledByKillSwitch: false,
  };
}
