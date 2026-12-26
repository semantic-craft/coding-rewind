import { randomUUID } from "node:crypto";
import { realpath } from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { mcpAuthRouter, getOAuthProtectedResourceMetadataUrl } from "@modelcontextprotocol/sdk/server/auth/router.js";
import { requireBearerAuth } from "@modelcontextprotocol/sdk/server/auth/middleware/bearerAuth.js";
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { hostHeaderValidation, localhostHostValidation } from "@modelcontextprotocol/sdk/server/middleware/hostHeaderValidation.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import { resourceUrlFromServerUrl } from "@modelcontextprotocol/sdk/shared/auth-utils.js";
import { CallToolRequestSchema, ListToolsRequestSchema } from "@modelcontextprotocol/sdk/types.js";
import express, { type NextFunction, type Request, type Response } from "express";
import { loadConfig, type ServerConfig } from "./config.js";
import { getActiveKillSwitches, isRearviewEnabled } from "./flags.js";
import { logEvent, requestIp, requestPath } from "./logger.js";
import { SingleUserOAuthProvider } from "./oauth-provider.js";
import {
  DEFAULT_RING_SIZE,
  RearviewLedger,
  type Mark,
  type RearviewTrace,
} from "./rearview/index.js";
import { peerGuardMiddleware } from "./security/peer-guard.js";
import { shutdownHttpServer } from "./server-shutdown.js";
import { listenOnHosts, resolveBindHosts } from "./tailscale-bind.js";
import { GW_REWIND_VERSION } from "./version.js";
import {
  callXRewindTool,
  isXRewindTool,
  xRewindServerInstructions,
  xRewindToolDefinitions,
  type McpToolCallResult,
} from "./x-rewind/mcp-tools.js";
import { createMobileApiRouter, MOBILE_API_PREFIX } from "./x-rewind/mobile-api.js";
import { XRewindService, type XRewindServiceDeps } from "./x-rewind/service.js";

export const GW_REWIND_SERVICE_NAME = "gw-rewind";

export interface RunningServer {
  app: express.Express;
  config: ServerConfig;
  xRewind: XRewindService;
  rearview: RearviewLedger;
  close(): Promise<void>;
}

export interface CreateServerOptions {
  extraAllowedHosts?: readonly string[];
  xRewindDeps?: XRewindServiceDeps;
}

export async function createServer(
  config: ServerConfig = loadConfig(),
  options: CreateServerOptions = {},
): Promise<RunningServer> {
  const app = express();
  if (config.logging.trustProxy !== false) {
    app.set("trust proxy", config.logging.trustProxy);
  }

  app.use((req, res, next) => {
    const startedAt = performance.now();
    let oauthError: string | undefined;
    let oauthErrorDescription: string | undefined;
    const origJson: Response["json"] = res.json.bind(res);
    res.json = function captureOAuthError(body?: unknown): Response {
      if (res.statusCode >= 400 && isPlainRecord(body) && typeof body.error === "string") {
        const errCode = body.error.trim();
        if (errCode) {
          oauthError = errCode;
          if (typeof body.error_description === "string" && body.error_description.trim()) {
            oauthErrorDescription = body.error_description.trim().slice(0, 200);
          }
        }
      }
      return origJson(body);
    };

    res.on("finish", () => {
      const reqPath = requestPath(req);
      if (!config.logging.requests) return;
      const grantType =
        reqPath === "/token" && isPlainRecord(req.body) && typeof req.body.grant_type === "string"
          ? req.body.grant_type.trim().slice(0, 40)
          : undefined;
      logEvent(config.logging, "info", "http_request", {
        method: req.method,
        path: reqPath,
        status: res.statusCode,
        durationMs: Math.round(performance.now() - startedAt),
        ip: requestIp(req, config.logging.trustProxy) ?? null,
        host: req.header("host") ?? null,
        userAgent: req.header("user-agent") ?? null,
        ...(grantType ? { grantType } : {}),
        ...(oauthError ? { oauthError } : {}),
        ...(oauthErrorDescription ? { oauthErrorDescription } : {}),
      });
    });
    next();
  });

  let rearview: RearviewLedger | undefined;

  const peerGuard = peerGuardMiddleware(config.allowedPeerIps);
  app.use((req, res, next) => {
    let passed = false;
    const onPeerFinish = () => {
      if (!passed && res.statusCode === 403 && rearview) {
        recordAuthEvent(rearview, "auth");
      }
    };
    res.once("finish", onPeerFinish);
    peerGuard(req, res, (err?: unknown) => {
      passed = true;
      res.off("finish", onPeerFinish);
      next(err);
    });
  });

  app.use((req, res, next) => {
    const rawPath = requestPath(req);
    const normalizedPath =
      rawPath.length > 1 && rawPath.endsWith("/") ? rawPath.slice(0, -1) : rawPath;
    if (!OAUTH_AUTH_PATHS.has(normalizedPath)) {
      next();
      return;
    }
    res.once("finish", () => {
      if (!rearview) return;
      if (res.statusCode === 401 || res.statusCode === 403) {
        recordAuthEvent(rearview, "auth");
      } else if (res.statusCode === 429) {
        recordAuthEvent(rearview, "rate_limit");
      }
    });
    next();
  });

  app.use(express.json({ limit: "16mb" }));

  const allowedHosts = config.allowedHosts.includes("*")
    ? undefined
    : Array.from(new Set([config.host, ...config.allowedHosts, ...(options.extraAllowedHosts ?? [])]));
  if (allowedHosts) {
    app.use(hostHeaderValidation(allowedHosts));
  } else if (["127.0.0.1", "localhost", "::1"].includes(config.host)) {
    app.use(localhostHostValidation());
  }

  const displayName = "Coding Rewind Gateway";
  const mcpUrl = new URL("/mcp", config.publicBaseUrl);
  const resourceServerUrl = resourceUrlFromServerUrl(mcpUrl);
  const oauthProvider = new SingleUserOAuthProvider(config.oauth, mcpUrl, config.stateDir, displayName);

  const bearerAuth = requireBearerAuth({
    verifier: oauthProvider,
    requiredScopes: [config.oauth.scopes[0] ?? "coding-rewind"],
    resourceMetadataUrl: getOAuthProtectedResourceMetadataUrl(resourceServerUrl),
  });

  const rearviewLedger = await RearviewLedger.open({
    dir: path.join(config.stateDir, "rearview"),
    service: GW_REWIND_SERVICE_NAME,
    isEnabled: isRearviewEnabled,
    getActiveKillSwitches,
  });
  rearview = rearviewLedger;

  const xRewind = new XRewindService(config.xRewind, config.stateDir, {
    ...options.xRewindDeps,
    rearview: options.xRewindDeps?.rearview ?? rearviewLedger,
  });

  const instructions = xRewindServerInstructions();
  const cachedAllTools = xRewindToolDefinitions();

  app.use(
    mcpAuthRouter({
      provider: oauthProvider,
      issuerUrl: new URL(config.publicBaseUrl),
      baseUrl: new URL(config.publicBaseUrl),
      resourceServerUrl,
      scopesSupported: config.oauth.scopes,
      resourceName: displayName,
    }),
  );

  app.use(MOBILE_API_PREFIX, createMobileApiRouter(xRewind, { rearview: rearviewLedger }));

  app.get("/rearview/stats", (_req, res) => {
    res.setHeader("Cache-Control", "no-store");
    res.json(rearviewLedger.stats());
  });

  app.get("/rearview/show", (req, res) => {
    const stats = rearviewLedger.stats();
    const limit = parseRearviewLimit(req.query.limit, 50);
    res.setHeader("Cache-Control", "no-store");
    res.json({
      service: stats.service,
      host: stats.host,
      enabled: stats.enabled,
      entries: rearviewLedger.show(limit),
    });
  });

  app.get("/rearview/freeze", (req, res) => {
    const limit = parseRearviewLimit(req.query.limit, DEFAULT_RING_SIZE);
    res.setHeader("Cache-Control", "no-store");
    res.status(200).type("text/plain; charset=utf-8").send(rearviewLedger.freeze(limit));
  });

  app.get("/healthz", (_req, res) => {
    rearviewLedger.recordIdlePoll("mcp");
    const dbHealth = oauthProvider.getHealthStats();
    res.json({
      ok: dbHealth.sqliteIntegrity === "ok",
      service: GW_REWIND_SERVICE_NAME,
      version: GW_REWIND_VERSION,
      xRewindEnabled: config.xRewind.enabled,
      rotateRefreshTokens: config.oauth.rotateRefreshTokens !== false,
      oauthClients: dbHealth.oauthClients,
      oauthRefreshTokens: dbHealth.oauthRefreshTokens,
      sqliteIntegrity: dbHealth.sqliteIntegrity,
    });
  });

  app.all("/mcp", async (req, res) => {
    let finalizeMcpTrace: ((mark: Mark) => void) | undefined;
    try {
      await new Promise<void>((resolveAuth, rejectAuth) => {
        const finished = () => resolveAuth();
        res.once("finish", finished);
        bearerAuth(req, res, (err?: unknown) => {
          res.off("finish", finished);
          if (err) rejectAuth(err);
          else resolveAuth();
        });
      });
      if (res.headersSent) {
        if (res.statusCode === 401 || res.statusCode === 403) {
          recordAuthEvent(rearviewLedger, "auth");
        } else if (res.statusCode === 429) {
          recordAuthEvent(rearviewLedger, "rate_limit");
        }
        return;
      }

      if (!req.auth?.resource || !oauthProvider.isResourceAllowed(req.auth.resource)) {
        recordAuthEvent(rearviewLedger, "auth");
        sendJsonRpcError(res, 401, -32001, "Unauthorized");
        return;
      }

      if (req.method === "GET") {
        sendJsonRpcError(res, 405, -32000, "Method not allowed.");
        return;
      }

      const incomingSessionId = req.header("mcp-session-id")?.trim() || undefined;

      if (req.method === "DELETE") {
        res.status(200).end();
        return;
      }

      if (req.method !== "POST") {
        sendJsonRpcError(res, 405, -32000, "Method not allowed.");
        return;
      }

      const mcpTrace: RearviewTrace = rearviewLedger.begin("mcp");
      mcpTrace.step("auth", "✓");
      mcpTrace.step("sqlite", "✓");
      let traceFinished = false;
      finalizeMcpTrace = (mark: Mark) => {
        if (traceFinished) return;
        traceFinished = true;
        mcpTrace.finish(mark);
      };
      const onMcpFinish = () => {
        finalizeMcpTrace?.(res.statusCode >= 500 ? "!" : "✓");
      };
      const onMcpClose = () => {
        if (!res.writableEnded) {
          finalizeMcpTrace?.("?");
        } else {
          onMcpFinish();
        }
      };
      res.once("finish", onMcpFinish);
      res.once("close", onMcpClose);

      const isInit = isInitializePayload(req.body);
      const transport = new StreamableHTTPServerTransport({
        sessionIdGenerator: isInit && !incomingSessionId ? () => randomUUID() : undefined,
      });

      const mcpServer = new Server(
        { name: GW_REWIND_SERVICE_NAME, version: GW_REWIND_VERSION },
        {
          capabilities: { tools: {} },
          instructions,
        },
      );

      mcpServer.setRequestHandler(ListToolsRequestSchema, async () => ({
        tools: cachedAllTools,
      }));

      mcpServer.setRequestHandler(CallToolRequestSchema, async (callReq) => {
        const { name, arguments: rawToolArgs } = callReq.params;
        const toolArgs = rawToolArgs as Record<string, unknown> | undefined;
        const t0 = Date.now();
        let result: McpToolCallResult;
        try {
          if (isXRewindTool(name)) {
            result = await callXRewindTool(xRewind, name, toolArgs);
          } else {
            result = {
              content: [{ type: "text" as const, text: `Tool '${name}' is not enabled on gw-rewind.` }],
              isError: true,
            };
          }
        } catch (error) {
          result = {
            content: [
              {
                type: "text" as const,
                text: error instanceof Error ? error.message : String(error),
              },
            ],
            isError: true,
          };
        }

        const routeMark: Mark = result.isError ? "!" : "✓";
        mcpTrace.step("tool_route", routeMark);

        if (config.logging.toolCalls) {
          logEvent(config.logging, "info", "tool_call", {
            tool: name,
            mcpSessionId: (incomingSessionId ?? "stateless").slice(0, 12),
            durationMs: Date.now() - t0,
            isError: Boolean(result.isError),
          });
        }

        return result;
      });

      res.on("close", () => {
        void transport.close();
        void mcpServer.close();
      });

      await mcpServer.connect(transport);
      await transport.handleRequest(req, res, req.body);
    } catch (error) {
      finalizeMcpTrace?.("!");
      logEvent(config.logging, "error", "mcp_request_error", {
        error: error instanceof Error ? error.message : String(error),
      });
      if (!res.headersSent) {
        sendJsonRpcError(res, 500, -32603, "Internal server error");
      } else if (!res.writableEnded && !res.destroyed) {
        res.destroy();
      }
    }
  });

  app.use((error: unknown, req: Request, res: Response, next: NextFunction) => {
    if (requestPath(req) !== "/mcp") return next(error);
    const status = (error as { status?: number })?.status === 413 ? 413 : 400;
    if (!res.headersSent) {
      sendJsonRpcError(res, status, -32700, "Invalid MCP request");
    } else {
      res.destroy();
    }
  });

  let closePromise: Promise<void> | undefined;
  return {
    app,
    config,
    xRewind,
    rearview: rearviewLedger,
    close: () => {
      closePromise ??= (async () => {
        xRewind.close();
        oauthProvider.close();
        try {
          await rearviewLedger.close({ markUnfinished: true });
        } catch (err) {
          const code =
            typeof err === "object" && err !== null && "code" in err
              ? err.code
              : undefined;
          if (code !== "ENOENT") throw err;
        }
      })();
      return closePromise;
    },
  };
}

const OAUTH_AUTH_PATHS = new Set(["/token", "/authorize", "/register", "/revoke"]);

function recordAuthEvent(rearview: RearviewLedger, waypoint: "auth" | "rate_limit"): void {
  const trace = rearview.begin("auth");
  trace.step(waypoint, "!");
  trace.finish("!");
}

function parseRearviewLimit(
  raw: unknown,
  defaultLimit: number,
  maxLimit: number = DEFAULT_RING_SIZE,
): number {
  if (raw === undefined || raw === null || raw === "") return defaultLimit;
  const text = (Array.isArray(raw) ? String(raw[0] ?? "") : String(raw)).trim();
  if (!/^-?\d+$/.test(text)) return defaultLimit;
  const parsed = Number.parseInt(text, 10);
  if (!Number.isFinite(parsed)) return defaultLimit;
  return Math.min(maxLimit, Math.max(1, parsed));
}

function isPlainRecord(value: unknown): value is Record<string, unknown> {
  return Boolean(value && typeof value === "object" && !Array.isArray(value));
}

function isInitializePayload(body: unknown): boolean {
  if (Array.isArray(body)) {
    return body.some((item) => isInitializeMessage(item));
  }
  return isInitializeMessage(body);
}

function isInitializeMessage(msg: unknown): boolean {
  return Boolean(
    msg
      && typeof msg === "object"
      && (msg as { method?: unknown }).method === "initialize",
  );
}

function sendJsonRpcError(res: Response, status: number, code: number, message: string): void {
  res.status(status).json({
    jsonrpc: "2.0",
    error: { code, message },
    id: null,
  });
}

async function isMainModule(): Promise<boolean> {
  if (!process.argv[1]) return false;
  const modulePath = await realpath(fileURLToPath(import.meta.url));
  const entrypointPath = await realpath(process.argv[1]);
  return modulePath === entrypointPath;
}

if (await isMainModule()) {
  const config = loadConfig();
  const bindHosts = await resolveBindHosts(config);
  const { app, close, xRewind } = await createServer(config, {
    extraAllowedHosts: bindHosts,
  });
  const httpServers = await listenOnHosts(app, bindHosts, config.listenPort);
  void xRewind.resumePendingIngests().catch(() => console.error("Ingest recovery needs review."));
  for (const boundHost of bindHosts) {
    console.log(`gw-rewind listening on http://${boundHost}:${config.listenPort}/mcp`);
  }
  console.log(`public base url: ${config.publicBaseUrl}`);
  console.log(`peer guard: ${config.allowedPeerIps.length > 0 ? config.allowedPeerIps.join(", ") : "open"}`);

  let shuttingDown = false;
  const handleShutdown = () => {
    if (shuttingDown) return;
    shuttingDown = true;
    void shutdownHttpServer(httpServers, close)
      .then(() => process.exit(0))
      .catch((error) => {
        console.error("gw-rewind shutdown failed", error);
        process.exit(1);
      });
  };
  process.once("SIGINT", handleShutdown);
  process.once("SIGTERM", handleShutdown);
}
