import assert from "node:assert/strict";
import { describe, it } from "node:test";
import {
  collectPostImageCandidates,
  fetchPostImages,
  normalizeXImageFetchUrl,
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
});
