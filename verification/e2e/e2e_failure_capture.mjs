// SPDX-License-Identifier: MIT

import fs from "node:fs";
import path from "node:path";

const SENSITIVE_QUERY_KEYS = new Set(["token", "access_token", "api_key", "password", "secret"]);
const SENSITIVE_OBJ_KEYS = new Set([
  "memostoken",
  "memos_token",
  "accesstoken",
  "access_token",
  "apikey",
  "api_key",
  "password",
  "secret",
  "token",
  "authorization",
  "x-sidecar-token"
]);

const OVERLAY_INJECT_EXPR = `(() => {
  const nodes = Array.from(document.querySelectorAll('input, [data-secret]'));
  let count = 0;
  const root = document.body || document.documentElement;
  if (!root) return 0;
  for (const el of nodes) {
    const isPassword = el.tagName === 'INPUT' && String(el.type || '').toLowerCase() === 'password';
    const isSecretAttr = el.hasAttribute('data-secret');
    if (!isPassword && !isSecretAttr) continue;
    const cs = typeof window.getComputedStyle === 'function' ? window.getComputedStyle(el) : null;
    if (cs && (cs.display === 'none' || cs.visibility === 'hidden')) continue;
    const rect = el.getBoundingClientRect();
    if (!rect || rect.width <= 0 || rect.height <= 0) continue;
    const cover = document.createElement('div');
    cover.setAttribute('data-cr-redaction-cover', '1');
    cover.style.position = 'fixed';
    cover.style.left = Math.max(0, Math.floor(rect.left) - 2) + 'px';
    cover.style.top = Math.max(0, Math.floor(rect.top) - 2) + 'px';
    cover.style.width = (Math.ceil(rect.width) + 4) + 'px';
    cover.style.height = (Math.ceil(rect.height) + 4) + 'px';
    cover.style.background = '#000000';
    cover.style.zIndex = '2147483647';
    cover.style.pointerEvents = 'none';
    root.appendChild(cover);
    count += 1;
  }
  void document.documentElement.offsetHeight;
  return count;
})()`;

const OVERLAY_CLEANUP_EXPR = `(() => {
  const covers = Array.from(document.querySelectorAll('[data-cr-redaction-cover="1"]'));
  for (const el of covers) {
    el.remove();
  }
  return covers.length;
})()`;

const DOM_SNAPSHOT_EXPR = `(() => {
  const secretTexts = Array.from(document.querySelectorAll('[data-secret]'))
    .map((el) => String(el.innerText || el.textContent || '').trim())
    .filter(Boolean)
    .sort((a, b) => b.length - a.length);
  const scrubInlineSecrets = (txt) => {
    let out = String(txt || '');
    for (const s of secretTexts) {
      out = out.split(s).join('[REDACTED]');
    }
    return out;
  };
  const inputs = Array.from(document.querySelectorAll('input, textarea, select')).slice(0, 60).map((el) => {
    const tag = String(el.tagName || '').toLowerCase();
    const type = tag === 'input' ? String(el.type || 'text').toLowerCase() : tag;
    const isSecret = type === 'password' || el.hasAttribute('data-secret');
    const rawVal = typeof el.value === 'string' ? el.value : '';
    return {
      tag,
      type,
      id: el.id || '',
      name: el.getAttribute('name') || '',
      ariaLabel: el.getAttribute('aria-label') || '',
      value: isSecret ? '[REDACTED]' : scrubInlineSecrets(rawVal.slice(0, 200))
    };
  });
  const statusNodes = Array.from(
    document.querySelectorAll('#status, [role="status"], [role="alert"], [data-kind], .toast, .status, #statusText, #outbox-count')
  ).slice(0, 25);
  const visibleStatuses = [];
  for (const node of statusNodes) {
    const rect = node.getBoundingClientRect ? node.getBoundingClientRect() : null;
    if (rect && rect.width === 0 && rect.height === 0) continue;
    const txt = scrubInlineSecrets(String(node.textContent || '').trim());
    if (txt) {
      visibleStatuses.push({
        id: node.id || '',
        role: node.getAttribute('role') || '',
        kind: node.getAttribute('data-kind') || '',
        text: txt.slice(0, 300)
      });
    }
  }
  const rawBodyText = document.body ? String(document.body.innerText || document.body.textContent || '') : '';
  return {
    url: window.location ? String(window.location.href || '') : '',
    title: String(document.title || ''),
    readyState: String(document.readyState || ''),
    scrollY: typeof window.scrollY === 'number' ? Math.round(window.scrollY) : 0,
    inputs,
    visibleStatuses,
    bodyTextPreview: scrubInlineSecrets(rawBodyText.trim()).slice(0, 2000)
  };
})()`;

function normalizeSecrets(extraSecrets) {
  if (!extraSecrets) return [];
  const unique = new Set();
  for (const item of extraSecrets) {
    if (typeof item === "string" && item.length > 0) {
      unique.add(item);
    }
  }
  return Array.from(unique).sort((a, b) => b.length - a.length);
}

function redactHtmlPasswordValues(text) {
  return text.replace(/<input\b[^>]*>/gi, (tag) => {
    if (!/\btype\s*=\s*(?:"password"|'password'|password\b)/i.test(tag) && !/\bdata-secret\b/i.test(tag)) {
      return tag;
    }
    return tag.replace(/(\bvalue\s*=\s*)(?:"[^"]*"|'[^']*'|[^\s>]+)/gi, '$1"[REDACTED]"');
  });
}

function redactHtmlSecrets(html, extraSecrets = []) {
  let scrubbed = redactHtmlPasswordValues(String(html ?? ""));
  scrubbed = scrubbed.replace(
    /(<([a-z0-9-]+)\b[^>]*\bdata-secret\b[^>]*>)([\s\S]*?)(<\/\2>)/gi,
    "$1[REDACTED]$4"
  );
  return redactText(scrubbed, extraSecrets);
}

export function resolveArtifactDir(argv = process.argv.slice(2), env = process.env) {
  let raw = "";
  const args = Array.isArray(argv) ? argv : [];
  for (let i = 0; i < args.length; i += 1) {
    const arg = String(args[i] ?? "");
    if (arg === "--artifact-dir") {
      if (i + 1 < args.length) {
        raw = String(args[i + 1] ?? "").trim();
        i += 1;
      }
    } else if (arg.startsWith("--artifact-dir=")) {
      raw = arg.slice("--artifact-dir=".length).trim();
    }
  }
  if (!raw && env && typeof env.CODING_REWIND_E2E_ARTIFACT_DIR === "string") {
    raw = env.CODING_REWIND_E2E_ARTIFACT_DIR.trim();
  }
  return raw ? path.resolve(raw) : null;
}

export function redactText(input, extraSecrets = []) {
  if (input === null || input === undefined) {
    return "";
  }
  let out = String(input);
  const secrets = normalizeSecrets(extraSecrets);
  for (const secret of secrets) {
    out = out.split(secret).join("[REDACTED]");
    if (secret.length >= 4) {
      const encoded = encodeURIComponent(secret);
      if (encoded !== secret) {
        out = out.split(encoded).join("[REDACTED]");
      }
    }
  }
  out = out.replace(/(\bBearer\s+)(?:\[REDACTED\]|[^\s"',;)}\]])+/gi, "$1[REDACTED]");
  out = out.replace(/(\bX-Sidecar-Token\s*:\s*)(?:\[REDACTED\]|[^\s"',;)}\]])+/gi, "$1[REDACTED]");
  out = out.replace(
    /([?&](?:token|access_token|api_key|password|secret)=)(?:\[REDACTED\]|[^&#\s"'<>)}\]])+/gi,
    "$1[REDACTED]"
  );
  out = out.replace(
    /((?:%3F|%26)(?:token|access_token|api_key|password|secret)%3D)(?:\[REDACTED\]|(?!%26|%23)[^\s"'<>)}\]])+/gi,
    "$1[REDACTED]"
  );
  out = out.replace(
    /(\b(?:CODING_REWIND_MEMOS_TOKEN|ANTIGRAVITY_SIDECAR_UI_TOKEN|SIDECAR_TOKEN|MEMOS_E2E_TOKEN)=)(["'])(?:\\.|(?!\2).)*\2/g,
    "$1$2[REDACTED]$2"
  );
  out = out.replace(
    /(\b(?:CODING_REWIND_MEMOS_TOKEN|ANTIGRAVITY_SIDECAR_UI_TOKEN|SIDECAR_TOKEN|MEMOS_E2E_TOKEN)=)(?:\[REDACTED\]|[^\s"',;)}\]])+/g,
    "$1[REDACTED]"
  );
  out = out.replace(
    /("(?:memosToken|memos_token|accessToken|access_token|apiKey|api_key|token|password|secret|Authorization|X-Sidecar-Token)"\s*:\s*")((?:\\.|[^"\\])*)(")/gi,
    "$1[REDACTED]$3"
  );
  out = out.replace(/\bsk-[A-Za-z0-9_-]{8,}(?![A-Za-z0-9_-])/g, "[REDACTED]");
  out = out.replace(/\bwhsec_[A-Za-z0-9+/=_-]{8,}(?![A-Za-z0-9+/=_-])/g, "[REDACTED]");
  out = out.replace(/\bghp_[A-Za-z0-9_]{8,}(?![A-Za-z0-9_])/g, "[REDACTED]");
  out = out.replace(/\bgho_[A-Za-z0-9_]{8,}(?![A-Za-z0-9_])/g, "[REDACTED]");
  out = redactHtmlPasswordValues(out);
  return out;
}

export function redactUrl(rawUrl, extraSecrets = []) {
  if (rawUrl === null || rawUrl === undefined) {
    return "";
  }
  const input = String(rawUrl);
  if (!input) {
    return "";
  }
  try {
    const parsed = new URL(input);
    if (parsed.password) {
      parsed.password = "[REDACTED]";
    }
    const nextParams = new URLSearchParams();
    for (const [key, val] of parsed.searchParams.entries()) {
      if (SENSITIVE_QUERY_KEYS.has(key.toLowerCase())) {
        nextParams.append(key, "[REDACTED]");
      } else if (/^https?:\/\//i.test(val)) {
        nextParams.append(key, redactUrl(val, extraSecrets));
      } else {
        nextParams.append(key, redactText(val, extraSecrets));
      }
    }
    parsed.search = nextParams.toString();
    const serialized = parsed.toString().replace(/%5BREDACTED%5D/gi, "[REDACTED]");
    return redactText(serialized, extraSecrets);
  } catch {
    return redactText(input, extraSecrets);
  }
}

export function redactObj(value, extraSecrets = []) {
  const secrets = normalizeSecrets(extraSecrets);

  function walk(node, ancestors) {
    if (node === null || node === undefined) {
      return node;
    }
    if (typeof node === "string") {
      return redactText(node, secrets);
    }
    if (typeof node === "number" || typeof node === "boolean") {
      return node;
    }
    if (typeof node === "bigint") {
      return String(node);
    }
    if (node instanceof Date) {
      return node.toISOString();
    }
    if (node instanceof URL) {
      return redactUrl(node.toString(), secrets);
    }
    if (node instanceof Error) {
      return {
        name: String(node.name || "Error"),
        message: redactText(node.message || "", secrets),
        stack: redactText(node.stack || "", secrets)
      };
    }
    if (typeof node !== "object") {
      return redactText(String(node), secrets);
    }
    if (ancestors.has(node)) {
      return "[Circular]";
    }
    const nextAncestors = new Set(ancestors);
    nextAncestors.add(node);

    if (Array.isArray(node)) {
      return node.map((item) => walk(item, nextAncestors));
    }

    const out = {};
    for (const [key, val] of Object.entries(node)) {
      const lowerKey = key.toLowerCase();
      if (SENSITIVE_OBJ_KEYS.has(lowerKey) && typeof val === "string") {
        out[key] = "[REDACTED]";
      } else if ((lowerKey === "url" || lowerKey === "href") && typeof val === "string") {
        out[key] = redactUrl(val, secrets);
      } else {
        out[key] = walk(val, nextAncestors);
      }
    }
    return out;
  }

  return walk(value, new Set());
}

export async function fetchSanitizedMemosSnapshot({ memosUrl, memosToken, extraSecrets = [] } = {}) {
  const secrets = normalizeSecrets([...(Array.isArray(extraSecrets) ? extraSecrets : []), memosToken]);
  const base = String(memosUrl || "").trim().replace(/\/+$/, "");
  if (!base) {
    return {
      ok: false,
      memosUrl: "",
      count: 0,
      memos: [],
      error: "memosUrl not provided"
    };
  }
  const safeBaseUrl = redactUrl(base, secrets);
  try {
    const headers = { Accept: "application/json" };
    if (typeof memosToken === "string" && memosToken.length > 0) {
      headers.Authorization = `Bearer ${memosToken}`;
    }
    const resp = await fetch(`${base}/api/memos?pageSize=50`, {
      method: "GET",
      headers,
      signal: AbortSignal.timeout(4000)
    });
    if (!resp.ok) {
      return {
        ok: false,
        memosUrl: safeBaseUrl,
        status: resp.status,
        count: 0,
        memos: [],
        error: redactText(`HTTP ${resp.status}`, secrets)
      };
    }
    const payload = await resp.json();
    const rawMemos = Array.isArray(payload?.memos) ? payload.memos : [];
    const memos = rawMemos.map((memo) => {
      const rawContent = typeof memo?.content === "string" ? memo.content : "";
      const firstLineRaw = rawContent.split(/\r?\n/, 1)[0] || "";
      return {
        name: redactText(String(memo?.name || ""), secrets),
        visibility: redactText(String(memo?.visibility || ""), secrets),
        createTime: redactText(String(memo?.createTime || memo?.displayTime || ""), secrets),
        firstLine: redactText(firstLineRaw.slice(0, 200), secrets),
        contentLength: rawContent.length,
        redactedPreview: redactText(rawContent.slice(0, 240), secrets)
      };
    });
    return {
      ok: true,
      memosUrl: safeBaseUrl,
      status: resp.status,
      count: memos.length,
      memos
    };
  } catch (err) {
    return {
      ok: false,
      memosUrl: safeBaseUrl,
      count: 0,
      memos: [],
      error: redactText(err?.message || String(err), secrets)
    };
  }
}

async function withTimeout(promise, ms, label) {
  let timer = null;
  try {
    return await Promise.race([
      promise,
      new Promise((_, reject) => {
        timer = setTimeout(() => reject(new Error(`Timed out during ${label} (${ms}ms)`)), ms);
        timer.unref?.();
      })
    ]);
  } finally {
    if (timer !== null) {
      clearTimeout(timer);
    }
  }
}

async function evalCdp(pageCdp, expression) {
  if (pageCdp && typeof pageCdp.send === "function") {
    const res = await pageCdp.send("Runtime.evaluate", {
      expression,
      returnByValue: true,
      awaitPromise: true
    });
    if (res?.exceptionDetails) {
      const desc =
        res.exceptionDetails.exception?.description ||
        res.exceptionDetails.text ||
        "Runtime.evaluate exception";
      throw new Error(desc);
    }
    return res?.result?.value;
  }
  if (pageCdp && typeof pageCdp.evalValue === "function") {
    return pageCdp.evalValue(expression);
  }
  throw new Error("CDP client does not expose send() or evalValue()");
}

function sanitizeDomSnapshot(rawDom, secrets) {
  if (!rawDom || typeof rawDom !== "object") {
    return {
      url: "",
      title: "",
      readyState: "",
      scrollY: 0,
      inputs: [],
      visibleStatuses: [],
      bodyTextPreview: ""
    };
  }
  const sanitized = {
    url: typeof rawDom.url === "string" ? redactUrl(rawDom.url, secrets) : "",
    title: typeof rawDom.title === "string" ? redactText(rawDom.title, secrets) : "",
    readyState: typeof rawDom.readyState === "string" ? rawDom.readyState : "",
    scrollY: typeof rawDom.scrollY === "number" ? rawDom.scrollY : 0,
    inputs: Array.isArray(rawDom.inputs)
      ? rawDom.inputs.map((item) => {
          const entry = item && typeof item === "object" ? item : {};
          const type = String(entry.type || "").toLowerCase();
          const nameOrId = `${entry.id || ""} ${entry.name || ""} ${entry.ariaLabel || ""}`;
          const isSensitive =
            type === "password" || /(?:password|token|secret|api[_-]?key)/i.test(nameOrId);
          return {
            tag: String(entry.tag || ""),
            type,
            id: redactText(String(entry.id || ""), secrets),
            name: redactText(String(entry.name || ""), secrets),
            ariaLabel: redactText(String(entry.ariaLabel || ""), secrets),
            value: isSensitive ? "[REDACTED]" : redactText(String(entry.value || ""), secrets)
          };
        })
      : [],
    visibleStatuses: Array.isArray(rawDom.visibleStatuses) ? redactObj(rawDom.visibleStatuses, secrets) : [],
    bodyTextPreview: redactText(String(rawDom.bodyTextPreview ?? rawDom.text ?? ""), secrets)
  };
  if (typeof rawDom.html === "string") {
    sanitized.html = redactHtmlSecrets(rawDom.html, secrets);
  }
  return sanitized;
}

export async function captureSanitizedCdpFailure({
  pageCdp = null,
  outDir,
  suite = "unknown",
  error = null,
  extraSecrets = [],
  steps = [],
  consoleLogs = [],
  networkFailures = [],
  memosUrl = "",
  memosToken = ""
} = {}) {
  const captureNotes = [];
  const artifacts = [];
  if (!outDir || typeof outDir !== "string" || !outDir.trim()) {
    return { ok: false, outDir: null, artifacts, captureNotes: ["outDir not provided"] };
  }

  const resolvedOutDir = path.resolve(outDir.trim());
  const secrets = normalizeSecrets([...(Array.isArray(extraSecrets) ? extraSecrets : []), memosToken]);
  try {
    fs.mkdirSync(resolvedOutDir, { recursive: true });
  } catch (mkdirErr) {
    return {
      ok: false,
      outDir: resolvedOutDir,
      artifacts,
      captureNotes: [`mkdir failed: ${redactText(mkdirErr?.message || String(mkdirErr), secrets)}`]
    };
  }

  if (pageCdp) {
    try {
      await withTimeout(evalCdp(pageCdp, OVERLAY_INJECT_EXPR), 4000, "overlay injection");
      if (typeof pageCdp.send === "function") {
        const shot = await withTimeout(
          pageCdp.send("Page.captureScreenshot", { format: "png" }),
          5000,
          "Page.captureScreenshot"
        );
        if (shot && typeof shot.data === "string" && shot.data.length > 0) {
          fs.writeFileSync(path.join(resolvedOutDir, "failure_screen.png"), Buffer.from(shot.data, "base64"));
          artifacts.push("failure_screen.png");
        } else {
          captureNotes.push("screenshot returned empty base64 payload");
        }
      } else {
        captureNotes.push("pageCdp does not expose send() for Page.captureScreenshot");
      }
    } catch (shotErr) {
      captureNotes.push(`screenshot capture failed: ${redactText(shotErr?.message || String(shotErr), secrets)}`);
    } finally {
      try {
        await withTimeout(evalCdp(pageCdp, OVERLAY_CLEANUP_EXPR), 3000, "overlay cleanup");
      } catch (cleanupErr) {
        captureNotes.push(`overlay cleanup failed: ${redactText(cleanupErr?.message || String(cleanupErr), secrets)}`);
      }
    }

    try {
      const rawDom = await withTimeout(evalCdp(pageCdp, DOM_SNAPSHOT_EXPR), 4000, "DOM snapshot");
      const domSnapshot = sanitizeDomSnapshot(rawDom, secrets);
      fs.writeFileSync(
        path.join(resolvedOutDir, "dom_snapshot.json"),
        `${JSON.stringify(domSnapshot, null, 2)}\n`,
        "utf8"
      );
      artifacts.push("dom_snapshot.json");
    } catch (domErr) {
      captureNotes.push(`dom snapshot failed: ${redactText(domErr?.message || String(domErr), secrets)}`);
    }
  } else {
    captureNotes.push("no active pageCdp available at failure time");
  }

  if (typeof memosUrl === "string" && memosUrl.trim()) {
    try {
      const memosSnap = await fetchSanitizedMemosSnapshot({
        memosUrl: memosUrl.trim(),
        memosToken,
        extraSecrets: secrets
      });
      fs.writeFileSync(
        path.join(resolvedOutDir, "memos_snapshot.json"),
        `${JSON.stringify(memosSnap, null, 2)}\n`,
        "utf8"
      );
      artifacts.push("memos_snapshot.json");
    } catch (memosErr) {
      captureNotes.push(`memos snapshot failed: ${redactText(memosErr?.message || String(memosErr), secrets)}`);
    }
  }

  const rawErrorText =
    error instanceof Error
      ? error.stack || error.message || String(error)
      : typeof error === "string"
        ? error
        : error != null
          ? String(error)
          : "Unknown error";

  artifacts.push("trace.json");
  const tracePayload = {
    ok: false,
    suite: redactText(String(suite || "unknown"), secrets),
    capturedAt: new Date().toISOString(),
    error: redactText(rawErrorText, secrets),
    steps: redactObj(Array.isArray(steps) ? steps : [], secrets),
    consoleLogs: redactObj(Array.isArray(consoleLogs) ? consoleLogs : [], secrets),
    networkFailures: redactObj(Array.isArray(networkFailures) ? networkFailures : [], secrets),
    artifacts,
    captureNotes: redactObj(captureNotes, secrets)
  };
  try {
    fs.writeFileSync(
      path.join(resolvedOutDir, "trace.json"),
      `${JSON.stringify(tracePayload, null, 2)}\n`,
      "utf8"
    );
  } catch (traceErr) {
    captureNotes.push(`trace write failed: ${redactText(traceErr?.message || String(traceErr), secrets)}`);
    return { ok: false, outDir: resolvedOutDir, artifacts, captureNotes };
  }

  return { ok: true, outDir: resolvedOutDir, artifacts, captureNotes };
}
