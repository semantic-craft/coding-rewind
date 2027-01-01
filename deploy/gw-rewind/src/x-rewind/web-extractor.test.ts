import assert from "node:assert/strict";
import { mkdtempSync, rmSync } from "node:fs";
import { createServer as createHttpServer } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, it } from "node:test";
import { defaultGwRewindConfig } from "../config-schema.js";
import type { ServerConfig } from "../config.js";
import { createServer } from "../server.js";
import { buildClipMemoContent, formatExtractedWebArticleAsVerbatimMarkdown, parseClipMemoContent } from "./memos-bridge.js";
import { RelevanceAnalyzer } from "./relevance-analyzer.js";
import {
  assertSafePublicUrl,
  extractFirstXUrlFromText,
  followRedirectsSafely,
  isPrivateOrReservedIp,
  normalizeWebOrWeChatUrl,
  resolveIngestTarget,
  validateIngestInputSync,
  XUrlValidationError,
} from "./url-normalizer.js";
import {
  detectWeChatUnavailableReason,
  extractWebArticle,
} from "./web-extractor.js";

const SAMPLE_WECHAT_HTML = `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8" />
  <meta property="og:title" content="深入拆解 Agent 记忆架构" />
  <meta property="og:image" content="http://mmbiz.qpic.cn/mmbiz_jpg/cover123/640?wx_fmt=jpeg" />
  <meta name="author" content="编辑部" />
  <script>
    var msg_title = '深入拆解 Agent 记忆架构';
    var nickname = htmlDecode("工程前线");
    var ct = "1798714521";
  </script>
</head>
<body>
  <h1 id="activity-name">深入拆解 Agent 记忆架构</h1>
  <a id="js_name">工程前线</a>
  <div id="js_content" style="visibility: hidden; opacity: 0;">
    <p>第一段讨论了长程上下文压缩与 Memos 单一事实源的设计取舍，避免多端状态分裂。</p>
    <p><img data-src="http://mmbiz.qpic.cn/mmbiz_png/diagram456/640?wx_fmt=png" alt="架构图" /></p>
    <section class="code-snippet__fix">
      <ul class="code-snippet__line-index"><li>1</li><li>2</li></ul>
      <pre data-lang="typescript"><code>const a = 1;</code><code>const b = a + 2;</code></pre>
    </section>
    <p>参考项目 <a href="https://github.com/kepano/defuddle">kepano/defuddle</a> 进行无损正文提取。</p>
    <div id="js_pc_qr_code">扫码关注公众号</div>
  </div>
</body>
</html>`;

const SAMPLE_WECHAT_CAPTCHA_HTML = `<!doctype html>
<html><head><title>验证</title></head>
<body><div class="weui-msg">环境异常，当前环境异常，完成验证后即可继续访问 wappoc_appmsgcaptcha</div></body>
</html>`;

const SAMPLE_WEB_HTML = `<!doctype html>
<html lang="en">
<head>
  <title>Clean Web Extraction</title>
  <meta name="author" content="Jane Doe" />
  <meta property="og:site_name" content="Systems Blog" />
</head>
<body>
  <nav>Home | About | Login</nav>
  <article>
    <h1>Clean Web Extraction</h1>
    <p>Modern reading pipelines extract article prose without navigation chrome, preserving semantic headings and inline links.</p>
    <p>When server-side HTML fails due to anti-bot gates, cascading cleanly to Firecrawl or Jina prevents silent data loss.</p>
  </article>
  <footer>Copyright 2026</footer>
</body>
</html>`;

describe("WeChat & generic web URL normalization", () => {
  it("strips WeChat tracking parameters and derives deterministic wx- memo IDs", () => {
    const a = normalizeWebOrWeChatUrl(
      "文章标题 https://mp.weixin.qq.com/s/zdEoY7Kdywa80P4A9JsY3w?chksm=abc&mpshare=1&scene=1#rd",
    );
    const b = normalizeWebOrWeChatUrl("http://mp.weixin.qq.com/s/zdEoY7Kdywa80P4A9JsY3w");
    assert.equal(a.sourcePlatform, "wechat");
    assert.equal(a.canonicalUrl, "https://mp.weixin.qq.com/s/zdEoY7Kdywa80P4A9JsY3w");
    assert.equal(a.canonicalUrl, b.canonicalUrl);
    assert.equal(a.memoId, b.memoId);
    assert.match(a.memoId, /^wx-[0-9a-f]{16}$/);

    const longUrl = normalizeWebOrWeChatUrl(
      "https://mp.weixin.qq.com/s?__biz=MzA1&mid=2650&idx=1&sn=abcd&chksm=999&scene=21#wechat_redirect",
    );
    assert.equal(longUrl.sourcePlatform, "wechat");
    assert.equal(longUrl.canonicalUrl, "https://mp.weixin.qq.com/s?__biz=MzA1&mid=2650&idx=1&sn=abcd");
  });

  it("strips utm tracking parameters on generic web URLs and validates synchronously", () => {
    const web = normalizeWebOrWeChatUrl("https://example.com/posts/ios?utm_source=x&utm_medium=social&id=42#top");
    assert.equal(web.sourcePlatform, "web");
    assert.equal(web.canonicalUrl, "https://example.com/posts/ios?id=42");
    assert.match(web.memoId, /^web-[0-9a-f]{16}$/);

    assert.deepEqual(validateIngestInputSync("https://mp.weixin.qq.com/s/zdEoY7Kdywa80P4A9JsY3w"), {
      ok: true,
      sourceHint: "wechat",
    });
    assert.deepEqual(validateIngestInputSync("https://x.com/jack/status/20"), {
      ok: true,
      sourceHint: "x",
    });
    assert.equal(validateIngestInputSync("http://127.0.0.1:5230/api/memos").ok, false);
    assert.equal(validateIngestInputSync("just plain text without a url").ok, false);
  });

  it("routes t.co links pointing to WeChat articles to wechat sourcePlatform", async () => {
    const target = await resolveIngestTarget("https://t.co/wxshort", async (input) => {
      if (String(input) === "https://t.co/wxshort") {
        return new Response(null, {
          status: 302,
          headers: { location: "https://mp.weixin.qq.com/s/zdEoY7Kdywa80P4A9JsY3w?scene=1" },
        });
      }
      return new Response(null, { status: 200 });
    });
    assert.equal(target.sourcePlatform, "wechat");
    assert.equal(target.canonicalUrl, "https://mp.weixin.qq.com/s/zdEoY7Kdywa80P4A9JsY3w");
  });
});

describe("WeChat & web extractor cascade", () => {
  it("extracts WeChat #js_content metadata, lazy data-src images, and code blocks via defuddle", async () => {
    const target = normalizeWebOrWeChatUrl("https://mp.weixin.qq.com/s/zdEoY7Kdywa80P4A9JsY3w");
    const article = await extractWebArticle(
      target,
      {},
      {
        fetchFn: async () => new Response(SAMPLE_WECHAT_HTML, {
          status: 200,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        }),
      },
    );

    assert.equal(article.sourcePlatform, "wechat");
    assert.equal(article.backendUsed, "defuddle");
    assert.equal(article.title, "深入拆解 Agent 记忆架构");
    assert.equal(article.accountName, "工程前线");
    assert.equal(article.authorName, "编辑部");
    assert.ok(article.publishedAt?.startsWith("2026-12-31T"));
    assert.equal(article.coverImageUrl, "https://mmbiz.qpic.cn/mmbiz_jpg/cover123/640?wx_fmt=jpeg");
    assert.match(article.markdown, /Memos 单一事实源/);
    assert.match(article.markdown, /https:\/\/mmbiz\.qpic\.cn\/mmbiz_png\/diagram456\/640\?wx_fmt=png/);
    assert.match(article.markdown, /const a = 1;\nconst b = a \+ 2;/);
    assert.doesNotMatch(article.markdown, /扫码关注公众号/);

    const formatted = formatExtractedWebArticleAsVerbatimMarkdown(article);
    assert.ok(formatted.startsWith("# 深入拆解 Agent 记忆架构"));
    assert.match(formatted, /公众号：工程前线/);
  });

  it("detects WeChat captcha/deleted pages, cascades to Firecrawl, and refuses to store captcha garbage", async () => {
    assert.ok(detectWeChatUnavailableReason(SAMPLE_WECHAT_CAPTCHA_HTML));
    assert.ok(detectWeChatUnavailableReason("<div>该内容已被发布者删除</div>"));

    const target = normalizeWebOrWeChatUrl("https://mp.weixin.qq.com/s/captchaCase123");
    let firecrawlCalled = false;
    const recovered = await extractWebArticle(
      target,
      {},
      {
        firecrawlBaseUrl: "https://api.firecrawl.dev",
        firecrawlApiKey: "fc-test-token",
        fetchFn: async (input) => {
          const url = String(input);
          if (url.startsWith("https://mp.weixin.qq.com/")) {
            return new Response(SAMPLE_WECHAT_CAPTCHA_HTML, {
              status: 200,
              headers: { "Content-Type": "text/html; charset=utf-8" },
            });
          }
          if (url === "https://api.firecrawl.dev/v2/scrape") {
            firecrawlCalled = true;
            return Response.json({
              success: true,
              data: {
                markdown: "这是通过 Firecrawl 云端兜底抓取到的完整公众号文章正文内容，足够长且无验证码提示。",
                metadata: { title: "云端兜底标题", ogSiteName: "技术周刊" },
              },
            });
          }
          return new Response("not found", { status: 404 });
        },
      },
    );
    assert.equal(firecrawlCalled, true);
    assert.equal(recovered.backendUsed, "firecrawl");
    assert.equal(recovered.title, "云端兜底标题");

    await assert.rejects(
      () => extractWebArticle(
        target,
        {},
        {
          fetchFn: async () => new Response(SAMPLE_WECHAT_CAPTCHA_HTML, {
            status: 200,
            headers: { "Content-Type": "text/html" },
          }),
        },
      ),
      /verification/i,
    );
  });

  it("extracts generic web articles via defuddle and blocks redirects to private hosts", async () => {
    const target = normalizeWebOrWeChatUrl("https://blog.example.com/clean-web");
    const article = await extractWebArticle(
      target,
      {},
      {
        fetchFn: async () => new Response(SAMPLE_WEB_HTML, {
          status: 200,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        }),
      },
    );
    assert.equal(article.sourcePlatform, "web");
    assert.equal(article.backendUsed, "defuddle");
    assert.equal(article.title, "Clean Web Extraction");
    assert.match(article.markdown, /Modern reading pipelines/);

    const ssrfTarget = normalizeWebOrWeChatUrl("https://redirect.example.com/evil");
    await assert.rejects(
      () => extractWebArticle(
        ssrfTarget,
        {},
        {
          fetchFn: async () => new Response(null, {
            status: 302,
            headers: { location: "http://127.0.0.1:5230/api/memos" },
          }),
        },
      ),
      /Blocked private or internal host/,
    );
  });
});

describe("Memos & Mobile API end-to-end WeChat ingest", () => {
  it("tags WeChat clips with #source/wechat and #wechat-inbox while preserving verbatim body", () => {
    const content = buildClipMemoContent({
      memoId: "wx-0123456789abcdef",
      sourcePlatform: "wechat",
      verbatimBody: "# 深入拆解\n\n原文第一段。",
      sourceTitle: "工程前线（微信公众号）",
      sourceUrl: "https://mp.weixin.qq.com/s/zdEoY7Kdywa80P4A9JsY3w",
      title: "深入拆解 Agent 记忆架构",
      sessionTopic: "公众号 · 工程前线",
      contextSummary: "长程上下文与 Memos 设计",
      keywords: ["wechat", "agent"],
      ready: true,
    });
    const parsed = parseClipMemoContent(content);
    assert.ok(parsed);
    assert.equal(parsed.sourcePlatform, "wechat");
    assert.ok(parsed.customTags.includes("wechat-inbox"));
    assert.equal(parsed.verbatimBody, "# 深入拆解\n\n原文第一段。");
  });

  it("ingests a WeChat article via /api/mobile/v1/ingest, rejects invalid URLs synchronously, and honors kill switch", async () => {
    const dir = mkdtempSync(join(tmpdir(), "gw-wechat-e2e-"));
    const memos = new Map<string, { name: string; content: string; createTime: string; updateTime: string }>();
    const comments = new Map<string, Array<{ name: string; content: string; createTime: string }>>();

    const fetchFn: typeof fetch = async (input, init) => {
      const url = String(input);
      const method = init?.method ?? "GET";
      if (url === "https://short.example/rewind") {
        return Response.redirect("https://mp.weixin.qq.com/s/zdEoY7Kdywa80P4A9JsY3w?scene=1&chksm=xyz");
      }
      if (url.startsWith("https://mp.weixin.qq.com/")) {
        return new Response(SAMPLE_WECHAT_HTML, {
          status: 200,
          headers: { "Content-Type": "text/html; charset=utf-8" },
        });
      }
      if (url.startsWith("https://memos.invalid/api/memos")) {
        const u = new URL(url);
        const commentMatch = u.pathname.match(/^\/api\/memos\/([^/]+)\/comments$/);
        if (commentMatch) {
          const parentId = commentMatch[1]!;
          if (method === "GET") {
            return Response.json({ memos: comments.get(parentId) ?? [] });
          }
          const body = JSON.parse(String(init?.body ?? "{}")) as { content: string };
          const cid = u.searchParams.get("commentId") ?? `c-${Date.now()}`;
          const row = { name: `memos/${cid}`, content: body.content, createTime: new Date().toISOString() };
          comments.set(parentId, [...(comments.get(parentId) ?? []), row]);
          return Response.json(row);
        }
        if (u.pathname === "/api/memos") {
          if (method === "GET") {
            return Response.json({ memos: Array.from(memos.values()) });
          }
          const memoId = u.searchParams.get("memoId")!;
          const body = JSON.parse(String(init?.body ?? "{}")) as { content: string };
          const now = new Date().toISOString();
          const row = { name: `memos/${memoId}`, content: body.content, createTime: now, updateTime: now };
          memos.set(memoId, row);
          return Response.json(row);
        }
        const singleMatch = u.pathname.match(/^\/api\/memos\/([^/]+)$/);
        if (singleMatch) {
          const id = singleMatch[1]!;
          const row = memos.get(id);
          if (!row) return new Response("not found", { status: 404 });
          return Response.json(row);
        }
      }
      return new Response("unexpected url: " + url, { status: 404 });
    };

    const defaults = defaultGwRewindConfig();
    const serverCfg: ServerConfig = {
      configDir: dir,
      stateDir: dir,
      host: "127.0.0.1",
      port: 0,
      listenPort: 0,
      bindTailscale: false,
      alsoBindLoopback: true,
      bindRetrySeconds: 0,
      allowWildcardBind: false,
      allowedPeerIps: [],
      oauth: {
        ownerToken: "0123456789abcdef0123456789abcdef",
        accessTokenTtlSeconds: 3600,
        refreshTokenTtlSeconds: 86400,
        rotateRefreshTokens: false,
        refreshTokenGraceSeconds: 300,
        scopes: ["coding-rewind"],
        allowedResourceUrls: [],
        allowedRedirectHosts: ["gemini.google.com"],
      },
      allowedHosts: ["*"],
      publicBaseUrl: "http://127.0.0.1:0",
      logging: { ...defaults.logging, level: "silent", trustProxy: false },
      xRewind: {
        enabled: true,
        memosBaseUrl: "https://memos.invalid",
        memosToken: "fixture-token",
        xurlBin: "/nonexistent/xurl",
        twitterCliBin: "/nonexistent/twitter",
        opencliBin: "/nonexistent/opencli",
        fxtwitterBaseUrl: "https://api.fxtwitter.com",
        firecrawlBaseUrl: "https://api.firecrawl.dev",
        firecrawlApiKey: "",
        jinaBaseUrl: "",
        githubToken: "",
        aiBaseUrl: "",
        aiApiKey: "",
        aiModel: "qwen3.8-flash",
        reposCatalogPath: "",
        bookmarkAutoSyncDefault: false,
        bookmarkSyncIntervalMinutes: 30,
        bookmarkMaxPerRun: 50,
      },
    };

    const running = await createServer(serverCfg, {
      xRewindDeps: {
        fetchFn,
        execFileFn: async () => { throw new Error("no cli"); },
      },
    });
    const httpServer = createHttpServer(running.app);
    await new Promise<void>((resolve) => httpServer.listen(0, "127.0.0.1", resolve));
    const port = (httpServer.address() as AddressInfo).port;
    const base = `http://127.0.0.1:${port}`;
    const savedSwitch = process.env.CODING_REWIND_NO_GW_WEB_INGEST;

    try {
      const pairing = running.xRewind.jobs.createPairingCode("iPhone QA", 300);
      const pairRes = await fetch(`${base}/api/mobile/v1/pair/exchange`, {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ code: pairing.code, deviceName: "iPhone QA" }),
      });
      assert.equal(pairRes.status, 200);
      const { token } = (await pairRes.json()) as { token: string };
      const headers = { Authorization: `Bearer ${token}`, "Content-Type": "application/json" };

      // 1. Invalid & SSRF URLs are rejected synchronously with HTTP 400 (no false-success 202).
      delete process.env.CODING_REWIND_NO_GW_WEB_INGEST;
      for (const url of ["http://127.0.0.1:5230/api/memos", "https://x.com/karpathy"]) {
        const badRes = await fetch(`${base}/api/mobile/v1/ingest`, {
          method: "POST",
          headers,
          body: JSON.stringify({ url }),
        });
        assert.equal(badRes.status, 400, url);
      }

      // 2. Kill switch rejects non-X URLs synchronously without restarting the server.
      process.env.CODING_REWIND_NO_GW_WEB_INGEST = "1";
      const disabledRes = await fetch(`${base}/api/mobile/v1/ingest`, {
        method: "POST",
        headers,
        body: JSON.stringify({ url: "https://mp.weixin.qq.com/s/zdEoY7Kdywa80P4A9JsY3w" }),
      });
      assert.equal(disabledRes.status, 400);
      delete process.env.CODING_REWIND_NO_GW_WEB_INGEST;

      // Direct and redirected shares must land on the same memo.
      const expected = normalizeWebOrWeChatUrl("https://mp.weixin.qq.com/s/zdEoY7Kdywa80P4A9JsY3w");
      for (const url of [expected.canonicalUrl + "?scene=1", "https://short.example/rewind"]) {
        const okRes = await fetch(`${base}/api/mobile/v1/ingest`, {
          method: "POST",
          headers: { ...headers, "Idempotency-Key": `wx-idem-${url}` },
          body: JSON.stringify({
            url,
            userNote: "很好的架构拆解",
          }),
        });
        assert.equal(okRes.status, 202);
        const { job } = (await okRes.json()) as { job: { id: string } };

        let finalJob: { canonicalUrl?: string; status: string; clipId: string | null; backendUsed: string | null; error: string | null } = {
          status: "queued",
          clipId: null,
          backendUsed: null,
          error: null,
        };
        for (let i = 0; i < 40; i++) {
          const jr = await fetch(`${base}/api/mobile/v1/jobs/${job.id}`, { headers });
          const payload = (await jr.json()) as { job: typeof finalJob };
          finalJob = payload.job;
          if (finalJob.status === "completed" || finalJob.status === "failed") break;
          await new Promise((r) => setTimeout(r, 25));
        }
        assert.equal(finalJob.status, "completed", `Job failed: ${finalJob.error}`);
        assert.equal(finalJob.backendUsed, "defuddle");
        assert.equal(finalJob.clipId, expected.memoId);
        assert.equal(finalJob.canonicalUrl, expected.canonicalUrl);
      }
      assert.equal(memos.size, 1);
      assert.equal(parseClipMemoContent(memos.get(expected.memoId)!.content)?.sourceUrl, expected.canonicalUrl);

      // 4. Filter /api/mobile/v1/clips?source=wechat returns the saved article.
      const listRes = await fetch(`${base}/api/mobile/v1/clips?source=wechat`, { headers });
      assert.equal(listRes.status, 200);
      const { clips } = (await listRes.json()) as { clips: Array<{ id: string; sourcePlatform: string; title: string }> };
      assert.equal(clips.length, 1);
      assert.equal(clips[0]?.sourcePlatform, "wechat");
      assert.equal(clips[0]?.title, "深入拆解 Agent 记忆架构");
    } finally {
      if (savedSwitch === undefined) delete process.env.CODING_REWIND_NO_GW_WEB_INGEST;
      else process.env.CODING_REWIND_NO_GW_WEB_INGEST = savedSwitch;
      httpServer.close();
      await running.close();
      rmSync(dir, { recursive: true, force: true });
    }
  });
});

it("rejects private mapped addresses in literal and URL forms and the full IPv6 link-local range", () => {
  for (const ip of [
    "::ffff:127.0.0.1", "::ffff:7f00:1", "::ffff:a00:1", "::ffff:a9fe:a9fe", "::ffff:6440:1",
    "0:0:0:0:0:ffff:c0a8:1", "::ffff:ac10:1", "::ffff:c612:1", "fe80::1", "fe90::1", "fea0::1", "febf::1",
  ]) {
    assert.throws(() => assertSafePublicUrl(`https://[${ip}]/`), /Blocked/, ip);
    assert.ok(isPrivateOrReservedIp(ip), ip);
  }
  assert.doesNotThrow(() => assertSafePublicUrl("https://[::ffff:8.8.8.8]/"));
});

it("rejects userinfo and private hostnames with trailing dots", () => {
  for (const host of ["localhost.", "a.localhost..", "a.local.", "a.internal.", "a.ts.net.", "127.0.0.1.",
    "user@example.com", ":pass@example.com"]) {
    assert.throws(() => assertSafePublicUrl(`https://${host}/`), host);
  }
});

for (const ip of ["127.0.0.1", "100.100.100.200", "169.254.169.254", "::ffff:7f00:1"]) {
  for (const redirect of [false, true]) {
    it(`blocks mixed DNS answers containing ${ip} on the ${redirect ? "redirect" : "initial"} hop`, async () => {
      const target = normalizeWebOrWeChatUrl("https://short.example/link");
      const resolveHostIps = async (host: string) =>
        redirect && host === target.host ? ["8.8.8.8"] : ["8.8.8.8", ip];
      const calls: string[] = [];
      const fetchFn: typeof fetch = async input => {
        calls.push(String(input));
        return redirect && calls.length === 1
          ? Response.redirect("https://article.example/page")
          : new Response(SAMPLE_WEB_HTML);
      };
      for (const run of [
        () => extractWebArticle(target, {}, { fetchFn, resolveHostIps, jinaBaseUrl: "https://reader.example" }),
        () => followRedirectsSafely(target.canonicalUrl, fetchFn, 5, resolveHostIps),
      ]) {
        calls.length = 0;
        await assert.rejects(run(), /Blocked private or internal host/);
        assert.deepEqual(calls, redirect ? [target.canonicalUrl] : []);
      }
    });
  }
}

for (const preferBackend of ["jina", "firecrawl"] as const) {
  for (const failure of ["private", "unresolvable"]) {
    it(`rejects ${failure} targets before contacting explicitly selected ${preferBackend}`, async () => {
      const target = normalizeWebOrWeChatUrl("https://article.example/post");
      const calls: string[] = [];
      await assert.rejects(extractWebArticle(target, { preferBackend }, {
        firecrawlApiKey: "test",
        firecrawlBaseUrl: "https://scraper.example",
        jinaBaseUrl: "https://reader.example",
        resolveHostIps: async () => {
          if (failure === "private") return ["10.0.0.1"];
          throw new Error("DNS failure");
        },
        fetchFn: async input => {
          calls.push(String(input));
          return new Response(null, { status: 502 });
        },
      }), {
        name: "XUrlValidationError",
        message: failure === "private"
          ? "Blocked private or internal host: article.example"
          : "Could not resolve host: article.example",
      });
      assert.deepEqual(calls, []);
    });
  }
}

it("blocks a loopback DNS answer on the fifth redirect before fetching that destination", async () => {
  let calls = 0;
  const fetchFn: typeof fetch = async () => {
    calls++;
    return Response.redirect(calls === 5 ? "https://final.example/" : `https://short.example/${calls}`);
  };
  const resolveHostIps = async (host: string) => [host === "final.example" ? "127.0.0.1" : "8.8.8.8"];
  await assert.rejects(
    followRedirectsSafely("https://short.example/0", fetchFn, 5, resolveHostIps),
    /Blocked private or internal host: final\.example/,
  );
  assert.equal(calls, 5);
});

it("accepts a public destination at the redirect limit but rejects another redirect", async () => {
  const start = "https://short.example/";
  const end = "https://article.example/";
  const resolveHostIps = async () => ["8.8.8.8"];
  assert.equal(await followRedirectsSafely(start, async input =>
    String(input) === start ? Response.redirect(end) : new Response(null), 1, resolveHostIps), end);
  await assert.rejects(followRedirectsSafely(start, async () => Response.redirect(end), 1, resolveHostIps),
    /Too many redirects/);
});

it("rejects a redirect without a Location header", async () => {
  await assert.rejects(
    followRedirectsSafely("https://short.example/", async () => new Response(null, { status: 302 })),
    /Redirect without Location/,
  );
});

it("revalidates the host before retrying a rejected HEAD as GET", async () => {
  let checks = 0;
  let calls = 0;
  await assert.rejects(followRedirectsSafely("https://short.example/", async () => {
    calls++;
    return new Response(null, { status: 405 });
  }, 5, async () => [++checks === 1 ? "8.8.8.8" : "127.0.0.1"]), /Blocked/);
  assert.equal(calls, 1);
});

it("rejects X profiles as ingest targets and keeps short links out of web normalization", async () => {
  const profile = "https://x.com/karpathy";
  assert.deepEqual(validateIngestInputSync(profile), { ok: false, error: `Unsupported X URL path: ${profile}` });
  assert.equal(validateIngestInputSync(`Check ${profile}`).ok, false);
  assert.throws(() => normalizeWebOrWeChatUrl("https://t.co/short"), XUrlValidationError);
  await assert.rejects(resolveIngestTarget(profile), XUrlValidationError);
  await assert.rejects(resolveIngestTarget("https://t.co/short", async input =>
    String(input) === profile ? new Response(null) : Response.redirect(profile)), /Unsupported X URL path/);
});

it("skips an X profile before a web or WeChat URL and normalizes /s/ consistently", async () => {
  const wx = "https://mp.weixin.qq.com/s?__biz=abc&mid=123";
  for (const [url, sourceHint] of [[wx, "wechat"], ["https://blog.example/post", "web"]] as const) {
    const text = `Author https://x.com/karpathy article ${url}`;
    assert.equal(extractFirstXUrlFromText(text), null);
    assert.deepEqual(validateIngestInputSync(text), { ok: true, sourceHint });
    assert.equal((await resolveIngestTarget(text)).canonicalUrl, url);
  }
  const withSlash = normalizeWebOrWeChatUrl(wx.replace("/s?", "/s/?"));
  assert.equal(withSlash.canonicalUrl, wx);
  assert.equal(withSlash.memoId, normalizeWebOrWeChatUrl(wx).memoId);
});

it("reads array completions and limits streamed analyzer responses by bytes", async () => {
  const article = await extractWebArticle(normalizeWebOrWeChatUrl("https://blog.example/"), {}, {
    fetchFn: async () => new Response(SAMPLE_WEB_HTML),
  });
  const options = { aiBaseUrl: "https://ai.example", aiApiKey: "test", aiModel: "test" };
  const analyzer = new RelevanceAnalyzer({
    ...options,
    fetchFn: async () => Response.json({
      choices: [{ message: { content: [{ text: '{"title":"Result",' }, '"places":["project/unknown"]}'] } }],
    }),
  });
  const analysis = await analyzer.analyzeWebArticle(article, []);
  assert.equal(analysis.title, "Result");
  assert.equal(analysis.suggestedColor, "amber");
  assert.deepEqual(analysis.places, []);
  const large = new RelevanceAnalyzer({ ...options, fetchFn: async () => new Response("文".repeat(400_000)) });
  await assert.rejects(large.analyzeWebArticle(article, []), /exceeds limit/);
});

it("rejects oversized Firecrawl replies before JSON parsing including HTTP errors", async () => {
  for (const status of [200, 500]) {
    await assert.rejects(extractWebArticle(normalizeWebOrWeChatUrl("https://blog.example/"), {
      preferBackend: "firecrawl",
    }, {
      firecrawlApiKey: "test",
      fetchFn: async () => new Response("{}", { status, headers: { "content-length": "99999999" } }),
    }), /exceeds limit/);
  }
});

it("preserves balanced parentheses from shared text through the stored Source link", () => {
  const url = "https://en.wikipedia.org/wiki/Swift_(programming_language)";
  for (const share of [url, `Read [Swift](${url}).`]) {
    const target = normalizeWebOrWeChatUrl(share);
    assert.equal(target.canonicalUrl, url);
    const content = buildClipMemoContent({
      memoId: target.memoId, sourcePlatform: "web", sourceTitle: "[译] Swift",
      sourceUrl: target.canonicalUrl, verbatimBody: "Swift",
    });
    assert.equal(decodeURI(parseClipMemoContent(content)!.sourceUrl), url);
  }
});

it("does not hand an unresolved target to a fallback extractor", async () => {
  let calls = 0;
  const target = normalizeWebOrWeChatUrl("https://short.example/link");
  await assert.rejects(extractWebArticle(target, {}, {
    fetchFn: async () => { calls++; return new Response(SAMPLE_WEB_HTML); },
    resolveHostIps: async () => { throw new Error("DNS failure"); },
    jinaBaseUrl: "https://reader.example",
  }), /resolve/i);
  assert.equal(calls, 0);
});
