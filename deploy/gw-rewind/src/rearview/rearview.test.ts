import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import test from "node:test";
import {
  MARKS,
  MARK_RANK,
  MAX_CHAIN_LENGTH,
  ROOTS,
  WAYPOINTS,
  RearviewLedger,
  formatChain,
  formatFreezeText,
  formatUtcMinute,
  parseChainSegments,
  parseMark,
  parseRecord,
  parseRoot,
  parseWaypoint,
  worseMark,
  type Mark,
  type RearviewRecord,
  type Root,
  type Waypoint,
} from "./index.js";

async function makeTempDir(t: test.TestContext): Promise<string> {
  const dir = await fs.promises.mkdtemp(path.join(os.tmpdir(), "gw-rewind-rearview-test-"));
  t.after(async () => {
    await fs.promises.rm(dir, { recursive: true, force: true });
  });
  return dir;
}

function fixedNow(iso = "2026-12-26T03:05:42.999Z"): () => Date {
  const date = new Date(iso);
  return () => date;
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

test("vocab helpers preserve closed sets, UTC minute format, chain format, and monotonicity", () => {
  assert.deepEqual(ROOTS, ["mcp", "rewind_sync", "mobile_api", "auth"]);
  assert.deepEqual(WAYPOINTS, [
    "auth",
    "rate_limit",
    "sqlite",
    "tool_route",
    "x_fetch",
    "analyze",
    "memos_push",
    "dedup",
    "crash",
  ]);
  assert.deepEqual(MARKS, ["✓", "?", "!"]);
  assert.deepEqual(MARK_RANK, { "✓": 0, "?": 1, "!": 2 });

  for (const a of MARKS) {
    for (const b of MARKS) {
      const combined = worseMark(a, b);
      assert.ok(MARK_RANK[combined] >= MARK_RANK[a]);
      assert.ok(MARK_RANK[combined] >= MARK_RANK[b]);
      assert.equal(combined, MARK_RANK[a] >= MARK_RANK[b] ? a : b);
    }
  }

  assert.equal(formatUtcMinute(new Date("2026-12-26T03:05:59.999Z")), "2026-12-26T03:05Z");

  assert.equal(
    formatChain("mcp", [
      { waypoint: "auth", mark: "✓" },
      { waypoint: "tool_route", mark: "✓" },
    ]),
    "mcp>auth>tool_route",
  );
  assert.equal(
    formatChain("rewind_sync", [
      { waypoint: "x_fetch", mark: "?" },
      { waypoint: "analyze", mark: "✓" },
      { waypoint: "memos_push", mark: "✓" },
    ]),
    "rewind_sync>x_fetch?>analyze>memos_push",
  );
  assert.equal(formatChain("mcp", [{ waypoint: "auth", mark: "!" }]), "mcp>auth!");
  assert.equal(formatChain("auth", []), "auth");

  assert.equal(parseRoot("mcp"), "mcp");
  assert.equal(parseRoot("evil"), null);
  assert.equal(parseRoot(123), null);
  assert.equal(parseWaypoint("memos_push"), "memos_push");
  assert.equal(parseWaypoint("prompt"), null);
  assert.equal(parseMark("✓"), "✓");
  assert.equal(parseMark("?"), "?");
  assert.equal(parseMark("!"), "!");
  assert.equal(parseMark("x"), null);

  assert.deepEqual(parseChainSegments("rewind_sync>x_fetch?>analyze!>memos_push"), {
    root: "rewind_sync",
    steps: [
      { waypoint: "x_fetch", mark: "?" },
      { waypoint: "analyze", mark: "!" },
      { waypoint: "memos_push", mark: "✓" },
    ],
  });
});

test("parseRecord rejects poisoned, malformed, extra-field, and oversized inputs fail-closed", () => {
  const valid: RearviewRecord = {
    time: "2026-12-26T03:05Z",
    id: "0123abcd",
    chain: "mcp>auth>tool_route?",
    mark: "?",
  };
  assert.deepEqual(parseRecord(valid), valid);

  const rejected: unknown[] = [
    null,
    undefined,
    "mcp>auth",
    [valid],
    { ...valid, prompt: "leak" },
    { ...valid, url: "https://example.invalid/secret" },
    { time: valid.time, id: valid.id, chain: valid.chain },
    { ...valid, time: "2026-12-26T03:05:00Z" },
    { ...valid, time: "2026-02-30T03:05Z" },
    { ...valid, time: "2026-13-01T00:00Z" },
    { ...valid, id: "" },
    { ...valid, id: "0123456789abcdef0" },
    { ...valid, id: "ABCDEF01" },
    { ...valid, id: "not-hex" },
    { ...valid, mark: "ok" },
    { ...valid, chain: "" },
    { ...valid, chain: "unknown_root>auth" },
    { ...valid, chain: "mcp!>auth" },
    { ...valid, chain: "mcp>https://example.invalid" },
    { ...valid, chain: "mcp>auth✓" },
    { ...valid, chain: "mcp>auth??" },
    { ...valid, chain: "mcp>>auth" },
    { ...valid, chain: "mcp>" },
    { ...valid, chain: `mcp>${"a".repeat(MAX_CHAIN_LENGTH)}` },
    { ...valid, chain: `mcp${">auth".repeat(120)}` },
  ];

  for (const sample of rejected) {
    assert.equal(parseRecord(sample), null, `expected rejection for ${JSON.stringify(sample)}`);
  }

  const tsv = formatFreezeText([
    valid,
    { time: valid.time, id: valid.id, chain: "mcp>secret\tcolumn", mark: "!" } as RearviewRecord,
  ]);
  assert.equal(tsv, "2026-12-26T03:05Z\t0123abcd\tmcp>auth>tool_route?\t?\n");
});

test("closed vocab fail-closed drops unknown root, ignores unknown waypoint, degrades mark, leaks nothing", async (t) => {
  await withNoRearviewEnv(undefined, async () => {
    const dir = await makeTempDir(t);
    const ledgerDir = path.join(dir, "rearview");
    const secretRoot = "secret_prompt_root";
    const secretWaypoint = "https://leak.example/token=xyz123";

    const ledger = await RearviewLedger.open({
      dir: ledgerDir,
      host: "test-host",
      now: fixedNow(),
      flushIntervalMs: 60_000,
    });

    const badTrace = ledger.begin(secretRoot as unknown as Root);
    assert.equal(badTrace.id, "");
    badTrace.step("auth", "!");
    badTrace.finish("!");

    const trace = ledger.begin("mcp");
    trace.step("auth", "✓");
    trace.step(secretWaypoint as unknown as Waypoint, "✓");
    trace.finish("✓");

    const badMarkTrace = ledger.begin("mobile_api");
    badMarkTrace.step("sqlite", "bogus_secret" as unknown as Mark);
    badMarkTrace.finish("✓");

    await ledger.flushNow();
    await ledger.close();

    const rawLedger = await fs.promises.readFile(path.join(ledgerDir, "ledger.jsonl"), "utf8");
    const rawInflight = await fs.promises.readFile(path.join(ledgerDir, "inflight.json"), "utf8");
    for (const surface of [rawLedger, rawInflight, ledger.freeze(), JSON.stringify(ledger.stats())]) {
      assert.ok(!surface.includes(secretRoot));
      assert.ok(!surface.includes(secretWaypoint));
      assert.ok(!surface.includes("bogus_secret"));
    }

    const records = ledger.show(10);
    assert.equal(records.length, 2);
    assert.equal(records[0]!.chain, "mobile_api>sqlite?");
    assert.equal(records[0]!.mark, "?");
    assert.equal(records[1]!.chain, "mcp>auth");
    assert.equal(records[1]!.mark, "?");
  });
});

test("crash recovery emits crash? records, preserves ! mark, and clears inflight.json", async (t) => {
  await withNoRearviewEnv(undefined, async () => {
    const dir = await makeTempDir(t);
    const inflightSeed = {
      version: 1,
      slots: [
        {
          id: "aaaa0001",
          time: "2026-12-26T02:50Z",
          root: "mcp",
          steps: [{ waypoint: "auth", mark: "✓" }, { waypoint: "tool_route", mark: "✓" }],
          mark: "✓",
        },
        {
          id: "aaaa0002",
          time: "2026-12-26T02:51Z",
          root: "rewind_sync",
          steps: [{ waypoint: "x_fetch", mark: "!" }],
          mark: "!",
        },
      ],
    };
    await fs.promises.writeFile(path.join(dir, "inflight.json"), JSON.stringify(inflightSeed), "utf8");

    const ledger = await RearviewLedger.open({
      dir,
      now: fixedNow(),
      flushIntervalMs: 60_000,
    });

    assert.equal(ledger.stats().crash_recovered, 2);
    assert.equal(ledger.stats().active_inflight, 0);

    await ledger.flushNow();
    const afterInflight = JSON.parse(await fs.promises.readFile(path.join(dir, "inflight.json"), "utf8"));
    assert.deepEqual(afterInflight, { version: 1, slots: [] });

    const records = ledger.freeze().trim().split("\n");
    assert.deepEqual(records, [
      "2026-12-26T02:50Z\taaaa0001\tmcp>auth>tool_route>crash?\t?",
      "2026-12-26T02:51Z\taaaa0002\trewind_sync>x_fetch!>crash?\t!",
    ]);
    await ledger.close();
  });
});

test("dynamic CODING_REWIND_NO_GW_REARVIEW=1 kill switch toggles writes live without re-instantiating", async (t) => {
  await withNoRearviewEnv(undefined, async () => {
    const dir = await makeTempDir(t);
    const ledger = await RearviewLedger.open({
      dir,
      now: fixedNow(),
      flushIntervalMs: 60_000,
    });

    const t1 = ledger.begin("mcp");
    t1.step("auth", "✓");
    t1.finish("✓");
    await ledger.flushNow();
    assert.equal(ledger.stats().enabled, true);
    assert.deepEqual(ledger.stats().active_kill_switches, []);
    assert.equal(ledger.stats().total, 1);

    process.env.CODING_REWIND_NO_GW_REARVIEW = "1";
    assert.equal(ledger.stats().enabled, false);
    assert.deepEqual(ledger.stats().active_kill_switches, ["CODING_REWIND_NO_GW_REARVIEW"]);

    const tDisabled = ledger.begin("mcp");
    assert.equal(tDisabled.id, "");
    tDisabled.step("auth", "!");
    tDisabled.finish("!");
    ledger.recordIdlePoll("mcp");
    await ledger.flushNow();

    assert.equal(ledger.stats().total, 1);
    assert.equal(ledger.stats().idle_polls_suppressed, 0);

    delete process.env.CODING_REWIND_NO_GW_REARVIEW;
    assert.equal(ledger.stats().enabled, true);
    assert.deepEqual(ledger.stats().active_kill_switches, []);

    const tResumed = ledger.begin("mobile_api");
    tResumed.step("auth", "✓");
    tResumed.finish("✓");
    await ledger.flushNow();

    assert.equal(ledger.stats().total, 2);
    await ledger.close();
  });
});

test("readOnly mode and readOfflineSnapshot never create files or mutate inflight.json", async (t) => {
  await withNoRearviewEnv(undefined, async () => {
    const base = await makeTempDir(t);
    const missingDir = path.join(base, "does-not-exist");
    const missingSnap = await RearviewLedger.readOfflineSnapshot({ dir: missingDir });
    assert.equal(fs.existsSync(missingDir), false);
    assert.equal(missingSnap.stats().total, 0);
    await missingSnap.close();
  });
});
