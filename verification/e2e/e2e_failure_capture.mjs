// SPDX-License-Identifier: MIT

import fs from "node:fs";
import os from "node:os";
import path from "node:path";

const DEFAULT_CHROME_BIN = "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome";
const CHROME_PATH_CANDIDATES = ["google-chrome", "chromium", "chromium-browser"];

const SENSITIVE_QUERY_KEYS = new Set([
  "token",
  "access_token",
  "refresh_token",
  "api_key",
  "apikey",
  "password",
  "passwd",
  "secret"
]);
const SENSITIVE_OBJ_KEYS = new Set([
  "memostoken",
  "memos_token",
  "accesstoken",
  "access_token",
  "refreshtoken",
  "refresh_token",
  "apikey",
  "api_key",
  "password",
  "passwd",
  "secret",
  "token",
  "authorization",
  "x-sidecar-token",
  "x-api-key"
]);
const URL_OBJ_KEY_RE = /^(?:url|href|uri|src|redirecturl|location)$/i;

const OVERLAY_INJECT_EXPR = `(() => {
  const root = document.documentElement;
  if (!root) {
    return { ok: false, targets: 0, covered: 0, reason: 'missing documentElement' };
  }
  const sensitiveHintRe = /password|token|secret|api[_-]?key/i;
  const visitedRoots = new Set();
  let targets = 0;
  let covered = 0;
  const isSensitive = (el) => {
    const tag = String(el.tagName || '').toLowerCase();
    if (el.hasAttribute && el.hasAttribute('data-secret')) return true;
    if (tag === 'input' && String(el.type || '').toLowerCase() === 'password') return true;
    if (tag === 'input' || tag === 'textarea') {
      const hint = [
        el.id || '',
        el.getAttribute('name') || '',
        el.getAttribute('aria-label') || '',
        el.getAttribute('placeholder') || ''
      ].join(' ');
      if (sensitiveHintRe.test(hint)) return true;
    }
    return false;
  };
  const getVisibleRect = (el, win) => {
    const cs = win && typeof win.getComputedStyle === 'function' ? win.getComputedStyle(el) : null;
    if (cs && (cs.display === 'none' || cs.visibility === 'hidden')) return null;
    const rect = typeof el.getBoundingClientRect === 'function' ? el.getBoundingClientRect() : null;
    if (!rect || rect.width <= 0 || rect.height <= 0) return null;
    return rect;
  };
  const clipBox = (box, clip) => {
    if (!clip) return box;
    const left = Math.max(box.left, clip.left);
    const top = Math.max(box.top, clip.top);
    const right = Math.min(box.right, clip.right);
    const bottom = Math.min(box.bottom, clip.bottom);
    if (right <= left || bottom <= top) return null;
    return { left, top, right, bottom, width: right - left, height: bottom - top };
  };
  const coverBox = (box) => {
    targets += 1;
    const cover = document.createElement('div');
    cover.setAttribute('data-cr-redaction-cover', '1');
    cover.style.setProperty('position', 'fixed', 'important');
    cover.style.setProperty('display', 'block', 'important');
    cover.style.setProperty('visibility', 'visible', 'important');
    cover.style.setProperty('opacity', '1', 'important');
    cover.style.setProperty('left', (Math.floor(box.left) - 2) + 'px', 'important');
    cover.style.setProperty('top', (Math.floor(box.top) - 2) + 'px', 'important');
    cover.style.setProperty('width', (Math.ceil(box.width) + 4) + 'px', 'important');
    cover.style.setProperty('height', (Math.ceil(box.height) + 4) + 'px', 'important');
    cover.style.setProperty('margin', '0', 'important');
    cover.style.setProperty('padding', '0', 'important');
    cover.style.setProperty('border', '0', 'important');
    cover.style.setProperty('background', '#000000', 'important');
    cover.style.setProperty('background-color', '#000000', 'important');
    cover.style.setProperty('z-index', '2147483647', 'important');
    cover.style.setProperty('pointer-events', 'none', 'important');
    cover.style.setProperty('box-sizing', 'border-box', 'important');
    root.appendChild(cover);
    if (cover.isConnected) {
      covered += 1;
    }
  };
  const walkRoot = (container, win, offsetX, offsetY, clip) => {
    if (!container || visitedRoots.has(container)) return;
    visitedRoots.add(container);
    const nodes = Array.from(container.querySelectorAll('*'));
    for (const el of nodes) {
      if (el.getAttribute && el.getAttribute('data-cr-redaction-cover') === '1') continue;
      if (isSensitive(el)) {
        const rect = getVisibleRect(el, win);
        if (rect) {
          const absBox = {
            left: offsetX + rect.left,
            top: offsetY + rect.top,
            right: offsetX + rect.left + rect.width,
            bottom: offsetY + rect.top + rect.height,
            width: rect.width,
            height: rect.height
          };
          const clipped = clipBox(absBox, clip);
          if (clipped) {
            coverBox(clipped);
          }
        }
      }
      if (el.shadowRoot) {
        walkRoot(el.shadowRoot, win, offsetX, offsetY, clip);
      }
      if (String(el.tagName || '').toLowerCase() === 'iframe') {
        try {
          const subDoc = el.contentDocument;
          const subWin = el.contentWindow || (subDoc && subDoc.defaultView) || null;
          if (subDoc && subDoc.documentElement) {
            const frameRect = getVisibleRect(el, win);
            if (frameRect) {
              const subOffsetX = offsetX + frameRect.left + (el.clientLeft || 0);
              const subOffsetY = offsetY + frameRect.top + (el.clientTop || 0);
              const innerW = el.clientWidth > 0 ? el.clientWidth : frameRect.width;
              const innerH = el.clientHeight > 0 ? el.clientHeight : frameRect.height;
              const frameBox = {
                left: subOffsetX,
                top: subOffsetY,
                right: subOffsetX + innerW,
                bottom: subOffsetY + innerH,
                width: innerW,
                height: innerH
              };
              const subClip = clipBox(frameBox, clip);
              if (subClip) {
                walkRoot(subDoc, subWin, subOffsetX, subOffsetY, subClip);
              }
            }
          }
        } catch {}
      }
    }
  };
  try {
    walkRoot(document, window, 0, 0, null);
    void root.offsetHeight;
    if (covered !== targets) {
      return { ok: false, targets, covered, reason: 'incomplete redaction coverage' };
    }
    return { ok: true, targets, covered };
  } catch (err) {
    return {
      ok: false,
      targets,
      covered,
      reason: String(err && err.message ? err.message : err)
    };
  }
})()`;

const OVERLAY_CLEANUP_EXPR = `(() => {
  const covers = Array.from(document.querySelectorAll('[data-cr-redaction-cover="1"]'));
  for (const el of covers) {
    el.remove();
  }
  return covers.length;
})()`;

const DOM_SNAPSHOT_EXPR = `(() => {
  const secretTextSet = new Set();
  for (const el of Array.from(document.querySelectorAll('[data-secret]'))) {
    const tag = String(el.tagName || '').toLowerCase();
    const txt = String(el.innerText || el.textContent || '').trim();
    if (txt) secretTextSet.add(txt);
    if ((tag === 'input' || tag === 'textarea') && typeof el.value === 'string') {
      const val = el.value.trim();
      if (val) secretTextSet.add(val);
    }
  }
  const secretTexts = Array.from(secretTextSet).sort((a, b) => b.length - a.length);
  const scrubInlineSecrets = (txt) => {
    let out = String(txt || '');
    for (const s of secretTexts) {
      out = out.split(s).join('[REDACTED]');
    }
    return out;
  };
  const sensitiveHintRe = /password|token|secret|api[_-]?key/i;
  const inputs = Array.from(document.querySelectorAll('input, textarea, select')).slice(0, 60).map((el) => {
    const tag = String(el.tagName || '').toLowerCase();
    const type = tag === 'input' ? String(el.type || 'text').toLowerCase() : tag;
    const hintText = [
      el.id || '',
      el.getAttribute('name') || '',
      el.getAttribute('aria-label') || '',
      el.getAttribute('placeholder') || ''
    ].join(' ');
    const isSecret = type === 'password' || el.hasAttribute('data-secret') || sensitiveHintRe.test(hintText);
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

function expandHome(rawPath) {
  if (rawPath === "~") return os.homedir();
  if (rawPath.startsWith("~/")) return path.join(os.homedir(), rawPath.slice(2));
  return rawPath;
}

function isExecutableFile(filePath) {
  try {
    const stat = fs.statSync(filePath);
    if (!stat.isFile()) return false;
    fs.accessSync(filePath, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

export function resolveChromeBinary(env = process.env) {
  const sourceEnv = env && typeof env === "object" ? env : {};
  for (const envKey of ["CODING_REWIND_CHROME_BIN", "CODING_REWIND_E2E_CHROME_BIN"]) {
    const raw = typeof sourceEnv[envKey] === "string" ? sourceEnv[envKey].trim() : "";
    if (raw) {
      return expandHome(raw);
    }
  }

  const checked = [DEFAULT_CHROME_BIN];
  if (isExecutableFile(DEFAULT_CHROME_BIN)) {
    return DEFAULT_CHROME_BIN;
  }

  const pathVar = typeof sourceEnv.PATH === "string" ? sourceEnv.PATH : "";
  const pathDirs = pathVar.split(path.delimiter).filter(Boolean);
  for (const exe of CHROME_PATH_CANDIDATES) {
    checked.push(exe);
    for (const dir of pathDirs) {
      const candidate = path.join(dir, exe);
      if (isExecutableFile(candidate)) {
        return candidate;
      }
    }
  }

  throw new Error(`Chrome binary not found (checked: ${checked.join(", ")})`);
}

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

function isSameOrWithin(candidatePath, rootPath) {
  const rel = path.relative(rootPath, candidatePath);
  return rel === "" || (!rel.startsWith("..") && !path.isAbsolute(rel));
}

function getForbiddenSystemTempRoots() {
  const candidates = [
    path.join(path.sep, "tmp"),
    path.join(path.sep, "private", "tmp")
  ];
  const roots = new Set();
  for (const candidate of candidates) {
    const resolved = path.resolve(candidate);
    roots.add(resolved);
    try {
      roots.add(fs.realpathSync(resolved));
    } catch {
      // Forbidden root may not exist on this platform (for example private tmp on Linux).
    }
  }
  return Array.from(roots);
}

function resolveWithExistingRealpath(lexicalPath) {
  let cursor = lexicalPath;
  const tail = [];
  while (true) {
    try {
      const realBase = fs.realpathSync(cursor);
      return tail.length > 0 ? path.join(realBase, ...tail.reverse()) : realBase;
    } catch (err) {
      if (err && err.code === "ENOENT") {
        const parent = path.dirname(cursor);
        if (parent === cursor) {
          return lexicalPath;
        }
        tail.push(path.basename(cursor));
        cursor = parent;
        continue;
      }
      return lexicalPath;
    }
  }
}

export function guardNotSystemTemp(rawPath) {
  if (typeof rawPath !== "string" || !rawPath.trim()) {
    throw new Error("Artifact directory path must be a non-empty string");
  }
  let expanded = rawPath.trim();
  if (expanded === "~") {
    expanded = os.homedir();
  } else if (expanded.startsWith("~/")) {
    expanded = path.join(os.homedir(), expanded.slice(2));
  }
  const lexicalPath = path.resolve(expanded);
  const forbiddenRoots = getForbiddenSystemTempRoots();
  for (const forbidden of forbiddenRoots) {
    if (isSameOrWithin(lexicalPath, forbidden)) {
      throw new Error(`Refusing to write failure artifacts under system temp directory: ${lexicalPath}`);
    }
  }

  const parsed = path.parse(lexicalPath);
  const relativeParts = lexicalPath.slice(parsed.root.length).split(path.sep).filter(Boolean);
  let current = parsed.root;
  for (const part of relativeParts) {
    current = path.join(current, part);
    let stat;
    try {
      stat = fs.lstatSync(current);
    } catch (err) {
      if (err && (err.code === "ENOENT" || err.code === "ENOTDIR")) {
        break;
      }
      throw err;
    }
    if (stat.isSymbolicLink()) {
      throw new Error(`Refusing symlinked artifact directory path: ${current}`);
    }
  }

  const canonicalPath = resolveWithExistingRealpath(lexicalPath);
  for (const forbidden of forbiddenRoots) {
    if (isSameOrWithin(canonicalPath, forbidden)) {
      throw new Error(`Refusing to write failure artifacts under system temp directory: ${canonicalPath}`);
    }
  }
  return canonicalPath;
}

function writeArtifactFileSync(filePath, data, encoding) {
  let stat = null;
  try {
    stat = fs.lstatSync(filePath);
  } catch (err) {
    if (!err || err.code !== "ENOENT") {
      throw err;
    }
  }
  if (stat && stat.isSymbolicLink()) {
    throw new Error(`Refusing symlinked artifact file: ${filePath}`);
  }
  if (encoding) {
    fs.writeFileSync(filePath, data, encoding);
  } else {
    fs.writeFileSync(filePath, data);
  }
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
  return raw ? guardNotSystemTemp(raw) : null;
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
  out = out.replace(/(\bBearer[ \t]+)(?:\[REDACTED\]|[^\s"',;<>)}\]])+/gi, "$1[REDACTED]");
  out = out.replace(/(\bAuthorization\s*:\s*Basic[ \t]+)(?:\[REDACTED\]|[^\s"',;<>)}\]])+/gi, "$1[REDACTED]");
  out = out.replace(/(\b(?:X-Sidecar-Token|X-Api-Key)\s*:\s*)(?:\[REDACTED\]|[^\s"',;<>)}\]])+/gi, "$1[REDACTED]");
  out = out.replace(
    /((?:[?&#;\s]|^)(?:token|access_token|refresh_token|api_key|apikey|password|passwd|secret)=)(?:\[REDACTED\]|[^&#\s"'<>)}\]\\])+/gi,
    "$1[REDACTED]"
  );
  out = out.replace(
    /((?:%3F|%26|%23)(?:token|access_token|refresh_token|api_key|apikey|password|passwd|secret)%3D)(?:\[REDACTED\]|(?!%26|%23)[^\s"'<>)}\]])+/gi,
    "$1[REDACTED]"
  );
  out = out.replace(
    /(\b(?:CODING_REWIND_MEMOS_TOKEN|ANTIGRAVITY_SIDECAR_UI_TOKEN|SIDECAR_TOKEN|MEMOS_E2E_TOKEN|[A-Z][A-Z0-9_]*(?:_TOKEN|_SECRET|_PASSWORD|_API_KEY))=)(["'])(?:\\.|(?!\2).)*\2/g,
    "$1$2[REDACTED]$2"
  );
  out = out.replace(
    /(\b(?:CODING_REWIND_MEMOS_TOKEN|ANTIGRAVITY_SIDECAR_UI_TOKEN|SIDECAR_TOKEN|MEMOS_E2E_TOKEN|[A-Z][A-Z0-9_]*(?:_TOKEN|_SECRET|_PASSWORD|_API_KEY))=)(?:\[REDACTED\]|[^\s"',;<>)}\]\\])+/g,
    "$1[REDACTED]"
  );
  out = out.replace(
    /("(?:memosToken|memos_token|accessToken|access_token|refreshToken|refresh_token|apiKey|api_key|token|password|passwd|secret|Authorization|X-Sidecar-Token|X-Api-Key)"\s*:\s*")((?:\\.|[^"\\])*)(")/gi,
    "$1[REDACTED]$3"
  );
  out = out.replace(
    /(\\"(?:memosToken|memos_token|accessToken|access_token|refreshToken|refresh_token|apiKey|api_key|token|password|passwd|secret|Authorization|X-Sidecar-Token|X-Api-Key)\\"\s*:\s*\\")((?:\\\\\\"|\\(?!")[\s\S]|[^"\\])*)(\\")/gi,
    "$1[REDACTED]$3"
  );
  out = out.replace(/\bsk-[A-Za-z0-9_-]{8,}(?![A-Za-z0-9_-])/g, "[REDACTED]");
  out = out.replace(/\bwhsec_[A-Za-z0-9+/=_-]{8,}(?![A-Za-z0-9+/=_-])/g, "[REDACTED]");
  out = out.replace(/\bghp_[A-Za-z0-9_]{8,}(?![A-Za-z0-9_])/g, "[REDACTED]");
  out = out.replace(/\bgho_[A-Za-z0-9_]{8,}(?![A-Za-z0-9_])/g, "[REDACTED]");
  out = out.replace(/\b(?:cr-e2e|qa-dsh|qa-gui|verify-tok)-[A-Za-z0-9_-]{8,}(?![A-Za-z0-9_-])/g, "[REDACTED]");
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
      const cleanKey = redactText(key, secrets);
      const trimmedKey = key.trim();
      const lowerKey = trimmedKey.toLowerCase();
      if (SENSITIVE_OBJ_KEYS.has(lowerKey) && typeof val === "string") {
        out[cleanKey] = "[REDACTED]";
      } else if (URL_OBJ_KEY_RE.test(trimmedKey) && typeof val === "string") {
        out[cleanKey] = redactUrl(val, secrets);
      } else {
        out[cleanKey] = walk(val, nextAncestors);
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

function isCdpConnectionOrTimeoutError(err) {
  const msg = String(err?.message || err || "");
  return /timed out|timeout|socket closed|not open|connection|econnreset|epipe|broken pipe|target closed|session closed|websocket/i.test(
    msg
  );
}

function isVerifiedOverlayResult(result) {
  return Boolean(
    result &&
      typeof result === "object" &&
      result.ok === true &&
      Number.isInteger(result.covered) &&
      Number.isInteger(result.targets) &&
      result.covered >= 0 &&
      result.covered === result.targets
  );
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
          const nameOrId = `${entry.id || ""} ${entry.name || ""} ${entry.ariaLabel || ""} ${entry.placeholder || ""}`;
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
  let resolvedOutDir = null;
  let secrets = [];
  try {
    if (!outDir || typeof outDir !== "string" || !outDir.trim()) {
      return { ok: false, outDir: null, artifacts, captureNotes: ["outDir not provided"] };
    }

    secrets = normalizeSecrets([...(Array.isArray(extraSecrets) ? extraSecrets : []), memosToken]);
    try {
      resolvedOutDir = guardNotSystemTemp(outDir);
    } catch (guardErr) {
      return {
        ok: false,
        outDir: null,
        artifacts,
        captureNotes: [redactText(guardErr?.message || String(guardErr), secrets)]
      };
    }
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
      let cdpUnusable = false;
      let shouldCleanupOverlay = false;
      let overlayVerified = false;
      try {
        const overlayResult = await withTimeout(
          evalCdp(pageCdp, OVERLAY_INJECT_EXPR),
          4000,
          "overlay injection"
        );
        if (isVerifiedOverlayResult(overlayResult)) {
          overlayVerified = true;
          shouldCleanupOverlay = true;
          if (typeof pageCdp.send === "function") {
            const shot = await withTimeout(
              pageCdp.send("Page.captureScreenshot", { format: "png" }),
              5000,
              "Page.captureScreenshot"
            );
            if (shot && typeof shot.data === "string" && shot.data.length > 0) {
              writeArtifactFileSync(path.join(resolvedOutDir, "failure_screen.png"), Buffer.from(shot.data, "base64"));
              artifacts.push("failure_screen.png");
            } else {
              captureNotes.push("screenshot returned empty base64 payload");
            }
          } else {
            captureNotes.push("pageCdp does not expose send() for Page.captureScreenshot");
          }
        } else {
          if (overlayResult && typeof overlayResult === "object" && Number(overlayResult.covered) > 0) {
            shouldCleanupOverlay = true;
          }
          const reason =
            overlayResult && typeof overlayResult === "object" && overlayResult.reason
              ? ` (${redactText(String(overlayResult.reason), secrets)})`
              : "";
          captureNotes.push(`screenshot skipped: redaction overlay unverified${reason}`);
        }
      } catch (shotErr) {
        if (isCdpConnectionOrTimeoutError(shotErr)) {
          cdpUnusable = true;
        } else {
          shouldCleanupOverlay = true;
        }
        const errDetail = redactText(shotErr?.message || String(shotErr), secrets);
        if (overlayVerified) {
          captureNotes.push(`screenshot capture failed: ${errDetail}`);
        } else {
          captureNotes.push(`screenshot skipped: redaction overlay unverified (${errDetail})`);
        }
      } finally {
        if (!cdpUnusable && shouldCleanupOverlay) {
          try {
            await withTimeout(evalCdp(pageCdp, OVERLAY_CLEANUP_EXPR), 3000, "overlay cleanup");
          } catch (cleanupErr) {
            if (isCdpConnectionOrTimeoutError(cleanupErr)) {
              cdpUnusable = true;
            }
            captureNotes.push(
              `overlay cleanup failed: ${redactText(cleanupErr?.message || String(cleanupErr), secrets)}`
            );
          }
        }
      }

      if (!cdpUnusable) {
        try {
          const rawDom = await withTimeout(evalCdp(pageCdp, DOM_SNAPSHOT_EXPR), 4000, "DOM snapshot");
          const domSnapshot = sanitizeDomSnapshot(rawDom, secrets);
          writeArtifactFileSync(
            path.join(resolvedOutDir, "dom_snapshot.json"),
            `${JSON.stringify(domSnapshot, null, 2)}\n`,
            "utf8"
          );
          artifacts.push("dom_snapshot.json");
        } catch (domErr) {
          captureNotes.push(`dom snapshot failed: ${redactText(domErr?.message || String(domErr), secrets)}`);
        }
      } else {
        captureNotes.push("overlay cleanup and dom snapshot skipped: CDP connection unusable");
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
        writeArtifactFileSync(
          path.join(resolvedOutDir, "memos_snapshot.json"),
          `${JSON.stringify(memosSnap, null, 2)}\n`,
          "utf8"
        );
        artifacts.push("memos_snapshot.json");
      } catch (memosErr) {
        captureNotes.push(`memos snapshot failed: ${redactText(memosErr?.message || String(memosErr), secrets)}`);
      }
    }

    try {
      const rawErrorText =
        error instanceof Error
          ? error.stack || error.message || String(error)
          : typeof error === "string"
            ? error
            : error != null
              ? String(error)
              : "Unknown error";

      const traceArtifacts = [...artifacts, "trace.json"];
      const tracePayload = {
        ok: false,
        suite: redactText(String(suite || "unknown"), secrets),
        capturedAt: new Date().toISOString(),
        error: redactText(rawErrorText, secrets),
        steps: redactObj(Array.isArray(steps) ? steps : [], secrets),
        consoleLogs: redactObj(Array.isArray(consoleLogs) ? consoleLogs : [], secrets),
        networkFailures: redactObj(Array.isArray(networkFailures) ? networkFailures : [], secrets),
        artifacts: traceArtifacts,
        captureNotes: redactObj(captureNotes, secrets)
      };
      writeArtifactFileSync(
        path.join(resolvedOutDir, "trace.json"),
        `${JSON.stringify(tracePayload, null, 2)}\n`,
        "utf8"
      );
      artifacts.push("trace.json");
    } catch (traceErr) {
      captureNotes.push(`trace write failed: ${redactText(traceErr?.message || String(traceErr), secrets)}`);
      return { ok: false, outDir: resolvedOutDir, artifacts, captureNotes };
    }

    return { ok: true, outDir: resolvedOutDir, artifacts, captureNotes };
  } catch (fatalErr) {
    captureNotes.push(`failure capture aborted: ${redactText(fatalErr?.message || String(fatalErr), secrets)}`);
    return { ok: false, outDir: resolvedOutDir, artifacts, captureNotes };
  }
}
