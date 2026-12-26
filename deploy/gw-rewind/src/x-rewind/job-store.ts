import { createHash, randomBytes, randomUUID } from "node:crypto";
import { chmodSync, mkdirSync } from "node:fs";
import { join } from "node:path";
import { openSqlite, transaction, type SqliteDatabase } from "../db/sqlite.js";
import { isRewindIndexesEnabled } from "../flags.js";
import type { BookmarkSyncRunRecord, ExtractorBackend, IngestJobRecord } from "./types.js";

function sha256Hex(raw: string): string {
  return createHash("sha256").update(raw).digest("hex");
}

export class RequestConflict extends Error {
  constructor() { super("This idempotency key belongs to another request."); }
}

function requestFingerprint(target: string, device: string | null | undefined, request: string): string {
  return sha256Hex(JSON.stringify([target, device, request]));
}

export interface PendingIngest {
  rawUrl: string;
  userNote: string | null;
  fingerprint: string;
  version: number;
  id: string;
  request: string;
  target: string;
  deviceId: string | null;
  memoId: string | null;
  noteId: string | null;
}

export interface MobileDeviceRecord {
  deviceId: string;
  name: string;
  createdAt: string;
  lastSeenAt: string | null;
  revokedAt: string | null;
}

export class XRewindJobStore {
  private readonly sqlite: SqliteDatabase;

  constructor(stateDir: string) {
    mkdirSync(stateDir, { recursive: true, mode: 0o700 });
    chmodSync(stateDir, 0o700);
    const dbPath = join(stateDir, "x-rewind.sqlite");
    this.sqlite = openSqlite(dbPath);
    chmodSync(dbPath, 0o600);
    this.sqlite.exec(`
      pragma journal_mode = WAL;
      pragma synchronous = NORMAL;
      pragma busy_timeout = 5000;

      create table if not exists ingest_jobs (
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

      create index if not exists ingest_jobs_created_at_idx
        on ingest_jobs(created_at desc);

      create table if not exists ingest_receipts (
        version integer not null default 1,
        job_id text primary key references ingest_jobs(id) on delete cascade,
        fingerprint text not null,
        target text not null,
        device_id text,
        request_json text,
        memo_id text,
        note_id text
      );

      create trigger if not exists ingest_release_payload after update of status on ingest_jobs
      when new.status in ('completed','failed')
      begin
        update ingest_receipts set request_json=null where job_id=new.id;
      end;

      create table if not exists synced_bookmarks (
        tweet_id text primary key,
        clip_id text not null,
        backend text not null,
        synced_at text not null
      );

      create table if not exists bookmark_sync_runs (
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

      create index if not exists bookmark_sync_runs_created_at_idx
        on bookmark_sync_runs(created_at desc);

      create table if not exists mobile_devices (
        device_id text primary key,
        name text not null,
        token_hash text not null unique,
        created_at text not null,
        last_seen_at text,
        revoked_at text
      );

      create table if not exists pairing_codes (
        code_hash text primary key,
        device_name text not null,
        expires_at integer not null,
        used_at integer
      );

      create table if not exists kv_settings (
        key text primary key,
        value text not null
      );
    `);
  }

  close(): void {
    this.sqlite.close();
  }

  createOrGetJob(input: {
    idempotencyKey?: string | null;
    rawUrl: string;
    userNote?: string | null;
    recovery?: { request: string; target: string; deviceId?: string };
  }): { job: IngestJobRecord; existing: boolean } {
    // The key lookup, original request and job must survive a crash together.
    return transaction(this.sqlite, () => {
      const key = input.idempotencyKey?.trim() || null;
      const receipt = input.recovery;
      const fingerprint = receipt && requestFingerprint(receipt.target, receipt.deviceId, receipt.request);
      if (key) {
        const existing = this.getJobByIdempotencyKey(key);
        if (existing) {
          const saved = this.sqlite.prepare("select fingerprint from ingest_receipts where job_id = ?").get(existing.id);
          if (saved?.fingerprint !== fingerprint || existing.rawUrl !== input.rawUrl.trim()
              || existing.userNote !== (input.userNote?.trim() || null)) throw new RequestConflict();
          return { job: existing, existing: true };
        }
      }
      const now = new Date().toISOString();
      const id = `job-${randomUUID().slice(0, 12)}`;
      this.sqlite.prepare(
        `insert into ingest_jobs
          (id, idempotency_key, raw_url, canonical_url, user_note, status, clip_id, backend_used, title, places_json, error, created_at, updated_at)
         values (?, ?, ?, null, ?, 'queued', null, null, null, '[]', null, ?, ?)`,
      ).run(id, key, input.rawUrl.trim(), input.userNote?.trim() || null, now, now);
      if (receipt && fingerprint) {
        this.sqlite.prepare(
          "insert into ingest_receipts(job_id,fingerprint,target,device_id,request_json) values(?,?,?,?,?)",
        ).run(id, fingerprint, receipt.target, receipt.deviceId ?? null, receipt.request);
      }
      return { job: this.getJob(id)!, existing: false };
    }, "immediate");
  }

  intactReceipt(row: PendingIngest): boolean {
    return row.fingerprint === requestFingerprint(row.target, row.deviceId, row.request)
      && ((row.noteId === null && row.memoId === null)
          || (row.noteId === `n-${row.id}` && Boolean(row.memoId)));
  }

  pendingIngests(id?: string): PendingIngest[] {
    return this.sqlite.prepare(
      `select j.id, j.raw_url as rawUrl, j.user_note as userNote, r.fingerprint, r.version, r.request_json as request, r.target, r.device_id as deviceId, r.memo_id as memoId, r.note_id as noteId
       from ingest_receipts r join ingest_jobs j on r.job_id = j.id
       where j.status in ('queued','running') and r.request_json is not null
       ${id ? "and j.id = ?" : ""} order by j.created_at, j.id`,
    ).all(...(id ? [id] : [])) as unknown as PendingIngest[];
  }

  deviceActive(deviceId: string): boolean {
    return Boolean(this.sqlite.prepare(
      "select 1 from mobile_devices where device_id = ? and revoked_at is null",
    ).get(deviceId));
  }

  // Persist a write barrier before dispatching a non-repeatable comment. After
  // this point recovery may only reconcile it, never send a second comment.
  claimNote(jobId: string, memoId: string, noteId: string): void {
    const result = this.sqlite.prepare(
      "update ingest_receipts set memo_id=?,note_id=? where job_id=? and note_id is null and request_json is not null",
    ).run(memoId, noteId, jobId);
    if (!result.changes) throw new Error("Comment already dispatched or receipt unavailable.");
  }

  updateJob(
    id: string,
    patch: Partial<Pick<IngestJobRecord, "canonicalUrl" | "status" | "clipId" | "backendUsed" | "title" | "places" | "error">>,
  ): IngestJobRecord | null {
    const current = this.getJob(id);
    if (!current) return null;
    const now = new Date().toISOString();
    this.sqlite
      .prepare(
        `update ingest_jobs set
          canonical_url = ?,
          status = ?,
          clip_id = ?,
          backend_used = ?,
          title = ?,
          places_json = ?,
          error = ?,
          updated_at = ?
         where id = ?`,
      )
      .run(
        patch.canonicalUrl !== undefined ? patch.canonicalUrl : current.canonicalUrl,
        patch.status ?? current.status,
        patch.clipId !== undefined ? patch.clipId : current.clipId,
        patch.backendUsed !== undefined ? patch.backendUsed : current.backendUsed,
        patch.title !== undefined ? patch.title : current.title,
        patch.places !== undefined ? JSON.stringify(patch.places) : JSON.stringify(current.places),
        patch.error !== undefined ? patch.error : current.error,
        now,
        id,
      );
    return this.getJob(id);
  }

  getJob(id: string): IngestJobRecord | null {
    const row = this.sqlite.prepare("select * from ingest_jobs where id = ?").get(id);
    return row ? this.mapJobRow(row) : null;
  }

  getJobByIdempotencyKey(key: string): IngestJobRecord | null {
    const row = this.sqlite.prepare("select * from ingest_jobs where idempotency_key = ?").get(key);
    return row ? this.mapJobRow(row) : null;
  }

  listRecentJobs(limit = 20): IngestJobRecord[] {
    const sql = isRewindIndexesEnabled()
      ? "select * from ingest_jobs order by created_at desc limit ?"
      : "select * from ingest_jobs not indexed order by created_at desc limit ?";
    const rows = this.sqlite.prepare(sql).all(Math.max(1, Math.min(limit, 100)));
    return rows.map((r) => this.mapJobRow(r));
  }

  private mapJobRow(row: Record<string, unknown>): IngestJobRecord {
    let places: string[] = [];
    try {
      const parsed = JSON.parse(String(row.places_json ?? "[]"));
      if (Array.isArray(parsed)) places = parsed.filter((p): p is string => typeof p === "string");
    } catch {
      places = [];
    }
    const statusRaw = String(row.status ?? "queued");
    const status: IngestJobRecord["status"] =
      statusRaw === "running" || statusRaw === "completed" || statusRaw === "failed" ? statusRaw : "queued";
    return {
      id: String(row.id),
      idempotencyKey: row.idempotency_key ? String(row.idempotency_key) : null,
      rawUrl: String(row.raw_url),
      canonicalUrl: row.canonical_url ? String(row.canonical_url) : null,
      userNote: row.user_note ? String(row.user_note) : null,
      status,
      clipId: row.clip_id ? String(row.clip_id) : null,
      backendUsed: row.backend_used ? String(row.backend_used) : null,
      title: row.title ? String(row.title) : null,
      places,
      error: row.error ? String(row.error) : null,
      createdAt: String(row.created_at),
      updatedAt: String(row.updated_at),
    };
  }

  getSyncedBookmarkIds(): Set<string> {
    const rows = this.sqlite.prepare("select tweet_id from synced_bookmarks").all();
    return new Set(rows.map((r) => String(r.tweet_id)));
  }

  markBookmarkSynced(tweetId: string, clipId: string, backend: ExtractorBackend): void {
    this.sqlite
      .prepare(
        `insert or replace into synced_bookmarks (tweet_id, clip_id, backend, synced_at)
         values (?, ?, ?, ?)`,
      )
      .run(tweetId, clipId, backend, new Date().toISOString());
  }

  recordBookmarkSyncRun(run: Omit<BookmarkSyncRunRecord, "id" | "createdAt">): BookmarkSyncRunRecord {
    const id = `sync-${randomUUID().slice(0, 10)}`;
    const createdAt = new Date().toISOString();
    this.sqlite
      .prepare(
        `insert into bookmark_sync_runs
          (id, backend, folder, fetched_count, saved_count, skipped_count, estimated_cost_usd, clip_ids_json, status, error, created_at)
         values (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)`,
      )
      .run(
        id,
        run.backend,
        run.folder,
        run.fetchedCount,
        run.savedCount,
        run.skippedCount,
        run.estimatedCostUsd,
        JSON.stringify(run.clipIds),
        run.status,
        run.error,
        createdAt,
      );
    return { ...run, id, createdAt };
  }

  listBookmarkSyncRuns(limit = 20): BookmarkSyncRunRecord[] {
    const sql = isRewindIndexesEnabled()
      ? "select * from bookmark_sync_runs order by created_at desc limit ?"
      : "select * from bookmark_sync_runs not indexed order by created_at desc limit ?";
    const rows = this.sqlite.prepare(sql).all(Math.max(1, Math.min(limit, 100)));
    return rows.map((r) => {
      let clipIds: string[] = [];
      try {
        const parsed = JSON.parse(String(r.clip_ids_json ?? "[]"));
        if (Array.isArray(parsed)) clipIds = parsed.filter((x): x is string => typeof x === "string");
      } catch {
        clipIds = [];
      }
      const backendRaw = String(r.backend);
      const backend: BookmarkSyncRunRecord["backend"] =
        backendRaw === "fxtwitter" || backendRaw === "x_api_v2" || backendRaw === "local_cli" ? backendRaw : "none";
      const statusRaw = String(r.status);
      const status: BookmarkSyncRunRecord["status"] =
        statusRaw === "ok" || statusRaw === "partial" ? statusRaw : "error";
      return {
        id: String(r.id),
        backend,
        folder: r.folder ? String(r.folder) : null,
        fetchedCount: Number(r.fetched_count ?? 0),
        savedCount: Number(r.saved_count ?? 0),
        skippedCount: Number(r.skipped_count ?? 0),
        estimatedCostUsd: Number(r.estimated_cost_usd ?? 0),
        clipIds,
        status,
        error: r.error ? String(r.error) : null,
        createdAt: String(r.created_at),
      };
    });
  }

  createPairingCode(deviceName = "iPhone", ttlSeconds = 300): { code: string; expiresAt: number } {
    const code = randomBytes(12).toString("base64url").toUpperCase().replace(/[^A-Z0-9]/g, "").slice(0, 12);
    const formatted = `${code.slice(0, 4)}-${code.slice(4, 8)}-${code.slice(8, 12)}`;
    const expiresAt = Math.floor(Date.now() / 1000) + ttlSeconds;
    this.sqlite
      .prepare("insert into pairing_codes (code_hash, device_name, expires_at, used_at) values (?, ?, ?, null)")
      .run(sha256Hex(formatted), deviceName.trim() || "iPhone", expiresAt);
    return { code: formatted, expiresAt };
  }

  exchangePairingCode(rawCode: string, deviceNameOverride?: string): { deviceId: string; deviceName: string; bearerToken: string } | null {
    const normalized = rawCode.trim().toUpperCase();
    const nowSec = Math.floor(Date.now() / 1000);
    const hash = sha256Hex(normalized);
    const row = this.sqlite
      .prepare("select code_hash, device_name, expires_at, used_at from pairing_codes where code_hash = ?")
      .get(hash);
    if (!row) return null;
    if (row.used_at !== null && row.used_at !== undefined) return null;
    if (Number(row.expires_at) < nowSec) return null;

    const updated = this.sqlite
      .prepare("update pairing_codes set used_at = ? where code_hash = ? and used_at is null")
      .run(nowSec, hash);
    if (updated.changes !== 1) return null;

    const deviceId = `dev-${randomUUID().slice(0, 10)}`;
    const deviceName = deviceNameOverride?.trim() || String(row.device_name || "iPhone");
    const bearerToken = `cr_mob_${randomBytes(32).toString("hex")}`;
    this.sqlite
      .prepare(
        `insert into mobile_devices (device_id, name, token_hash, created_at, last_seen_at, revoked_at)
         values (?, ?, ?, ?, null, null)`,
      )
      .run(deviceId, deviceName, sha256Hex(bearerToken), new Date().toISOString());

    return { deviceId, deviceName, bearerToken };
  }

  verifyMobileToken(bearerToken: string): MobileDeviceRecord | null {
    const trimmed = bearerToken.trim();
    if (!trimmed.startsWith("cr_mob_") || trimmed.length < 32) return null;
    const hash = sha256Hex(trimmed);
    const row = this.sqlite
      .prepare("select device_id, name, created_at, last_seen_at, revoked_at from mobile_devices where token_hash = ?")
      .get(hash);
    if (!row || row.revoked_at) return null;
    const now = new Date().toISOString();
    this.sqlite.prepare("update mobile_devices set last_seen_at = ? where device_id = ?").run(now, String(row.device_id));
    return {
      deviceId: String(row.device_id),
      name: String(row.name),
      createdAt: String(row.created_at),
      lastSeenAt: now,
      revokedAt: null,
    };
  }

  listDevices(): MobileDeviceRecord[] {
    const rows = this.sqlite
      .prepare("select device_id, name, created_at, last_seen_at, revoked_at from mobile_devices order by created_at desc")
      .all();
    return rows.map((r) => ({
      deviceId: String(r.device_id),
      name: String(r.name),
      createdAt: String(r.created_at),
      lastSeenAt: r.last_seen_at ? String(r.last_seen_at) : null,
      revokedAt: r.revoked_at ? String(r.revoked_at) : null,
    }));
  }

  revokeDevice(deviceId: string): boolean {
    const res = this.sqlite
      .prepare("update mobile_devices set revoked_at = ? where device_id = ? and revoked_at is null")
      .run(new Date().toISOString(), deviceId);
    return res.changes === 1;
  }

  getSetting(key: string): string | null {
    const row = this.sqlite.prepare("select value from kv_settings where key = ?").get(key);
    return row ? String(row.value) : null;
  }

  setSetting(key: string, value: string): void {
    this.sqlite
      .prepare("insert or replace into kv_settings (key, value) values (?, ?)")
      .run(key, value);
  }
}
