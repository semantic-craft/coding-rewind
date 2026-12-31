export type ExtractorBackend = "fxtwitter" | "firecrawl" | "x_api_v2" | "local_cli" | "defuddle" | "jina";
export type PreferredBackend = "auto" | ExtractorBackend;
export type IngestSourcePlatform = "x" | "wechat" | "web";

export interface XRewindConfig {
  enabled: boolean;
  memosBaseUrl: string;
  memosToken: string;
  xurlBin: string;
  twitterCliBin: string;
  opencliBin: string;
  fxtwitterBaseUrl: string;
  firecrawlBaseUrl: string;
  firecrawlApiKey: string;
  jinaBaseUrl: string;
  githubToken: string;
  aiBaseUrl: string;
  aiApiKey: string;
  aiModel: string;
  reposCatalogPath: string;
  nowCatalogPath: string;
  bookmarkAutoSyncDefault: boolean;
  bookmarkSyncIntervalMinutes: number;
  bookmarkMaxPerRun: number;
}

export interface NormalizedXUrl {
  originalUrl: string;
  canonicalUrl: string;
  kind: "status" | "article";
  tweetId?: string;
  articleId?: string;
  screenName?: string;
}

export interface NormalizedWebUrl {
  originalUrl: string;
  canonicalUrl: string;
  sourcePlatform: "wechat" | "web";
  memoId: string;
  host: string;
}

export interface ExtractedWebArticle {
  sourcePlatform: "wechat" | "web";
  url: string;
  title: string;
  authorName?: string;
  accountName?: string;
  siteName?: string;
  publishedAt?: string;
  markdown: string;
  coverImageUrl?: string;
  media: XMediaItem[];
  externalUrls: string[];
  backendUsed: "defuddle" | "firecrawl" | "jina";
  completeness: "full" | "partial";
  warnings: string[];
}

export interface XMediaItem {
  type: "photo" | "video" | "gif" | "unknown";
  url: string;
  thumbnailUrl?: string;
  altText?: string;
}

export interface QuotedXPost {
  id: string;
  url: string;
  authorHandle: string;
  authorName: string;
  text: string;
  createdAt?: string;
}

export interface ExtractedXArticle {
  title: string;
  markdown: string;
  coverImageUrl?: string;
}

export interface ExtractedXThreadItem {
  id: string;
  authorHandle: string;
  authorName: string;
  text: string;
  createdAt?: string;
  url: string;
}

export interface ExpandedLink {
  originalUrl: string;
  resolvedUrl: string;
  kind: "github_repo" | "web_article" | "other";
  title?: string;
  summary?: string;
  github?: {
    fullName: string;
    description: string;
    stars: number;
    language: string | null;
    topics: string[];
    readmeExcerpt?: string;
  };
}

export interface ExtractedXPost {
  id: string;
  url: string;
  authorHandle: string;
  authorName: string;
  authorBio?: string;
  createdAt?: string;
  text: string;
  isNoteTweet?: boolean;
  article?: ExtractedXArticle;
  thread: ExtractedXThreadItem[];
  replies: ExtractedXThreadItem[];
  quotedPost?: QuotedXPost;
  media: XMediaItem[];
  externalUrls: string[];
  expandedLinks: ExpandedLink[];
  metrics?: {
    likes?: number;
    reposts?: number;
    replies?: number;
    bookmarks?: number;
    views?: number;
  };
  backendUsed: ExtractorBackend;
  completeness: "full" | "partial";
  warnings: string[];
}

export interface ProjectCatalogEntry {
  place: string;
  kind: "project" | "topic" | "person";
  slug: string;
  title: string;
  aliases: string[];
  ref?: string;
  description?: string;
}

export interface RelevanceAnalysis {
  title: string;
  sessionTopic: string;
  contextSummary: string;
  keywords: string[];
  places: string[];
  relevanceNote: string;
  suggestedColor?: "amber" | "blue" | "green" | "purple" | "rose";
  modelUsed: string;
}

export interface RewindNote {
  id: string;
  author: string;
  content: string;
  createdAt: string;
}

export interface RewindClip {
  id: string;
  serverId: string;
  status: "pending" | "ready" | "synthesized";
  sourcePlatform: string;
  title: string;
  sessionTopic: string;
  contextSummary: string;
  keywords: string[];
  places: string[];
  tags: string[];
  color: string | null;
  sourceTitle: string;
  sourceUrl: string;
  verbatimBody: string;
  createdAt: string;
  updatedAt: string;
  notes: RewindNote[];
}

export interface IngestJobRecord {
  id: string;
  idempotencyKey: string | null;
  rawUrl: string;
  canonicalUrl: string | null;
  userNote: string | null;
  status: "queued" | "running" | "completed" | "failed";
  clipId: string | null;
  backendUsed: string | null;
  title: string | null;
  places: string[];
  error: string | null;
  createdAt: string;
  updatedAt: string;
}

export interface BookmarkSyncRunRecord {
  id: string;
  backend: ExtractorBackend | "none";
  folder: string | null;
  fetchedCount: number;
  savedCount: number;
  skippedCount: number;
  estimatedCostUsd: number;
  clipIds: string[];
  status: "ok" | "partial" | "error";
  error: string | null;
  createdAt: string;
}

export interface XRewindHealthStatus {
  ok: boolean;
  memos: { reachable: boolean; configured: boolean; placeCount: number; error?: string };
  extractors: {
    fxtwitter: { available: boolean; baseUrl: string };
    firecrawl: { available: boolean; configured: boolean; baseUrl: string };
    xApiV2: { available: boolean; bin: string };
    twitterCli: { available: boolean; bin: string };
    opencli: { available: boolean; bin: string };
    webDefuddle?: { available: boolean };
  };
  aiAnalyzer: { configured: boolean; model: string };
  bookmarkSync: {
    autoSyncEnabled: boolean;
    intervalMinutes: number;
    lastRun: BookmarkSyncRunRecord | null;
  };
}
