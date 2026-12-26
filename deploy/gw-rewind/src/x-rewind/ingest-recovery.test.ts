import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { it } from "node:test";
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
