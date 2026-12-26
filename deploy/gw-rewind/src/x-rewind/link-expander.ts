import type { ExpandedLink } from "./types.js";
import { assertSafePublicUrl, followRedirectsSafely } from "./url-normalizer.js";

const GITHUB_REPO_RE = /^\/([A-Za-z0-9_.-]+)\/([A-Za-z0-9_.-]+)(?:\/|$)/;
const GITHUB_RESERVED_ROOTS = new Set([
  "topics",
  "explore",
  "settings",
  "notifications",
  "marketplace",
  "sponsors",
  "orgs",
  "search",
  "login",
  "signup",
]);

export interface LinkExpanderOptions {
  fetchFn?: typeof fetch;
  githubToken?: string;
  jinaBaseUrl?: string;
  firecrawlBaseUrl?: string;
  firecrawlApiKey?: string;
  maxLinks?: number;
  maxSummaryChars?: number;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value && typeof value === "object" && !Array.isArray(value));
}

function asString(value: unknown): string {
  return typeof value === "string" ? value : "";
}

async function fetchGithubRepoSummary(
  owner: string,
  repoRaw: string,
  fetchFn: typeof fetch,
  githubToken: string,
  maxReadmeChars: number,
): Promise<ExpandedLink["github"] | undefined> {
  const repo = repoRaw.replace(/\.git$/i, "");
  const headers: Record<string, string> = {
    Accept: "application/vnd.github+json",
    "User-Agent": "CodingRewindXBridge/1.0",
  };
  if (githubToken.trim()) {
    headers.Authorization = `Bearer ${githubToken.trim()}`;
  }

  const repoRes = await fetchFn(`https://api.github.com/repos/${encodeURIComponent(owner)}/${encodeURIComponent(repo)}`, {
    headers,
    signal: AbortSignal.timeout(10_000),
  });
  if (!repoRes.ok) return undefined;
  const repoJson = await repoRes.json();
  if (!isRecord(repoJson)) return undefined;

  let readmeExcerpt: string | undefined;
  try {
    const readmeRes = await fetchFn(
      `https://api.github.com/repos/${encodeURIComponent(owner)}/${encodeURIComponent(repo)}/readme`,
      {
        headers: { ...headers, Accept: "application/vnd.github.raw+json" },
        signal: AbortSignal.timeout(10_000),
      },
    );
    if (readmeRes.ok) {
      const rawReadme = (await readmeRes.text()).trim();
      if (rawReadme) {
        readmeExcerpt = rawReadme.slice(0, maxReadmeChars);
      }
    }
  } catch {
    // README is best-effort
  }

  const topics = Array.isArray(repoJson.topics)
    ? repoJson.topics.filter((t): t is string => typeof t === "string")
    : [];

  return {
    fullName: asString(repoJson.full_name) || `${owner}/${repo}`,
    description: asString(repoJson.description),
    stars: typeof repoJson.stargazers_count === "number" ? repoJson.stargazers_count : 0,
    language: typeof repoJson.language === "string" ? repoJson.language : null,
    topics,
    readmeExcerpt,
  };
}

async function fetchWebArticleSummary(
  resolvedUrl: string,
  fetchFn: typeof fetch,
  jinaBaseUrl: string,
  maxChars: number,
): Promise<{ title?: string; summary?: string } | undefined> {
  const base = jinaBaseUrl.trim().replace(/\/+$/, "");
  if (!base) return undefined;
  const readerUrl = `${base}/${resolvedUrl}`;
  const res = await fetchFn(readerUrl, {
    headers: {
      Accept: "text/plain",
      "X-No-Cache": "true",
      "User-Agent": "CodingRewindXBridge/1.0",
    },
    signal: AbortSignal.timeout(12_000),
  });
  if (!res.ok) return undefined;
  const rawText = (await res.text()).trim();
  if (!rawText) return undefined;
  const titleMatch = rawText.match(/^Title:\s*(.+)$/m);
  const title = titleMatch?.[1]?.trim();
  const body = rawText.slice(0, maxChars).trim();
  return { title, summary: body };
}

async function fetchWebArticleViaFirecrawl(
  resolvedUrl: string,
  fetchFn: typeof fetch,
  firecrawlBaseUrl: string,
  firecrawlApiKey: string,
  maxChars: number,
): Promise<{ title?: string; summary?: string } | undefined> {
  const apiKey = firecrawlApiKey.trim();
  const base = firecrawlBaseUrl.trim().replace(/\/+$/, "");
  if (!apiKey || !base) return undefined;
  const res = await fetchFn(`${base}/v2/scrape`, {
    method: "POST",
    headers: {
      Authorization: `Bearer ${apiKey}`,
      "Content-Type": "application/json",
      "User-Agent": "CodingRewindXBridge/1.0",
    },
    body: JSON.stringify({
      url: resolvedUrl,
      formats: ["markdown"],
      onlyMainContent: true,
    }),
    signal: AbortSignal.timeout(15_000),
  });
  if (!res.ok) return undefined;
  const parsed = await res.json();
  if (!isRecord(parsed) || parsed.success !== true || !isRecord(parsed.data)) return undefined;
  const md = asString(parsed.data.markdown).trim();
  if (!md) return undefined;
  const meta = isRecord(parsed.data.metadata) ? parsed.data.metadata : undefined;
  const title = asString(meta?.title).trim() || undefined;
  return { title, summary: md.slice(0, maxChars).trim() };
}

export async function expandExternalLinks(
  urls: readonly string[],
  options: LinkExpanderOptions = {},
): Promise<ExpandedLink[]> {
  const fetchFn = options.fetchFn ?? fetch;
  const maxLinks = Math.max(0, Math.min(options.maxLinks ?? 5, 10));
  const maxSummaryChars = Math.max(500, Math.min(options.maxSummaryChars ?? 3_000, 8_000));
  const githubToken = options.githubToken ?? "";
  const jinaBaseUrl = options.jinaBaseUrl ?? "";
  const firecrawlBaseUrl = options.firecrawlBaseUrl ?? "https://api.firecrawl.dev";
  const firecrawlApiKey = options.firecrawlApiKey ?? "";

  const candidates = urls.slice(0, maxLinks);
  const results: ExpandedLink[] = [];

  for (const originalUrl of candidates) {
    try {
      assertSafePublicUrl(originalUrl);
      const resolvedUrl = await followRedirectsSafely(originalUrl, fetchFn, 5);
      const parsed = assertSafePublicUrl(resolvedUrl);
      const host = parsed.hostname.toLowerCase();

      if (host === "x.com" || host === "twitter.com" || host === "www.x.com" || host === "www.twitter.com") {
        continue;
      }

      if (host === "github.com" || host === "www.github.com") {
        const repoMatch = parsed.pathname.match(GITHUB_REPO_RE);
        if (repoMatch && !GITHUB_RESERVED_ROOTS.has(repoMatch[1]!.toLowerCase())) {
          const github = await fetchGithubRepoSummary(
            repoMatch[1]!,
            repoMatch[2]!,
            fetchFn,
            githubToken,
            maxSummaryChars,
          );
          if (github) {
            results.push({
              originalUrl,
              resolvedUrl,
              kind: "github_repo",
              title: github.fullName,
              summary: github.description || github.readmeExcerpt?.slice(0, 400),
              github,
            });
            continue;
          }
        }
      }

      let article = await fetchWebArticleSummary(resolvedUrl, fetchFn, jinaBaseUrl, maxSummaryChars).catch(() => undefined);
      if (!article?.summary && firecrawlApiKey.trim()) {
        article = await fetchWebArticleViaFirecrawl(
          resolvedUrl,
          fetchFn,
          firecrawlBaseUrl,
          firecrawlApiKey,
          maxSummaryChars,
        ).catch(() => undefined);
      }
      if (article?.summary) {
        results.push({
          originalUrl,
          resolvedUrl,
          kind: "web_article",
          title: article.title,
          summary: article.summary,
        });
      } else {
        results.push({
          originalUrl,
          resolvedUrl,
          kind: "other",
        });
      }
    } catch {
      // Skip unsafe/unreachable link without failing primary tweet extraction.
    }
  }

  return results;
}

export function wrapUntrustedContent(label: string, content: string): string {
  const sanitized = content.replaceAll("</untrusted_content>", "[/untrusted_content]");
  return `<untrusted_content source="${label}">\n${sanitized}\n</untrusted_content>`;
}
