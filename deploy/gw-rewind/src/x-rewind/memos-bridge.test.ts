import assert from "node:assert/strict";
import { it } from "node:test";
import {
  buildClipMemoContent,
  formatExtractedWebArticleAsVerbatimMarkdown,
  MemosBridge,
  parseClipMemoContent,
  rewriteClipMetadataPreservingBody,
  TemporaryMemosReadError,
} from "./memos-bridge.js";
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
  const read = (bridge: MemosBridge) => method === "listNotes" ? bridge.listNotes("a/b") : bridge[method]();
  const firstMemo = {
    listActivePlaces: { content: "#rewind/place #project/lab" },
    listClips: clip("partial"),
    listNotes: { name: "memos/note", content: "<!-- rewind-note-v1 -->\n\ntext" },
  }[method];
  const firstPage = { memos: [firstMemo], nextPageToken: "b" };

  for (const invalid of [[], null, "invalid"]) {
    it(`${method} rejects HTTP 200 with ${JSON.stringify(invalid)} on page two`, async () => {
      const { bridge, tokens } = history(n => n === 1 ? firstPage : Response.json(invalid), method === "listNotes");
      await assert.rejects(read(bridge), /Invalid Memos page/);
      assert.deepEqual(tokens, [null, "b"]);
    });
  }

  it(`${method} accepts an empty final page with omitted or empty lists`, async () => {
    for (const empty of [{}, { memos: [], nextPageToken: "" }]) {
      const { bridge, tokens } = history(n => n === 1 ? firstPage : empty, method === "listNotes");
      assert.equal((await read(bridge)).length, 1);
      assert.deepEqual(tokens, [null, "b"]);
    }
  });

  it(`${method} rejects repeated or cycling cursors and mid-scan HTTP errors`, async () => {
    for (const { next, error, requests } of [
      { next: ["a", "a"], error: /Repeated Memos nextPageToken/, requests: 2 },
      { next: ["a", "b", "a"], error: /Repeated Memos nextPageToken/, requests: 3 },
      { next: ["a", "b"], error: TemporaryMemosReadError, requests: 3 },
    ]) {
      const { bridge, tokens } = history(n => n > next.length
        ? new Response("unavailable", { status: 503 })
        : { memos: [firstMemo], nextPageToken: next[n - 1] }, method === "listNotes");
      await assert.rejects(read(bridge), error);
      assert.equal(tokens.length, requests);
    }
  });
}

it("keeps the appendNote fallback for a non-object success response", async () => {
  const bridge = new MemosBridge({
    baseUrl: "http://127.0.0.1",
    token: "fixture",
    fetchFn: async () => Response.json(null),
  });
  assert.equal((await bridge.appendNote("clip", "note")).content, "note");
});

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

it("keeps the receipt lookup bound when comment cursors never end", async () => {
  const { bridge, tokens } = history(n => {
    assert.ok(n <= 1_000, "unbounded comment requests");
    return { comments: [], nextPageToken: String(n) };
  }, true);
  await assert.rejects(bridge.listNotes("a/b"), /Memos pagination limit/);
  assert.equal(tokens.length, 1_000);
});

it("keeps roles out of clip tags and preserves the existing role once across rewrites", async () => {
  const memo = clip("r", date, "#rewind/ready #source/web #role/claim #reading");
  const { bridge } = history(() => ({ memos: [memo] }));
  assert.deepEqual((await bridge.listClips())[0]?.tags, ["reading"]);
  const rewritten = rewriteClipMetadataPreservingBody(memo.content, { title: "Edited" });
  assert.deepEqual(parseClipMemoContent(rewritten)?.tagTokens, ["#rewind/ready", "#source/web", "#role/claim", "#reading"]);
  const updated = rewriteClipMetadataPreservingBody(rewritten, {
    addTags: ["role/evidence", "#Role/Claim", "kept"],
    removeTags: ["role/claim", "reading"],
  });
  const parsed = parseClipMemoContent(updated)!;
  assert.deepEqual(parsed.tagTokens, ["#rewind/ready", "#source/web", "#role/claim", "#kept"]);
  assert.deepEqual(parsed.customTags, ["kept"]);
  assert.equal(parsed.verbatimBody, body);
});

const wiki = "https://en.wikipedia.org/wiki/Swift_(programming_language)";
const source = { memoId: "web-1", sourceTitle: "[译] Swift", sourceUrl: wiki, verbatimBody: body };

it("rejects custom role tags during creation and metadata updates", () => {
  const content = buildClipMemoContent({ ...source, tags: ["#ROLE/claim"] }, date);
  assert.doesNotMatch(content, /#role\//i);
  assert.doesNotMatch(rewriteClipMetadataPreservingBody(content, { addTags: ["role/evidence"] }), /#role\//i);
});

it("keeps square brackets and parentheses inside the Source link safe", () => {
  const content = buildClipMemoContent(source, date);
  const parsed = parseClipMemoContent(content)!;
  assert.equal(parsed.sourceTitle, "［译］ Swift");
  assert.equal(parsed.sourceUrl, "https://en.wikipedia.org/wiki/Swift_%28programming_language%29");
  assert.equal(decodeURI(parsed.sourceUrl), wiki);
  assert.equal(parsed.verbatimBody, body);
});

it("reads legacy Source links with parentheses with or without a timestamp", () => {
  for (const suffix of ["", " · " + date]) {
    const content = `#rewind/ready #source/web\n\n> **Source:** [Swift](${wiki})${suffix}\n\n${body}`;
    assert.equal(parseClipMemoContent(content)?.sourceUrl, wiki);
  }
});

for (const sourcePlatform of ["web", "wechat"] as const) {
  it(`keeps an existing ${sourcePlatform} article heading before metadata`, () => {
    const markdown = formatExtractedWebArticleAsVerbatimMarkdown({
      sourcePlatform, url: wiki, title: "Fallback", siteName: "Wiki", accountName: "Wiki",
      markdown: "# Swift\n\n    code\n\n## History", media: [], externalUrls: [],
      backendUsed: "defuddle", completeness: "full", warnings: [],
    });
    const label = sourcePlatform === "web" ? "来源" : "公众号";
    assert.equal(markdown, `# Swift\n\n> ${label}：Wiki\n\n    code\n\n## History`);
  });
}
