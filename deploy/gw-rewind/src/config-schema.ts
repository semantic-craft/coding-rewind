import * as z from "zod/v4";

export const GW_REWIND_CONFIG_VERSION = 1 as const;
export const DEFAULT_GW_REWIND_PORT = 7677;
export const DEFAULT_GW_REWIND_CONFIG_DIR = "~/.config/coding-rewind-gateway";
export const DEFAULT_GW_REWIND_STATE_DIR = "~/.local/share/coding-rewind-gateway";

const trustProxySchema = z.union([
  z.boolean(),
  z.literal("loopback"),
  z.string().trim().min(1),
  z.array(z.string().trim().min(1)).min(1),
]);

const serverConfigSchema = z.object({
  host: z.string().trim().min(1).default("127.0.0.1"),
  port: z.number().int().min(1).max(65_535).default(DEFAULT_GW_REWIND_PORT),
  publicBaseUrl: z.string().url().nullable().default(null),
  allowedHosts: z.array(z.string().trim().min(1)).default([]),
  trustProxy: trustProxySchema.default(false),
  bindTailscale: z.boolean().default(false),
  alsoBindLoopback: z.boolean().default(true),
  bindRetrySeconds: z.number().int().min(0).max(120).default(30),
  allowWildcardBind: z.boolean().default(false),
  allowedPeerIps: z.array(z.string().trim().min(1)).default([]),
}).passthrough().prefault({});

const storageConfigSchema = z.object({
  stateDir: z.string().trim().min(1).default(DEFAULT_GW_REWIND_STATE_DIR),
}).passthrough().prefault({});

const loggingConfigSchema = z.object({
  level: z.enum(["silent", "error", "warn", "info", "debug"]).default("info"),
  format: z.enum(["json", "pretty"]).default("json"),
  requests: z.boolean().default(true),
  toolCalls: z.boolean().default(true),
}).passthrough().prefault({});

const xRewindConfigSchema = z.object({
  enabled: z.boolean().default(true),
  memosBaseUrl: z.string().trim().default("http://127.0.0.1:5230"),
  xurlBin: z.string().trim().min(1).default("xurl"),
  twitterCliBin: z.string().trim().min(1).default("twitter"),
  opencliBin: z.string().trim().min(1).default("opencli"),
  fxtwitterBaseUrl: z.string().trim().url().default("https://api.fxtwitter.com"),
  firecrawlBaseUrl: z.string().trim().url().default("https://api.firecrawl.dev"),
  jinaBaseUrl: z.string().trim().default("https://r.jina.ai"),
  aiBaseUrl: z.string().trim().default("https://dashscope.aliyuncs.com/compatible-mode/v1"),
  aiModel: z.string().trim().default("qwen3.8-flash"),
  reposCatalogPath: z.string().trim().default(""),
  nowCatalogPath: z.string().trim().default(""),
  bookmarkAutoSyncDefault: z.boolean().default(false),
  bookmarkSyncIntervalMinutes: z.number().int().min(10).max(240).default(30),
  bookmarkMaxPerRun: z.number().int().min(1).max(50).default(50),
}).passthrough().prefault({});

const oauthConfigSchema = z.object({
  accessTokenTtlSeconds: z.number().int().positive().default(60 * 60),
  refreshTokenTtlSeconds: z.number().int().positive().default(180 * 24 * 60 * 60),
  rotateRefreshTokens: z.boolean().default(false),
  refreshTokenGraceSeconds: z.number().int().min(0).max(600).default(300),
  scopes: z.array(z.string().trim().min(1)).min(1).default(["coding-rewind"]),
  allowedResourceUrls: z.array(z.string().trim().url().refine((value) => {
    const url = URL.parse(value);
    return url !== null && (url.protocol === "https:"
      || (url.protocol === "http:" && ["localhost", "127.0.0.1", "[::1]"].includes(url.hostname)));
  }, "Resource URLs must use HTTPS, or HTTP on localhost, 127.0.0.1, or [::1]"))
    .default([]),
  allowedRedirectHosts: z.array(z.string().trim().min(1)).min(1).default([
    "gemini.google.com",
    "oauth-redirect.googleusercontent.com",
    "oauth-redirect-sandbox.googleusercontent.com",
    "oauth-redirect-test.googleusercontent.com",
    "chatgpt.com",
    "localhost",
    "127.0.0.1",
  ]),
}).passthrough().prefault({});

/**
 * `.passthrough()` lets migrated gateway configs carrying legacy sections load cleanly.
 */
export const gwRewindConfigSchema = z.object({
  configVersion: z.literal(GW_REWIND_CONFIG_VERSION).default(GW_REWIND_CONFIG_VERSION),
  server: serverConfigSchema,
  storage: storageConfigSchema,
  logging: loggingConfigSchema,
  oauth: oauthConfigSchema,
  xRewind: xRewindConfigSchema,
}).passthrough();

export type GwRewindConfig = z.output<typeof gwRewindConfigSchema>;
export type GwRewindConfigInput = z.input<typeof gwRewindConfigSchema>;

export function defaultGwRewindConfig(): GwRewindConfig {
  return gwRewindConfigSchema.parse({ configVersion: GW_REWIND_CONFIG_VERSION });
}
