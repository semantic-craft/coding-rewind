import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, it } from "node:test";
import { openSqlite } from "../db/sqlite.js";
import { XRewindJobStore } from "./job-store.js";

function withRewindIndexesFlag(value: string | undefined, run: () => void): void {
  const prev = process.env.CODING_REWIND_NO_GW_INDEXES;
  if (value === undefined) {
    delete process.env.CODING_REWIND_NO_GW_INDEXES;
  } else {
    process.env.CODING_REWIND_NO_GW_INDEXES = value;
  }
  try {
    run();
  } finally {
    if (prev === undefined) {
      delete process.env.CODING_REWIND_NO_GW_INDEXES;
    } else {
      process.env.CODING_REWIND_NO_GW_INDEXES = prev;
    }
  }
}

function queryPlanDetails(db: ReturnType<typeof openSqlite>, sql: string, limit: number): string[] {
  const rows = db.prepare(`EXPLAIN QUERY PLAN ${sql}`).all(limit) as Array<{ detail: string }>;
  return rows.map((row) => String(row.detail));
}

describe("XRewindJobStore secondary indexes and kill-switch fallback", () => {
  it("uses created_at DESC indexes normally and falls back to byte-equivalent NOT INDEXED results", () => {
    const dir = mkdtempSync(join(tmpdir(), "gw-rewind-job-index-"));
    const dbPath = join(dir, "x-rewind.sqlite");
    const store = new XRewindJobStore(dir);
    const inspectDb = openSqlite(dbPath, { readOnly: true });
    const seedDb = openSqlite(dbPath);

    try {
      const indexRows = inspectDb
        .prepare("select name from sqlite_master where type = 'index' and name like '%_created_at_idx' order by name")
        .all() as Array<{ name: string }>;
      assert.deepEqual(
        indexRows.map((row) => row.name),
        ["bookmark_sync_runs_created_at_idx", "ingest_jobs_created_at_idx"],
      );

      const baseMs = Date.UTC(2026, 11, 1, 0, 0, 0);
      const insertJob = seedDb.prepare(
        `insert into ingest_jobs
          (id, idempotency_key, raw_url, canonical_url, user_note, status, clip_id, backend_used, title, places_json, error, created_at, updated_at)
         values (?, ?, ?, null, ?, ?, null, null, ?, '[]', null, ?, ?)`,
      );
      const insertRun = seedDb.prepare(
        `insert into bookmark_sync_runs
          (id, backend, folder, fetched_count, saved_count, skipped_count, estimated_cost_usd, clip_ids_json, status, error, created_at)
         values (?, 'fxtwitter', ?, ?, ?, ?, ?, ?, 'ok', null, ?)`,
      );

      const indices = Array.from({ length: 40 }, (_, i) => (i * 17) % 40);
      seedDb.exec("begin");
      for (const i of indices) {
        const ts = new Date(baseMs + i * 1_000).toISOString();
        const padded = String(i).padStart(3, "0");
        insertJob.run(
          `job-${padded}`,
          `idem-${padded}`,
          `https://x.com/dev/status/${1000 + i}`,
          i % 2 === 0 ? `note-${padded}` : null,
          i % 3 === 0 ? "completed" : "queued",
          `Title ${padded}`,
          ts,
          ts,
        );
        insertRun.run(
          `sync-${padded}`,
          i % 2 === 0 ? "ai" : null,
          i + 5,
          i + 1,
          4,
          Number((i * 0.001).toFixed(3)),
          JSON.stringify([`x-${1000 + i}`]),
          ts,
        );
      }
      seedDb.exec("commit");

      const jobIndexedPlan = queryPlanDetails(
        inspectDb,
        "select * from ingest_jobs order by created_at desc limit ?",
        15,
      );
      assert.ok(
        jobIndexedPlan.some((d) => d.includes("USING INDEX ingest_jobs_created_at_idx")),
        `Expected ingest_jobs_created_at_idx in plan: ${jobIndexedPlan.join(" | ")}`,
      );

      const runIndexedPlan = queryPlanDetails(
        inspectDb,
        "select * from bookmark_sync_runs order by created_at desc limit ?",
        15,
      );
      assert.ok(
        runIndexedPlan.some((d) => d.includes("USING INDEX bookmark_sync_runs_created_at_idx")),
        `Expected bookmark_sync_runs_created_at_idx in plan: ${runIndexedPlan.join(" | ")}`,
      );

      const jobFallbackPlan = queryPlanDetails(
        inspectDb,
        "select * from ingest_jobs not indexed order by created_at desc limit ?",
        15,
      );
      assert.equal(
        jobFallbackPlan.some((d) => d.includes("USING INDEX")),
        false,
        `Unexpected USING INDEX in ingest_jobs fallback plan: ${jobFallbackPlan.join(" | ")}`,
      );

      const runFallbackPlan = queryPlanDetails(
        inspectDb,
        "select * from bookmark_sync_runs not indexed order by created_at desc limit ?",
        15,
      );
      assert.equal(
        runFallbackPlan.some((d) => d.includes("USING INDEX")),
        false,
        `Unexpected USING INDEX in bookmark_sync_runs fallback plan: ${runFallbackPlan.join(" | ")}`,
      );

      let indexedJobs: ReturnType<XRewindJobStore["listRecentJobs"]> = [];
      let indexedRuns: ReturnType<XRewindJobStore["listBookmarkSyncRuns"]> = [];
      let fallbackJobs: ReturnType<XRewindJobStore["listRecentJobs"]> = [];
      let fallbackRuns: ReturnType<XRewindJobStore["listBookmarkSyncRuns"]> = [];

      withRewindIndexesFlag(undefined, () => {
        indexedJobs = store.listRecentJobs(15);
        indexedRuns = store.listBookmarkSyncRuns(15);
      });
      withRewindIndexesFlag("1", () => {
        fallbackJobs = store.listRecentJobs(15);
        fallbackRuns = store.listBookmarkSyncRuns(15);
      });

      assert.equal(indexedJobs.length, 15);
      assert.equal(indexedJobs[0]?.id, "job-039");
      assert.equal(indexedJobs[14]?.id, "job-025");
      assert.equal(JSON.stringify(fallbackJobs), JSON.stringify(indexedJobs));

      assert.equal(indexedRuns.length, 15);
      assert.equal(indexedRuns[0]?.id, "sync-039");
      assert.equal(indexedRuns[14]?.id, "sync-025");
      assert.equal(JSON.stringify(fallbackRuns), JSON.stringify(indexedRuns));
    } finally {
      seedDb.close();
      inspectDb.close();
      store.close();
      rmSync(dir, { recursive: true, force: true });
    }
  });

  it("idempotently adds secondary indexes when opening a pre-existing unindexed database", () => {
    const dir = mkdtempSync(join(tmpdir(), "gw-rewind-job-index-legacy-"));
    const dbPath = join(dir, "x-rewind.sqlite");
    const legacyDb = openSqlite(dbPath);
    legacyDb.exec(`
      create table ingest_jobs (
        id text primary key,
        idempotency_key text unique,
        raw_url text not null,
        canonical_url text,
        user_note text,
        status text not null,
        clip_id text,
        backend_used text,
        title text,
        places_json text not null default '[]',
        error text,
        created_at text not null,
        updated_at text not null
      );
      create table bookmark_sync_runs (
        id text primary key,
        backend text not null,
        folder text,
        fetched_count integer not null,
        saved_count integer not null,
        skipped_count integer not null,
        estimated_cost_usd real not null,
        clip_ids_json text not null,
        status text not null,
        error text,
        created_at text not null
      );
    `);
    legacyDb.close();

    const store = new XRewindJobStore(dir);
    const verifyDb = openSqlite(dbPath, { readOnly: true });
    try {
      const indexRows = verifyDb
        .prepare("select name from sqlite_master where type = 'index' and name like '%_created_at_idx' order by name")
        .all() as Array<{ name: string }>;
      assert.deepEqual(
        indexRows.map((row) => row.name),
        ["bookmark_sync_runs_created_at_idx", "ingest_jobs_created_at_idx"],
      );
    } finally {
      verifyDb.close();
      store.close();
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
