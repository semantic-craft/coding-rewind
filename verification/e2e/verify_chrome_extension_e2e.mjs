#!/usr/bin/env node
// SPDX-License-Identifier: MIT

import { spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { fileURLToPath } from "node:url";

import {
  captureSanitizedCdpFailure,
  redactText,
  resolveArtifactDir,
  resolveChromeBinary
} from "./e2e_failure_capture.mjs";

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(SCRIPT_DIR, "..", "..");
const EXTENSION_DIR = path.resolve(REPO_ROOT, "extensions", "web-clipper");
const MEMOS_SERVER_SCRIPT = path.resolve(REPO_ROOT, "verification", "e2e", "sqlite_memos_server.py");
const suiteSecrets = [];

const PARAGRAPH_ONE =
  "Alpha deterministic snippet proving closed shadow pill capture and text fragment scroll.";
const PARAGRAPH_TWO =
  "Bravo offline recovery snippet proving persisted local outbox survives Chromium restart.";

const ARTICLE_HTML = `<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Coding Rewind E2E Article</title>
  <style>
    body {
      margin: 0;
      padding: 0 32px;
      font: 400 18px/1.8 -apple-system, BlinkMacSystemFont, sans-serif;
      color: #111;
      background: #fff;
    }
    .top-spacer { height: 2800px; }
    .mid-spacer { height: 240px; }
    .bottom-spacer { height: 1800px; }
    article { max-width: 980px; margin: 0 auto; }
    p { margin: 24px 0; }
  </style>
</head>
<body>
  <div class="top-spacer">Top spacer heading for scroll provenance verification.</div>
  <article>
    <h1>Coding Rewind Verification Fixture</h1>
    <p id="p1">${PARAGRAPH_ONE}</p>
    <div class="mid-spacer"></div>
    <p id="p2">${PARAGRAPH_TWO}</p>
  </article>
  <div class="bottom-spacer"></div>
</body>
</html>`;

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function pollUntil(label, fn, { timeoutMs = 15000, intervalMs = 100 } = {}) {
  const deadline = Date.now() + timeoutMs;
  let lastError = null;
  while (Date.now() < deadline) {
    try {
      const value = await fn();
      if (value !== undefined && value !== null && value !== false) {
        return value;
      }
    } catch (err) {
      lastError = err;
    }
    await sleep(intervalMs);
  }
  const detail = lastError ? ` (last error: ${lastError.message})` : "";
  throw new Error(`Timed out waiting for ${label} after ${timeoutMs}ms${detail}`);
}

class CdpClient {
  constructor(wsUrl) {
    this.wsUrl = wsUrl;
    this.ws = null;
    this.nextId = 1;
    this.pending = new Map();
    this.listeners = new Map();
    this.closed = false;
  }

  async connect(timeoutMs = 10000) {
    await new Promise((resolve, reject) => {
      const ws = new WebSocket(this.wsUrl);
      this.ws = ws;
      const timer = setTimeout(() => {
        try {
          ws.close();
        } catch {}
        reject(new Error(`WebSocket connect timeout for ${this.wsUrl}`));
      }, timeoutMs);

      ws.addEventListener("open", () => {
        clearTimeout(timer);
        resolve();
      });

      ws.addEventListener("error", () => {
        clearTimeout(timer);
        reject(new Error(`WebSocket error for ${this.wsUrl}`));
      });

      ws.addEventListener("close", () => {
        this.closed = true;
        for (const entry of this.pending.values()) {
          clearTimeout(entry.timer);
          entry.reject(new Error(`CDP socket closed (${this.wsUrl})`));
        }
        this.pending.clear();
      });

      ws.addEventListener("message", (event) => {
        let msg;
        try {
          msg = JSON.parse(String(event.data));
        } catch {
          return;
        }
        if (typeof msg.id === "number") {
          const entry = this.pending.get(msg.id);
          if (!entry) return;
          this.pending.delete(msg.id);
          clearTimeout(entry.timer);
          if (msg.error) {
            entry.reject(new Error(`CDP ${entry.method} failed: ${msg.error.message || JSON.stringify(msg.error)}`));
          } else {
            entry.resolve(msg.result ?? {});
          }
          return;
        }
        if (typeof msg.method === "string") {
          const handlers = this.listeners.get(msg.method);
          if (handlers) {
            for (const handler of Array.from(handlers)) {
              try {
                handler(msg.params ?? {});
              } catch {}
            }
          }
        }
      });
    });
    return this;
  }

  on(method, handler) {
    let set = this.listeners.get(method);
    if (!set) {
      set = new Set();
      this.listeners.set(method, set);
    }
    set.add(handler);
    return () => set.delete(handler);
  }

  send(method, params = {}, timeoutMs = 15000) {
    if (this.closed || !this.ws || this.ws.readyState !== WebSocket.OPEN) {
      return Promise.reject(new Error(`CDP client is not open for ${method}`));
    }
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`CDP ${method} timed out after ${timeoutMs}ms`));
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer, method });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }

  async evalValue(expression, { awaitPromise = true } = {}) {
    const res = await this.send("Runtime.evaluate", {
      expression,
      returnByValue: true,
      awaitPromise
    });
    if (res.exceptionDetails) {
      const desc = res.exceptionDetails.exception?.description || res.exceptionDetails.text || "evaluation exception";
      throw new Error(`Runtime.evaluate failed: ${desc}`);
    }
    return res.result?.value;
  }

  async close() {
    if (!this.ws || this.closed) return;
    this.closed = true;
    for (const entry of this.pending.values()) {
      clearTimeout(entry.timer);
      entry.reject(new Error("CDP client closed"));
    }
    this.pending.clear();
    try {
      this.ws.close();
    } catch {}
  }
}

async function stopChildProcess(proc, label, timeoutMs = 8000) {
  if (!proc || proc.exitCode !== null || proc.signalCode !== null) return;
  const exitPromise = new Promise((resolve) => {
    proc.once("exit", () => resolve());
  });
  try {
    proc.kill("SIGTERM");
  } catch {
    return;
  }
  const raced = await Promise.race([
    exitPromise.then(() => "exited"),
    sleep(timeoutMs).then(() => "timeout")
  ]);
  if (raced === "timeout" && proc.exitCode === null && proc.signalCode === null) {
    try {
      proc.kill("SIGKILL");
    } catch {}
    await Promise.race([exitPromise, sleep(3000)]);
  }
  if (proc.exitCode === null && proc.signalCode === null) {
    throw new Error(`Failed to terminate ${label} (pid=${proc.pid})`);
  }
}

async function startMemosServer({ dbPath, port, token, readyFile }) {
  fs.rmSync(readyFile, { force: true });
  const stderrChunks = [];
  const proc = spawn(
    "python3",
    [
      "-B",
      MEMOS_SERVER_SCRIPT,
      "--db",
      dbPath,
      "--port",
      String(port),
      "--token",
      token,
      "--ready-file",
      readyFile
    ],
    {
      cwd: REPO_ROOT,
      stdio: ["ignore", "pipe", "pipe"]
    }
  );
  proc.stderr.on("data", (chunk) => stderrChunks.push(String(chunk)));

  const ready = await pollUntil(
    `sqlite_memos_server ready file (${path.basename(readyFile)})`,
    () => {
      if (proc.exitCode !== null) {
        throw new Error(`sqlite_memos_server exited early (${proc.exitCode}): ${stderrChunks.join("")}`);
      }
      if (!fs.existsSync(readyFile)) return null;
      return JSON.parse(fs.readFileSync(readyFile, "utf8"));
    },
    { timeoutMs: 10000, intervalMs: 50 }
  );

  await pollUntil(
    "sqlite_memos_server /healthz",
    async () => {
      const resp = await fetch(`${ready.url}/healthz`);
      return resp.ok;
    },
    { timeoutMs: 5000, intervalMs: 50 }
  );

  return {
    proc,
    url: ready.url,
    port: Number(new URL(ready.url).port)
  };
}

async function startArticleServer() {
  const server = http.createServer((req, res) => {
    const reqUrl = new URL(req.url || "/", "http://127.0.0.1");
    if (reqUrl.pathname === "/article") {
      res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
      res.end(ARTICLE_HTML);
      return;
    }
    res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8" });
    res.end("not found");
  });
  await new Promise((resolve, reject) => {
    server.once("error", reject);
    server.listen(0, "127.0.0.1", () => {
      server.removeListener("error", reject);
      resolve();
    });
  });
  const addr = server.address();
  return {
    server,
    url: `http://127.0.0.1:${addr.port}`
  };
}

async function launchChrome({ chromeBin, profileDir }) {
  fs.mkdirSync(profileDir, { recursive: true });
  const activePortFile = path.join(profileDir, "DevToolsActivePort");
  fs.rmSync(activePortFile, { force: true });

  const stderrChunks = [];
  const proc = spawn(
    chromeBin,
    [
      "--headless=new",
      "--no-first-run",
      "--no-default-browser-check",
      "--enable-unsafe-extension-debugging",
      `--user-data-dir=${profileDir}`,
      "--remote-debugging-port=0",
      "--window-size=1280,900",
      "about:blank"
    ],
    {
      cwd: REPO_ROOT,
      stdio: ["ignore", "pipe", "pipe"]
    }
  );
  proc.stderr.on("data", (chunk) => {
    if (stderrChunks.length < 40) stderrChunks.push(String(chunk));
  });

  const devToolsInfo = await pollUntil(
    "Chrome DevToolsActivePort",
    () => {
      if (proc.exitCode !== null) {
        throw new Error(`Chrome exited early (${proc.exitCode}): ${stderrChunks.join("")}`);
      }
      if (!fs.existsSync(activePortFile)) return null;
      const lines = fs.readFileSync(activePortFile, "utf8").split(/\r?\n/).map((s) => s.trim()).filter(Boolean);
      if (lines.length < 2) return null;
      const port = Number(lines[0]);
      if (!Number.isInteger(port) || port <= 0) return null;
      return { port, wsPath: lines[1] };
    },
    { timeoutMs: 15000, intervalMs: 100 }
  );

  const browserWsUrl = `ws://127.0.0.1:${devToolsInfo.port}${devToolsInfo.wsPath}`;
  const browserCdp = await new CdpClient(browserWsUrl).connect(10000);
  return {
    proc,
    port: devToolsInfo.port,
    browserCdp,
    openClients: [browserCdp]
  };
}

async function listDevToolsTargets(port) {
  const resp = await fetch(`http://127.0.0.1:${port}/json/list`);
  if (!resp.ok) {
    throw new Error(`Failed to fetch /json/list (HTTP ${resp.status})`);
  }
  return resp.json();
}

function appendConsoleEntry(consoleLogs, entry) {
  if (!Array.isArray(consoleLogs)) return;
  consoleLogs.push(entry);
  if (consoleLogs.length > 80) {
    consoleLogs.splice(0, consoleLogs.length - 80);
  }
}

async function openTab(chrome, url, { waitForComplete = true, consoleLogs = null } = {}) {
  const { targetId } = await chrome.browserCdp.send("Target.createTarget", { url });
  const target = await pollUntil(
    `CDP page target for ${url}`,
    async () => {
      const targets = await listDevToolsTargets(chrome.port);
      return targets.find((item) => item.id === targetId && item.webSocketDebuggerUrl) || null;
    },
    { timeoutMs: 10000, intervalMs: 50 }
  );

  const pageCdp = await new CdpClient(target.webSocketDebuggerUrl).connect(10000);
  chrome.openClients.push(pageCdp);
  const executionContexts = [];
  pageCdp.on("Runtime.executionContextCreated", (params) => {
    if (params?.context) {
      executionContexts.push(params.context);
    }
  });
  pageCdp.on("Runtime.consoleAPICalled", (params) => {
    const args = Array.isArray(params?.args)
      ? params.args.map((a) => (a?.value !== undefined ? String(a.value) : a?.description || a?.type || "")).join(" ")
      : "";
    appendConsoleEntry(consoleLogs, { type: params?.type || "log", text: args.slice(0, 500) });
  });
  pageCdp.on("Runtime.exceptionThrown", (params) => {
    const detail = params?.exceptionDetails?.exception?.description || params?.exceptionDetails?.text || "exception";
    appendConsoleEntry(consoleLogs, { type: "exception", text: String(detail).slice(0, 500) });
  });
  await pageCdp.send("Page.enable");
  await pageCdp.send("Runtime.enable");
  await pageCdp.send("DOM.enable");
  await chrome.browserCdp.send("Target.activateTarget", { targetId });

  if (waitForComplete) {
    await pollUntil(
      `document complete for ${url}`,
      async () => {
        const state = await pageCdp.evalValue("document.readyState");
        const href = await pageCdp.evalValue("location.href");
        return state === "complete" && href && href !== "about:blank";
      },
      { timeoutMs: 15000, intervalMs: 50 }
    );
  }

  return { targetId, pageCdp, executionContexts };
}

function getAttrFromCdpNode(node, attrName) {
  const attrs = Array.isArray(node?.attributes) ? node.attributes : [];
  for (let i = 0; i + 1 < attrs.length; i += 2) {
    if (attrs[i] === attrName) return attrs[i + 1];
  }
  return null;
}

function findNodeInCdpTree(root, predicate) {
  if (!root || typeof root !== "object") return null;
  if (predicate(root)) return root;
  if (Array.isArray(root.shadowRoots)) {
    for (const sr of root.shadowRoots) {
      const found = findNodeInCdpTree(sr, predicate);
      if (found) return found;
    }
  }
  if (Array.isArray(root.children)) {
    for (const child of root.children) {
      const found = findNodeInCdpTree(child, predicate);
      if (found) return found;
    }
  }
  if (root.contentDocument) {
    const found = findNodeInCdpTree(root.contentDocument, predicate);
    if (found) return found;
  }
  return null;
}

async function findClosedShadowPill(pageCdp, expectedState = "ready") {
  const { root } = await pageCdp.send("DOM.getDocument", { depth: -1, pierce: true });
  const host = findNodeInCdpTree(
    root,
    (node) => node.nodeType === 1 && getAttrFromCdpNode(node, "data-coding-rewind-ui") === "1"
  );
  if (!host) return null;
  const closedShadow = Array.isArray(host.shadowRoots)
    ? host.shadowRoots.find((sr) => sr.shadowRootType === "closed")
    : null;
  if (!closedShadow) return null;
  const pill = findNodeInCdpTree(closedShadow, (node) => {
    if (node.nodeType !== 1) return false;
    const cls = getAttrFromCdpNode(node, "class") || "";
    const state = getAttrFromCdpNode(node, "data-state") || "";
    return cls.split(/\s+/).includes("rw-pill") && state === expectedState;
  });
  if (!pill) return null;
  return { hostNodeId: host.nodeId, pillNodeId: pill.nodeId };
}

async function getViewportCenterForFixedNode(pageCdp, nodeId) {
  const { model } = await pageCdp.send("DOM.getBoxModel", { nodeId });
  const quad = model.border || model.content;
  const rawX = (quad[0] + quad[2] + quad[4] + quad[6]) / 4;
  const rawY = (quad[1] + quad[3] + quad[5] + quad[7]) / 4;
  const viewport = await pageCdp.evalValue(
    "({ scrollX: window.scrollX, scrollY: window.scrollY, vw: window.innerWidth, vh: window.innerHeight })"
  );
  const x = rawX > viewport.vw ? rawX - viewport.scrollX : rawX;
  const y = rawY > viewport.vh ? rawY - viewport.scrollY : rawY;
  const roundedX = Math.round(x);
  const roundedY = Math.round(y);
  if (roundedX < 0 || roundedX > viewport.vw || roundedY < 0 || roundedY > viewport.vh) {
    throw new Error(
      `Computed pill center (${roundedX}, ${roundedY}) outside viewport ${viewport.vw}x${viewport.vh} (raw=${rawX},${rawY})`
    );
  }
  return { x: roundedX, y: roundedY, rawX, rawY, viewport };
}

async function dispatchTrustedDragSelect(pageCdp, paragraphId) {
  const rect = await pageCdp.evalValue(`(() => {
    const el = document.getElementById(${JSON.stringify(paragraphId)});
    if (!el) return null;
    window.getSelection()?.removeAllRanges?.();
    el.scrollIntoView({ block: "center", behavior: "instant" });
    return new Promise((resolve) => {
      requestAnimationFrame(() => {
        const range = document.createRange();
        const textNode = el.firstChild;
        range.setStart(textNode, 0);
        range.setEnd(textNode, textNode.textContent.length);
        const rects = Array.from(range.getClientRects()).filter((r) => r.width > 0 && r.height > 0);
        const first = rects[0] || el.getBoundingClientRect();
        resolve({
          left: first.left,
          right: first.right,
          top: first.top,
          bottom: first.bottom,
          width: first.width,
          height: first.height,
          text: el.textContent || ""
        });
      });
    });
  })()`);

  if (!rect || rect.width < 60) {
    throw new Error(`Paragraph #${paragraphId} rect invalid or too narrow: ${JSON.stringify(rect)}`);
  }

  const startX = Math.max(1, Math.round(rect.left + 2));
  const endX = Math.round(rect.right - 2);
  const y = Math.round(rect.top + rect.height / 2);
  if (endX - startX < 60) {
    throw new Error(`Drag span too small for #${paragraphId}: ${endX - startX}px`);
  }

  await pageCdp.send("Input.dispatchMouseEvent", {
    type: "mouseMoved",
    x: startX,
    y,
    button: "none",
    buttons: 0
  });
  await pageCdp.send("Input.dispatchMouseEvent", {
    type: "mousePressed",
    x: startX,
    y,
    button: "left",
    buttons: 1,
    clickCount: 1
  });
  const steps = 6;
  for (let i = 1; i <= steps; i += 1) {
    const stepX = Math.round(startX + ((endX - startX) * i) / steps);
    await pageCdp.send("Input.dispatchMouseEvent", {
      type: "mouseMoved",
      x: stepX,
      y,
      button: "left",
      buttons: 1
    });
  }
  await pageCdp.send("Input.dispatchMouseEvent", {
    type: "mouseReleased",
    x: endX,
    y,
    button: "left",
    buttons: 0,
    clickCount: 1
  });

  const selectedText = await pageCdp.evalValue("String(window.getSelection()?.toString() || '').trim()");
  if (!selectedText || selectedText.length < 20) {
    throw new Error(`Trusted drag on #${paragraphId} produced insufficient selection: ${JSON.stringify(selectedText)}`);
  }
  return selectedText;
}

async function dispatchTrustedClick(pageCdp, x, y) {
  await pageCdp.send("Input.dispatchMouseEvent", {
    type: "mouseMoved",
    x,
    y,
    button: "none",
    buttons: 0
  });
  await pageCdp.send("Input.dispatchMouseEvent", {
    type: "mousePressed",
    x,
    y,
    button: "left",
    buttons: 1,
    clickCount: 1
  });
  await pageCdp.send("Input.dispatchMouseEvent", {
    type: "mouseReleased",
    x,
    y,
    button: "left",
    buttons: 0,
    clickCount: 1
  });
}

async function fetchAllMemos(memosUrl, token) {
  const resp = await fetch(`${memosUrl}/api/memos?pageSize=100`, {
    method: "GET",
    headers: { Authorization: `Bearer ${token}` }
  });
  if (!resp.ok) {
    throw new Error(`GET /api/memos failed with HTTP ${resp.status}`);
  }
  const data = await resp.json();
  return Array.isArray(data.memos) ? data.memos : [];
}

async function setOptionsFieldsAndSubmit(pageCdp, { urlValue, tokenValue, clickTestFirst = false }) {
  await pageCdp.evalValue(`(() => {
    const urlEl = document.getElementById("memos-url");
    const tokenEl = document.getElementById("memos-token");
    urlEl.value = ${JSON.stringify(urlValue)};
    urlEl.dispatchEvent(new Event("input", { bubbles: true }));
    urlEl.dispatchEvent(new Event("change", { bubbles: true }));
    tokenEl.value = ${JSON.stringify(tokenValue)};
    tokenEl.dispatchEvent(new Event("input", { bubbles: true }));
    tokenEl.dispatchEvent(new Event("change", { bubbles: true }));
  })()`);

  if (clickTestFirst) {
    await pageCdp.evalValue(`document.getElementById("test-btn").click()`);
    return;
  }
  await pageCdp.evalValue(`document.getElementById("settings-form").requestSubmit()`);
}

async function readOptionsStatus(pageCdp) {
  return pageCdp.evalValue(`(() => {
    const statusEl = document.getElementById("status");
    const outboxEl = document.getElementById("outbox-count");
    const flushBtn = document.getElementById("flush-btn");
    const tokenEl = document.getElementById("memos-token");
    return {
      kind: statusEl?.getAttribute("data-kind") || "",
      text: (statusEl?.textContent || "").trim(),
      outboxText: (outboxEl?.textContent || "").trim(),
      flushHidden: Boolean(flushBtn?.hidden),
      tokenInputValue: tokenEl?.value ?? ""
    };
  })()`);
}

function parseOutboxNumber(outboxText) {
  const match = String(outboxText || "").match(/(\d+)/);
  return match ? match[1] : null;
}

async function waitForOptionsInitialized(pageCdp) {
  await pollUntil(
    "options.html initial state",
    async () => {
      const ready = await pageCdp.evalValue(`(() => {
        const excluded = document.getElementById("excluded-domains");
        const outbox = document.getElementById("outbox-count");
        return Boolean(excluded && excluded.value.includes("docs.google.com") && outbox && /\\d+/.test(outbox.textContent || ""));
      })()`);
      return ready;
    },
    { timeoutMs: 10000, intervalMs: 50 }
  );
}

async function closeChromeCleanly(chrome) {
  if (!chrome) return;
  for (const client of chrome.openClients || []) {
    await client.close();
  }
  await stopChildProcess(chrome.proc, "Google Chrome", 10000);
}

async function main() {
  const jsonOutput = process.argv.includes("--json");
  const artifactDir = resolveArtifactDir();

  const runRoot = path.join(REPO_ROOT, ".build", `verify-chrome-ext-${Date.now()}-${process.pid}`);
  const chromeProfileDir = path.join(runRoot, "chrome-profile");
  const memosDbPath = path.join(runRoot, "memos.sqlite3");
  const readyFile1 = path.join(runRoot, "ready.json");
  const readyFile2 = path.join(runRoot, "ready2.json");
  const runToken = `cr-e2e-${crypto.randomBytes(12).toString("hex")}`;
  suiteSecrets.push(runToken);

  let memosHandle = null;
  let memosUrl = "";
  let articleHandle = null;
  let chromeHandle = null;
  let activePageCdp = null;
  const checks = [];
  const consoleLogs = [];
  const networkFailures = [];

  function recordCheck(name, detail) {
    checks.push({ name, ok: true, detail });
    if (!jsonOutput) {
      console.log(`PASS: ${name} (${detail})`);
    }
  }

  try {
    const chromeBin = resolveChromeBinary();
    try {
      fs.accessSync(chromeBin, fs.constants.X_OK);
    } catch {
      throw new Error(`Chrome binary not found or not executable: ${chromeBin}`);
    }
    fs.mkdirSync(runRoot, { recursive: true });

    memosHandle = await startMemosServer({
      dbPath: memosDbPath,
      port: 0,
      token: runToken,
      readyFile: readyFile1
    });
    memosUrl = memosHandle.url;
    const memosPort = memosHandle.port;
    articleHandle = await startArticleServer();
    const articleUrl = `${articleHandle.url}/article`;

    chromeHandle = await launchChrome({ chromeBin, profileDir: chromeProfileDir });
    const loadResult = await chromeHandle.browserCdp.send("Extensions.loadUnpacked", {
      path: EXTENSION_DIR
    });
    const extensionId = loadResult?.id;
    if (!extensionId) {
      throw new Error(`Extensions.loadUnpacked did not return extension id: ${JSON.stringify(loadResult)}`);
    }
    recordCheck("extension-loaded-unpacked", `id=${extensionId}`);

    const optionsUrl = `chrome-extension://${extensionId}/options.html`;
    const { targetId: optionsTargetId, pageCdp: optionsPage } = await openTab(chromeHandle, optionsUrl, { consoleLogs });
    activePageCdp = optionsPage;
    await waitForOptionsInitialized(optionsPage);

    await setOptionsFieldsAndSubmit(optionsPage, { urlValue: "", tokenValue: "" });
    const statusA = await pollUntil(
      "options Test A local-only status",
      async () => {
        const st = await readOptionsStatus(optionsPage);
        return st.kind === "ok" && /(?:disabled|未启用|未填写)/i.test(st.text) ? st : null;
      },
      { timeoutMs: 8000, intervalMs: 50 }
    );
    recordCheck("options-test-a-empty-url", `kind=${statusA.kind} text=${statusA.text}`);

    await setOptionsFieldsAndSubmit(optionsPage, { urlValue: memosUrl, tokenValue: "" });
    const statusB = await pollUntil(
      "options Test B missing-token warning",
      async () => {
        const st = await readOptionsStatus(optionsPage);
        return st.kind === "info" && /(?:token|令牌)/i.test(st.text) && st.text !== statusA.text ? st : null;
      },
      { timeoutMs: 8000, intervalMs: 50 }
    );
    recordCheck("options-test-b-missing-token", `kind=${statusB.kind} text=${statusB.text}`);

    await setOptionsFieldsAndSubmit(optionsPage, { urlValue: memosUrl, tokenValue: "wrong-tok" });
    const statusC = await pollUntil(
      "options Test C bad-token 401 error",
      async () => {
        const st = await readOptionsStatus(optionsPage);
        return st.kind === "error" && st.text.includes("401") ? st : null;
      },
      { timeoutMs: 10000, intervalMs: 50 }
    );
    recordCheck("options-test-c-bad-token-401", `kind=${statusC.kind} text=${statusC.text}`);

    await setOptionsFieldsAndSubmit(optionsPage, {
      urlValue: memosUrl,
      tokenValue: runToken,
      clickTestFirst: true
    });
    const statusDTest = await pollUntil(
      "options Test D test-connection ok",
      async () => {
        const st = await readOptionsStatus(optionsPage);
        return st.kind === "ok" && st.text.length > 0 ? st : null;
      },
      { timeoutMs: 10000, intervalMs: 50 }
    );
    await optionsPage.evalValue(`document.getElementById("settings-form").requestSubmit()`);
    const statusDSave = await pollUntil(
      "options Test D save-and-connected ok",
      async () => {
        const st = await readOptionsStatus(optionsPage);
        return st.kind === "ok" && /(?:connected|连接成功)/i.test(st.text) && st.text !== statusDTest.text && st.tokenInputValue === ""
          ? st
          : null;
      },
      { timeoutMs: 10000, intervalMs: 50 }
    );
    recordCheck("options-test-d-valid-token", `test=${statusDTest.text} | save=${statusDSave.text}`);

    const {
      targetId: articleTargetId,
      pageCdp: articlePage,
      executionContexts: articleContexts
    } = await openTab(chromeHandle, articleUrl, { consoleLogs });
    activePageCdp = articlePage;
    const expectedExtensionOrigin = `chrome-extension://${extensionId}`;
    await pollUntil(
      "content script isolated world on /article",
      () => articleContexts.some((ctx) => ctx.origin === expectedExtensionOrigin),
      { timeoutMs: 10000, intervalMs: 50 }
    );

    const selectedText1 = await dispatchTrustedDragSelect(articlePage, "p1");
    const pillInfo1 = await pollUntil(
      "closed shadow .rw-pill (ready) for paragraph 1",
      () => findClosedShadowPill(articlePage, "ready"),
      { timeoutMs: 10000, intervalMs: 50 }
    );
    const pillCenter1 = await getViewportCenterForFixedNode(articlePage, pillInfo1.pillNodeId);
    await dispatchTrustedClick(articlePage, pillCenter1.x, pillCenter1.y);

    const memo1 = await pollUntil(
      "paragraph 1 memo in Memos",
      async () => {
        const memos = await fetchAllMemos(memosUrl, runToken);
        return memos.find((m) => typeof m.content === "string" && m.content.includes(selectedText1)) || null;
      },
      { timeoutMs: 15000, intervalMs: 100 }
    );
    if (!memo1.content.includes("#source/web") || !memo1.content.includes("#rewind/pending")) {
      throw new Error(`Memo 1 missing required tags: ${memo1.content}`);
    }
    const escapedArticleUrl = articleUrl.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
    const fragmentRegex = new RegExp(`${escapedArticleUrl}#:~:text=[^\\s)]+`);
    const fragmentMatch = memo1.content.match(fragmentRegex);
    if (!fragmentMatch) {
      throw new Error(`Memo 1 missing W3C #:~:text= URL pointing to ${articleUrl}: ${memo1.content}`);
    }
    const fragmentUrl = fragmentMatch[0];
    recordCheck("shadow-pill-capture-p1", `memo=${memo1.name} selectedLen=${selectedText1.length}`);

    const { pageCdp: fragmentPage } = await openTab(chromeHandle, fragmentUrl, { consoleLogs });
    activePageCdp = fragmentPage;
    const scrolledY = await pollUntil(
      "W3C #:~:text= scrollY > 500",
      async () => {
        const y = await fragmentPage.evalValue("window.scrollY");
        return typeof y === "number" && y > 500 ? y : null;
      },
      { timeoutMs: 10000, intervalMs: 100 }
    );
    recordCheck("w3c-text-fragment-scroll", `scrollY=${Math.round(scrolledY)} url=${fragmentUrl}`);

    await stopChildProcess(memosHandle.proc, "sqlite_memos_server (phase 1)", 8000);
    memosHandle = null;
    await pollUntil(
      "sqlite_memos_server offline confirmation",
      async () => {
        try {
          await fetch(`${memosUrl}/healthz`);
          return false;
        } catch {
          return true;
        }
      },
      { timeoutMs: 5000, intervalMs: 100 }
    );

    await chromeHandle.browserCdp.send("Target.activateTarget", { targetId: articleTargetId });
    activePageCdp = articlePage;
    const selectedText2 = await dispatchTrustedDragSelect(articlePage, "p2");
    const pillInfo2 = await pollUntil(
      "closed shadow .rw-pill (ready) for paragraph 2",
      () => findClosedShadowPill(articlePage, "ready"),
      { timeoutMs: 10000, intervalMs: 50 }
    );
    const pillCenter2 = await getViewportCenterForFixedNode(articlePage, pillInfo2.pillNodeId);
    await dispatchTrustedClick(articlePage, pillCenter2.x, pillCenter2.y);

    await chromeHandle.browserCdp.send("Target.activateTarget", { targetId: optionsTargetId });
    activePageCdp = optionsPage;
    await pollUntil(
      "chrome.storage.local outbox length === 1",
      async () => {
        const len = await optionsPage.evalValue(
          `chrome.storage.local.get("outbox").then((r) => (Array.isArray(r.outbox) ? r.outbox.length : 0))`
        );
        return len === 1 ? len : null;
      },
      { timeoutMs: 10000, intervalMs: 50 }
    );
    await optionsPage.send("Page.reload", { ignoreCache: true });
    await waitForOptionsInitialized(optionsPage);
    const queuedStatus = await pollUntil(
      "options.html outbox-count === 1",
      async () => {
        const st = await readOptionsStatus(optionsPage);
        return parseOutboxNumber(st.outboxText) === "1" ? st : null;
      },
      { timeoutMs: 10000, intervalMs: 100 }
    );
    recordCheck("offline-queue-captured-p2", `outbox=${queuedStatus.outboxText}`);

    await closeChromeCleanly(chromeHandle);
    chromeHandle = null;
    activePageCdp = null;

    memosHandle = await startMemosServer({
      dbPath: memosDbPath,
      port: memosPort,
      token: runToken,
      readyFile: readyFile2
    });
    if (memosHandle.port !== memosPort) {
      throw new Error(`Restarted Memos server bound port ${memosHandle.port} instead of ${memosPort}`);
    }
    const memosBeforeChromeRestart = await fetchAllMemos(memosUrl, runToken);
    if (memosBeforeChromeRestart.some((m) => typeof m.content === "string" && m.content.includes(selectedText2))) {
      throw new Error("Paragraph 2 unexpectedly existed on Memos before Chrome restart recovery");
    }

    chromeHandle = await launchChrome({ chromeBin, profileDir: chromeProfileDir });
    const targetsAfterRestart = await listDevToolsTargets(chromeHandle.port);
    const expectedSwUrl = `chrome-extension://${extensionId}/background.js`;
    let activeExtensionId = extensionId;
    let reloadedUnpacked = false;
    if (!targetsAfterRestart.some((t) => t.url === expectedSwUrl)) {
      const reloaded = await chromeHandle.browserCdp.send("Extensions.loadUnpacked", {
        path: EXTENSION_DIR
      });
      activeExtensionId = reloaded?.id || extensionId;
      reloadedUnpacked = true;
      if (activeExtensionId !== extensionId) {
        throw new Error(`Extension ID changed across restart: ${extensionId} -> ${activeExtensionId}`);
      }
    }

    const { pageCdp: optionsPageAfterRestart } = await openTab(
      chromeHandle,
      `chrome-extension://${activeExtensionId}/options.html`,
      { consoleLogs }
    );
    activePageCdp = optionsPageAfterRestart;
    await waitForOptionsInitialized(optionsPageAfterRestart);

    const restartState = await readOptionsStatus(optionsPageAfterRestart);
    const initialRestartCount = parseOutboxNumber(restartState.outboxText);
    if (initialRestartCount === "1" && !restartState.flushHidden) {
      await optionsPageAfterRestart.evalValue(`document.getElementById("flush-btn").click()`);
    }

    const drainedStatus = await pollUntil(
      "options.html outbox-count === 0 after restart",
      async () => {
        const st = await readOptionsStatus(optionsPageAfterRestart);
        return parseOutboxNumber(st.outboxText) === "0" ? st : null;
      },
      { timeoutMs: 15000, intervalMs: 100 }
    );

    const finalMemos = await pollUntil(
      "paragraph 2 memo delivered after restart",
      async () => {
        const memos = await fetchAllMemos(memosUrl, runToken);
        const hasP1 = memos.some((m) => typeof m.content === "string" && m.content.includes(selectedText1));
        const p2 = memos.find((m) => typeof m.content === "string" && m.content.includes(selectedText2));
        return hasP1 && p2 ? { memos, p2 } : null;
      },
      { timeoutMs: 15000, intervalMs: 100 }
    );
    if (!finalMemos.p2.content.includes("#source/web") || !finalMemos.p2.content.includes("#rewind/pending")) {
      throw new Error(`Memo 2 missing required tags: ${finalMemos.p2.content}`);
    }
    recordCheck(
      "offline-queue-recovered-after-restart",
      `reloadedUnpacked=${reloadedUnpacked} initialCount=${initialRestartCount} finalOutbox=${drainedStatus.outboxText} memo=${finalMemos.p2.name} totalMemos=${finalMemos.memos.length}`
    );

    if (jsonOutput) {
      console.log(JSON.stringify({ ok: true, suite: "chrome-extension-e2e", checks }, null, 2));
    }
  } catch (err) {
    if (artifactDir) {
      try {
        await captureSanitizedCdpFailure({
          pageCdp: activePageCdp,
          outDir: artifactDir,
          suite: "chrome-extension-e2e",
          error: err,
          extraSecrets: suiteSecrets,
          steps: checks,
          consoleLogs,
          networkFailures,
          memosUrl,
          memosToken: runToken
        });
      } catch {}
    }
    throw err;
  } finally {
    await closeChromeCleanly(chromeHandle);
    if (memosHandle) {
      await stopChildProcess(memosHandle.proc, "sqlite_memos_server", 5000);
    }
    if (articleHandle?.server) {
      await new Promise((resolve) => articleHandle.server.close(() => resolve()));
    }
    fs.rmSync(runRoot, { recursive: true, force: true });
  }
}

main().catch((err) => {
  const jsonOutput = process.argv.includes("--json");
  const safeMessage = redactText(err?.message || String(err), suiteSecrets);
  const safeStack = err?.stack ? redactText(err.stack, suiteSecrets) : "";
  const safeError = safeStack || safeMessage;
  if (jsonOutput) {
    console.log(JSON.stringify({ ok: false, suite: "chrome-extension-e2e", error: safeError }, null, 2));
  } else {
    console.error(`FAIL: ${safeError}`);
  }
  process.exit(1);
});
