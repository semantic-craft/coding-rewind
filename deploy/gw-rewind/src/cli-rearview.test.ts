import assert from "node:assert/strict";
import { spawn, spawnSync } from "node:child_process";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { afterEach, describe, it } from "node:test";
import { fileURLToPath } from "node:url";
import {
  WAYPOINTS,
  createEmptyWaypointCounts,
  type RearviewRecord,
  type RearviewStats,
} from "./rearview/index.js";

const REPO_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const TSX_BIN = path.join(REPO_ROOT, "node_modules", ".bin", "tsx");
const SILENCE_IMPORT = path.join(REPO_ROOT, "bin", "silence-sqlite-warning.js");
const CLI_TS = path.join(REPO_ROOT, "src", "cli.ts");

const tempDirs: string[] = [];

function makeFixture(options?: {
  port?: number;
  records?: RearviewRecord[];
  inflight?: unknown;
}): {
  root: string;
  configDir: string;
  stateDir: string;
  rearviewDir: string;
  port: number;
} {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "gw-rewind-cli-test-"));
  tempDirs.push(root);
  const configDir = path.join(root, "config");
  const stateDir = path.join(root, "state");
  const rearviewDir = path.join(stateDir, "rearview");
  fs.mkdirSync(configDir, { recursive: true });
  fs.mkdirSync(stateDir, { recursive: true });
  const port = options?.port ?? 19877;

  const config = {
    configVersion: 1,
    server: {
      host: "127.0.0.1",
      port,
      publicBaseUrl: "https://rewind.example.com",
      bindTailscale: false,
      alsoBindLoopback: true,
    },
    storage: { stateDir },
  };

  fs.writeFileSync(path.join(configDir, "config.jsonc"), JSON.stringify(config, null, 2));
  fs.writeFileSync(
    path.join(configDir, "auth.json"),
    JSON.stringify({ ownerToken: "0123456789abcdef0123456789abcdef" }),
    { mode: 0o600 },
  );

  if (options?.records || options?.inflight !== undefined) {
    fs.mkdirSync(rearviewDir, { recursive: true });
  }
  if (options?.records) {
    const content = options.records.map((r) => `${JSON.stringify(r)}\n`).join("");
    fs.writeFileSync(path.join(rearviewDir, "ledger.jsonl"), content, "utf8");
  }
  if (options?.inflight !== undefined) {
    fs.writeFileSync(
      path.join(rearviewDir, "inflight.json"),
      JSON.stringify(options.inflight),
      "utf8",
    );
  }

  return { root, configDir, stateDir, rearviewDir, port };
}

function runCli(
  args: string[],
  env: Record<string, string | undefined>,
): { status: number | null; stdout: string; stderr: string } {
  const mergedEnv: NodeJS.ProcessEnv = { ...process.env };
  delete mergedEnv.CODING_REWIND_NO_GW_REARVIEW;
  delete mergedEnv.CODING_REWIND_NO_GW_INDEXES;
  delete mergedEnv.CODING_REWIND_GW_PORT;
  for (const [k, v] of Object.entries(env)) {
    if (v === undefined) delete mergedEnv[k];
    else mergedEnv[k] = v;
  }

  const res = spawnSync(TSX_BIN, ["--import", SILENCE_IMPORT, CLI_TS, ...args], {
    cwd: REPO_ROOT,
    env: mergedEnv,
    encoding: "utf8",
    timeout: 15_000,
  });

  return { status: res.status, stdout: res.stdout, stderr: res.stderr };
}

function runCliAsync(
  args: string[],
  env: Record<string, string | undefined>,
): Promise<{ status: number | null; stdout: string; stderr: string }> {
  const mergedEnv: NodeJS.ProcessEnv = { ...process.env };
  delete mergedEnv.CODING_REWIND_NO_GW_REARVIEW;
  delete mergedEnv.CODING_REWIND_NO_GW_INDEXES;
  delete mergedEnv.CODING_REWIND_GW_PORT;
  for (const [k, v] of Object.entries(env)) {
    if (v === undefined) delete mergedEnv[k];
    else mergedEnv[k] = v;
  }

  return new Promise((resolve, reject) => {
    const child = spawn(TSX_BIN, ["--import", SILENCE_IMPORT, CLI_TS, ...args], {
      cwd: REPO_ROOT,
      env: mergedEnv,
      stdio: ["ignore", "pipe", "pipe"],
    });
    let stdout = "";
    let stderr = "";
    child.stdout.setEncoding("utf8");
    child.stderr.setEncoding("utf8");
    child.stdout.on("data", (chunk: string) => {
      stdout += chunk;
    });
    child.stderr.on("data", (chunk: string) => {
      stderr += chunk;
    });
    const timer = setTimeout(() => {
      child.kill("SIGKILL");
      reject(new Error(`CLI timed out: ${args.join(" ")}`));
    }, 15_000);
    child.on("error", (err) => {
      clearTimeout(timer);
      reject(err);
    });
    child.on("close", (status) => {
      clearTimeout(timer);
      resolve({ status, stdout, stderr });
    });
  });
}

function getUnusedPort(): Promise<number> {
  return new Promise((resolve, reject) => {
    const srv = http.createServer();
    srv.on("error", reject);
    srv.listen(0, "127.0.0.1", () => {
      const addr = srv.address();
      if (!addr || typeof addr === "string") {
        srv.close(() => reject(new Error("unexpected server address")));
        return;
      }
      const { port } = addr;
      srv.close((err) => (err ? reject(err) : resolve(port)));
    });
  });
}

afterEach(() => {
  while (tempDirs.length > 0) {
    const dir = tempDirs.pop();
    if (dir) fs.rmSync(dir, { recursive: true, force: true });
  }
});

describe("CLI rearview, pair, config, and version", () => {
  const sampleRecords: RearviewRecord[] = [
    { time: "2026-12-26T01:00Z", id: "aaaa00000001", chain: "mcp>auth>tool_route", mark: "✓" },
    { time: "2026-12-26T01:01Z", id: "aaaa00000002", chain: "mcp>auth?", mark: "?" },
    { time: "2026-12-26T01:02Z", id: "aaaa00000003", chain: "mobile_api>sqlite!", mark: "!" },
  ];

  it("reports offline rearview stats --json and never mutates inflight.json", async () => {
    const port = await getUnusedPort();
    const inflightObj = {
      version: 1,
      slots: [
        {
          id: "bbbb00000001",
          time: "2026-12-26T01:03Z",
          root: "mcp",
          steps: [{ waypoint: "auth", mark: "✓" }],
          mark: "✓",
        },
      ],
    };
    const fx = makeFixture({ port, records: sampleRecords, inflight: inflightObj });
    const inflightPath = path.join(fx.rearviewDir, "inflight.json");
    const inflightBefore = fs.readFileSync(inflightPath, "utf8");

    const res = runCli(["rearview", "stats", "--json"], {
      CODING_REWIND_GATEWAY_CONFIG_DIR: fx.configDir,
    });
    assert.equal(res.status, 0, res.stderr);

    const parsed = JSON.parse(res.stdout) as RearviewStats;
    assert.equal(parsed.service, "gw-rewind");
    assert.equal(parsed.enabled, true);
    assert.equal(parsed.total, 3);
    assert.deepEqual(parsed.by_mark, { "✓": 1, "?": 1, "!": 1 });
    for (const wp of WAYPOINTS) {
      assert.ok(wp in parsed.by_waypoint, `missing waypoint ${wp}`);
    }
    assert.equal(parsed.active_inflight, 1);
    assert.equal(fs.readFileSync(inflightPath, "utf8"), inflightBefore);
  });

  it("reflects dynamic CODING_REWIND_NO_GW_REARVIEW=1 in offline stats --json", async () => {
    const port = await getUnusedPort();
    const fx = makeFixture({ port, records: sampleRecords });
    const res = runCli(["rearview", "stats", "--json"], {
      CODING_REWIND_GATEWAY_CONFIG_DIR: fx.configDir,
      CODING_REWIND_NO_GW_REARVIEW: "1",
    });
    assert.equal(res.status, 0, res.stderr);
    const parsed = JSON.parse(res.stdout) as RearviewStats;
    assert.equal(parsed.service, "gw-rewind");
    assert.equal(parsed.enabled, false);
    assert.deepEqual(parsed.active_kill_switches, ["CODING_REWIND_NO_GW_REARVIEW"]);
  });

  it("prefers live HTTP loopback daemon over offline ledger", async () => {
    const liveStats: RearviewStats = {
      service: "gw-rewind",
      host: "live-mock-host",
      enabled: true,
      total: 42,
      by_mark: { "✓": 40, "?": 1, "!": 1 },
      unresolved_rate: 2 / 42,
      by_waypoint: createEmptyWaypointCounts(),
      top_anomalies: [{ chain: "mcp>tool_route!", mark: "!", count: 1 }],
      active_kill_switches: [],
      crash_recovered: 0,
      idle_polls_suppressed: 7,
      active_inflight: 0,
      bytes_active: 1024,
      lines_active: 42,
      has_rotated: false,
    };

    const server = http.createServer((req, res) => {
      if (req.url === "/rearview/stats") {
        res.writeHead(200, { "content-type": "application/json" });
        res.end(JSON.stringify(liveStats));
        return;
      }
      res.writeHead(404);
      res.end();
    });

    await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
    try {
      const addr = server.address();
      assert.ok(addr && typeof addr !== "string");
      const fx = makeFixture({ port: addr.port, records: sampleRecords });

      const res = await runCliAsync(["rearview", "stats", "--json"], {
        CODING_REWIND_GATEWAY_CONFIG_DIR: fx.configDir,
      });
      assert.equal(res.status, 0, res.stderr);
      assert.deepEqual(JSON.parse(res.stdout), liveStats);
    } finally {
      await new Promise<void>((resolve, reject) => server.close((e) => (e ? reject(e) : resolve())));
    }
  });

  it("generates single-use iOS pairing code via pair --json and prints version", async () => {
    const port = await getUnusedPort();
    const fx = makeFixture({ port });

    const pairRes = runCli(["pair", "--name", "iPhone QA", "--json"], {
      CODING_REWIND_GATEWAY_CONFIG_DIR: fx.configDir,
    });
    assert.equal(pairRes.status, 0, pairRes.stderr);
    const pairJson = JSON.parse(pairRes.stdout) as { ok: boolean; serverUrl: string; code: string; pairUri: string };
    assert.equal(pairJson.ok, true);
    assert.equal(pairJson.serverUrl, "https://rewind.example.com");
    assert.match(pairJson.code, /^[A-Z0-9]{4}-[A-Z0-9]{4}-[A-Z0-9]{4}$/);
    assert.ok(pairJson.pairUri.startsWith("codingrewind-ios://pair?url="));

    const verRes = runCli(["version"], {
      CODING_REWIND_GATEWAY_CONFIG_DIR: fx.configDir,
    });
    assert.equal(verRes.status, 0, verRes.stderr);
    assert.equal(verRes.stdout.trim(), "1.0.0");
  });
});
