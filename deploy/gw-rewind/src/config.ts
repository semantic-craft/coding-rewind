import { randomBytes } from "node:crypto";
import {
  existsSync,
  mkdirSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join, resolve } from "node:path";
import {
  applyEdits,
  modify,
  parse,
  printParseErrorCode,
  type ParseError,
} from "jsonc-parser";
import * as z from "zod/v4";
import {
  defaultGwRewindConfig,
  gwRewindConfigSchema,
  type GwRewindConfig,
  type GwRewindConfigInput,
} from "./config-schema.js";
import type { LoggingConfig } from "./logger.js";
import { canonicalScopes, type OAuthConfig } from "./oauth-provider.js";
import { expandHomePath } from "./path-utils.js";
import type { XRewindConfig } from "./x-rewind/types.js";

const authConfigSchema = z.object({
  ownerToken: z.string().optional(),
}).passthrough();

export type GwRewindAuthConfig = z.infer<typeof authConfigSchema>;

export interface GwRewindFiles {
  dir: string;
  configPath: string;
  authPath: string;
  configExists: boolean;
  authExists: boolean;
  config: GwRewindConfig;
  auth: GwRewindAuthConfig;
}

export interface GwRewindConfigEdit {
  path: (string | number)[];
  value: unknown;
}

export interface ServerConfig {
  configDir: string;
  stateDir: string;
  host: string;
  port: number;
  listenPort: number;
  bindTailscale: boolean;
  alsoBindLoopback: boolean;
  bindRetrySeconds: number;
  allowWildcardBind: boolean;
  allowedPeerIps: string[];
  oauth: OAuthConfig;
  allowedHosts: string[];
  publicBaseUrl: string;
  logging: LoggingConfig;
  xRewind: XRewindConfig;
}

interface LocalRewindSecretsFile {
  ownerToken?: string;
  memosToken?: string;
  aiApiKey?: string;
  githubToken?: string;
  firecrawlApiKey?: string;
}

class GwRewindConfigFileError extends Error {}

export function gwRewindConfigDir(env: NodeJS.ProcessEnv = process.env): string {
  const override = env.CODING_REWIND_GATEWAY_CONFIG_DIR?.trim();
  return resolve(expandHomePath(override || join(homedir(), ".config", "coding-rewind-gateway")));
}

export function gwRewindConfigPath(env: NodeJS.ProcessEnv = process.env): string {
  return join(gwRewindConfigDir(env), "config.jsonc");
}

export function gwRewindAuthPath(env: NodeJS.ProcessEnv = process.env): string {
  return join(gwRewindConfigDir(env), "auth.json");
}

export function loadGwRewindFiles(env: NodeJS.ProcessEnv = process.env): GwRewindFiles {
  const dir = gwRewindConfigDir(env);
  const configPath = gwRewindConfigPath(env);
  const authPath = gwRewindAuthPath(env);

  const configExists = existsSync(configPath);
  const authExists = existsSync(authPath);

  return {
    dir,
    configPath,
    authPath,
    configExists,
    authExists,
    config: configExists ? readJsoncConfig(configPath) : defaultGwRewindConfig(),
    auth: authExists ? readJsonFile(authPath, authConfigSchema) : {},
  };
}

export function writeGwRewindConfig(
  config: GwRewindConfigInput,
  env: NodeJS.ProcessEnv = process.env,
): string {
  const filePath = gwRewindConfigPath(env);
  const parsed = gwRewindConfigSchema.parse(config);
  atomicWrite(filePath, `${JSON.stringify(parsed, null, 2)}\n`, 0o600);
  return filePath;
}

export function setGwRewindConfigValue(
  path: (string | number)[],
  value: unknown,
  env: NodeJS.ProcessEnv = process.env,
): string {
  return setGwRewindConfigValues([{ path, value }], env);
}

export function setGwRewindConfigValues(
  edits: GwRewindConfigEdit[],
  env: NodeJS.ProcessEnv = process.env,
): string {
  const files = loadGwRewindFiles(env);
  const source = files.configExists
    ? readFileSync(files.configPath, "utf8")
    : `${JSON.stringify(files.config, null, 2)}\n`;

  const updated = edits.reduce(
    (document, edit) => applyEdits(document, modify(document, edit.path, edit.value, {
      formattingOptions: { insertSpaces: true, tabSize: 2, eol: "\n" },
    })),
    source,
  );

  parseJsoncConfig(updated, files.configPath);
  atomicWrite(files.configPath, updated.endsWith("\n") ? updated : `${updated}\n`, 0o600);
  return files.configPath;
}

export function writeGwRewindAuth(
  auth: GwRewindAuthConfig,
  env: NodeJS.ProcessEnv = process.env,
): string {
  const filePath = gwRewindAuthPath(env);
  mkdirSync(gwRewindConfigDir(env), { recursive: true, mode: 0o700 });
  atomicWrite(filePath, `${JSON.stringify(authConfigSchema.parse(auth), null, 2)}\n`, 0o600);
  return filePath;
}

export function generateOwnerToken(): string {
  return randomBytes(32).toString("hex");
}

function readLocalRewindSecrets(configDir: string): LocalRewindSecretsFile {
  const candidates = [
    join(configDir, "rewind-secrets.json"),
    join(configDir, "auth.json"),
  ];
  const merged: LocalRewindSecretsFile = {};
  for (const filePath of candidates) {
    if (!existsSync(filePath)) continue;
    try {
      const parsed = JSON.parse(readFileSync(filePath, "utf8"));
      if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) continue;
      const rec = parsed as Record<string, unknown>;
      if (!merged.ownerToken && typeof rec.ownerToken === "string" && rec.ownerToken.trim()) {
        merged.ownerToken = rec.ownerToken.trim();
      }
      if (!merged.memosToken && typeof rec.memosToken === "string" && rec.memosToken.trim()) {
        merged.memosToken = rec.memosToken.trim();
      }
      if (!merged.aiApiKey && typeof rec.aiApiKey === "string" && rec.aiApiKey.trim()) {
        merged.aiApiKey = rec.aiApiKey.trim();
      }
      if (!merged.githubToken && typeof rec.githubToken === "string" && rec.githubToken.trim()) {
        merged.githubToken = rec.githubToken.trim();
      }
      if (!merged.firecrawlApiKey && typeof rec.firecrawlApiKey === "string" && rec.firecrawlApiKey.trim()) {
        merged.firecrawlApiKey = rec.firecrawlApiKey.trim();
      }
    } catch {
      // Ignore unreadable optional secrets file
    }
  }
  return merged;
}

function resolveCatalogPath(input: string): string {
  const expanded = expandHomePath(input);
  return expanded ? resolve(expanded) : "";
}

export function loadConfig(env: NodeJS.ProcessEnv = process.env): ServerConfig {
  const files = loadGwRewindFiles(env);
  const stored = files.config;
  const stateDir = resolve(expandHomePath(stored.storage.stateDir));
  const host = stored.server.host;
  const portOverride = env.CODING_REWIND_GW_PORT?.trim();
  const port = portOverride ? parsePort(portOverride) : stored.server.port;
  const listenPort = port;

  const publicBaseUrl = parsePublicBaseUrl(
    stored.server.publicBaseUrl ?? localPublicBaseUrl(host, port),
  );

  const derivedAllowedHosts = [
    "localhost",
    "127.0.0.1",
    "::1",
    "[::1]",
    host,
    new URL(publicBaseUrl).hostname,
    ...stored.server.allowedHosts,
  ];

  const rewindSecrets = readLocalRewindSecrets(files.dir);
  const storedXRewind = stored.xRewind;

  // Credential resolution order: Environment > rewind-secrets.json / auth.json > config.jsonc
  const ownerToken = parseRequiredSecret(
    env.CODING_REWIND_GW_OWNER_TOKEN
      ?? files.auth.ownerToken
      ?? rewindSecrets.ownerToken,
  );

  return {
    configDir: files.dir,
    stateDir,
    host,
    port,
    listenPort,
    bindTailscale: stored.server.bindTailscale,
    alsoBindLoopback: stored.server.alsoBindLoopback,
    bindRetrySeconds: stored.server.bindRetrySeconds,
    allowWildcardBind: stored.server.allowWildcardBind,
    allowedPeerIps: stored.server.allowedPeerIps,
    oauth: {
      ownerToken,
      accessTokenTtlSeconds: stored.oauth.accessTokenTtlSeconds,
      refreshTokenTtlSeconds: stored.oauth.refreshTokenTtlSeconds,
      rotateRefreshTokens: stored.oauth.rotateRefreshTokens,
      refreshTokenGraceSeconds: stored.oauth.refreshTokenGraceSeconds,
      scopes: canonicalScopes(stored.oauth.scopes),
      allowedResourceUrls: stored.oauth.allowedResourceUrls,
      allowedRedirectHosts: stored.oauth.allowedRedirectHosts,
    },
    allowedHosts: normalizeAllowedHosts(derivedAllowedHosts),
    publicBaseUrl,
    logging: {
      ...stored.logging,
      trustProxy: stored.server.trustProxy,
    },
    xRewind: {
      enabled: storedXRewind.enabled,
      memosBaseUrl: (env.CODING_REWIND_MEMOS_URL ?? env.MEMOS_BASE_URL ?? storedXRewind.memosBaseUrl).trim(),
      memosToken: (env.CODING_REWIND_MEMOS_TOKEN ?? env.MEMOS_ACCESS_TOKEN ?? rewindSecrets.memosToken ?? "").trim(),
      xurlBin: expandHomePath(env.X_REWIND_XURL_BIN ?? storedXRewind.xurlBin),
      twitterCliBin: expandHomePath(env.X_REWIND_TWITTER_CLI_BIN ?? storedXRewind.twitterCliBin),
      opencliBin: expandHomePath(env.X_REWIND_OPENCLI_BIN ?? storedXRewind.opencliBin),
      fxtwitterBaseUrl: (env.X_REWIND_FXTWITTER_BASE_URL ?? storedXRewind.fxtwitterBaseUrl).trim(),
      firecrawlBaseUrl: (env.X_REWIND_FIRECRAWL_BASE_URL ?? storedXRewind.firecrawlBaseUrl).trim(),
      firecrawlApiKey: (
        env.X_REWIND_FIRECRAWL_API_KEY
        ?? env.FIRECRAWL_API_KEY
        ?? rewindSecrets.firecrawlApiKey
        ?? ""
      ).trim(),
      jinaBaseUrl: (env.X_REWIND_JINA_BASE_URL ?? storedXRewind.jinaBaseUrl).trim(),
      githubToken: (env.X_REWIND_GITHUB_TOKEN ?? env.GH_TOKEN ?? rewindSecrets.githubToken ?? "").trim(),
      aiBaseUrl: (env.X_REWIND_AI_BASE_URL ?? env.DASHSCOPE_BASE_URL ?? storedXRewind.aiBaseUrl).trim(),
      aiApiKey: (env.X_REWIND_AI_API_KEY ?? env.DASHSCOPE_API_KEY ?? rewindSecrets.aiApiKey ?? "").trim(),
      aiModel: (env.X_REWIND_AI_MODEL ?? storedXRewind.aiModel).trim(),
      reposCatalogPath: resolveCatalogPath(env.X_REWIND_REPOS_CATALOG_PATH ?? storedXRewind.reposCatalogPath),
      nowCatalogPath: resolveCatalogPath(env.X_REWIND_NOW_CATALOG_PATH ?? storedXRewind.nowCatalogPath),
      bookmarkAutoSyncDefault: storedXRewind.bookmarkAutoSyncDefault,
      bookmarkSyncIntervalMinutes: storedXRewind.bookmarkSyncIntervalMinutes,
      bookmarkMaxPerRun: storedXRewind.bookmarkMaxPerRun,
    },
  };
}

function parsePort(raw: string): number {
  const n = Number(raw.trim());
  if (!Number.isInteger(n) || n < 1 || n > 65_535) {
    throw new Error(`Invalid CODING_REWIND_GW_PORT override: ${raw}`);
  }
  return n;
}

function normalizeAllowedHosts(hosts: string[]): string[] {
  if (hosts.includes("*")) return ["*"];
  return Array.from(new Set(hosts.map((h) => h.trim()).filter(Boolean)));
}

function parseRequiredSecret(value: string | undefined): string {
  const secret = value?.trim();
  if (!secret) {
    throw new Error("OAuth owner token is required. Run: gw-rewind init");
  }
  if (secret.length < 16) {
    throw new Error("OAuth owner token must be at least 16 characters long.");
  }
  return secret;
}

function parsePublicBaseUrl(value: string): string {
  const parsed = new URL(value);
  parsed.hash = "";
  parsed.search = "";
  parsed.pathname = parsed.pathname.replace(/\/+$/, "");
  return parsed.toString().replace(/\/$/, "");
}

function localPublicBaseUrl(host: string, port: number): string {
  const publicHost = host === "0.0.0.0" || host === "::" ? "127.0.0.1" : host;
  const formattedHost = publicHost.includes(":") && !publicHost.startsWith("[")
    ? `[${publicHost}]`
    : publicHost;
  return `http://${formattedHost}:${port}`;
}

function readJsoncConfig(filePath: string): GwRewindConfig {
  try {
    return parseJsoncConfig(readFileSync(filePath, "utf8"), filePath);
  } catch (error) {
    if (error instanceof GwRewindConfigFileError) throw error;
    throw fileError(filePath, error);
  }
}

function parseJsoncConfig(source: string, filePath: string): GwRewindConfig {
  const errors: ParseError[] = [];
  const value = parse(source, errors, { allowTrailingComma: true });

  if (errors.length > 0) {
    const first = errors[0]!;
    throw new GwRewindConfigFileError(
      `Unable to read ${filePath}: ${printParseErrorCode(first.error)} at offset ${first.offset}`,
    );
  }

  try {
    return gwRewindConfigSchema.parse(value);
  } catch (error) {
    throw fileError(filePath, error);
  }
}

function atomicWrite(filePath: string, source: string, mode: number): void {
  mkdirSync(dirname(filePath), { recursive: true });
  const temporaryPath = join(
    dirname(filePath),
    `.${basename(filePath)}.${process.pid}.${randomBytes(8).toString("hex")}.tmp`,
  );

  try {
    writeFileSync(temporaryPath, source, { mode, flag: "wx" });
    renameSync(temporaryPath, filePath);
  } catch (error) {
    rmSync(temporaryPath, { force: true });
    throw error;
  }
}

function readJsonFile<T>(filePath: string, schema: z.ZodType<T>): T {
  try {
    return schema.parse(JSON.parse(readFileSync(filePath, "utf8")));
  } catch (error) {
    throw fileError(filePath, error);
  }
}

function fileError(filePath: string, error: unknown): Error {
  const reason = error instanceof Error ? error.message : String(error);
  return new GwRewindConfigFileError(`Unable to read ${filePath}: ${reason}`);
}
