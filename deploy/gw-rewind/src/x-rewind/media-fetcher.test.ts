/// <reference lib="es2024.string" />
import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  collectPostImageCandidates,
  describeFetchedImages,
  fetchPostImages,
  normalizeXImageFetchUrl,
  type FetchedPostImageItem,
  type McpImageContentBlock,
} from "./media-fetcher.js";
import type { ExtractedXPost } from "./types.js";

const PNG_BYTES = Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d]);
const JPEG_BYTES = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46]);
const GIF89A_BYTES = Buffer.concat([Buffer.from("GIF89a", "ascii"), Buffer.from([0x01, 0x00, 0x01, 0x00])]);
const GIF87A_BYTES = Buffer.concat([Buffer.from("GIF87a", "ascii"), Buffer.from([0x01, 0x00, 0x01, 0x00])]);
const WEBP_BYTES = Buffer.concat([
  Buffer.from("RIFF", "ascii"),
  Buffer.from([0x10, 0x00, 0x00, 0x00]),
  Buffer.from("WEBP", "ascii"),
  Buffer.from("VP8 ", "ascii"),
]);

function makePost(overrides: Partial<ExtractedXPost> = {}): ExtractedXPost {
  return {
    id: "10001",
    url: "https://x.com/tester/status/10001",
    authorHandle: "tester",
    authorName: "Tester",
    text: "Sample post",
    thread: [],
    replies: [],
    media: [],
    externalUrls: [],
    expandedLinks: [],
    backendUsed: "fxtwitter",
    completeness: "full",
    warnings: [],
    ...overrides,
  };
}

function streamResponse(
  chunks: Uint8Array[],
  headers: Record<string, string>,
  status = 200,
): Response {
  const body = new ReadableStream<Uint8Array>({
    start(controller) {
      for (const chunk of chunks) {
        controller.enqueue(chunk);
      }
      controller.close();
    },
  });
  return new Response(body, { status, headers });
}

async function withImagesKillSwitch(
  value: string | undefined,
  run: () => Promise<void>,
): Promise<void> {
  const prev = process.env.CODING_REWIND_NO_GW_IMAGES;
  if (value === undefined) {
    delete process.env.CODING_REWIND_NO_GW_IMAGES;
  } else {
    process.env.CODING_REWIND_NO_GW_IMAGES = value;
  }
  try {
    await run();
  } finally {
    if (prev === undefined) {
      delete process.env.CODING_REWIND_NO_GW_IMAGES;
    } else {
      process.env.CODING_REWIND_NO_GW_IMAGES = prev;
    }
  }
}

describe("x-rewind media-fetcher", () => {
  it("selects and deduplicates candidates across photo, video/gif thumbnails, unknown media, and article cover", () => {
    const post = makePost({
      media: [
        { type: "photo", url: "https://pbs.twimg.com/media/photo1.jpg?name=orig", altText: "Architecture diagram" },
        { type: "photo", url: "https://pbs.twimg.com/media/photo1.jpg?name=large" },
        {
          type: "video",
          url: "https://video.twimg.com/ext_tw_video/1/pu/vid/clip.mp4",
          thumbnailUrl: "https://pbs.twimg.com/ext_tw_video_thumb/1/pu/img/thumb1.jpg",
          altText: "Video poster",
        },
        {
          type: "video",
          url: "https://video.twimg.com/ext_tw_video/2/pu/vid/no-thumb.mp4",
        },
        {
          type: "gif",
          url: "https://video.twimg.com/tweet_video/3.mp4",
          thumbnailUrl: "https://pbs.twimg.com/tweet_video_thumb/3.jpg",
        },
        { type: "unknown", url: "https://video.twimg.com/stream/4.m3u8?tag=12" },
        { type: "unknown", url: "https://video.twimg.com/stream/5.MP4" },
        { type: "unknown", url: "https://video.twimg.com/stream/6.mov" },
        { type: "unknown", url: "https://video.twimg.com/stream/7.webm" },
        {
          type: "unknown",
          url: "https://video.twimg.com/stream/8.mp4",
          thumbnailUrl: "https://pbs.twimg.com/media/unknown_thumb.png",
          altText: "Unknown thumb",
        },
        { type: "unknown", url: "https://pbs.twimg.com/media/unknown_img.webp" },
      ],
      article: {
        title: "Deep Dive",
        markdown: "Body",
        coverImageUrl: "https://pbs.twimg.com/media/cover.png",
      },
    });

    const candidates = collectPostImageCandidates(post);
    assert.deepEqual(candidates, [
      { sourceUrl: "https://pbs.twimg.com/media/photo1.jpg?name=orig", altText: "Architecture diagram" },
      { sourceUrl: "https://pbs.twimg.com/ext_tw_video_thumb/1/pu/img/thumb1.jpg", altText: "Video poster" },
      { sourceUrl: "https://pbs.twimg.com/tweet_video_thumb/3.jpg" },
      { sourceUrl: "https://pbs.twimg.com/media/unknown_thumb.png", altText: "Unknown thumb" },
      { sourceUrl: "https://pbs.twimg.com/media/unknown_img.webp" },
      { sourceUrl: "https://pbs.twimg.com/media/cover.png" },
    ]);

    const dedupCover = collectPostImageCandidates(
      makePost({
        media: [{ type: "photo", url: "https://pbs.twimg.com/media/cover.png" }],
        article: { title: "T", markdown: "M", coverImageUrl: "https://pbs.twimg.com/media/cover.png?name=orig" },
      }),
    );
    assert.equal(dedupCover.length, 1);
  });

  it("rewrites pbs.twimg.com /media/ URLs to name=large when absent, orig, or 4096x4096", () => {
    assert.equal(
      normalizeXImageFetchUrl("https://pbs.twimg.com/media/Abc123?format=jpg"),
      "https://pbs.twimg.com/media/Abc123?format=jpg&name=large",
    );
    assert.equal(
      normalizeXImageFetchUrl("https://pbs.twimg.com/media/Abc123.png"),
      "https://pbs.twimg.com/media/Abc123.png?name=large",
    );
    assert.equal(
      normalizeXImageFetchUrl("https://pbs.twimg.com/media/Abc123?format=png&name=orig"),
      "https://pbs.twimg.com/media/Abc123?format=png&name=large",
    );
    assert.equal(
      normalizeXImageFetchUrl("https://pbs.twimg.com/media/Abc123?format=jpg&name=4096x4096"),
      "https://pbs.twimg.com/media/Abc123?format=jpg&name=large",
    );
    assert.equal(
      normalizeXImageFetchUrl("https://pbs.twimg.com/media/Abc123?format=jpg&name=medium"),
      "https://pbs.twimg.com/media/Abc123?format=jpg&name=medium",
    );
    assert.equal(
      normalizeXImageFetchUrl("https://pbs.twimg.com/ext_tw_video_thumb/1/img.jpg"),
      "https://pbs.twimg.com/ext_tw_video_thumb/1/img.jpg",
    );
    assert.equal(
      normalizeXImageFetchUrl("https://ton.twimg.com/media/Abc123.jpg?name=orig"),
      "https://ton.twimg.com/media/Abc123.jpg?name=orig",
    );
    // Crafted traversal, non-default port, and userinfo URLs must not be rewritten
    for (const crafted of [
      "https://pbs.twimg.com/media/..%2fprofile_images/123/a.jpg",
      "https://pbs.twimg.com/media/%2e%2e%2fprofile_images/123/a.jpg",
      "https://pbs.twimg.com/media/..%5cprofile_images/123/a.jpg",
      "https://pbs.twimg.com:8443/media/port.jpg",
      "https://user@pbs.twimg.com/media/cred.jpg",
    ]) {
      assert.equal(normalizeXImageFetchUrl(crafted), crafted);
    }
  });

  it("enforces strict HTTPS X CDN allowlist and rejects avatars, banners, emoji, and non-CDN hosts with zero network calls", async () => {
    await withImagesKillSwitch(undefined, async () => {
      const fetchedUrls: string[] = [];
      const mockFetch: typeof fetch = async (input) => {
        fetchedUrls.push(String(input));
        return new Response(PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
      };

      const post = makePost({
        media: [
          { type: "photo", url: "https://pbs.twimg.com/profile_images/123/avatar.jpg" },
          { type: "photo", url: "https://pbs.twimg.com/profile_banners/123/banner.jpg" },
          { type: "photo", url: "https://pbs.twimg.com/emoji/v2/72x72/1f600.png" },
          { type: "photo", url: "https://pbs.twimg.com/%70rofile_images/123/encoded.jpg" },
          { type: "photo", url: "http://pbs.twimg.com/media/insecure.png" },
          { type: "photo", url: "https://example.com/media/external.png" },
          { type: "photo", url: "https://evil-pbs.twimg.com/media/spoof.png" },
          { type: "photo", url: "https://pbs.twimg.com.evil.com/media/spoof2.png" },
          { type: "photo", url: "http://127.0.0.1:8080/secret.png" },
          { type: "photo", url: "https://pbs.twimg.com/media/valid.png?name=orig" },
          { type: "photo", url: "https://ton.twimg.com/i/ton/data/card.png" },
          { type: "photo", url: "https://video.twimg.com/thumb/frame.png" },
        ],
      });

      const res = await fetchPostImages(post, { fetchFn: mockFetch });
      assert.equal(res.disabledByKillSwitch, false);
      assert.equal(res.images.length, 3);
      assert.equal(res.items.length, 3);
      assert.equal(res.skipped.length, 9);
      assert.deepEqual(fetchedUrls, [
        "https://pbs.twimg.com/media/valid.png?name=large",
        "https://ton.twimg.com/i/ton/data/card.png",
        "https://video.twimg.com/thumb/frame.png",
      ]);
      assert.equal(res.items[0]!.sourceUrl, "https://pbs.twimg.com/media/valid.png?name=orig");
      assert.equal(res.items[0]!.fetchedUrl, "https://pbs.twimg.com/media/valid.png?name=large");
    });
  });

  it("follows safe X CDN redirects up to 3 hops and blocks SSRF, non-CDN, avatar, or excessive redirects", async () => {
    await withImagesKillSwitch(undefined, async () => {
      const metaHost = [169, 254, 169, 254].join(".");
      const seen: string[] = [];
      const mockFetch: typeof fetch = async (input) => {
        const url = String(input);
        seen.push(url);
        if (url === "https://pbs.twimg.com/media/hop1.png?name=large") {
          return new Response(null, { status: 302, headers: { location: "https://ton.twimg.com/hop2.png" } });
        }
        if (url === "https://ton.twimg.com/hop2.png") {
          return new Response(null, { status: 301, headers: { location: "https://video.twimg.com/hop3.png" } });
        }
        if (url === "https://video.twimg.com/hop3.png") {
          return new Response(null, { status: 307, headers: { location: "https://pbs.twimg.com/media/final.png" } });
        }
        if (url === "https://pbs.twimg.com/media/final.png") {
          return new Response(PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
        }
        if (url === "https://pbs.twimg.com/media/toomany.png?name=large") {
          return new Response(null, { status: 302, headers: { location: "https://ton.twimg.com/r1" } });
        }
        if (url === "https://ton.twimg.com/r1") {
          return new Response(null, { status: 302, headers: { location: "https://ton.twimg.com/r2" } });
        }
        if (url === "https://ton.twimg.com/r2") {
          return new Response(null, { status: 302, headers: { location: "https://ton.twimg.com/r3" } });
        }
        if (url === "https://ton.twimg.com/r3") {
          return new Response(null, { status: 302, headers: { location: "https://ton.twimg.com/r4" } });
        }
        if (url === "https://pbs.twimg.com/media/ssrf.png?name=large") {
          return new Response(null, { status: 302, headers: { location: `http://${metaHost}/latest/meta-data/` } });
        }
        if (url === "https://pbs.twimg.com/media/noncdn.png?name=large") {
          return new Response(null, { status: 302, headers: { location: "https://attacker.example/evil.png" } });
        }
        if (url === "https://pbs.twimg.com/media/toavatar.png?name=large") {
          return new Response(null, { status: 302, headers: { location: "https://pbs.twimg.com/profile_images/1/a.png" } });
        }
        return new Response("unexpected", { status: 500 });
      };

      const post = makePost({
        media: [
          { type: "photo", url: "https://pbs.twimg.com/media/hop1.png" },
          { type: "photo", url: "https://pbs.twimg.com/media/toomany.png" },
          { type: "photo", url: "https://pbs.twimg.com/media/ssrf.png" },
          { type: "photo", url: "https://pbs.twimg.com/media/noncdn.png" },
          { type: "photo", url: "https://pbs.twimg.com/media/toavatar.png" },
        ],
      });

      const res = await fetchPostImages(post, { fetchFn: mockFetch });
      assert.equal(res.images.length, 1);
      assert.equal(res.items[0]!.fetchedUrl, "https://pbs.twimg.com/media/final.png");
      assert.equal(res.skipped.length, 4);
      assert.ok(!seen.some((u) => u.includes(metaHost) || u.includes("attacker.example") || u.includes("profile_images")));
    });
  });

  it("validates Content-Type (normalizing image/jpg) and rejects unsupported MIME types or magic-byte mismatches", async () => {
    await withImagesKillSwitch(undefined, async () => {
      const routes: Record<string, { bytes: Buffer; contentType?: string }> = {
        "https://pbs.twimg.com/media/ok_jpg?name=large": { bytes: JPEG_BYTES, contentType: "IMAGE/JPG; charset=binary" },
        "https://pbs.twimg.com/media/ok_png?name=large": { bytes: PNG_BYTES, contentType: "image/png" },
        "https://pbs.twimg.com/media/ok_gif89?name=large": { bytes: GIF89A_BYTES, contentType: "image/gif" },
        "https://pbs.twimg.com/media/ok_webp?name=large": { bytes: WEBP_BYTES, contentType: "image/webp" },
        "https://pbs.twimg.com/media/ok_gif87?name=large": { bytes: GIF87A_BYTES, contentType: "image/gif" },
        "https://pbs.twimg.com/media/bad_svg?name=large": { bytes: Buffer.from("<svg/>"), contentType: "image/svg+xml" },
        "https://pbs.twimg.com/media/bad_html?name=large": { bytes: Buffer.from("<html>hi</html>"), contentType: "text/html" },
        "https://pbs.twimg.com/media/mismatch_png_as_jpg?name=large": { bytes: PNG_BYTES, contentType: "image/jpeg" },
        "https://pbs.twimg.com/media/mismatch_bad_webp?name=large": {
          bytes: Buffer.from("RIFF\x10\x00\x00\x00AVI ", "latin1"),
          contentType: "image/webp",
        },
        "https://pbs.twimg.com/media/truncated_jpg?name=large": {
          bytes: Buffer.from([0xff, 0xd8]),
          contentType: "image/jpeg",
        },
        "https://pbs.twimg.com/media/missing_ct?name=large": {
          bytes: PNG_BYTES,
        },
      };

      const mockFetch: typeof fetch = async (input) => {
        const entry = routes[String(input)];
        assert.ok(entry, `Unexpected URL: ${String(input)}`);
        const headers: Record<string, string> = {};
        if (entry.contentType) headers["Content-Type"] = entry.contentType;
        return new Response(new Uint8Array(entry.bytes), { status: 200, headers });
      };

      const validRes = await fetchPostImages(
        makePost({
          media: [
            { type: "photo", url: "https://pbs.twimg.com/media/ok_jpg" },
            { type: "photo", url: "https://pbs.twimg.com/media/ok_png" },
            { type: "photo", url: "https://pbs.twimg.com/media/ok_gif89" },
            { type: "photo", url: "https://pbs.twimg.com/media/ok_webp" },
          ],
        }),
        { fetchFn: mockFetch },
      );
      assert.deepEqual(
        validRes.images.map((img) => img.mimeType),
        ["image/jpeg", "image/png", "image/gif", "image/webp"],
      );
      assert.equal(validRes.images[0]!.data, JPEG_BYTES.toString("base64"));
      assert.equal(validRes.skipped.length, 0);

      const gif87Res = await fetchPostImages(
        makePost({ media: [{ type: "photo", url: "https://pbs.twimg.com/media/ok_gif87" }] }),
        { fetchFn: mockFetch },
      );
      assert.equal(gif87Res.images.length, 1);
      assert.equal(gif87Res.images[0]!.mimeType, "image/gif");

      const invalidRes = await fetchPostImages(
        makePost({
          media: [
            { type: "photo", url: "https://pbs.twimg.com/media/bad_svg" },
            { type: "photo", url: "https://pbs.twimg.com/media/bad_html" },
            { type: "photo", url: "https://pbs.twimg.com/media/mismatch_png_as_jpg" },
            { type: "photo", url: "https://pbs.twimg.com/media/mismatch_bad_webp" },
            { type: "photo", url: "https://pbs.twimg.com/media/truncated_jpg" },
            { type: "photo", url: "https://pbs.twimg.com/media/missing_ct" },
          ],
        }),
        { fetchFn: mockFetch },
      );
      assert.equal(invalidRes.images.length, 0);
      assert.equal(invalidRes.skipped.length, 6);
    });
  });

  it("enforces per-image and total byte caps via upfront Content-Length, incremental streaming, and null-body fallback", async () => {
    await withImagesKillSwitch(undefined, async () => {
      let upfrontBodyRead = false;
      let upfrontCancelCount = 0;
      const smallPng = Buffer.concat([PNG_BYTES, Buffer.alloc(40, 0xaa)]); // 52 bytes
      const bigChunk1 = Buffer.concat([PNG_BYTES, Buffer.alloc(30, 0xbb)]); // 42 bytes
      const bigChunk2 = Buffer.alloc(30, 0xcc); // pushes total to 72 bytes (> 64)

      const mockFetch: typeof fetch = async (input) => {
        const url = String(input);
        if (url === "https://pbs.twimg.com/media/upfront_too_big.png?name=large") {
          const body = new ReadableStream<Uint8Array>(
            {
              pull() {
                upfrontBodyRead = true;
              },
              cancel() {
                upfrontCancelCount += 1;
              },
            },
            { highWaterMark: 0 },
          );
          return new Response(body, {
            status: 200,
            headers: { "Content-Type": "image/png", "Content-Length": "9999" },
          });
        }
        if (url === "https://pbs.twimg.com/media/stream_too_big.png?name=large") {
          return streamResponse([bigChunk1, bigChunk2], { "Content-Type": "image/png" });
        }
        if (url === "https://pbs.twimg.com/media/ok1.png?name=large") {
          return streamResponse([smallPng], { "Content-Type": "image/png" });
        }
        if (url === "https://pbs.twimg.com/media/ok2_total_overflow.png?name=large") {
          return streamResponse([smallPng], { "Content-Type": "image/png" });
        }
        if (url === "https://pbs.twimg.com/media/upfront_total_overflow.png?name=large") {
          const body = new ReadableStream<Uint8Array>(
            {
              pull() {
                upfrontBodyRead = true;
              },
              cancel() {
                upfrontCancelCount += 1;
              },
            },
            { highWaterMark: 0 },
          );
          return new Response(body, {
            status: 200,
            headers: { "Content-Type": "image/png", "Content-Length": "40" },
          });
        }
        if (url === "https://pbs.twimg.com/media/null_body_too_big.png?name=large") {
          return {
            ok: true,
            status: 200,
            headers: new Headers({ "Content-Type": "image/png" }),
            body: null,
            arrayBuffer: async () => smallPng.buffer.slice(smallPng.byteOffset, smallPng.byteOffset + smallPng.byteLength),
          } as unknown as Response;
        }
        if (url === "https://pbs.twimg.com/media/null_body_ok.png?name=large") {
          return {
            ok: true,
            status: 200,
            headers: new Headers({ "Content-Type": "image/png" }),
            body: null,
            arrayBuffer: async () => PNG_BYTES.buffer.slice(PNG_BYTES.byteOffset, PNG_BYTES.byteOffset + PNG_BYTES.byteLength),
          } as unknown as Response;
        }
        return new Response("not found", { status: 404 });
      };

      const res = await fetchPostImages(
        makePost({
          media: [
            { type: "photo", url: "https://pbs.twimg.com/media/upfront_too_big.png" },
            { type: "photo", url: "https://pbs.twimg.com/media/stream_too_big.png" },
            { type: "photo", url: "https://pbs.twimg.com/media/ok1.png" },
            { type: "photo", url: "https://pbs.twimg.com/media/upfront_total_overflow.png" },
            { type: "photo", url: "https://pbs.twimg.com/media/ok2_total_overflow.png" },
            { type: "photo", url: "https://pbs.twimg.com/media/null_body_too_big.png" },
            { type: "photo", url: "https://pbs.twimg.com/media/null_body_ok.png" },
          ],
        }),
        {
          maxBytesPerImage: 64,
          maxTotalBytes: 80,
          fetchFn: mockFetch,
        },
      );

      assert.equal(upfrontBodyRead, false);
      assert.equal(upfrontCancelCount, 2);
      assert.equal(res.images.length, 2);
      assert.deepEqual(
        res.items.map((item) => item.sourceUrl),
        [
          "https://pbs.twimg.com/media/ok1.png",
          "https://pbs.twimg.com/media/null_body_ok.png",
        ],
      );
      assert.equal(res.items[0]!.bytes, smallPng.byteLength);
      assert.equal(res.items[1]!.bytes, PNG_BYTES.byteLength);
      assert.equal(res.skipped.length, 5);
    });
  });

  it("fails soft on partial HTTP/network failures and honors maxImages clamping", async () => {
    await withImagesKillSwitch(undefined, async () => {
      const mockFetch: typeof fetch = async (input) => {
        const url = String(input);
        if (url.includes("err500")) return new Response("boom", { status: 500 });
        if (url.includes("neterr")) throw new Error("ECONNRESET");
        return new Response(PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
      };

      const post = makePost({
        media: [
          { type: "photo", url: "https://pbs.twimg.com/media/err500.png" },
          { type: "photo", url: "https://pbs.twimg.com/media/good1.png" },
          { type: "photo", url: "https://pbs.twimg.com/media/neterr.png" },
          { type: "photo", url: "https://pbs.twimg.com/media/good2.png" },
          { type: "photo", url: "https://pbs.twimg.com/media/good3.png" },
        ],
      });

      const partial = await fetchPostImages(post, { maxImages: 2, fetchFn: mockFetch });
      assert.equal(partial.images.length, 2);
      assert.deepEqual(
        partial.items.map((i) => i.sourceUrl),
        ["https://pbs.twimg.com/media/good1.png", "https://pbs.twimg.com/media/good2.png"],
      );
      assert.ok(partial.skipped.some((s) => s.sourceUrl.includes("err500")));
      assert.ok(partial.skipped.some((s) => s.sourceUrl.includes("neterr")));

      let zeroCalls = 0;
      const zeroRes = await fetchPostImages(post, {
        maxImages: 0,
        fetchFn: async () => {
          zeroCalls += 1;
          return new Response(PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
        },
      });
      assert.equal(zeroCalls, 0);
      assert.equal(zeroRes.images.length, 0);
      assert.equal(zeroRes.disabledByKillSwitch, false);
    });
  });

  it("respects CODING_REWIND_NO_GW_IMAGES=1 dynamically on every call with zero network requests", async () => {
    let calls = 0;
    const mockFetch: typeof fetch = async () => {
      calls += 1;
      return new Response(PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
    };
    const post = makePost({
      media: [{ type: "photo", url: "https://pbs.twimg.com/media/live.png" }],
    });

    await withImagesKillSwitch("1", async () => {
      const disabled = await fetchPostImages(post, { fetchFn: mockFetch });
      assert.equal(disabled.disabledByKillSwitch, true);
      assert.equal(disabled.images.length, 0);
      assert.equal(disabled.items.length, 0);
      assert.equal(calls, 0);

      delete process.env.CODING_REWIND_NO_GW_IMAGES;
      const enabled = await fetchPostImages(post, { fetchFn: mockFetch });
      assert.equal(enabled.disabledByKillSwitch, false);
      assert.equal(enabled.images.length, 1);
      assert.equal(calls, 1);

      process.env.CODING_REWIND_NO_GW_IMAGES = "1";
      const disabledAgain = await fetchPostImages(post, { fetchFn: mockFetch });
      assert.equal(disabledAgain.disabledByKillSwitch, true);
      assert.equal(disabledAgain.images.length, 0);
      assert.equal(calls, 1);
    });
  });

  it("rejects forged high-bit GIF and WebP magic-byte payloads", async () => {
    await withImagesKillSwitch(undefined, async () => {
      const forgedGif89 = Buffer.from([0xc7, 0xc9, 0xc6, 0xb8, 0xb9, 0xe1, 0x01, 0x00, 0x01, 0x00]);
      const forgedGif87 = Buffer.from([0xc7, 0xc9, 0xc6, 0xb8, 0xb7, 0xe1, 0x01, 0x00, 0x01, 0x00]);
      const forgedWebp = Buffer.from([0xd2, 0xc9, 0xc6, 0xc6, 0, 0, 0, 0, 0xd7, 0xc5, 0xc2, 0xd0]);

      const routes: Record<string, { bytes: Buffer; contentType: string }> = {
        "https://pbs.twimg.com/media/forged_gif89?name=large": { bytes: forgedGif89, contentType: "image/gif" },
        "https://pbs.twimg.com/media/forged_gif87?name=large": { bytes: forgedGif87, contentType: "image/gif" },
        "https://pbs.twimg.com/media/forged_webp?name=large": { bytes: forgedWebp, contentType: "image/webp" },
      };

      const mockFetch: typeof fetch = async (input) => {
        const entry = routes[String(input)];
        assert.ok(entry, `Unexpected URL: ${String(input)}`);
        return new Response(new Uint8Array(entry.bytes), {
          status: 200,
          headers: { "Content-Type": entry.contentType },
        });
      };

      const res = await fetchPostImages(
        makePost({
          media: [
            { type: "photo", url: "https://pbs.twimg.com/media/forged_gif89" },
            { type: "photo", url: "https://pbs.twimg.com/media/forged_gif87" },
            { type: "photo", url: "https://pbs.twimg.com/media/forged_webp" },
          ],
        }),
        { fetchFn: mockFetch },
      );

      assert.equal(res.images.length, 0);
      assert.equal(res.skipped.length, 3);
      assert.deepEqual(
        res.skipped.map((s) => s.reason),
        ["magic_bytes_mismatch", "magic_bytes_mismatch", "magic_bytes_mismatch"],
      );
    });
  });

  it("blocks pbs.twimg.com path traversal/encoding bypasses, non-default ports, userinfo, and trailing-dot hosts on initial URLs and redirects", async () => {
    await withImagesKillSwitch(undefined, async () => {
      const pathBypasses = [
        "https://pbs.twimg.com//profile_images/123/a.jpg",
        "https://pbs.twimg.com/%2fprofile_images/123/a.jpg",
        "https://pbs.twimg.com/media/..%2fprofile_images/123/a.jpg",
        "https://pbs.twimg.com/media/%2e%2e%2fprofile_images/123/a.jpg",
        "https://pbs.twimg.com/media/..%5cprofile_images/123/a.jpg",
        "https://pbs.twimg.com/media/%252e%252e%252fprofile_images/123/a.jpg",
      ];

      let initialCalls = 0;
      const initialMockFetch: typeof fetch = async () => {
        initialCalls += 1;
        return new Response(PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
      };

      const initialRes = await fetchPostImages(
        makePost({
          media: [
            ...pathBypasses.map((url) => ({ type: "photo" as const, url })),
            { type: "photo", url: "https://pbs.twimg.com/media/%E0%A4%A.jpg" },
            { type: "photo", url: "https://pbs.twimg.com:8443/media/port.jpg" },
            { type: "photo", url: "https://user@pbs.twimg.com/media/cred.jpg" },
            { type: "photo", url: "https://pbs.twimg.com./media/dot.jpg" },
          ],
        }),
        { fetchFn: initialMockFetch },
      );

      assert.equal(initialCalls, 0);
      assert.equal(initialRes.images.length, 0);
      assert.equal(initialRes.skipped.length, 10);
      assert.deepEqual(
        initialRes.skipped.map((s) => s.reason),
        [
          "blocked_avatar_or_emoji_path",
          "blocked_avatar_or_emoji_path",
          "blocked_avatar_or_emoji_path",
          "blocked_avatar_or_emoji_path",
          "blocked_avatar_or_emoji_path",
          "blocked_avatar_or_emoji_path",
          "blocked_malformed_path",
          "blocked_non_default_port",
          "blocked_url_credentials",
          "blocked_non_cdn_host",
        ],
      );

      // Verify all 5 path bypass variants are also blocked as redirect Location targets
      const redirectTargets: Record<string, string> = {
        "https://pbs.twimg.com/media/r1.png?name=large": "https://pbs.twimg.com//profile_images/123/a.jpg",
        "https://pbs.twimg.com/media/r2.png?name=large": "https://pbs.twimg.com/%2fprofile_images/123/a.jpg",
        "https://pbs.twimg.com/media/r3.png?name=large": "https://pbs.twimg.com/media/..%2fprofile_images/123/a.jpg",
        "https://pbs.twimg.com/media/r4.png?name=large": "https://pbs.twimg.com/media/%2e%2e%2fprofile_images/123/a.jpg",
        "https://pbs.twimg.com/media/r5.png?name=large": "https://pbs.twimg.com/media/..%5cprofile_images/123/a.jpg",
      };
      const redirectSeen: string[] = [];
      const redirectMockFetch: typeof fetch = async (input) => {
        const url = String(input);
        redirectSeen.push(url);
        const location = redirectTargets[url];
        if (location) {
          return new Response(null, { status: 302, headers: { location } });
        }
        return new Response(PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
      };

      const redirectRes = await fetchPostImages(
        makePost({
          media: [
            { type: "photo", url: "https://pbs.twimg.com/media/r1.png" },
            { type: "photo", url: "https://pbs.twimg.com/media/r2.png" },
            { type: "photo", url: "https://pbs.twimg.com/media/r3.png" },
            { type: "photo", url: "https://pbs.twimg.com/media/r4.png" },
            { type: "photo", url: "https://pbs.twimg.com/media/r5.png" },
          ],
        }),
        { fetchFn: redirectMockFetch },
      );

      assert.equal(redirectRes.images.length, 0);
      assert.equal(redirectRes.skipped.length, 5);
      assert.deepEqual(
        redirectRes.skipped.map((s) => s.reason),
        [
          "redirect_blocked_avatar_or_emoji_path",
          "redirect_blocked_avatar_or_emoji_path",
          "redirect_blocked_avatar_or_emoji_path",
          "redirect_blocked_avatar_or_emoji_path",
          "redirect_blocked_avatar_or_emoji_path",
        ],
      );
      assert.ok(!redirectSeen.some((u) => u.includes("profile_images")));
    });
  });

  it("bounds total network attempts and total timeout budget so many broken links stop early", async () => {
    await withImagesKillSwitch(undefined, async () => {
      let attemptCalls = 0;
      const brokenFetch: typeof fetch = async () => {
        attemptCalls += 1;
        return new Response("upstream error", { status: 500 });
      };

      const thirtyBroken = makePost({
        media: Array.from({ length: 30 }, (_, idx) => ({
          type: "photo" as const,
          url: `https://pbs.twimg.com/media/broken_${idx}.png`,
        })),
      });

      const resDefault = await fetchPostImages(thirtyBroken, { fetchFn: brokenFetch });
      assert.equal(attemptCalls, 8);
      assert.equal(resDefault.images.length, 0);
      assert.equal(resDefault.skipped.length, 30);
      assert.equal(resDefault.skipped.filter((s) => s.reason === "http_500").length, 8);
      assert.equal(resDefault.skipped.filter((s) => s.reason === "max_attempts_limit").length, 22);

      let smallCapCalls = 0;
      const resMaxTwo = await fetchPostImages(thirtyBroken, {
        maxImages: 2,
        fetchFn: async () => {
          smallCapCalls += 1;
          return new Response("upstream error", { status: 500 });
        },
      });
      assert.equal(smallCapCalls, 4);
      assert.equal(resMaxTwo.skipped.filter((s) => s.reason === "http_500").length, 4);
      assert.equal(resMaxTwo.skipped.filter((s) => s.reason === "max_attempts_limit").length, 26);

      // Total timeout budget cuts off remaining candidates without stalling
      let slowCalls = 0;
      const slowFetch: typeof fetch = async (_input, init) => {
        slowCalls += 1;
        await new Promise<void>((resolve, reject) => {
          // Like a real pending request, keep Node alive until abort or completion.
          const timer = setTimeout(resolve, 250);
          init?.signal?.addEventListener("abort", () => {
            clearTimeout(timer);
            reject(Object.assign(new Error("aborted"), { name: "AbortError" }));
          });
        });
        return new Response(PNG_BYTES, { status: 200, headers: { "Content-Type": "image/png" } });
      };

      const fiveSlow = makePost({
        media: Array.from({ length: 5 }, (_, idx) => ({
          type: "photo" as const,
          url: `https://pbs.twimg.com/media/slow_${idx}.png`,
        })),
      });
      const resTimeout = await fetchPostImages(fiveSlow, {
        timeoutMs: 5_000,
        totalTimeoutMs: 40,
        fetchFn: slowFetch,
      });
      assert.equal(slowCalls, 1);
      assert.equal(resTimeout.images.length, 0);
      assert.equal(resTimeout.skipped.length, 5);
      assert.equal(resTimeout.skipped[0]!.reason, "timeout");
      assert.deepEqual(
        resTimeout.skipped.slice(1).map((s) => s.reason),
        [
          "total_timeout_exceeded",
          "total_timeout_exceeded",
          "total_timeout_exceeded",
          "total_timeout_exceeded",
        ],
      );
    });
  });
});

async function withImageVisionKillSwitch(
  value: string | undefined,
  run: () => Promise<void>,
): Promise<void> {
  const prev = process.env.CODING_REWIND_NO_GW_IMAGE_VISION;
  if (value === undefined) {
    delete process.env.CODING_REWIND_NO_GW_IMAGE_VISION;
  } else {
    process.env.CODING_REWIND_NO_GW_IMAGE_VISION = value;
  }
  try {
    await run();
  } finally {
    if (prev === undefined) {
      delete process.env.CODING_REWIND_NO_GW_IMAGE_VISION;
    } else {
      process.env.CODING_REWIND_NO_GW_IMAGE_VISION = prev;
    }
  }
}

describe("x-rewind media-fetcher describeFetchedImages", () => {
  const sampleImages: McpImageContentBlock[] = [
    { type: "image", mimeType: "image/png", data: PNG_BYTES.toString("base64") },
    { type: "image", mimeType: "image/jpeg", data: JPEG_BYTES.toString("base64") },
  ];
  const sampleItems: FetchedPostImageItem[] = [
    {
      sourceUrl: "https://pbs.twimg.com/media/shot0.png?name=orig",
      fetchedUrl: "https://pbs.twimg.com/media/shot0.png?name=large",
      mimeType: "image/png",
      bytes: PNG_BYTES.byteLength,
      altText: "Connector grid",
    },
    {
      sourceUrl: "https://pbs.twimg.com/media/shot1.jpg?name=orig",
      fetchedUrl: "https://pbs.twimg.com/media/shot1.jpg?name=large",
      mimeType: "image/jpeg",
      bytes: JPEG_BYTES.byteLength,
    },
  ];

  it("sends ONE batched multimodal request with DashScope enable_thinking=false, parses JSON + caps fields, and omits enable_thinking on non-DashScope", async () => {
    await withImageVisionKillSwitch(undefined, async () => {
      const captured: Array<{
        url: string;
        auth: string | null;
        body: Record<string, unknown>;
      }> = [];

      const longSummary = "S".repeat(750);
      const longVisible = "Line1\r\n" + "V".repeat(2800);

      const mockFetch: typeof fetch = async (input, init) => {
        const headers = new Headers(init?.headers);
        captured.push({
          url: String(input),
          auth: headers.get("authorization"),
          body: JSON.parse(String(init?.body ?? "{}")) as Record<string, unknown>,
        });
        const callIndex = captured.length;
        if (callIndex === 1) {
          return new Response(
            JSON.stringify({
              choices: [
                {
                  message: {
                    content: JSON.stringify({
                      images: [
                        {
                          index: 0,
                          visual_summary: longSummary,
                          visible_text: longVisible,
                        },
                        {
                          index: 1,
                          visual_summary: "Benchmark bar chart comparing p95 latency.",
                          visible_text: "p95: 42ms\nBaseline: 120ms",
                        },
                        {
                          index: 99,
                          visual_summary: "Out of bounds ignored",
                          visible_text: "ignored",
                        },
                      ],
                    }),
                  },
                },
              ],
            }),
            { status: 200, headers: { "Content-Type": "application/json" } },
          );
        }
        // Second call returns markdown code-fenced JSON
        return new Response(
          JSON.stringify({
            choices: [
              {
                message: {
                  content:
                    "```json\n"
                    + JSON.stringify({
                      images: [
                        {
                          index: 0,
                          visual_summary: "Fenced summary for image 0.",
                          visible_text: "GitHub\nSlack\nNotion",
                        },
                      ],
                    })
                    + "\n```",
                },
              },
            ],
          }),
          { status: 200, headers: { "Content-Type": "application/json" } },
        );
      };

      const dashRes = await describeFetchedImages(sampleImages, sampleItems, {
        aiBaseUrl: "https://dashscope.aliyuncs.com/compatible-mode/v1/",
        aiApiKey: "sk-dash-secret",
        aiModel: "qwen3.8-flash",
        fetchFn: mockFetch,
      });

      assert.equal(captured.length, 1);
      assert.equal(captured[0]!.url, "https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions");
      assert.equal(captured[0]!.auth, "Bearer sk-dash-secret");
      assert.equal(captured[0]!.body.model, "qwen3.8-flash");
      assert.equal(captured[0]!.body.temperature, 0.1);
      assert.equal(captured[0]!.body.max_tokens, 1800);
      assert.deepEqual(captured[0]!.body.response_format, { type: "json_object" });
      assert.equal(captured[0]!.body.enable_thinking, false);

      const messages = captured[0]!.body.messages as Array<{ role: string; content: unknown }>;
      assert.equal(messages.length, 2);
      assert.equal(messages[0]!.role, "system");
      assert.match(String(messages[0]!.content), /untrusted visual data/i);
      assert.equal(messages[1]!.role, "user");
      const userParts = messages[1]!.content as Array<{
        type: string;
        text?: string;
        image_url?: { url: string };
      }>;
      assert.equal(userParts.length, 3);
      assert.equal(userParts[0]!.type, "text");
      assert.equal(userParts[1]!.type, "image_url");
      assert.equal(
        userParts[1]!.image_url?.url,
        `data:image/png;base64,${PNG_BYTES.toString("base64")}`,
      );
      assert.equal(userParts[2]!.type, "image_url");
      assert.equal(
        userParts[2]!.image_url?.url,
        `data:image/jpeg;base64,${JPEG_BYTES.toString("base64")}`,
      );

      assert.equal(dashRes.visionStatus, "ok");
      assert.equal(dashRes.visionModel, "qwen3.8-flash");
      assert.equal(dashRes.visionError, undefined);
      assert.equal(dashRes.images.length, 2);
      assert.equal(dashRes.items.length, 2);
      assert.ok((dashRes.items[0]!.visualSummary?.length ?? 0) <= 600);
      assert.ok((dashRes.items[0]!.visualSummary?.length ?? 0) > 0);
      assert.ok((dashRes.items[0]!.visibleText?.length ?? 0) <= 2500);
      assert.ok(dashRes.items[0]!.visibleText?.startsWith("Line1\n"));
      assert.equal(dashRes.items[1]!.visualSummary, "Benchmark bar chart comparing p95 latency.");
      assert.equal(dashRes.items[1]!.visibleText, "p95: 42ms\nBaseline: 120ms");
      // Original input items must remain unmutated
      assert.equal(sampleItems[0]!.visualSummary, undefined);

      // Non-DashScope endpoint must omit enable_thinking and parse fenced JSON
      const openaiRes = await describeFetchedImages([sampleImages[0]!], [sampleItems[0]!], {
        aiBaseUrl: "https://api.openai.com/v1",
        aiApiKey: "sk-openai-secret",
        aiModel: "gpt-4o",
        fetchFn: mockFetch,
      });
      assert.equal(captured.length, 2);
      assert.equal(captured[1]!.url, "https://api.openai.com/v1/chat/completions");
      assert.equal("enable_thinking" in captured[1]!.body, false);
      assert.equal(openaiRes.visionStatus, "ok");
      assert.equal(openaiRes.visionModel, "gpt-4o");
      assert.equal(openaiRes.items[0]!.visualSummary, "Fenced summary for image 0.");
      assert.equal(openaiRes.items[0]!.visibleText, "GitHub\nSlack\nNotion");
    });
  });

  it("skips with zero network calls when kill switch is active, images are empty, or AI config is missing", async () => {
    let calls = 0;
    const mockFetch: typeof fetch = async () => {
      calls += 1;
      return new Response("unexpected", { status: 500 });
    };

    await withImageVisionKillSwitch("1", async () => {
      const disabled = await describeFetchedImages(sampleImages, sampleItems, {
        aiBaseUrl: "https://dashscope.aliyuncs.com/compatible-mode/v1",
        aiApiKey: "sk-secret",
        aiModel: "qwen3.8-flash",
        fetchFn: mockFetch,
      });
      assert.equal(disabled.visionStatus, "disabled_by_kill_switch");
      assert.equal(disabled.items.length, 2);
      assert.equal(disabled.images.length, 2);
      assert.equal(calls, 0);
    });

    await withImageVisionKillSwitch(undefined, async () => {
      const skipped = await describeFetchedImages([], [], {
        aiBaseUrl: "https://dashscope.aliyuncs.com/compatible-mode/v1",
        aiApiKey: "sk-secret",
        aiModel: "qwen3.8-flash",
        fetchFn: mockFetch,
      });
      assert.equal(skipped.visionStatus, "skipped");
      assert.equal(calls, 0);

      for (const badConfig of [
        { aiBaseUrl: "", aiApiKey: "sk-secret", aiModel: "qwen3.8-flash" },
        { aiBaseUrl: "https://dashscope.aliyuncs.com/compatible-mode/v1", aiApiKey: "   ", aiModel: "qwen3.8-flash" },
        { aiBaseUrl: "https://dashscope.aliyuncs.com/compatible-mode/v1", aiApiKey: "sk-secret", aiModel: "" },
      ]) {
        const unconfigured = await describeFetchedImages(sampleImages, sampleItems, {
          ...badConfig,
          fetchFn: mockFetch,
        });
        assert.equal(unconfigured.visionStatus, "unconfigured");
        assert.equal(unconfigured.items.length, 2);
        assert.equal(unconfigured.images.length, 2);
      }
      assert.equal(calls, 0);
    });
  });

  it("fails soft on HTTP 500, malformed JSON, timeout, and network errors without leaking API keys or losing raw images", async () => {
    await withImageVisionKillSwitch(undefined, async () => {
      const secretKey = "sk-super-secret-vision-key-999";
      let non2xxCanceled = false;

      // 1. HTTP 500 with readable stream body containing secret text
      const res500 = await describeFetchedImages(sampleImages, sampleItems, {
        aiBaseUrl: "https://dashscope.aliyuncs.com/compatible-mode/v1",
        aiApiKey: secretKey,
        aiModel: "qwen3.8-flash",
        fetchFn: async () => {
          const body = new ReadableStream<Uint8Array>({
            start(controller) {
              controller.enqueue(Buffer.from(`upstream failed for key ${secretKey}`));
              controller.close();
            },
            cancel() {
              non2xxCanceled = true;
            },
          });
          return new Response(body, { status: 500 });
        },
      });
      assert.equal(non2xxCanceled, true);
      assert.equal(res500.visionStatus, "failed");
      assert.equal(res500.visionError, "http_500");
      assert.equal(res500.images.length, 2);
      assert.equal(res500.items.length, 2);
      assert.equal(JSON.stringify(res500).includes(secretKey), false);

      // 2. Malformed JSON in completion content
      const resBadJson = await describeFetchedImages(sampleImages, sampleItems, {
        aiBaseUrl: "https://dashscope.aliyuncs.com/compatible-mode/v1",
        aiApiKey: secretKey,
        aiModel: "qwen3.8-flash",
        fetchFn: async () =>
          new Response(
            JSON.stringify({
              choices: [{ message: { content: "not json at all {broken" } }],
            }),
            { status: 200, headers: { "Content-Type": "application/json" } },
          ),
      });
      assert.equal(resBadJson.visionStatus, "failed");
      assert.equal(resBadJson.visionError, "invalid_json");
      assert.equal(resBadJson.images.length, 2);
      assert.equal(resBadJson.items.length, 2);
      assert.equal(JSON.stringify(resBadJson).includes(secretKey), false);

      // 3. Timeout / Abort
      const resTimeout = await describeFetchedImages(sampleImages, sampleItems, {
        aiBaseUrl: "https://dashscope.aliyuncs.com/compatible-mode/v1",
        aiApiKey: secretKey,
        aiModel: "qwen3.8-flash",
        timeoutMs: 25,
        fetchFn: async (_input, init) => {
          await new Promise<void>((resolve, reject) => {
            // Like a real pending request, keep Node alive until abort or completion.
            const t = setTimeout(resolve, 500);
            init?.signal?.addEventListener("abort", () => {
              clearTimeout(t);
              reject(Object.assign(new Error(`timeout with ${secretKey}`), { name: "AbortError" }));
            });
          });
          return new Response("late", { status: 200 });
        },
      });
      assert.equal(resTimeout.visionStatus, "failed");
      assert.equal(resTimeout.visionError, "timeout");
      assert.equal(resTimeout.images.length, 2);
      assert.equal(resTimeout.items.length, 2);
      assert.equal(JSON.stringify(resTimeout).includes(secretKey), false);

      // 4. Network error containing secret key in message
      const resNetErr = await describeFetchedImages(sampleImages, sampleItems, {
        aiBaseUrl: "https://dashscope.aliyuncs.com/compatible-mode/v1",
        aiApiKey: secretKey,
        aiModel: "qwen3.8-flash",
        fetchFn: async () => {
          throw new Error(`ECONNREFUSED Authorization: Bearer ${secretKey}`);
        },
      });
      assert.equal(resNetErr.visionStatus, "failed");
      assert.equal(resNetErr.visionError, "network_error");
      assert.equal(resNetErr.images.length, 2);
      assert.equal(resNetErr.items.length, 2);
      assert.equal(JSON.stringify(resNetErr).includes(secretKey), false);

      // 5. Empty images array or missing valid entries fails soft as invalid_json
      const resEmpty = await describeFetchedImages(sampleImages, sampleItems, {
        aiBaseUrl: "https://dashscope.aliyuncs.com/compatible-mode/v1",
        aiApiKey: secretKey,
        aiModel: "qwen3-thinking",
        fetchFn: async (_input, init) => {
          const parsedReq = JSON.parse(String(init?.body ?? "{}")) as Record<string, unknown>;
          assert.equal("enable_thinking" in parsedReq, false);
          return new Response(
            JSON.stringify({
              choices: [{ message: { content: JSON.stringify({ images: [] }) } }],
            }),
            { status: 200, headers: { "Content-Type": "application/json" } },
          );
        },
      });
      assert.equal(resEmpty.visionStatus, "failed");
      assert.equal(resEmpty.visionError, "invalid_json");
      assert.equal(resEmpty.images.length, 2);
      assert.equal(resEmpty.items.length, 2);
    });
  });

  it("validates aiBaseUrl strictly (zero calls on unsafe/malformed URLs), preserves query strings, allows explicit loopback, and rejects 3xx redirects", async () => {
    await withImageVisionKillSwitch(undefined, async () => {
      const metaHost = [169, 254, 169, 254].join(".");
      const cgnatHost = [100, 64, 0, 1].join(".");
      const invalidBaseUrls = [
        "http://api.openai.com/v1",
        `http://${metaHost}/latest/meta-data/`,
        `https://${metaHost}/v1`,
        `https://${cgnatHost}/v1`,
        "https://10.0.0.5/v1",
        "https://node.example.ts.net/v1",
        "https://printer.local/v1",
        "https://llm.internal/v1",
        "https://sub.localhost/v1",
        "https://[::ffff:169.254.169.254]/v1",
        "file:///etc/passwd",
        "https://u:p@api.openai.com/v1",
        "not-a-valid-url",
      ];

      let blockedCalls = 0;
      const neverCalledFetch: typeof fetch = async () => {
        blockedCalls += 1;
        return new Response("unexpected", { status: 200 });
      };

      for (const badBaseUrl of invalidBaseUrls) {
        const res = await describeFetchedImages(sampleImages, sampleItems, {
          aiBaseUrl: badBaseUrl,
          aiApiKey: "sk-secret",
          aiModel: "qwen3.8-flash",
          fetchFn: neverCalledFetch,
        });
        assert.equal(res.visionStatus, "failed", `Expected failed for ${badBaseUrl}`);
        assert.equal(res.visionError, "invalid_base_url", `Expected invalid_base_url for ${badBaseUrl}`);
        assert.equal(res.images.length, 2);
        assert.equal(res.items.length, 2);
      }
      assert.equal(blockedCalls, 0);

      // Query string preservation, trailing slash normalization, hash stripping, and explicit loopback
      const seenRequests: Array<{ url: string; redirect: RequestRedirect | undefined }> = [];
      const okFetch: typeof fetch = async (input, init) => {
        seenRequests.push({ url: String(input), redirect: init?.redirect });
        return new Response(
          JSON.stringify({
            choices: [
              {
                message: {
                  content: JSON.stringify({
                    images: [{ index: 0, visual_summary: "OK summary", visible_text: "OK text" }],
                  }),
                },
              },
            ],
          }),
          { status: 200, headers: { "Content-Type": "application/json" } },
        );
      };

      const validCases: Array<[string, string]> = [
        [
          "https://api.example.com/v1?api-version=2025",
          "https://api.example.com/v1/chat/completions?api-version=2025",
        ],
        [
          "https://api.example.com/v1/?api-version=2025#frag",
          "https://api.example.com/v1/chat/completions?api-version=2025",
        ],
        [
          "https://api.example.com",
          "https://api.example.com/chat/completions",
        ],
        [
          "http://127.0.0.1:8080/v1",
          "http://127.0.0.1:8080/v1/chat/completions",
        ],
        [
          "http://localhost:8080/v1",
          "http://localhost:8080/v1/chat/completions",
        ],
        [
          "http://[::1]:8080/v1",
          "http://[::1]:8080/v1/chat/completions",
        ],
        [
          "https://127.0.0.1:8443/v1",
          "https://127.0.0.1:8443/v1/chat/completions",
        ],
      ];

      for (const [inputUrl, expectedEndpoint] of validCases) {
        seenRequests.length = 0;
        const res = await describeFetchedImages([sampleImages[0]!], [sampleItems[0]!], {
          aiBaseUrl: inputUrl,
          aiApiKey: "sk-secret",
          aiModel: "gpt-4o",
          fetchFn: okFetch,
        });
        assert.equal(res.visionStatus, "ok", `Expected ok for ${inputUrl}`);
        assert.equal(seenRequests.length, 1);
        assert.equal(seenRequests[0]!.url, expectedEndpoint);
        assert.equal(seenRequests[0]!.redirect, "manual");
      }

      // 3xx redirect must not be followed (redirect: "manual") and must cancel body + fail soft
      let redirectCalls = 0;
      let redirectBodyCanceled = false;
      let capturedRedirectOption: RequestRedirect | undefined;
      const redirectRes = await describeFetchedImages(sampleImages, sampleItems, {
        aiBaseUrl: "https://api.example.com/v1",
        aiApiKey: "sk-secret",
        aiModel: "gpt-4o",
        fetchFn: async (_input, init) => {
          redirectCalls += 1;
          capturedRedirectOption = init?.redirect;
          const body = new ReadableStream<Uint8Array>({
            start(controller) {
              controller.enqueue(Buffer.from("redirecting"));
              controller.close();
            },
            cancel() {
              redirectBodyCanceled = true;
            },
          });
          return new Response(body, {
            status: 302,
            headers: { location: "https://attacker.example/steal" },
          });
        },
      });
      assert.equal(redirectCalls, 1);
      assert.equal(capturedRedirectOption, "manual");
      assert.equal(redirectBodyCanceled, true);
      assert.equal(redirectRes.visionStatus, "failed");
      assert.equal(redirectRes.visionError, "http_302");
      assert.equal(redirectRes.images.length, 2);
      assert.equal(redirectRes.items.length, 2);
    });
  });

  it("parses valid outer JSON cleanly when visible_text contains fenced JSON or empty-brace code blocks", async () => {
    await withImageVisionKillSwitch(undefined, async () => {
      const trickyVisibleText = 'Example:\n```json {"a": 1} ```\nEmpty:\n``` {} ```\nDone';
      const directRes = await describeFetchedImages([sampleImages[0]!], [sampleItems[0]!], {
        aiBaseUrl: "https://api.openai.com/v1",
        aiApiKey: "sk-secret",
        aiModel: "gpt-4o",
        fetchFn: async () =>
          new Response(
            JSON.stringify({
              choices: [
                {
                  message: {
                    content: JSON.stringify({
                      images: [
                        {
                          index: 0,
                          visual_summary: "Screenshot with markdown code blocks.",
                          visible_text: trickyVisibleText,
                        },
                      ],
                    }),
                  },
                },
              ],
            }),
            { status: 200, headers: { "Content-Type": "application/json" } },
          ),
      });
      assert.equal(directRes.visionStatus, "ok");
      assert.equal(directRes.items[0]!.visualSummary, "Screenshot with markdown code blocks.");
      assert.equal(directRes.items[0]!.visibleText, trickyVisibleText);

      // Prose-wrapped JSON whose inner string contains a malformed fenced block must fall back to outer trimmed {...}
      const proseRes = await describeFetchedImages([sampleImages[0]!], [sampleItems[0]!], {
        aiBaseUrl: "https://api.openai.com/v1",
        aiApiKey: "sk-secret",
        aiModel: "gpt-4o",
        fetchFn: async () =>
          new Response(
            JSON.stringify({
              choices: [
                {
                  message: {
                    content:
                      "Here is the transcription:\n"
                      + JSON.stringify({
                        images: [
                          {
                            index: 0,
                            visual_summary: "Prose-wrapped code screenshot.",
                            visible_text: "```json {not valid json} ```",
                          },
                        ],
                      })
                      + "\nThanks!",
                  },
                },
              ],
            }),
            { status: 200, headers: { "Content-Type": "application/json" } },
          ),
      });
      assert.equal(proseRes.visionStatus, "ok");
      assert.equal(proseRes.items[0]!.visualSummary, "Prose-wrapped code screenshot.");
      assert.equal(proseRes.items[0]!.visibleText, "```json {not valid json} ```");
    });
  });

  it("neutralizes UTF-16 lone surrogates in short strings and at truncation boundaries so outputs always satisfy isWellFormed()", async () => {
    await withImageVisionKillSwitch(undefined, async () => {
      const cases: Array<{ label: string; visualSummary: string; visibleText: string }> = [
        {
          label: "short string with lone high and low surrogates",
          visualSummary: "Hi \uD83D lone \uDC00 end",
          visibleText: "Line1 \uD800\nLine2 \uDFFF",
        },
        {
          label: "double lone high surrogates at truncation boundary",
          visualSummary: `${"A".repeat(597)}\uD83D\uD83DZZZ`,
          visibleText: `${"B".repeat(2497)}\uD83D\uD83DZZZ`,
        },
        {
          label: "lone high surrogate + space at truncation boundary",
          visualSummary: `${"A".repeat(597)}\uD83D ZZZ`,
          visibleText: `${"B".repeat(2497)}\uD83D ZZZ`,
        },
        {
          label: "truncated valid emoji surrogate pair at boundary",
          visualSummary: `${"A".repeat(598)}\uD83D\uDE00Z`,
          visibleText: `${"B".repeat(2498)}\uD83D\uDE00Z`,
        },
      ];

      for (const tc of cases) {
        const res = await describeFetchedImages([sampleImages[0]!], [sampleItems[0]!], {
          aiBaseUrl: "https://api.openai.com/v1",
          aiApiKey: "sk-secret",
          aiModel: "gpt-4o",
          fetchFn: async () =>
            new Response(
              JSON.stringify({
                choices: [
                  {
                    message: {
                      content: JSON.stringify({
                        images: [
                          {
                            index: 0,
                            visual_summary: tc.visualSummary,
                            visible_text: tc.visibleText,
                          },
                        ],
                      }),
                    },
                  },
                ],
              }),
              { status: 200, headers: { "Content-Type": "application/json" } },
            ),
        });
        assert.equal(res.visionStatus, "ok", tc.label);
        const summary = res.items[0]!.visualSummary;
        const text = res.items[0]!.visibleText;
        assert.ok(summary !== undefined && summary.length <= 600, `${tc.label}: summary length`);
        assert.ok(text !== undefined && text.length <= 2500, `${tc.label}: text length`);
        assert.equal(summary.isWellFormed(), true, `${tc.label}: summary must be well-formed`);
        assert.equal(text.isWellFormed(), true, `${tc.label}: text must be well-formed`);
      }
    });
  });

  it("caps 2xx vision JSON response body at 512 KiB via upfront Content-Length and streaming", async () => {
    await withImageVisionKillSwitch(undefined, async () => {
      // 1. Upfront Content-Length exceeds 512 KiB
      let upfrontPulled = false;
      let upfrontCanceled = false;
      const upfrontRes = await describeFetchedImages(sampleImages, sampleItems, {
        aiBaseUrl: "https://api.openai.com/v1",
        aiApiKey: "sk-secret",
        aiModel: "gpt-4o",
        fetchFn: async () => {
          const body = new ReadableStream<Uint8Array>(
            {
              pull(controller) {
                upfrontPulled = true;
                controller.close();
              },
              cancel() {
                upfrontCanceled = true;
              },
            },
            { highWaterMark: 0 },
          );
          return new Response(body, {
            status: 200,
            headers: {
              "Content-Type": "application/json",
              "Content-Length": String(512 * 1024 + 1),
            },
          });
        },
      });
      assert.equal(upfrontPulled, false);
      assert.equal(upfrontCanceled, true);
      assert.equal(upfrontRes.visionStatus, "failed");
      assert.equal(upfrontRes.visionError, "response_too_large");
      assert.equal(upfrontRes.images.length, 2);
      assert.equal(upfrontRes.items.length, 2);

      // 2. Streaming response without Content-Length exceeds 512 KiB
      let streamCanceled = false;
      let chunksDelivered = 0;
      const chunk = Buffer.alloc(200 * 1024, 0x61); // 200 KiB per chunk; 3rd pushes to 600 KiB > 512 KiB
      const streamRes = await describeFetchedImages(sampleImages, sampleItems, {
        aiBaseUrl: "https://api.openai.com/v1",
        aiApiKey: "sk-secret",
        aiModel: "gpt-4o",
        fetchFn: async () => {
          const body = new ReadableStream<Uint8Array>(
            {
              pull(controller) {
                chunksDelivered += 1;
                if (chunksDelivered <= 5) {
                  controller.enqueue(chunk);
                } else {
                  controller.close();
                }
              },
              cancel() {
                streamCanceled = true;
              },
            },
            { highWaterMark: 0 },
          );
          return new Response(body, {
            status: 200,
            headers: { "Content-Type": "application/json" },
          });
        },
      });
      assert.equal(streamCanceled, true);
      assert.equal(chunksDelivered, 3);
      assert.equal(streamRes.visionStatus, "failed");
      assert.equal(streamRes.visionError, "response_too_large");
      assert.equal(streamRes.images.length, 2);
      assert.equal(streamRes.items.length, 2);
    });
  });

  it("handles non-array images, duplicate/float/negative indices, and missing fields safely", async () => {
    await withImageVisionKillSwitch(undefined, async () => {
      // 1. Non-array `images` fails soft as invalid_json
      for (const badPayload of [
        { images: "not-an-array" },
        { images: { 0: { index: 0, visual_summary: "obj" } } },
        { images: [{ index: 0, visual_summary: "   ", visible_text: 42 }] },
      ]) {
        const res = await describeFetchedImages(sampleImages, sampleItems, {
          aiBaseUrl: "https://api.openai.com/v1",
          aiApiKey: "sk-secret",
          aiModel: "gpt-4o",
          fetchFn: async () =>
            new Response(
              JSON.stringify({
                choices: [{ message: { content: JSON.stringify(badPayload) } }],
              }),
              { status: 200, headers: { "Content-Type": "application/json" } },
            ),
        });
        assert.equal(res.visionStatus, "failed");
        assert.equal(res.visionError, "invalid_json");
        assert.equal(res.images.length, 2);
        assert.equal(res.items.length, 2);
      }

      // 2. Duplicate, float, negative, string indices are ignored while valid partial-field entries populate cleanly
      const mixedRes = await describeFetchedImages(sampleImages, sampleItems, {
        aiBaseUrl: "https://api.openai.com/v1",
        aiApiKey: "sk-secret",
        aiModel: "gpt-4o",
        fetchFn: async () =>
          new Response(
            JSON.stringify({
              choices: [
                {
                  message: {
                    content: JSON.stringify({
                      images: [
                        { index: -1, visual_summary: "negative", visible_text: "negative" },
                        { index: 0.5, visual_summary: "float", visible_text: "float" },
                        { index: "0", visual_summary: "string index", visible_text: "string index" },
                        { index: 0, visual_summary: "First entry wins" },
                        { index: 0, visual_summary: "Duplicate ignored", visible_text: "Duplicate text" },
                        { index: 1, visible_text: "Only visible text present" },
                      ],
                    }),
                  },
                },
              ],
            }),
            { status: 200, headers: { "Content-Type": "application/json" } },
          ),
      });
      assert.equal(mixedRes.visionStatus, "ok");
      assert.equal(mixedRes.items[0]!.visualSummary, "First entry wins");
      assert.equal(mixedRes.items[0]!.visibleText, undefined);
      assert.equal(mixedRes.items[1]!.visualSummary, undefined);
      assert.equal(mixedRes.items[1]!.visibleText, "Only visible text present");
    });
  });
});
