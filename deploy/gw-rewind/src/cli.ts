#!/usr/bin/env node
import { createRequire } from "node:module";
import { hostname } from "node:os";
import path from "node:path";
import { satisfies } from "semver";
import {
  generateOwnerToken,
  loadConfig,
  loadGwRewindFiles,
  setGwRewindConfigValue,
  writeGwRewindAuth,
  writeGwRewindConfig,
  type ServerConfig,
} from "./config.js";
import { getActiveKillSwitches, isRearviewEnabled } from "./flags.js";
import {
  DEFAULT_MAX_LINES,
  DEFAULT_RING_SIZE,
  RearviewLedger,
  isPlainObject,
  parseRecord,
  type RearviewRecord,
  type RearviewStats,
} from "./rearview/index.js";
import { createServer, GW_REWIND_SERVICE_NAME } from "./server.js";
import { shutdownHttpServer } from "./server-shutdown.js";
import { listenOnHosts, resolveBindHosts } from "./tailscale-bind.js";
import { GW_REWIND_VERSION } from "./version.js";
import { XRewindJobStore } from "./x-rewind/job-store.js";
import { xRewindToolDefinitions } from "./x-rewind/mcp-tools.js";

type Command =
  | "serve"
  | "init"
  | "config"
  | "pair"
  | "devices"
  | "revoke"
  | "rearview"
  | "help"
  | "version";

type RearviewSubcommand = "stats" | "show" | "freeze";

interface RearviewShowPayload {
  service: string;
  host: string;
  enabled: boolean;
  entries: RearviewRecord[];
}

const REARVIEW_FETCH_TIMEOUT_MS = 2_000;
const REARVIEW_DEFAULT_SHOW_LIMIT = 50;
const REARVIEW_DEFAULT_FREEZE_LIMIT = DEFAULT_RING_SIZE;

const require = createRequire(import.meta.url);
const SUPPORTED_NODE_RANGE = (require("../package.json") as { engines: { node: string } }).engines.node;

async function main(argv: string[]): Promise<void> {
  if (!satisfies(process.versions.node, SUPPORTED_NODE_RANGE)) {
    throw new Error(
      `Unsupported Node.js ${process.versions.node}. Supported range: ${SUPPORTED_NODE_RANGE}`,
    );
  }

  const [rawCommand, ...args] = argv;
  const command = normalizeCommand(rawCommand);

  switch (command) {
    case "serve":
      await runServe();
      return;
    case "init":
      runInit(args);
      return;
    case "config":
      runConfigCommand(args);
      return;
    case "pair":
      runPairCommand(args);
      return;
    case "devices":
      runDevicesCommand();
      return;
    case "revoke":
      runRevokeCommand(args);
      return;
    case "rearview":
      await runRearview(args);
      return;
    case "help":
      printHelp();
      return;
    case "version":
      console.log(GW_REWIND_VERSION);
      return;
  }
}

function normalizeCommand(raw: string | undefined): Command {
  if (!raw || raw === "serve" || raw === "start") return "serve";
  if (
    raw === "init"
    || raw === "config"
    || raw === "pair"
    || raw === "devices"
    || raw === "revoke"
    || raw === "rearview"
  ) {
    return raw;
  }
  if (raw === "help" || raw === "--help" || raw === "-h") return "help";
  if (raw === "version" || raw === "--version" || raw === "-v") return "version";
  throw new Error(`Unknown command: ${raw}`);
}

async function runServe(): Promise<void> {
  const config = loadConfig();
  const bindHosts = await resolveBindHosts(config);
  const { app, close, xRewind } = await createServer(config, {
    extraAllowedHosts: bindHosts,
  });
  const httpServers = await listenOnHosts(app, bindHosts, config.listenPort);
  void xRewind.resumePendingIngests().catch(() => console.error("Ingest recovery needs review."));
  for (const boundHost of bindHosts) {
    console.log(`${GW_REWIND_SERVICE_NAME} listening on http://${boundHost}:${config.listenPort}/mcp`);
  }
  console.log(`public base url: ${config.publicBaseUrl}`);
  console.log(`peer guard: ${config.allowedPeerIps.length > 0 ? config.allowedPeerIps.join(", ") : "open"}`);
  console.log(`mcp tools: ${xRewindToolDefinitions().map((t) => t.name).join(", ")}`);

  let shuttingDown = false;
  const shutdown = () => {
    if (shuttingDown) return;
    shuttingDown = true;
    void shutdownHttpServer(httpServers, close)
      .then(() => process.exit(0))
      .catch((error) => {
        console.error("gw-rewind shutdown failed", error);
        process.exit(1);
      });
  };
  process.once("SIGINT", shutdown);
  process.once("SIGTERM", shutdown);
}

function runInit(args: string[]): void {
  const files = loadGwRewindFiles();
  let publicUrl: string | undefined;
  for (let i = 0; i < args.length; i += 1) {
    if (args[i] === "--public-url" && args[i + 1]) {
      publicUrl = args[i + 1];
      i += 1;
    }
  }

  if (!files.configExists) {
    writeGwRewindConfig({
      configVersion: 1,
      server: publicUrl ? { publicBaseUrl: publicUrl } : {},
    });
    console.log(`Initialized config at ${files.configPath}`);
  } else if (publicUrl) {
    setGwRewindConfigValue(["server", "publicBaseUrl"], publicUrl);
    console.log(`Updated server.publicBaseUrl in ${files.configPath}`);
  } else {
    console.log(`Existing config preserved at ${files.configPath}`);
  }

  if (!files.auth.ownerToken) {
    const token = generateOwnerToken();
    const authPath = writeGwRewindAuth({ ownerToken: token });
    console.log(`Generated owner token in ${authPath}`);
  } else {
    console.log(`Existing owner token preserved in ${files.authPath}`);
  }
}

function runConfigCommand(args: string[]): void {
  const [sub, key, rawVal] = args;
  const files = loadGwRewindFiles();
  if (!sub || sub === "show" || sub === "path") {
    console.log(files.configPath);
    console.log(JSON.stringify(files.config, null, 2));
    return;
  }
  if (sub === "set" && key && rawVal !== undefined) {
    let parsed: unknown = rawVal;
    try {
      parsed = JSON.parse(rawVal);
    } catch {
      // treat as string
    }
    const updatedPath = setGwRewindConfigValue(key.split("."), parsed);
    console.log(`Updated ${updatedPath}`);
    return;
  }
  throw new Error("Usage: gw-rewind config [show | set <dot.path> <json-or-string>]");
}

function runPairCommand(args: string[]): void {
  const config = loadConfig();
  const store = new XRewindJobStore(config.stateDir);
  try {
    let deviceName = "iPhone";
    let jsonMode = false;
    for (let i = 0; i < args.length; i += 1) {
      if (args[i] === "--name" && args[i + 1]) {
        deviceName = args[i + 1]!;
        i += 1;
      } else if (args[i] === "--json") {
        jsonMode = true;
      } else {
        throw new Error(`Usage: gw-rewind pair [--name <name>] [--json] (unexpected argument: ${args[i]})`);
      }
    }
    const { code, expiresAt } = store.createPairingCode(deviceName, 300);
    const pairUri = `codingrewind-ios://pair?url=${encodeURIComponent(config.publicBaseUrl)}&code=${encodeURIComponent(code)}`;
    if (jsonMode) {
      console.log(JSON.stringify({ ok: true, serverUrl: config.publicBaseUrl, code, expiresAt, pairUri }, null, 2));
    } else {
      console.log(`Server URL:   ${config.publicBaseUrl}`);
      console.log(`Pairing Code: ${code} (valid 5 minutes, single-use)`);
      console.log(`Deep Link:    ${pairUri}`);
    }
  } finally {
    store.close();
  }
}

function runDevicesCommand(): void {
  const config = loadConfig();
  const store = new XRewindJobStore(config.stateDir);
  try {
    const devices = store.listDevices();
    console.log(JSON.stringify({ ok: true, devices }, null, 2));
  } finally {
    store.close();
  }
}

function runRevokeCommand(args: string[]): void {
  const deviceId = args[0]?.trim();
  if (!deviceId) {
    throw new Error("Usage: gw-rewind revoke <device-id>");
  }
  const config = loadConfig();
  const store = new XRewindJobStore(config.stateDir);
  try {
    const revoked = store.revokeDevice(deviceId);
    console.log(JSON.stringify({ ok: revoked, deviceId }, null, 2));
    if (!revoked) process.exitCode = 1;
  } finally {
    store.close();
  }
}

function isStringArray(value: unknown): value is string[] {
  return Array.isArray(value) && value.every((item) => typeof item === "string");
}

function isRearviewStats(value: unknown): value is RearviewStats {
  if (!isPlainObject(value)) return false;
  if (typeof value.service !== "string") return false;
  if (typeof value.host !== "string") return false;
  if (typeof value.enabled !== "boolean") return false;
  if (typeof value.total !== "number" || !Number.isFinite(value.total)) return false;
  if (!isPlainObject(value.by_mark)) return false;
  if (
    typeof value.by_mark["✓"] !== "number"
    || typeof value.by_mark["?"] !== "number"
    || typeof value.by_mark["!"] !== "number"
  ) {
    return false;
  }
  if (typeof value.unresolved_rate !== "number" || !Number.isFinite(value.unresolved_rate)) return false;
  if (!isPlainObject(value.by_waypoint)) return false;
  if (!Array.isArray(value.top_anomalies)) return false;
  if (!isStringArray(value.active_kill_switches)) return false;
  if (typeof value.crash_recovered !== "number" || !Number.isFinite(value.crash_recovered)) return false;
  if (typeof value.idle_polls_suppressed !== "number" || !Number.isFinite(value.idle_polls_suppressed)) return false;
  return true;
}

function parseRearviewShowPayload(value: unknown): RearviewShowPayload | null {
  if (!isPlainObject(value)) return null;
  if (typeof value.service !== "string") return null;
  if (typeof value.host !== "string") return null;
  if (typeof value.enabled !== "boolean") return null;
  if (!Array.isArray(value.entries)) return null;
  const entries: RearviewRecord[] = [];
  for (const item of value.entries) {
    const parsed = parseRecord(item);
    if (!parsed) return null;
    entries.push(parsed);
  }
  return {
    service: value.service,
    host: value.host,
    enabled: value.enabled,
    entries,
  };
}

function isValidFreezeTsv(text: string): boolean {
  if (text.length === 0) return true;
  const trimmed = text.endsWith("\n") ? text.slice(0, -1) : text;
  if (trimmed.length === 0) return true;
  for (const line of trimmed.split("\n")) {
    const cols = line.split("\t");
    if (cols.length !== 4) return false;
    const record = parseRecord({
      time: cols[0],
      id: cols[1],
      chain: cols[2],
      mark: cols[3],
    });
    if (!record) return false;
  }
  return true;
}

function parsePositiveLimit(raw: string): number {
  const trimmed = raw.trim();
  if (!/^\d+$/.test(trimmed)) {
    throw new Error(`Invalid --limit value "${raw}": expected a positive integer`);
  }
  const parsed = Number(trimmed);
  if (!Number.isSafeInteger(parsed) || parsed < 1) {
    throw new Error(`Invalid --limit value "${raw}": expected a positive integer`);
  }
  return parsed;
}

async function fetchLiveRearviewStats(port: number): Promise<RearviewStats | null> {
  try {
    const res = await fetch(`http://127.0.0.1:${port}/rearview/stats`, {
      signal: AbortSignal.timeout(REARVIEW_FETCH_TIMEOUT_MS),
    });
    if (!res.ok) return null;
    const data: unknown = await res.json();
    return isRearviewStats(data) ? data : null;
  } catch {
    return null;
  }
}

async function fetchLiveRearviewShow(port: number, limit: number): Promise<RearviewShowPayload | null> {
  try {
    const res = await fetch(`http://127.0.0.1:${port}/rearview/show?limit=${limit}`, {
      signal: AbortSignal.timeout(REARVIEW_FETCH_TIMEOUT_MS),
    });
    if (!res.ok) return null;
    const data: unknown = await res.json();
    return parseRearviewShowPayload(data);
  } catch {
    return null;
  }
}

async function fetchLiveRearviewFreeze(port: number, limit: number): Promise<string | null> {
  try {
    const res = await fetch(`http://127.0.0.1:${port}/rearview/freeze?limit=${limit}`, {
      signal: AbortSignal.timeout(REARVIEW_FETCH_TIMEOUT_MS),
    });
    if (!res.ok) return null;
    const text = await res.text();
    return isValidFreezeTsv(text) ? text : null;
  } catch {
    return null;
  }
}

async function openOfflineRearview(
  config: ServerConfig,
  ringHint = DEFAULT_RING_SIZE,
): Promise<RearviewLedger> {
  const rearviewDir = path.join(config.stateDir, "rearview");
  const ringSize = Math.max(DEFAULT_RING_SIZE, Math.min(ringHint, DEFAULT_MAX_LINES));
  return RearviewLedger.readOfflineSnapshot({
    dir: rearviewDir,
    service: GW_REWIND_SERVICE_NAME,
    ringSize,
    isEnabled: isRearviewEnabled,
    getActiveKillSwitches,
  });
}

async function loadRearviewStats(
  config: ServerConfig,
): Promise<{ source: "live" | "offline"; stats: RearviewStats }> {
  const live = await fetchLiveRearviewStats(config.listenPort);
  if (live) {
    return { source: "live", stats: live };
  }
  const ledger = await openOfflineRearview(config);
  try {
    return { source: "offline", stats: ledger.stats() };
  } finally {
    await ledger.close();
  }
}

function formatRearviewStatsText(stats: RearviewStats, source: "live" | "offline"): string {
  const ksText = stats.active_kill_switches.length > 0
    ? stats.active_kill_switches.join(", ")
    : "none";
  const lines = [
    `service:               ${stats.service}`,
    `host:                  ${stats.host}`,
    `enabled:               ${stats.enabled}`,
    `source:                ${source}`,
    `total:                 ${stats.total} (✓=${stats.by_mark["✓"]} ?=${stats.by_mark["?"]} !=${stats.by_mark["!"]})`,
    `unresolved_rate:       ${(stats.unresolved_rate * 100).toFixed(1)}% (${stats.unresolved_rate.toFixed(4)})`,
    `active_kill_switches:  ${ksText}`,
    `crash_recovered:       ${stats.crash_recovered}`,
    `idle_polls_suppressed: ${stats.idle_polls_suppressed}`,
  ];
  if (stats.top_anomalies.length > 0) {
    lines.push("top_anomalies:");
    for (const item of stats.top_anomalies) {
      lines.push(`  ${item.count}x ${item.mark} ${item.chain}`);
    }
  }
  return lines.join("\n");
}

function parseRearviewArgs(args: string[]): { subcmd: RearviewSubcommand; json: boolean; limit: number } {
  let subcmd: RearviewSubcommand | null = null;
  let json = false;
  let limit: number | null = null;

  for (let i = 0; i < args.length; i += 1) {
    const arg = args[i]!;
    if (arg === "--json") {
      json = true;
      continue;
    }
    if (arg === "--limit") {
      const next = args[i + 1];
      if (!next) {
        throw new Error("Missing value for --limit (expected a positive integer)");
      }
      limit = parsePositiveLimit(next);
      i += 1;
      continue;
    }
    if (arg.startsWith("--limit=")) {
      limit = parsePositiveLimit(arg.slice("--limit=".length));
      continue;
    }
    if (subcmd === null && (arg === "stats" || arg === "show" || arg === "freeze")) {
      subcmd = arg;
      continue;
    }
    throw new Error(`Usage: gw-rewind rearview [stats|show|freeze] [--json] [--limit N] (unexpected argument: ${arg})`);
  }

  const resolvedSubcmd: RearviewSubcommand = subcmd ?? "stats";
  if (resolvedSubcmd === "stats" && limit !== null) {
    throw new Error("--limit is only supported for rearview 'show' and 'freeze'");
  }
  const defaultLimit = resolvedSubcmd === "freeze"
    ? REARVIEW_DEFAULT_FREEZE_LIMIT
    : REARVIEW_DEFAULT_SHOW_LIMIT;
  return { subcmd: resolvedSubcmd, json, limit: limit ?? defaultLimit };
}

async function runRearview(args: string[]): Promise<void> {
  const { subcmd, json, limit } = parseRearviewArgs(args);
  const config = loadConfig();

  if (subcmd === "stats") {
    const { source, stats } = await loadRearviewStats(config);
    if (json) {
      console.log(JSON.stringify(stats, null, 2));
    } else {
      console.log(formatRearviewStatsText(stats, source));
    }
    return;
  }

  if (subcmd === "show") {
    const live = await fetchLiveRearviewShow(config.listenPort, limit);
    let payload: RearviewShowPayload;
    if (live) {
      payload = live;
    } else {
      const ledger = await openOfflineRearview(config, limit);
      try {
        const snapshot = ledger.stats();
        payload = {
          service: snapshot.service,
          host: snapshot.host,
          enabled: snapshot.enabled,
          entries: ledger.show(limit),
        };
      } finally {
        await ledger.close();
      }
    }
    if (json) {
      console.log(JSON.stringify(payload, null, 2));
    } else {
      for (const entry of payload.entries) {
        console.log(`${entry.time} ${entry.id} ${entry.chain} ${entry.mark}`);
      }
    }
    return;
  }

  const liveTsv = await fetchLiveRearviewFreeze(config.listenPort, limit);
  let tsv: string;
  let meta: { service: string; host: string; enabled: boolean };
  if (liveTsv !== null) {
    tsv = liveTsv;
    if (json) {
      const liveStats = await fetchLiveRearviewStats(config.listenPort);
      meta = liveStats
        ? { service: liveStats.service, host: liveStats.host, enabled: liveStats.enabled }
        : { service: GW_REWIND_SERVICE_NAME, host: hostname(), enabled: isRearviewEnabled() };
    } else {
      meta = { service: GW_REWIND_SERVICE_NAME, host: hostname(), enabled: isRearviewEnabled() };
    }
  } else {
    const ledger = await openOfflineRearview(config, limit);
    try {
      const snapshot = ledger.stats();
      tsv = ledger.freeze(limit);
      meta = { service: snapshot.service, host: snapshot.host, enabled: snapshot.enabled };
    } finally {
      await ledger.close();
    }
  }

  if (json) {
    const lines = tsv.length === 0 ? [] : tsv.replace(/\r?\n$/, "").split(/\r?\n/);
    console.log(JSON.stringify({ ...meta, format: "tsv", lines }, null, 2));
  } else {
    process.stdout.write(tsv);
  }
}

function printHelp(): void {
  console.log(
    [
      "gw-rewind — Coding Rewind Standalone OAuth 2.1 MCP & Mobile Gateway",
      "",
      "Commands:",
      "  gw-rewind serve                                   Start the gateway HTTP server",
      "  gw-rewind init [--public-url <url>]               Initialize config.jsonc and auth.json",
      "  gw-rewind config [show | set <key> <value>]       Inspect or update config.jsonc",
      "  gw-rewind pair [--name <name>] [--json]           Generate a 5-minute single-use iOS pairing code",
      "  gw-rewind devices                                 List paired mobile devices",
      "  gw-rewind revoke <device-id>                      Revoke a paired mobile device",
      "  gw-rewind rearview [stats|show|freeze] [--json] [--limit N]",
      "                                                    Inspect Rearview trajectory ledger",
      "  gw-rewind version                                 Show package version",
    ].join("\n"),
  );
}

main(process.argv.slice(2)).catch((error: unknown) => {
  console.error(error instanceof Error ? error.message : String(error));
  process.exit(1);
});
