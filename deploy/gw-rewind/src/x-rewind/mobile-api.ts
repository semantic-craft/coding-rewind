import express, { type NextFunction, type Request, type Response, type Router } from "express";
import { isGwWebIngestEnabled } from "../flags.js";
import type { RearviewLedger, Waypoint } from "../rearview/index.js";
import { RequestConflict } from "./job-store.js";
import type { XRewindService } from "./service.js";
import type { PreferredBackend } from "./types.js";
import { validateIngestInputSync } from "./url-normalizer.js";

export const MOBILE_API_PREFIX = "/api/mobile/v1";

export interface MobileApiOptions {
  rearview?: RearviewLedger;
}

interface PairRateBucket {
  count: number;
  resetAt: number;
}

function mobileRouteWaypoint(routePath: string): Waypoint {
  if (routePath === "/ingest" || routePath === "/bookmarks/sync") {
    return "x_fetch";
  }
  if (routePath === "/clips" || routePath.startsWith("/clips/") || routePath === "/places") {
    return "memos_push";
  }
  return "sqlite";
}

export function createMobileApiRouter(
  service: XRewindService,
  options: MobileApiOptions = {},
): Router {
  const router = express.Router();
  const pairAttempts = new Map<string, PairRateBucket>();
  const rearview = options.rearview;

  if (rearview) {
    router.use((req: Request, res: Response, next: NextFunction) => {
      const routePath = req.path || "/";
      const isPairRoute = routePath === "/pair/exchange" || routePath.startsWith("/pair/");
      let finalized = false;

      const recordOutcome = (aborted: boolean) => {
        if (finalized) return;
        finalized = true;

        if (res.statusCode === 401 || res.statusCode === 403) {
          const authTrace = rearview.begin("auth");
          authTrace.step("auth", "!");
          authTrace.finish("!");
          return;
        }
        if (res.statusCode === 429) {
          const authTrace = rearview.begin("auth");
          authTrace.step("rate_limit", "!");
          authTrace.finish("!");
          return;
        }

        const trace = rearview.begin("mobile_api");
        if (!isPairRoute && Boolean(res.locals.mobileDevice)) {
          trace.step("auth", "✓");
        }
        const waypoint = mobileRouteWaypoint(routePath);
        if (aborted) {
          trace.step(waypoint, "?");
          trace.finish("?");
        } else if (res.statusCode >= 500) {
          trace.step(waypoint, "!");
          trace.finish("!");
        } else {
          trace.step(waypoint, "✓");
          trace.finish("✓");
        }
      };

      res.once("finish", () => recordOutcome(false));
      res.once("close", () => {
        if (!res.writableEnded) {
          recordOutcome(true);
        }
      });
      next();
    });
  }

  const checkPairRateLimit = (ipKey: string): boolean => {
    const now = Date.now();
    const bucket = pairAttempts.get(ipKey);
    if (!bucket || now >= bucket.resetAt) {
      // Each window is ten minutes. Reinsert renewed buckets to keep expiry order.
      if (bucket) pairAttempts.delete(ipKey);
      pairAttempts.set(ipKey, { count: 1, resetAt: now + 10 * 60_000 });
      if (pairAttempts.size > 1000) {
        for (const [key, entry] of pairAttempts) {
          if (entry.resetAt > now) break;
          pairAttempts.delete(key);
        }
      }
      return true;
    }
    if (bucket.count >= 10) return false;
    bucket.count += 1;
    return true;
  };

  router.post("/pair/exchange", (req: Request, res: Response) => {
    const ipKey = req.ip || req.socket.remoteAddress || "unknown";
    if (!checkPairRateLimit(ipKey)) {
      res.status(429).json({ ok: false, error: "Too many pairing attempts; try again later." });
      return;
    }
    const body = req.body && typeof req.body === "object" ? (req.body as Record<string, unknown>) : {};
    const code = typeof body.code === "string" ? body.code.trim() : "";
    const deviceName = typeof body.deviceName === "string" ? body.deviceName.trim() : undefined;
    if (!code) {
      res.status(400).json({ ok: false, error: "Pairing code is required." });
      return;
    }
    const paired = service.jobs.exchangePairingCode(code, deviceName);
    if (!paired) {
      res.status(401).json({ ok: false, error: "Invalid, expired, or already used pairing code." });
      return;
    }
    res.setHeader("Cache-Control", "no-store");
    res.status(200).json({
      ok: true,
      deviceId: paired.deviceId,
      deviceName: paired.deviceName,
      token: paired.bearerToken,
    });
  });

  const requireMobileAuth = (req: Request, res: Response, next: NextFunction): void => {
    const header = req.header("authorization") ?? "";
    const match = header.match(/^Bearer\s+(.+)$/i);
    const token = match?.[1]?.trim();
    if (!token) {
      res.status(401).json({ ok: false, error: "Missing Bearer token." });
      return;
    }
    const device = service.jobs.verifyMobileToken(token);
    if (!device) {
      res.status(401).json({ ok: false, error: "Invalid or revoked device token." });
      return;
    }
    res.locals.mobileDevice = device;
    next();
  };

  router.use(requireMobileAuth);

  router.get("/status", async (_req: Request, res: Response) => {
    try {
      const status = await service.getHealthStatus();
      res.json({ ok: true, status });
    } catch (err) {
      res.status(500).json({ ok: false, error: err instanceof Error ? err.message : String(err) });
    }
  });

  router.get("/places", async (req: Request, res: Response) => {
    try {
      const refresh = req.query.refresh === "1" || req.query.refresh === "true";
      const places = await service.listProjects(refresh);
      res.json({ ok: true, places });
    } catch (err) {
      res.status(502).json({ ok: false, error: err instanceof Error ? err.message : String(err) });
    }
  });

  router.post("/ingest", (req: Request, res: Response) => {
    const body = req.body && typeof req.body === "object" ? (req.body as Record<string, unknown>) : {};
    const rawUrl = typeof body.url === "string" ? body.url.trim() : "";
    const validation = validateIngestInputSync(rawUrl);
    if (!validation.ok) {
      res.status(400).json({ ok: false, error: validation.error });
      return;
    }
    if (validation.sourceHint !== "x" && !isGwWebIngestEnabled()) {
      res.status(400).json({ ok: false, error: "WeChat/web ingest is disabled on this gateway." });
      return;
    }
    const headerKey = req.header("idempotency-key")?.trim();
    const bodyKey = typeof body.idempotencyKey === "string" ? body.idempotencyKey.trim() : undefined;
    if (headerKey && bodyKey && headerKey !== bodyKey) {
      res.status(409).json({ ok: false, error: "Conflicting idempotency keys." });
      return;
    }
    const idempotencyKey = headerKey || bodyKey;
    const preferRaw = typeof body.preferBackend === "string" ? body.preferBackend : "auto";
    const preferBackend: PreferredBackend =
      preferRaw === "fxtwitter"
      || preferRaw === "firecrawl"
      || preferRaw === "x_api_v2"
      || preferRaw === "local_cli"
      || preferRaw === "defuddle"
      || preferRaw === "jina"
        ? preferRaw
        : "auto";
    const places = Array.isArray(body.places)
      ? body.places.filter((p): p is string => typeof p === "string")
      : undefined;
    const tags = Array.isArray(body.tags)
      ? body.tags.filter((t): t is string => typeof t === "string")
      : undefined;

    try {
      const { job, existing } = service.enqueueIngest({
        url: rawUrl,
        userNote: typeof body.userNote === "string" ? body.userNote : undefined,
        places,
        color: typeof body.color === "string" ? body.color : undefined,
        tags,
        includeThread: typeof body.includeThread === "boolean" ? body.includeThread : true,
        includeReplies: typeof body.includeReplies === "boolean" ? body.includeReplies : false,
        expandLinks: typeof body.expandLinks === "boolean" ? body.expandLinks : true,
        preferBackend,
        idempotencyKey,
      }, res.locals.mobileDevice.deviceId);

      res.status(existing ? 200 : 202).json({ ok: true, existing, job });
    } catch (error) {
      if (!(error instanceof RequestConflict)) throw error;
      res.status(409).json({ ok: false, error: error.message });
    }
  });

  router.get("/jobs", (req: Request, res: Response) => {
    const limit = Number(req.query.limit ?? 20);
    const jobs = service.jobs.listRecentJobs(Number.isFinite(limit) ? limit : 20);
    res.json({ ok: true, jobs });
  });

  router.get("/jobs/:id", (req: Request, res: Response) => {
    const job = service.jobs.getJob(String(req.params.id ?? ""));
    if (!job) {
      res.status(404).json({ ok: false, error: "Job not found." });
      return;
    }
    res.json({ ok: true, job });
  });

  router.get("/clips", async (req: Request, res: Response) => {
    try {
      const sourceRaw = typeof req.query.source === "string" ? req.query.source.trim() : undefined;
      const source = sourceRaw === "all" ? undefined : sourceRaw;
      const place = typeof req.query.place === "string" && req.query.place.trim() ? req.query.place.trim() : undefined;
      const unplaced = req.query.unplaced === "1" || req.query.unplaced === "true";
      const statusRaw = typeof req.query.status === "string" ? req.query.status.trim() : "active";
      const status =
        statusRaw === "pending" || statusRaw === "ready" || statusRaw === "synthesized" || statusRaw === "all"
          ? statusRaw
          : "active";
      const query = typeof req.query.q === "string" ? req.query.q.trim() : undefined;
      const limit = Number(req.query.limit ?? 50);

      const clips = await service.listClips({
        source,
        place,
        unplaced,
        status,
        query,
        limit: Number.isFinite(limit) ? limit : 50,
      });
      res.json({ ok: true, clips });
    } catch (err) {
      res.status(502).json({ ok: false, error: err instanceof Error ? err.message : String(err) });
    }
  });

  router.get("/clips/:id", async (req: Request, res: Response) => {
    try {
      const clip = await service.getClip(String(req.params.id ?? ""));
      res.json({ ok: true, clip });
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      res.status(msg.includes("HTTP 404") ? 404 : 502).json({ ok: false, error: msg });
    }
  });

  router.patch("/clips/:id", async (req: Request, res: Response) => {
    try {
      const body = req.body && typeof req.body === "object" ? (req.body as Record<string, unknown>) : {};
      const clip = await service.updateClip(String(req.params.id ?? ""), {
        addPlaces: Array.isArray(body.addPlaces) ? body.addPlaces.filter((x): x is string => typeof x === "string") : undefined,
        removePlaces: Array.isArray(body.removePlaces) ? body.removePlaces.filter((x): x is string => typeof x === "string") : undefined,
        addTags: Array.isArray(body.addTags) ? body.addTags.filter((x): x is string => typeof x === "string") : undefined,
        removeTags: Array.isArray(body.removeTags) ? body.removeTags.filter((x): x is string => typeof x === "string") : undefined,
        color: typeof body.color === "string" ? body.color : undefined,
        clearColor: typeof body.clearColor === "boolean" ? body.clearColor : undefined,
        archive: typeof body.archive === "boolean" ? body.archive : undefined,
        unarchive: typeof body.unarchive === "boolean" ? body.unarchive : undefined,
        title: typeof body.title === "string" ? body.title : undefined,
        contextSummary: typeof body.contextSummary === "string" ? body.contextSummary : undefined,
      });
      res.json({ ok: true, clip });
    } catch (err) {
      res.status(502).json({ ok: false, error: err instanceof Error ? err.message : String(err) });
    }
  });

  router.post("/clips/:id/notes", async (req: Request, res: Response) => {
    try {
      const body = req.body && typeof req.body === "object" ? (req.body as Record<string, unknown>) : {};
      const content = typeof body.content === "string" ? body.content.trim() : "";
      if (!content) {
        res.status(400).json({ ok: false, error: "Note content is required." });
        return;
      }
      const author = typeof body.author === "string" && body.author.trim() ? body.author.trim() : "iPhone";
      const note = await service.appendNote(String(req.params.id ?? ""), content, author);
      res.status(201).json({ ok: true, note });
    } catch (err) {
      res.status(502).json({ ok: false, error: err instanceof Error ? err.message : String(err) });
    }
  });

  router.post("/bookmarks/sync", async (req: Request, res: Response) => {
    try {
      const body = req.body && typeof req.body === "object" ? (req.body as Record<string, unknown>) : {};
      const preferRaw = typeof body.preferBackend === "string" ? body.preferBackend : "auto";
      const preferBackend: PreferredBackend =
        preferRaw === "x_api_v2" || preferRaw === "local_cli" ? preferRaw : "auto";
      const { run } = await service.syncBookmarks({
        limit: typeof body.limit === "number" ? body.limit : 20,
        folder: typeof body.folder === "string" && body.folder.trim() ? body.folder.trim() : undefined,
        preferBackend,
        autoSaveToRewind: true,
      });
      res.json({ ok: true, run });
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      res.status(502).json({ ok: false, error: msg });
    }
  });

  router.get("/bookmarks/runs", (req: Request, res: Response) => {
    const limit = Number(req.query.limit ?? 20);
    const runs = service.jobs.listBookmarkSyncRuns(Number.isFinite(limit) ? limit : 20);
    res.json({ ok: true, runs });
  });

  router.get("/settings", (_req: Request, res: Response) => {
    res.json({ ok: true, bookmarkSync: service.getBookmarkSyncSettings() });
  });

  router.patch("/settings", (req: Request, res: Response) => {
    const body = req.body && typeof req.body === "object" ? (req.body as Record<string, unknown>) : {};
    const updated = service.updateBookmarkSyncSettings({
      autoSyncEnabled: typeof body.autoSyncEnabled === "boolean" ? body.autoSyncEnabled : undefined,
      intervalMinutes: typeof body.intervalMinutes === "number" ? body.intervalMinutes : undefined,
    });
    res.json({ ok: true, bookmarkSync: updated });
  });

  return router;
}
