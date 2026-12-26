import assert from "node:assert/strict";
import fs from "node:fs";
import { createServer as createHttpServer } from "node:http";
import type { AddressInfo } from "node:net";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import { defaultGwRewindConfig } from "../config-schema.js";
import type { ServerConfig } from "../config.js";
import { SingleUserOAuthProvider } from "../oauth-provider.js";
import { createServer, GW_REWIND_SERVICE_NAME } from "../server.js";
import type { RearviewRecord, RearviewStats } from "./index.js";

function jsonResponse(payload: unknown, status = 200): Response {
  return new Response(JSON.stringify(payload), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

async function withNoRearviewEnv(value: string | undefined, fn: () => Promise<void>): Promise<void> {
  const prev = process.env.CODING_REWIND_NO_GW_REARVIEW;
  if (value === undefined) {
    delete process.env.CODING_REWIND_NO_GW_REARVIEW;
  } else {
    process.env.CODING_REWIND_NO_GW_REARVIEW = value;
  }
  try {
    await fn();
  } finally {
    if (prev === undefined) {
      delete process.env.CODING_REWIND_NO_GW_REARVIEW;
    } else {
      process.env.CODING_REWIND_NO_GW_REARVIEW = prev;
    }
  }
}

async function withTempDir(fn: (dir: string) => Promise<void>): Promise<void> {
  const dir = await fs.promises.mkdtemp(path.join(os.tmpdir(), "gw-rewind-wire-"));
  try {
    await fn(dir);
  } finally {
    await fs.promises.rm(dir, { recursive: true, force: true });
  }
}

function makeServerConfig(
  dir: string,
  overrides: {
    allowedPeerIps?: string[];
    publicBaseUrl?: string;
    aiBaseUrl?: string;
    aiApiKey?: string;
  } = {},
): ServerConfig {
  const defaults = defaultGwRewindConfig();
  return {
    configDir: dir,
    stateDir: dir,
    host: "127.0.0.1",
    port: 0,
    listenPort: 0,
    bindTailscale: false,
    alsoBindLoopback: true,
    bindRetrySeconds: 0,
    allowWildcardBind: false,
    allowedPeerIps: overrides.allowedPeerIps ?? ["127.0.0.1", "::1"],
    oauth: {
      ownerToken: "wire-test-owner-token-secret-999999",
      accessTokenTtlSeconds: 3600,
      refreshTokenTtlSeconds: 86_400,
      rotateRefreshTokens: false,
      refreshTokenGraceSeconds: 300,
      scopes: ["coding-rewind"],
      allowedResourceUrls: [],
      allowedRedirectHosts: ["127.0.0.1"],
    },
    allowedHosts: ["*"],
    publicBaseUrl: overrides.publicBaseUrl ?? "http://127.0.0.1:0",
    logging: { ...defaults.logging, level: "silent", trustProxy: false },
    xRewind: {
      enabled: true,
      memosBaseUrl: "http://127.0.0.1:5230",
      memosToken: "DUMMY_MEMOS_TOKEN_NEVER_LEAK_777",
      xurlBin: "/nonexistent/xurl",
      twitterCliBin: "/nonexistent/twitter",
      opencliBin: "/nonexistent/opencli",
      fxtwitterBaseUrl: "https://api.fxtwitter.com",
      firecrawlBaseUrl: "https://api.firecrawl.dev",
      firecrawlApiKey: "",
      jinaBaseUrl: "",
      githubToken: "",
      aiBaseUrl: overrides.aiBaseUrl ?? "https://llm.invalid/v1",
      aiApiKey: overrides.aiApiKey ?? "DUMMY_AI_KEY_NEVER_LEAK_888",
      aiModel: "test-model",
      reposCatalogPath: path.join(dir, "REPOS.md"),
      nowCatalogPath: "",
      bookmarkAutoSyncDefault: false,
      bookmarkSyncIntervalMinutes: 30,
      bookmarkMaxPerRun: 50,
    },
  };
}

async function withHttpServer(
  config: ServerConfig,
  options: Parameters<typeof createServer>[1] | undefined,
  fn: (ctx: { base: string; running: Awaited<ReturnType<typeof createServer>> }) => Promise<void>,
): Promise<void> {
  const running = await createServer(config, options);
  const httpServer = createHttpServer(running.app);
  await new Promise<void>((resolve) => httpServer.listen(0, "127.0.0.1", resolve));
  const port = (httpServer.address() as AddressInfo).port;
  try {
    await fn({ base: `http://127.0.0.1:${port}`, running });
  } finally {
    await new Promise<void>((resolve) => httpServer.close(() => resolve()));
    await running.close();
  }
}

test("server wires /healthz idle suppression, /rearview/* HTTP contract, /mcp 401/200 (6 tools only), kill-switch toggle, and zero privacy leaks", async () => {
  await withNoRearviewEnv(undefined, async () => {
    await withTempDir(async (dir) => {
      const config = makeServerConfig(dir);
      const secretToken = "DUMMY_BEARER_SECRET_NEVER_LEAK_111";
      const secretUrl = "https://x.com/private/status/999888777?s=secret_query_222";
      await withHttpServer(config, undefined, async ({ base, running }) => {
        const healthRes = await fetch(`${base}/healthz`);
        assert.equal(healthRes.status, 200);
        const health = (await healthRes.json()) as Record<string, unknown>;
        assert.equal(health.ok, true);
        assert.equal(health.service, GW_REWIND_SERVICE_NAME);
        assert.equal(health.sqliteIntegrity, "ok");

        const statsRes = await fetch(`${base}/rearview/stats`);
        assert.equal(statsRes.status, 200);
        const stats = (await statsRes.json()) as RearviewStats;
        assert.equal(stats.service, GW_REWIND_SERVICE_NAME);
        assert.equal(stats.enabled, true);
        assert.equal(stats.total, 0);
        assert.equal(stats.idle_polls_suppressed, 1);
        assert.deepEqual(stats.active_kill_switches, []);

        const unauthMcp = await fetch(`${base}/mcp?next=${encodeURIComponent(secretUrl)}`, {
          method: "POST",
          headers: {
            "Content-Type": "application/json",
            Authorization: `Bearer ${secretToken}`,
          },
          body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/list", params: {} }),
        });
        assert.equal(unauthMcp.status, 401);

        const mcpUrl = new URL("/mcp", config.publicBaseUrl);
        const seedProvider = new SingleUserOAuthProvider(config.oauth, mcpUrl, dir);
        const oauthClient = await seedProvider.clientsStore.registerClient!({
          redirect_uris: ["http://127.0.0.1/callback"],
          client_name: "Wire Test",
        });
        seedProvider["codes"].set("wire-code", {
          clientId: oauthClient.client_id,
          params: {
            redirectUri: "http://127.0.0.1/callback",
            codeChallenge: "challenge",
            scopes: ["coding-rewind"],
            resource: mcpUrl,
          },
          expiresAtMs: Date.now() + 60_000,
        });
        const tokens = await seedProvider.exchangeAuthorizationCode(
          oauthClient,
          "wire-code",
          undefined,
          "http://127.0.0.1/callback",
          mcpUrl,
        );
        seedProvider.close();

        const listRes = await fetch(`${base}/mcp`, {
          method: "POST",
          headers: {
            Authorization: `Bearer ${tokens.access_token}`,
            "Content-Type": "application/json",
            Accept: "application/json, text/event-stream",
          },
          body: JSON.stringify({ jsonrpc: "2.0", id: 2, method: "tools/list", params: {} }),
        });
        assert.equal(listRes.status, 200);
        const listRaw = await listRes.text();
        assert.match(listRaw, /x_fetch_post/);
        assert.match(listRaw, /rewind_save_x_clip/);
        assert.doesNotMatch(listRaw, /run_command/);
        assert.doesNotMatch(listRaw, /read_file/);

        await running.rearview.flushNow();

        const showRes = await fetch(`${base}/rearview/show?limit=5`);
        assert.equal(showRes.status, 200);
        const showBody = (await showRes.json()) as {
          service: string;
          enabled: boolean;
          entries: RearviewRecord[];
        };
        assert.equal(showBody.service, GW_REWIND_SERVICE_NAME);
        assert.equal(showBody.entries.length, 2);
        assert.equal(showBody.entries[0]!.chain, "mcp>auth>sqlite");
        assert.equal(showBody.entries[1]!.chain, "auth>auth!");

        const freezeRes = await fetch(`${base}/rearview/freeze?limit=5`);
        assert.equal(freezeRes.status, 200);
        const freezeText = await freezeRes.text();
        assert.equal(freezeText.trim().split("\n").length, 2);

        process.env.CODING_REWIND_NO_GW_REARVIEW = "1";
        const disabledStats = (await (await fetch(`${base}/rearview/stats`)).json()) as RearviewStats;
        assert.equal(disabledStats.enabled, false);
        assert.ok(disabledStats.active_kill_switches.includes("CODING_REWIND_NO_GW_REARVIEW"));

        const ledgerRaw = await fs.promises.readFile(path.join(dir, "rearview", "ledger.jsonl"), "utf8");
        for (const surface of [ledgerRaw, JSON.stringify(disabledStats), freezeText]) {
          assert.equal(surface.includes(secretToken), false);
          assert.equal(surface.includes(secretUrl), false);
          assert.equal(surface.includes(tokens.access_token), false);
        }
      });
    });
  });
});

test("peer-guard 403 records auth>auth! via rearview", async () => {
  await withNoRearviewEnv(undefined, async () => {
    await withTempDir(async (dir) => {
      const otherPeer = [192, 0, 2, 10].join(".");
      const config = makeServerConfig(dir, { allowedPeerIps: [otherPeer] });
      await withHttpServer(config, undefined, async ({ base, running }) => {
        const res = await fetch(`${base}/healthz`);
        assert.equal(res.status, 403);
        await running.rearview.flushNow();

        const stats = running.rearview.stats();
        assert.equal(stats.total, 1);
        assert.equal(stats.by_mark["!"], 1);
        assert.equal(stats.idle_polls_suppressed, 0);
        assert.equal(running.rearview.show(5)[0]!.chain, "auth>auth!");
      });
    });
  });
});

test("mobile API auth/429/ok traces, syncBookmarks idle poll & ingest fallback degrade", async () => {
  await withNoRearviewEnv(undefined, async () => {
    await withTempDir(async (dir) => {
      const secretTweetUrl = "https://x.com/alice/status/123456789?s=secret_tok_333";
      const secretMobileToken = "DUMMY_MOBILE_TOKEN_NEVER_LEAK_444";

      const mockFetch: typeof fetch = async (input) => {
        const url = new URL(String(input));
        if (url.hostname === "api.fxtwitter.com") {
          return jsonResponse({
            code: 200,
            tweet: {
              id: "123456789",
              url: "https://x.com/alice/status/123456789",
              text: "Secret tweet text should never appear in rearview ledger",
              author: { screen_name: "alice", name: "Alice" },
            },
          });
        }
        if (url.hostname === "llm.invalid") {
          return new Response("upstream llm down", { status: 500 });
        }
        if (url.origin === "http://127.0.0.1:5230") {
          if (url.pathname === "/api/memos") {
            return jsonResponse({ memos: [] });
          }
          return jsonResponse({
            name: "memos/x-123456789",
            content: "#rewind/ready\n",
            createTime: "2026-12-26T00:00:00Z",
            updateTime: "2026-12-26T00:00:00Z",
          });
        }
        return new Response("not found", { status: 404 });
      };

      const mockExecFile = async (_file: string, args: readonly string[]) => {
        const joined = args.join(" ");
        if (joined.includes("/2/users/me")) {
          return { stdout: JSON.stringify({ data: { id: "me-1" } }), stderr: "" };
        }
        return {
          stdout: JSON.stringify({ data: [], includes: { users: [] }, meta: {} }),
          stderr: "",
        };
      };

      const config = makeServerConfig(dir);
      await withHttpServer(
        config,
        {
          xRewindDeps: {
            fetchFn: mockFetch,
            execFileFn: mockExecFile,
          },
        },
        async ({ base, running }) => {
          const idleResult = await running.xRewind.syncBookmarks({ limit: 10, preferBackend: "x_api_v2" });
          assert.equal(idleResult.run.fetchedCount, 0);
          await running.rearview.flushNow();
          assert.equal(running.rearview.stats().idle_polls_suppressed, 1);
          assert.equal(running.rearview.stats().total, 0);

          const unauthMobile = await fetch(`${base}/api/mobile/v1/status`, {
            headers: { Authorization: `Bearer ${secretMobileToken}` },
          });
          assert.equal(unauthMobile.status, 401);

          const { code } = running.xRewind.jobs.createPairingCode("iPhone Test", 300);
          const pairOk = await fetch(`${base}/api/mobile/v1/pair/exchange`, {
            method: "POST",
            headers: { "Content-Type": "application/json" },
            body: JSON.stringify({ code, deviceName: "iPhone Test" }),
          });
          assert.equal(pairOk.status, 200);
          const pairJson = (await pairOk.json()) as { token: string };

          const statusOk = await fetch(`${base}/api/mobile/v1/status`, {
            headers: { Authorization: `Bearer ${pairJson.token}` },
          });
          assert.equal(statusOk.status, 200);

          let saw429 = false;
          for (let i = 0; i < 12; i += 1) {
            const r = await fetch(`${base}/api/mobile/v1/pair/exchange`, {
              method: "POST",
              headers: { "Content-Type": "application/json" },
              body: JSON.stringify({ code: "bad-code" }),
            });
            if (r.status === 429) {
              saw429 = true;
              break;
            }
          }
          assert.equal(saw429, true);

          const { job } = running.xRewind.jobs.createOrGetJob({ rawUrl: secretTweetUrl });
          const processed = await running.xRewind.processIngestJob(job.id, { url: secretTweetUrl });
          assert.equal(processed.status, "completed");

          await running.rearview.flushNow();
          const entries = running.rearview.show(20);
          const chains = entries.map((e) => e.chain);
          assert.ok(chains.includes("auth>auth!"));
          assert.ok(chains.includes("auth>rate_limit!"));
          assert.ok(chains.includes("mobile_api>auth>sqlite"));
          const ingestEntry = entries.find((e) => e.chain.startsWith("rewind_sync>"));
          assert.ok(ingestEntry?.chain.includes("analyze?"));
          assert.equal(ingestEntry?.mark, "?");
        },
      );
    });
  });
});
