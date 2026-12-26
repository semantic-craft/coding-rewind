import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { it, type TestContext } from "node:test";
import { setImmediate } from "node:timers/promises";
import { openSqlite } from "../db/sqlite.js";
import { XRewindJobStore, RequestConflict } from "./job-store.js";
import { XRewindService } from "./service.js";
import { MemosBridge, buildClipMemoContent, buildNoteCommentContent } from "./memos-bridge.js";
import type { XRewindConfig } from "./types.js";

const config: XRewindConfig = {
  enabled: true, memosBaseUrl: "https://store.invalid", memosToken: "fixture",
  xurlBin: "", twitterCliBin: "", opencliBin: "", fxtwitterBaseUrl: "https://extract.invalid",
  firecrawlBaseUrl: "", firecrawlApiKey: "", jinaBaseUrl: "", githubToken: "",
  aiBaseUrl: "", aiApiKey: "", aiModel: "", reposCatalogPath: "", nowCatalogPath: "",
  bookmarkAutoSyncDefault: false, bookmarkSyncIntervalMinutes: 30, bookmarkMaxPerRun: 10,
};

const url = "https://x.com/test/status/12345";
const request = { url, userNote: "Test note", preferBackend: "fxtwitter", includeThread: false, expandLinks: false };
const receipt = { request: JSON.stringify(request), target: config.memosBaseUrl };

it("preserves the request through restart and rejects a changed destination or body", () => {
  const dir = mkdtempSync(join(tmpdir(), "ingest-store-"));
  let db = new XRewindJobStore(dir);
  try {
    const input = { idempotencyKey: "first", rawUrl: url, userNote: request.userNote, recovery: receipt };
    const { job } = db.createOrGetJob(input);
    db.close();
    db = new XRewindJobStore(dir);
    assert.equal(db.createOrGetJob(input).job.id, job.id);
    for (const change of [{ target: "https://other.invalid" }, { deviceId: "other" }, { request: "{}" }]) {
      assert.throws(() => db.createOrGetJob({ ...input, recovery: { ...receipt, ...change } }), RequestConflict);
    }
    db.claimNote(job.id, "x-12345", "n-test");
    assert.throws(() => db.claimNote(job.id, "x-12345", "n-test"));
    db.updateJob(job.id, { status: "completed" });
    assert.deepEqual(db.pendingIngests(), []);
    assert.equal(db.createOrGetJob(input).job.id, job.id);
  } finally {
    db.close();
    rmSync(dir, { recursive: true });
  }
});

it("reopens queued, running, memo-only and comment-dispatched jobs without duplicate writes", async () => {
  const dir = mkdtempSync(join(tmpdir(), "ingest-recovery-"));
  const memo = { name: "memos/x-12345", content: buildClipMemoContent({
    memoId: "x-12345", verbatimBody: "Original", sourceTitle: "Test", sourceUrl: url, ready: true,
  }) };
  const comments = new Map<string, { name: string; content: string }>();
  let writes = 0;
  const fetchFn: typeof fetch = async (input, init) => {
    const parsed = new URL(String(input));
    const method = init?.method ?? "GET";
    if (parsed.origin === config.fxtwitterBaseUrl) {
      return Response.json({ code: 200, tweet: { id: "12345", text: "Original", url,
        author: { screen_name: "test", name: "Test" }, created_at: "Mon Dec 21 10:00:00 +0000 2026" } });
    }
    assert.equal(parsed.origin, config.memosBaseUrl);
    if (parsed.pathname.endsWith("/comments")) {
      if (method === "GET") return Response.json({ memos: [...comments.values()] });
      const id = parsed.searchParams.get("commentId")!;
      assert.ok(!comments.has(id));
      writes++;
      comments.set(id, { name: "memos/" + id, content: JSON.parse(String(init?.body)).content });
      throw new Error("response lost after comment commit");
    }
    assert.equal(method, "GET");
    return Response.json(parsed.pathname.endsWith("/memos") ? { memos: [memo] } : memo);
  };
  const db = new XRewindJobStore(dir);
  const cases = new Map<string, boolean>();
  for (let i = 0; i < 20; i++) {
    for (const phase of ["queued", "running", "memo", "comment", "unknown", "changed"]) {
      const changed = phase === "changed";
      const { job } = db.createOrGetJob({ rawUrl: url, userNote: request.userNote, idempotencyKey: phase + i,
        recovery: changed ? { ...receipt, target: "https://old.invalid" } : receipt });
      if (phase !== "queued") db.updateJob(job.id, { status: "running" });
      if (phase === "comment" || phase === "unknown") {
        const id = "n-" + job.id;
        db.claimNote(job.id, "x-12345", id);
        if (phase === "comment") comments.set(id, {
          name: "memos/" + id, content: buildNoteCommentContent("Note", "QA", new Date().toISOString()),
        });
      }
      cases.set(job.id, phase !== "unknown" && !changed);
    }
  }
  db.close();
  const service = new XRewindService(config, dir, { fetchFn, execFileFn: async () => { throw new Error("no CLI"); } });
  const old = process.env.CODING_REWIND_NO_GW_REPLAY;
  try {
    process.env.CODING_REWIND_NO_GW_REPLAY = "1";
    await service.resumePendingIngests();
    assert.equal(service.jobs.pendingIngests().length, 120);
    delete process.env.CODING_REWIND_NO_GW_REPLAY;
    await service.resumePendingIngests();
    await service.resumePendingIngests();
    for (const [id, ok] of cases) {
      const job = service.jobs.getJob(id)!;
      assert.equal(job.status, ok ? "completed" : "failed", job.error ?? id);
      if (ok) assert.equal(job.clipId, "x-12345");
    }
    assert.equal(writes, 60);
    assert.equal(comments.size, 80);
    assert.deepEqual(service.jobs.pendingIngests(), []);
  } finally {
    if (old === undefined) delete process.env.CODING_REWIND_NO_GW_REPLAY;
    else process.env.CODING_REWIND_NO_GW_REPLAY = old;
    service.close();
    rmSync(dir, { recursive: true });
  }
});

it("reconciles a lost main memo response before sending a single comment", async () => {
  for (let i = 0; i < 20; i++) {
    const memoId = "x-12345";
    let memo: { name: string; content: string } | undefined;
    let note: { name: string; content: string } | undefined;
    let creates = 0;
    let claims = 0;
    let comments = 0;
    const fetchFn: typeof fetch = async (input, init) => {
      const path = new URL(String(input));
      if (path.pathname.endsWith("/comments")) {
        if (init?.method === "GET") return Response.json({ memos: note ? [note] : [] });
        comments++;
        note = { name: "memos/" + path.searchParams.get("commentId"), content: JSON.parse(String(init?.body)).content };
        return Response.json(note);
      }
      if (init?.method === "POST") {
        creates++;
        memo = { name: "memos/" + memoId, content: JSON.parse(String(init.body)).content };
        throw new Error("lost memo response");
      }
      return memo ? Response.json(memo) : new Response("", { status: 404 });
    };
    const bridge = new MemosBridge({ baseUrl: config.memosBaseUrl, token: "fixture", fetchFn });
    const { clip } = await bridge.saveXClip({
      memoId, sourceTitle: "Test", sourceUrl: url, verbatimBody: "Original",
      analysisNote: "Test note", receipt: { noteId: "n-ack", claim: () => { claims++; } },
    });
    assert.deepEqual([creates, claims, comments, clip.id, clip.notes[0].id], [1, 1, 1, memoId, "n-ack"]);
  }
});

// A single fake Memos instance survives fresh service processes. Capture the
// GET result before yielding so concurrent misses race without a timer or a
// barrier that would deadlock a correctly serialized implementation.
function ingestFixture(t: TestContext) {
  const dir = mkdtempSync(join(tmpdir(), "ingest-boundary-"));
  const memos = new Map<string, { name: string; content: string }>();
  const comments = new Map<string, { name: string; content: string }>();
  const writes: string[] = [];
  const extracts: string[] = [];
  const hooks = { onExtract() {}, afterCreate() {}, unavailable: false };
  const fetchFn: typeof fetch = async (input, init) => {
    const path = new URL(String(input));
    const method = init?.method ?? "GET";
    if (path.origin === config.fxtwitterBaseUrl) {
      const id = path.pathname.split("/").pop()!;
      extracts.push(id);
      hooks.onExtract();
      return Response.json({ code: 200, tweet: {
        id, text: "Original", url: "https://x.com/test/status/" + id,
        author: { screen_name: "test", name: "Test" }, created_at: "Mon Dec 21 10:00:00 +0000 2026",
      } });
    }
    assert.equal(path.origin, config.memosBaseUrl);
    if (method !== "GET") writes.push(method + " " + path.pathname);
    if (path.pathname.endsWith("/comments")) {
      if (method === "GET") {
        if (hooks.unavailable) return new Response("", { status: 503 });
        return Response.json({ memos: [...comments.values()] });
      }
      const id = path.searchParams.get("commentId")!;
      if (comments.has(id)) return new Response("", { status: 409 });
      const note = { name: "memos/" + id, content: JSON.parse(String(init?.body)).content };
      comments.set(id, note);
      return Response.json(note);
    }
    const id = path.searchParams.get("memoId") ?? path.pathname.split("/").pop()!;
    if (method === "GET") {
      if (path.pathname === "/api/memos") return Response.json({ memos: [...memos.values()] });
      const found = memos.get(id);
      await setImmediate();
      return found ? Response.json(found) : new Response("", { status: 404 });
    }
    if (method === "POST" && memos.has(id)) return new Response("", { status: 409 });
    const memo = { name: "memos/" + id, content: JSON.parse(String(init?.body)).content };
    memos.set(id, memo);
    if (method === "POST") hooks.afterCreate();
    return Response.json(memo);
  };
  const start = () => new XRewindService(config, dir, {
    fetchFn, execFileFn: async () => { throw new Error("no CLI"); },
  });
  let service = start();
  t.after(() => {
    service.close();
    rmSync(dir, { recursive: true });
  });
  function restart() {
    service.close();
    service = start();
    return service;
  }
  function queue(key: string, deviceId?: string) {
    const req = { ...request, preferBackend: "fxtwitter" as const, idempotencyKey: key,
      userNote: "Note " + key, places: ["project/" + key] };
    const { job } = service.jobs.createOrGetJob({
      rawUrl: req.url, userNote: req.userNote, idempotencyKey: key,
      recovery: { request: JSON.stringify(req), target: config.memosBaseUrl, deviceId },
    });
    return { job, req };
  }
  return { service, dir, memos, comments, writes, extracts, hooks, restart, queue };
}

it("retains both notes and projects when independent shares race to create one memo", async t => {
  const { queue, service, memos, comments, writes } = ingestFixture(t);
  const shares = [queue("first"), queue("second")];
  const jobs = await Promise.all(shares.map(({ job, req }) => service.processIngestJob(job.id, req, true)));
  assert.deepEqual(jobs.map(j => j.status), ["completed", "completed"]);
  assert.equal(memos.size, 1);
  assert.equal(writes.filter(w => w.endsWith("/comments")).length, 2);
  const clip = await service.memos.getClip("x-12345");
  assert.deepEqual(clip.places.sort(), ["project/first", "project/second"]);
  for (const { job, req } of shares) assert.ok(comments.get("n-" + job.id)?.content.includes(req.userNote));
});

it("keeps a dispatched comment after a 503, then reconciles on restart without another write", async t => {
  const { queue, service, memos, comments, hooks, restart, writes, extracts } = ingestFixture(t);
  const { job, req } = queue("outage");
  const id = "n-" + job.id;
  service.jobs.updateJob(job.id, { status: "running" });
  service.jobs.claimNote(job.id, "x-12345", id);
  memos.set("x-12345", { name: "memos/x-12345", content: buildClipMemoContent({
    memoId: "x-12345", sourceTitle: "Test", sourceUrl: url, verbatimBody: "Original", ready: true,
  }) });
  comments.set(id, { name: "memos/" + id, content: buildNoteCommentContent(req.userNote, "QA") });
  hooks.unavailable = true;
  const first = restart();
  await first.resumePendingIngests();
  assert.equal(first.jobs.getJob(job.id)?.status, "running");
  assert.equal(first.jobs.pendingIngests()[0]?.noteId, id);
  const next = restart();
  hooks.unavailable = false;
  await next.resumePendingIngests();
  assert.equal(next.jobs.getJob(job.id)?.status, "completed");
  assert.equal(next.jobs.getJob(job.id)?.clipId, "x-12345");
  assert.deepEqual(next.jobs.pendingIngests(), []);
  assert.deepEqual([writes, extracts], [[], []]);
});

for (const point of ["onExtract", "afterCreate"] as const) {
  it("stops subsequent writes when a paired device is revoked at " + point, async t => {
    const { service, queue, hooks, restart, writes } = ingestFixture(t);
    const code = service.jobs.createPairingCode();
    const device = service.jobs.exchangePairingCode(code.code)!;
    const { job } = queue("revoked", device.deviceId);
    const next = restart();
    let revoked = false;
    hooks[point] = () => { revoked = next.jobs.revokeDevice(device.deviceId); };
    await next.resumePendingIngests();
    assert.ok(revoked);
    assert.deepEqual(writes, point === "onExtract" ? [] : ["POST /api/memos"]);
    assert.equal(next.jobs.getJob(job.id)?.status, "failed");
  });
}

it("rejects a valid but substituted saved request before replaying it", async t => {
  const { service, queue, dir, restart, writes, extracts } = ingestFixture(t);
  const { job, req } = queue("original");
  service.jobs.updateJob(job.id, { status: "running" });
  const db = openSqlite(join(dir, "x-rewind.sqlite"));
  try {
    db.prepare("update ingest_receipts set request_json=? where job_id=?")
      .run(JSON.stringify({ ...req, url: "https://x.com/test/status/67890" }), job.id);
  } finally {
    db.close();
  }
  const next = restart();
  await next.resumePendingIngests();
  assert.deepEqual([extracts, writes], [[], []]);
  assert.equal(next.jobs.getJob(job.id)?.status, "failed");
  assert.equal(next.jobs.getJob(job.id)?.clipId, null);
});

it("automatically checks the original receipt after the live confirmation GET fails", async t => {
  const { service, queue, hooks, writes, extracts } = ingestFixture(t);
  const { job, req } = queue("live");
  hooks.unavailable = true;
  const first = await service.processIngestJob(job.id, req, true);
  assert.equal(first.status, "running");
  hooks.unavailable = false;
  const before = [...writes, ...extracts];
  for (let i = 0; i < 150 && service.jobs.getJob(job.id)?.status === "running"; i++) {
    await new Promise(resolve => setTimeout(resolve, 100));
  }
  assert.equal(service.jobs.getJob(job.id)?.status, "completed");
  assert.equal(writes.filter(w => w.endsWith("/comments")).length, 1);
  assert.deepEqual([...writes, ...extracts], before);
});

it("finds a late receipt beyond twenty pages and rejects a repeated page token", async () => {
  let repeat = false;
  const bridge = new MemosBridge({
    baseUrl: config.memosBaseUrl, token: "fixture",
    fetchFn: async input => {
      const page = Number(new URL(String(input)).searchParams.get("pageToken") || 1);
      return page === 21
        ? Response.json({ memos: [{ name: "memos/n-late", content: buildNoteCommentContent("Late", "QA") }] })
        : Response.json({ memos: [], nextPageToken: repeat ? "2" : String(page + 1) });
    },
  });
  assert.deepEqual((await bridge.listNotes("x-12345")).map(note => note.id), ["n-late"]);
  repeat = true;
  await assert.rejects(bridge.listNotes("x-12345"), /Repeated Memos/);
});
