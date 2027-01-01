import { execFile as nodeExecFile } from "node:child_process";
import { isGwWebIngestEnabled, isKillSwitchActive } from "../flags.js";
import { promisify } from "node:util";
import type { Mark, RearviewLedger, RearviewTrace } from "../rearview/index.js";
import {
  extractXPost,
  fetchXBookmarks,
  type ExecFileFn,
  type ExtractorDeps,
} from "./extractors.js";
import { XRewindJobStore, type PendingIngest } from "./job-store.js";
import { expandExternalLinks } from "./link-expander.js";
import {
  describeFetchedImages,
  fetchPostImages,
  type FetchPostImagesWithVisionResult,
} from "./media-fetcher.js";
import {
  formatExtractedPostAsVerbatimMarkdown,
  formatExtractedWebArticleAsVerbatimMarkdown,
  MemosBridge,
  TemporaryMemosReadError,
  normalizePlaceRef,
  type SaveXClipInput,
  type UpdateClipInput,
} from "./memos-bridge.js";
import { ProjectCatalogService } from "./project-catalog.js";
import { RelevanceAnalyzer } from "./relevance-analyzer.js";
import type {
  BookmarkSyncRunRecord,
  ExtractedXPost,
  IngestJobRecord,
  PreferredBackend,
  ProjectCatalogEntry,
  RewindClip,
  RewindNote,
  XRewindConfig,
  XRewindHealthStatus,
} from "./types.js";
import { deriveMemoIdForXPost, normalizeWebOrWeChatUrl, resolveIngestTarget, resolveXUrl } from "./url-normalizer.js";
import { extractWebArticle } from "./web-extractor.js";

const execFileAsync = promisify(nodeExecFile);

export interface XRewindServiceDeps {
  fetchFn?: typeof fetch;
  execFileFn?: ExecFileFn;
  rearview?: RearviewLedger;
}

function isTimeoutOrAbortError(err: unknown): boolean {
  if (typeof err === "object" && err !== null) {
    const rec = err as { name?: unknown; code?: unknown; killed?: unknown };
    if (rec.name === "AbortError" || rec.name === "TimeoutError") return true;
    if (
      rec.code === "ETIMEDOUT"
      || rec.code === "ECONNABORTED"
      || rec.code === "UND_ERR_HEADERS_TIMEOUT"
    ) {
      return true;
    }
    if (rec.killed === true) return true;
  }
  const msg = err instanceof Error ? err.message : String(err);
  return /\b(timeout|timed out|aborted)\b/i.test(msg);
}

export interface IngestRequest {
  url: string;
  userNote?: string;
  places?: string[];
  color?: string;
  tags?: string[];
  includeThread?: boolean;
  includeReplies?: boolean;
  expandLinks?: boolean;
  preferBackend?: PreferredBackend;
  idempotencyKey?: string;
}

export class XRewindService {
  readonly memos: MemosBridge;
  readonly catalog: ProjectCatalogService;
  readonly analyzer: RelevanceAnalyzer;
  readonly jobs: XRewindJobStore;
  private readonly fetchFn: typeof fetch;
  private readonly execFileFn: ExecFileFn;
  private readonly extractorDeps: ExtractorDeps;
  private readonly rearview?: RearviewLedger;
  private syncTimer: NodeJS.Timeout | undefined;
  private syncRunning = false;
  private closed = false;
  private readonly receiptChecks = new Map<string, NodeJS.Timeout>();

  constructor(
    readonly config: XRewindConfig,
    stateDir: string,
    deps: XRewindServiceDeps = {},
  ) {
    this.fetchFn = deps.fetchFn ?? fetch;
    this.execFileFn = deps.execFileFn ?? execFileAsync;
    this.rearview = deps.rearview;
    this.extractorDeps = {
      fetchFn: this.fetchFn,
      execFileFn: this.execFileFn,
      fxtwitterBaseUrl: config.fxtwitterBaseUrl,
      firecrawlBaseUrl: config.firecrawlBaseUrl,
      firecrawlApiKey: config.firecrawlApiKey,
      xurlBin: config.xurlBin,
      twitterCliBin: config.twitterCliBin,
      opencliBin: config.opencliBin,
    };
    this.memos = new MemosBridge({
      baseUrl: config.memosBaseUrl,
      token: config.memosToken,
      fetchFn: this.fetchFn,
    });
    this.catalog = new ProjectCatalogService(this.memos, config.reposCatalogPath);
    this.analyzer = new RelevanceAnalyzer({
      aiBaseUrl: config.aiBaseUrl,
      aiApiKey: config.aiApiKey,
      aiModel: config.aiModel,
      fetchFn: this.fetchFn,
    });
    this.jobs = new XRewindJobStore(stateDir);
    if (this.jobs.getSetting("bookmark_auto_sync_enabled") === null) {
      this.jobs.setSetting("bookmark_auto_sync_enabled", config.bookmarkAutoSyncDefault ? "true" : "false");
    }
    if (this.jobs.getSetting("bookmark_sync_interval_minutes") === null) {
      this.jobs.setSetting("bookmark_sync_interval_minutes", String(config.bookmarkSyncIntervalMinutes));
    }
    this.refreshScheduler();
  }

  close(): void {
    this.closed = true;
    if (this.syncTimer) {
      clearInterval(this.syncTimer);
      this.syncTimer = undefined;
    }
    for (const timer of this.receiptChecks.values()) clearTimeout(timer);
    this.receiptChecks.clear();
    this.jobs.close();
  }

  getBookmarkSyncSettings(): { autoSyncEnabled: boolean; intervalMinutes: number } {
    const enabled = this.jobs.getSetting("bookmark_auto_sync_enabled") === "true";
    const rawInterval = Number(this.jobs.getSetting("bookmark_sync_interval_minutes") ?? this.config.bookmarkSyncIntervalMinutes);
    const intervalMinutes = Number.isFinite(rawInterval) ? Math.max(10, Math.min(240, Math.round(rawInterval))) : 30;
    return { autoSyncEnabled: enabled, intervalMinutes };
  }

  updateBookmarkSyncSettings(patch: { autoSyncEnabled?: boolean; intervalMinutes?: number }): {
    autoSyncEnabled: boolean;
    intervalMinutes: number;
  } {
    if (patch.autoSyncEnabled !== undefined) {
      this.jobs.setSetting("bookmark_auto_sync_enabled", patch.autoSyncEnabled ? "true" : "false");
    }
    if (patch.intervalMinutes !== undefined && Number.isFinite(patch.intervalMinutes)) {
      const clamped = Math.max(10, Math.min(240, Math.round(patch.intervalMinutes)));
      this.jobs.setSetting("bookmark_sync_interval_minutes", String(clamped));
    }
    this.refreshScheduler();
    return this.getBookmarkSyncSettings();
  }

  private refreshScheduler(): void {
    if (this.syncTimer) {
      clearInterval(this.syncTimer);
      this.syncTimer = undefined;
    }
    const { autoSyncEnabled, intervalMinutes } = this.getBookmarkSyncSettings();
    if (!autoSyncEnabled) return;
    this.syncTimer = setInterval(() => {
      void this.syncBookmarks({
        limit: Math.min(20, this.config.bookmarkMaxPerRun),
        autoSaveToRewind: true,
      }).catch(() => {
        // Scheduled run errors are captured inside bookmark_sync_runs table.
      });
    }, intervalMinutes * 60_000);
    this.syncTimer.unref();
  }

  async extractPost(
    url: string,
    options: {
      includeThread?: boolean;
      includeReplies?: boolean;
      expandLinks?: boolean;
      preferBackend?: PreferredBackend;
    } = {},
  ): Promise<ExtractedXPost> {
    const post = await extractXPost(
      url,
      {
        includeThread: options.includeThread ?? true,
        includeReplies: options.includeReplies ?? false,
        preferBackend: options.preferBackend ?? "auto",
      },
      this.extractorDeps,
    );
    if (options.expandLinks !== false && post.externalUrls.length > 0) {
      post.expandedLinks = await expandExternalLinks(post.externalUrls, {
        fetchFn: this.fetchFn,
        githubToken: this.config.githubToken,
        jinaBaseUrl: this.config.jinaBaseUrl,
        firecrawlBaseUrl: this.config.firecrawlBaseUrl,
        firecrawlApiKey: this.config.firecrawlApiKey,
        maxLinks: 5,
      });
    }
    return post;
  }

  async fetchPostImages(
    post: ExtractedXPost,
    options?: { maxImages?: number },
  ): Promise<FetchPostImagesWithVisionResult> {
    const fetched = await fetchPostImages(post, {
      ...options,
      fetchFn: this.fetchFn,
    });
    if (fetched.images.length === 0) {
      return {
        ...fetched,
        visionStatus: "skipped",
      };
    }
    const vision = await describeFetchedImages(fetched.images, fetched.items, {
      aiBaseUrl: this.config.aiBaseUrl,
      aiApiKey: this.config.aiApiKey,
      aiModel: this.config.aiModel,
      fetchFn: this.fetchFn,
    });
    return {
      ...fetched,
      items: vision.items,
      visionStatus: vision.visionStatus,
      ...(vision.visionModel ? { visionModel: vision.visionModel } : {}),
      ...(vision.visionError ? { visionError: vision.visionError } : {}),
    };
  }

  async listProjects(forceRefresh = false): Promise<ProjectCatalogEntry[]> {
    return this.catalog.listProjects(forceRefresh);
  }

  async savePreAnalyzedClip(input: {
    url: string;
    verbatimContent: string;
    title: string;
    sessionTopic?: string;
    contextSummary: string;
    keywords?: string[];
    places?: string[];
    analysisNote?: string;
    analysisAuthor?: string;
    color?: string;
    tags?: string[];
  }): Promise<{ clip: RewindClip; created: boolean }> {
    const normalized = await resolveXUrl(input.url, this.fetchFn);
    const memoId = deriveMemoIdForXPost(normalized);
    const sourceTitle = normalized.screenName ? `@${normalized.screenName} on X` : "X Post";
    return this.memos.saveXClip({
      memoId,
      verbatimBody: input.verbatimContent,
      sourceTitle,
      sourceUrl: normalized.canonicalUrl,
      title: input.title,
      sessionTopic: input.sessionTopic || sourceTitle,
      contextSummary: input.contextSummary,
      keywords: input.keywords,
      places: input.places,
      tags: input.tags,
      color: input.color,
      analysisNote: input.analysisNote,
      analysisAuthor: input.analysisAuthor ?? "AI",
      ready: true,
    });
  }

  async processIngestJob(jobId: string, req: IngestRequest, journalled = false, deviceId?: string | null): Promise<IngestJobRecord> {
    const trace = this.rearview?.begin("rewind_sync");
    let phase: "x_fetch" | "analyze" | "memos_push" | "sqlite" = "sqlite";
    try {
      this.jobs.updateJob(jobId, { status: "running", error: null });
      trace?.step("sqlite", "✓");

      phase = "x_fetch";
      const target = await resolveIngestTarget(req.url, this.fetchFn);
      const catalog = await this.listProjects().catch(() => []);

      let saveInput: SaveXClipInput;
      let canonicalUrl: string;
      let backendUsed: string;

      if (target.sourcePlatform === "x") {
        const post = await this.extractPost(target.canonicalUrl, {
          includeThread: req.includeThread ?? true,
          includeReplies: req.includeReplies ?? false,
          expandLinks: req.expandLinks ?? true,
          preferBackend: req.preferBackend ?? "auto",
        });
        const normalized = await resolveXUrl(post.url, this.fetchFn);
        trace?.step("x_fetch", post.completeness === "partial" || post.warnings.length > 0 ? "?" : "✓");
        const memoId = deriveMemoIdForXPost(normalized);
        const verbatimBody = formatExtractedPostAsVerbatimMarkdown(post);

        phase = "analyze";
        let analyzeDegraded = false;
        const analysis = await this.analyzer.analyze(post, catalog, req.userNote).catch((err) => {
          analyzeDegraded = true;
          return {
            title: post.article?.title || `X @${post.authorHandle}: ${post.text.slice(0, 48)}`,
            sessionTopic: `X · @${post.authorHandle}`,
            contextSummary: post.text.slice(0, 160),
            keywords: ["x", post.authorHandle],
            places: [],
            relevanceNote: `### 自动分析降级\n\n分析器暂时不可用（${err instanceof Error ? err.message : String(err)}），已 100% 保存提取原文。`,
            suggestedColor: "amber" as const,
            modelUsed: "error-fallback",
          };
        });
        trace?.step("analyze", analyzeDegraded ? "?" : "✓");

        const mergedPlaces = Array.from(
          new Set([
            ...(req.places ?? []).map((p) => normalizePlaceRef(p)).filter((p): p is string => p !== null),
            ...analysis.places,
          ]),
        ).slice(0, 3);

        const noteSections = [
          req.userNote?.trim() ? `> **收藏备注**：${req.userNote.trim()}\n` : "",
          analysis.relevanceNote,
          `\n---\n_提取通道：\`${post.backendUsed}\` · 分析模型：\`${analysis.modelUsed}\`_`,
        ].filter(Boolean);

        canonicalUrl = post.url;
        backendUsed = post.backendUsed;
        saveInput = {
          memoId,
          sourcePlatform: "x",
          verbatimBody,
          sourceTitle: `@${post.authorHandle} on X`,
          sourceUrl: post.url,
          title: analysis.title,
          sessionTopic: analysis.sessionTopic,
          contextSummary: analysis.contextSummary,
          keywords: analysis.keywords,
          places: mergedPlaces,
          tags: req.tags,
          color: req.color ?? analysis.suggestedColor ?? "blue",
          analysisNote: noteSections.join("\n"),
          analysisAuthor: `X-Rewind (${analysis.modelUsed})`,
          ready: true,
        };
      } else {
        if (!isGwWebIngestEnabled()) {
          throw new Error("WeChat/web ingest is disabled by CODING_REWIND_NO_GW_WEB_INGEST=1");
        }
        const article = await extractWebArticle(
          target.normalized,
          { preferBackend: req.preferBackend ?? "auto" },
          {
            fetchFn: this.fetchFn,
            firecrawlBaseUrl: this.config.firecrawlBaseUrl,
            firecrawlApiKey: this.config.firecrawlApiKey,
            jinaBaseUrl: this.config.jinaBaseUrl,
          },
        );
        trace?.step("x_fetch", article.completeness === "partial" || article.warnings.length > 0 ? "?" : "✓");
        const destination = article.url === target.canonicalUrl ? target.normalized : normalizeWebOrWeChatUrl(article.url);
        const verbatimBody = formatExtractedWebArticleAsVerbatimMarkdown(article);

        phase = "analyze";
        let analyzeDegraded = false;
        const defaultTopic = article.sourcePlatform === "wechat"
          ? `公众号 · ${article.accountName || article.siteName || "微信"}`
          : `网页 · ${article.siteName || destination.host}`;
        const analysis = await this.analyzer.analyzeWebArticle(article, catalog, req.userNote).catch((err) => {
          analyzeDegraded = true;
          return {
            title: article.title,
            sessionTopic: defaultTopic,
            contextSummary: article.markdown.replace(/\s+/g, " ").slice(0, 160),
            keywords: [article.sourcePlatform, article.accountName || article.siteName || destination.host],
            places: [],
            relevanceNote: `### 自动分析降级\n\n分析器暂时不可用（${err instanceof Error ? err.message : String(err)}），已 100% 保存提取原文。`,
            suggestedColor: "amber" as const,
            modelUsed: "error-fallback",
          };
        });
        trace?.step("analyze", analyzeDegraded ? "?" : "✓");

        const mergedPlaces = Array.from(
          new Set([
            ...(req.places ?? []).map((p) => normalizePlaceRef(p)).filter((p): p is string => p !== null),
            ...analysis.places,
          ]),
        ).slice(0, 3);

        const noteSections = [
          req.userNote?.trim() ? `> **收藏备注**：${req.userNote.trim()}\n` : "",
          analysis.relevanceNote,
          `\n---\n_提取通道：\`${article.backendUsed}\` · 分析模型：\`${analysis.modelUsed}\`_`,
        ].filter(Boolean);

        const sourceTitle = article.sourcePlatform === "wechat"
          ? (article.accountName ? `${article.accountName}（微信公众号）` : article.title)
          : (article.siteName || destination.host);

        canonicalUrl = destination.canonicalUrl;
        backendUsed = article.backendUsed;
        saveInput = {
          memoId: destination.memoId,
          sourcePlatform: article.sourcePlatform,
          verbatimBody,
          sourceTitle,
          sourceUrl: canonicalUrl,
          title: analysis.title,
          sessionTopic: analysis.sessionTopic,
          contextSummary: analysis.contextSummary,
          keywords: analysis.keywords,
          places: mergedPlaces,
          tags: req.tags,
          color: req.color ?? analysis.suggestedColor ?? "amber",
          analysisNote: noteSections.join("\n"),
          analysisAuthor: `Rewind (${analysis.modelUsed})`,
          ready: true,
        };
      }

      phase = "memos_push";
      if (journalled) {
        const noteId = `n-${jobId}`;
        saveInput.beforeWrite = () => {
          if (this.closed || (deviceId && !this.jobs.deviceActive(deviceId))) {
            throw new Error("Ingest device no longer active.");
          }
        };
        saveInput.receipt = {
          noteId,
          claim: (serverId) => this.jobs.claimNote(jobId, serverId, noteId),
        };
      }
      const { clip } = await this.memos.saveXClip(saveInput);
      trace?.step("memos_push", "✓");

      phase = "sqlite";
      const completed = this.jobs.updateJob(jobId, {
        canonicalUrl,
        status: "completed",
        clipId: clip.id,
        backendUsed,
        title: clip.title,
        places: clip.places,
        error: null,
      })!;
      trace?.step("sqlite", "✓");
      trace?.finish("✓");
      return completed;
    } catch (err) {
      let errMark: Mark = isTimeoutOrAbortError(err) ? "?" : "!";
      trace?.step(phase, errMark);
      try {
        if (journalled && err instanceof TemporaryMemosReadError && this.jobs.pendingIngests(jobId)[0]?.noteId) {
          return this.deferReceiptCheck(jobId, 0);
        }
        const failed = this.jobs.updateJob(jobId, {
          status: "failed",
          error: err instanceof Error ? err.message : String(err),
        })!;
        trace?.step("sqlite", "✓");
        return failed;
      } catch (dbErr) {
        errMark = "!";
        trace?.step("sqlite", "!");
        throw dbErr;
      } finally {
        trace?.finish(errMark);
      }
    }
  }

  // Only poll the existing receipt after a comment may have been dispatched.
  // A transient read failure must never grant permission to post again.
  private deferReceiptCheck(id: string, attempt: number): IngestJobRecord {
    const job = this.jobs.updateJob(id, { status: "running", error: "Waiting for confirmation from Memos." })!;
    if (!this.receiptChecks.has(id)) {
      const timer = setTimeout(() => {
        this.receiptChecks.delete(id);
        if (this.closed || isKillSwitchActive("CODING_REWIND_NO_GW_REPLAY")) return;
        void this.retryReceiptCheck(id, attempt + 1).catch(() => console.error("Receipt check needs review."));
      }, Math.min(300_000, 5_000 * 2 ** attempt));
      this.receiptChecks.set(id, timer.unref());
    }
    return job;
  }

  private async retryReceiptCheck(id: string, attempt: number): Promise<void> {
    const row = this.jobs.pendingIngests(id)[0];
    if (row?.noteId) await this.resumeOne(row, attempt);
  }

  private async resumeOne(row: PendingIngest, attempt: number): Promise<void> {
    try {
      if (row.version !== 1 || row.target !== this.config.memosBaseUrl || !this.jobs.intactReceipt(row)
          || (row.deviceId && !this.jobs.deviceActive(row.deviceId))) {
        throw new Error("The original request, target or device is unavailable.");
      }
      const request = JSON.parse(row.request) as IngestRequest;
      if (request.url.trim() !== row.rawUrl || (request.userNote?.trim() || null) !== row.userNote) {
        throw new Error("Ingest job does not match the receipt.");
      }
      if (row.noteId && row.memoId) {
        const clip = await this.memos.getClip(row.memoId);
        if (clip.id !== row.memoId || !clip.notes.some(note => note.id === row.noteId)) throw new Error("Unconfirmed comment.");
        this.jobs.updateJob(row.id, {
          status: "completed", clipId: clip.id, canonicalUrl: clip.sourceUrl, title: clip.title,
          places: clip.places, error: null,
        });
      } else {
        await this.processIngestJob(row.id, request, true, row.deviceId);
      }
    } catch (error) {
      if (this.closed) return;
      if (row.noteId && error instanceof TemporaryMemosReadError) {
        this.deferReceiptCheck(row.id, attempt);
        return;
      }
      this.jobs.updateJob(row.id, { status: "failed", error: "Recovery needs review. Verify the original destination and clip." });
    }
  }

  // Called once after exclusive listener acquisition, never by CLI diagnostics.
  async resumePendingIngests(): Promise<void> {
    if (isKillSwitchActive("CODING_REWIND_NO_GW_REPLAY")) return;
    for (const row of this.jobs.pendingIngests()) {
      if (this.closed || isKillSwitchActive("CODING_REWIND_NO_GW_REPLAY")) break;
      await this.resumeOne(row, 0);
    }
  }

  enqueueIngest(req: IngestRequest, deviceId?: string): { job: IngestJobRecord; existing: boolean } {
    const { job, existing } = this.jobs.createOrGetJob({
      idempotencyKey: req.idempotencyKey,
      rawUrl: req.url,
      userNote: req.userNote,
      recovery: { request: JSON.stringify(req), target: this.config.memosBaseUrl, deviceId },
    });
    if (!existing) {
      void this.processIngestJob(job.id, req, true, deviceId).catch(() => {
        // A storage failure leaves the journal for restart reconciliation.
        if (!this.closed) console.error("Ingest journal update needs review.");
      });
    }
    return { job, existing };
  }

  async syncBookmarks(options: {
    limit?: number;
    folder?: string;
    preferBackend?: PreferredBackend;
    autoSaveToRewind?: boolean;
  } = {}): Promise<{ run: BookmarkSyncRunRecord; posts: ExtractedXPost[] }> {
    if (this.syncRunning) {
      throw new Error("A bookmark sync is already in progress");
    }
    this.syncRunning = true;
    const cappedLimit = Math.max(1, Math.min(options.limit ?? 20, this.config.bookmarkMaxPerRun));
    let trace: RearviewTrace | undefined;
    const ensureTrace = (): RearviewTrace | undefined => {
      trace ??= this.rearview?.begin("rewind_sync");
      return trace;
    };
    let phase: "x_fetch" | "analyze" | "memos_push" | "sqlite" = "sqlite";
    try {
      const known = this.jobs.getSyncedBookmarkIds();
      phase = "x_fetch";
      const batch = await fetchXBookmarks(
        {
          limit: cappedLimit,
          folder: options.folder,
          preferBackend: options.preferBackend ?? "auto",
          knownTweetIds: known,
        },
        this.extractorDeps,
      );

      const runError = batch.warnings.length > 0 ? batch.warnings.join("; ") : null;
      const isIdlePoll = batch.posts.length === 0 && !runError;
      if (!isIdlePoll) {
        const activeTrace = ensureTrace();
        activeTrace?.step("x_fetch", runError ? "?" : "✓");
      }

      const savedClipIds: string[] = [];
      let skipped = 0;

      if (options.autoSaveToRewind !== false) {
        const catalog = await this.listProjects().catch(() => []);
        for (const post of batch.posts) {
          if (known.has(post.id)) {
            skipped += 1;
            trace?.step("dedup", "✓");
            continue;
          }
          if (post.externalUrls.length > 0) {
            post.expandedLinks = await expandExternalLinks(post.externalUrls, {
              fetchFn: this.fetchFn,
              githubToken: this.config.githubToken,
              jinaBaseUrl: this.config.jinaBaseUrl,
              firecrawlBaseUrl: this.config.firecrawlBaseUrl,
              firecrawlApiKey: this.config.firecrawlApiKey,
              maxLinks: 4,
            });
          }
          const memoId = `x-${post.id}`;
          const verbatimBody = formatExtractedPostAsVerbatimMarkdown(post);

          phase = "analyze";
          let analyzeDegraded = false;
          const analysis = await this.analyzer.analyze(post, catalog).catch(() => {
            analyzeDegraded = true;
            return {
              title: post.article?.title || `X @${post.authorHandle}: ${post.text.slice(0, 48)}`,
              sessionTopic: `X Bookmark · @${post.authorHandle}`,
              contextSummary: post.text.slice(0, 160),
              keywords: ["x", "bookmark", post.authorHandle],
              places: [],
              relevanceNote: `### X 书签同步\n\n已通过 \`${batch.backendUsed}\` 自动同步原文。`,
              suggestedColor: "blue" as const,
              modelUsed: "fallback",
            };
          });
          trace?.step("analyze", analyzeDegraded ? "?" : "✓");

          phase = "memos_push";
          const { clip } = await this.memos.saveXClip({
            memoId,
            verbatimBody,
            sourceTitle: `@${post.authorHandle} on X`,
            sourceUrl: post.url,
            title: analysis.title,
            sessionTopic: `X Bookmark · @${post.authorHandle}`,
            contextSummary: analysis.contextSummary,
            keywords: analysis.keywords,
            places: analysis.places,
            tags: ["x-bookmark"],
            color: analysis.suggestedColor ?? "blue",
            analysisNote: `${analysis.relevanceNote}\n\n---\n_书签自动同步 · 通道：\`${batch.backendUsed}\`_`,
            analysisAuthor: `X-Rewind (${analysis.modelUsed})`,
            ready: true,
          });
          trace?.step("memos_push", "✓");

          phase = "sqlite";
          this.jobs.markBookmarkSynced(post.id, clip.id, batch.backendUsed);
          trace?.step("sqlite", "✓");
          savedClipIds.push(clip.id);
        }
      }

      phase = "sqlite";
      const run = this.jobs.recordBookmarkSyncRun({
        backend: batch.backendUsed,
        folder: options.folder ?? null,
        fetchedCount: batch.posts.length,
        savedCount: savedClipIds.length,
        skippedCount: skipped,
        estimatedCostUsd: batch.estimatedCostUsd,
        clipIds: savedClipIds,
        status: runError ? "partial" : "ok",
        error: runError,
      });

      if (batch.posts.length === 0 && savedClipIds.length === 0 && !runError) {
        this.rearview?.recordIdlePoll("rewind_sync");
      } else {
        const activeTrace = ensureTrace();
        activeTrace?.step("sqlite", "✓");
        activeTrace?.finish(runError ? "?" : "✓");
      }

      return { run, posts: batch.posts };
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      const errMark: Mark = isTimeoutOrAbortError(err) ? "?" : "!";
      const activeTrace = ensureTrace();
      activeTrace?.step(phase, errMark);
      let run: BookmarkSyncRunRecord | undefined;
      try {
        run = this.jobs.recordBookmarkSyncRun({
          backend: "none",
          folder: options.folder ?? null,
          fetchedCount: 0,
          savedCount: 0,
          skippedCount: 0,
          estimatedCostUsd: 0,
          clipIds: [],
          status: "error",
          error: msg,
        });
        activeTrace?.step("sqlite", "✓");
      } catch {
        activeTrace?.step("sqlite", "!");
      } finally {
        activeTrace?.finish(errMark);
      }
      throw Object.assign(new Error(msg), run ? { syncRun: run } : {});
    } finally {
      this.syncRunning = false;
    }
  }

  async listClips(filters: {
    source?: string;
    place?: string;
    unplaced?: boolean;
    status?: "active" | "pending" | "ready" | "synthesized" | "all";
    query?: string;
    limit?: number;
  } = {}): Promise<RewindClip[]> {
    return this.memos.listClips(filters);
  }

  async getClip(clipId: string): Promise<RewindClip> {
    return this.memos.getClip(clipId);
  }

  async updateClip(clipId: string, patch: UpdateClipInput): Promise<RewindClip> {
    return this.memos.updateClip(clipId, patch);
  }

  async appendNote(clipId: string, content: string, author = "iPhone"): Promise<RewindNote> {
    return this.memos.appendNote(clipId, content, author);
  }

  private async probeBinary(bin: string, args: readonly string[]): Promise<boolean> {
    try {
      await this.execFileFn(bin, args, { timeout: 4_000, maxBuffer: 256 * 1024 });
      return true;
    } catch {
      return false;
    }
  }

  async getHealthStatus(): Promise<XRewindHealthStatus> {
    let memosReachable = false;
    let placeCount = 0;
    let memosError: string | undefined;
    if (this.memos.isConfigured()) {
      try {
        const places = await this.listProjects(false);
        memosReachable = true;
        placeCount = places.length;
      } catch (err) {
        memosError = err instanceof Error ? err.message : String(err);
      }
    }

    const [xurlOk, twitterCliOk, opencliOk] = await Promise.all([
      this.probeBinary(this.config.xurlBin, ["--version"]),
      this.probeBinary(this.config.twitterCliBin, ["--help"]),
      this.probeBinary(this.config.opencliBin, ["--version"]),
    ]);

    const syncSettings = this.getBookmarkSyncSettings();
    const lastRun = this.jobs.listBookmarkSyncRuns(1)[0] ?? null;

    return {
      ok: memosReachable,
      memos: {
        reachable: memosReachable,
        configured: this.memos.isConfigured(),
        placeCount,
        ...(memosError ? { error: memosError } : {}),
      },
      extractors: {
        fxtwitter: { available: true, baseUrl: this.config.fxtwitterBaseUrl },
        firecrawl: {
          available: Boolean(this.config.firecrawlApiKey.trim()),
          configured: Boolean(this.config.firecrawlApiKey.trim()),
          baseUrl: this.config.firecrawlBaseUrl,
        },
        xApiV2: { available: xurlOk, bin: this.config.xurlBin },
        twitterCli: { available: twitterCliOk, bin: this.config.twitterCliBin },
        opencli: { available: opencliOk, bin: this.config.opencliBin },
        webDefuddle: { available: isGwWebIngestEnabled() },
      },
      aiAnalyzer: {
        configured: this.analyzer.isConfigured(),
        model: this.config.aiModel,
      },
      bookmarkSync: {
        autoSyncEnabled: syncSettings.autoSyncEnabled,
        intervalMinutes: syncSettings.intervalMinutes,
        lastRun,
      },
    };
  }
}
