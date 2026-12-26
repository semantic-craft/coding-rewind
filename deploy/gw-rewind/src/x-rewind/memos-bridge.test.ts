import assert from "node:assert/strict";
import { it } from "node:test";
import { MemosBridge, TemporaryMemosReadError } from "./memos-bridge.js";
import type { RewindClip } from "./types.js";

const date = "2026-01-01T00:00:00Z";
const body = "  科研摘录\r\n#source/x\n\t原文  \n";

function clip(id: string, createTime = date, tags = "#rewind/ready #source/Web #project/lab") {
  return { name: `memos/${id}`, createTime, content: `${tags}\n\n> **Title:** Study\n\n${body}` };
}

function history(page: (n: number) => Record<string, unknown> | Response, comments = false) {
  const tokens: (string | null)[] = [];
  let pageNumber = 0;
  const bridge = new MemosBridge({
    baseUrl: "http://127.0.0.1",
    token: "fixture",
    fetchFn: async (input, init) => {
      const url = new URL(String(input));
      assert.equal(init?.method, "GET");
      assert.equal(url.pathname, comments ? "/api/memos/a%2Fb/comments" : "/api/memos");
      assert.equal(url.searchParams.get("pageSize"), comments ? "50" : "100");
      tokens.push(url.searchParams.get("pageToken"));
      if (!url.searchParams.has("pageToken")) pageNumber = 0;
      const response = page(++pageNumber);
      return response instanceof Response ? response : Response.json(response);
    },
  });
  return { bridge, tokens };
}

it("finds the only project on page 31 after short and empty pages", async () => {
  const { bridge, tokens } = history(n => n === 31
    ? { memos: [{ content: "#rewind/place #project/lab" }] }
    : { memos: n % 2 ? [clip("other")] : [], nextPageToken: `+/=${n}` });
  assert.deepEqual((await bridge.listActivePlaces()).map(p => p.place), ["project/lab"]);
  assert.deepEqual(tokens, [null, ...Array.from({ length: 30 }, (_, i) => `+/=${i + 1}`)]);
});

it("keeps the first active entry per place and sorts by place", async () => {
  const place = (slug: string, title: string, status = "active") => ({
    content: `#rewind/place #project/${slug}\n> **Title:** ${title}\n> **Status:** ${status}`,
  });
  const { bridge } = history(n => n === 1
    ? { memos: [place("z", "First"), place("old", "Old", "archived")], nextPageToken: "b" }
    : { memos: [place("z", "Duplicate"), place("a", "Next")] });
  assert.deepEqual((await bridge.listActivePlaces()).map(p => p.title), ["Next", "First"]);
});

it("finds the only research clip on page 41 and preserves the exact body", async () => {
  const { bridge, tokens } = history(n => n === 41
    ? { memos: [clip("research")], nextPageToken: "" }
    : { memos: [{ content: "#rewind/ready\n\nother" }], nextPageToken: String(n) });
  const clips = await bridge.listClips({ query: " 科研摘录 ", limit: 1 });
  assert.deepEqual(clips.map(c => [c.id, c.serverId, c.verbatimBody]), [["research", "research", body]]);
  assert.equal(tokens.length, 41);
});

it("applies filters before the global limit and keeps distinct equal-time IDs in encounter order", async () => {
  const later = "2026-02-01T00:00:00Z";
  const first = [
    clip("z"),
    clip("x", later, "#rewind/ready #source/x #project/lab"),
    clip("archived", later, "#rewind/synthesized #source/web #project/lab"),
  ];
  const second = [
    clip("z"), clip("a"), clip("b"), clip("latest", later),
    clip("pending", later, "#rewind/pending #source/web #project/lab"),
    clip("other", later, "#rewind/ready #source/web #project/other"),
    clip("loose", later, "#rewind/ready #source/web"),
  ];
  const { bridge } = history(n => n === 1 ? { memos: first, nextPageToken: "b" } : { memos: second });
  const filters = { source: " WEB ", place: "#Project/Lab", query: " STUDY " };
  const ids = (clips: RewindClip[]) => clips.map(c => c.id);
  assert.deepEqual(ids(await bridge.listClips({ ...filters, status: "ready", limit: 3 })), ["latest", "z", "a"]);
  assert.deepEqual(ids(await bridge.listClips(filters)), ["latest", "pending", "z", "a", "b"]);
  assert.deepEqual(ids(await bridge.listClips({ unplaced: true })), ["loose"]);
  assert.deepEqual(ids(await bridge.listClips({ status: "synthesized" })), ["archived"]);
  assert.deepEqual(ids(await bridge.listClips({ ...filters, status: "all", limit: 0 })), ["archived"]);
});

it("retains the default and maximum limits across full pages", async () => {
  const { bridge } = history(n => ({
    memos: Array.from({ length: 100 }, (_, i) => clip(`${n}-${i}`)),
    nextPageToken: n < 3 ? String(n) : "",
  }));
  assert.equal((await bridge.listClips()).length, 50);
  assert.equal((await bridge.listClips({ limit: 999 })).length, 200);
});

it("follows both comment envelopes past page 20 and sorts notes oldest first", async () => {
  const note = (id: string, createTime = date) => ({
    name: `memos/${id}`, createTime, content: "<!-- rewind-note-v1 -->\n\ntext",
  });
  const { bridge, tokens } = history(n => n === 21
    ? { comments: [note("one"), note("two", "2025-01-01T00:00:00Z")] }
    : { memos: n === 1 ? [note("one")] : [], nextPageToken: String(n) }, true);
  assert.deepEqual((await bridge.listNotes("a/b")).map(note => note.id), ["two", "one"]);
  assert.equal(tokens.length, 21);
});

for (const method of ["listActivePlaces", "listClips", "listNotes"] as const) {
  it(`${method} rejects repeated or cycling cursors and mid-scan HTTP errors`, async () => {
    for (const { next, error, requests } of [
      { next: ["a", "a"], error: /Repeated Memos nextPageToken/, requests: 2 },
      { next: ["a", "b", "a"], error: /Repeated Memos nextPageToken/, requests: 3 },
      { next: ["a", "b"], error: TemporaryMemosReadError, requests: 3 },
    ]) {
      const { bridge, tokens } = history(n => n > next.length
        ? new Response("unavailable", { status: 503 })
        : { memos: [clip("partial")], nextPageToken: next[n - 1] }, method === "listNotes");
      const read = method === "listNotes" ? bridge.listNotes("a/b") : bridge[method]();
      await assert.rejects(read, error);
      assert.equal(tokens.length, requests);
    }
  });
}

it("rejects malformed page data instead of reporting a complete scan", async () => {
  await assert.rejects(history(() => ({ memos: {} })).bridge.listClips(), /Invalid Memos page/);
  await assert.rejects(history(() => ({ nextPageToken: 1 })).bridge.listActivePlaces(), /Invalid Memos nextPageToken/);
});

it("fails explicitly if the server never ends pagination, even with fresh tokens", async () => {
  const { bridge, tokens } = history(n => {
    assert.ok(n <= 10_000, "unbounded page requests");
    return { memos: [], nextPageToken: String(n) };
  });
  await assert.rejects(bridge.listClips(), /Memos pagination limit/);
  assert.equal(tokens.length, 10_000);
});
