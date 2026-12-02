#!/usr/bin/env node
// SPDX-License-Identifier: MIT

import { execFileSync, spawn } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import http from "node:http";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

import {
  DshPrivateStore,
  unixMsToAppleSec,
  writePrivateJsonAtomic,
} from "../../dsh-plugin/coding-rewind-dsh/lib/handoff.js";
import * as dshHostPlugin from "../../dsh-plugin/coding-rewind-dsh/lib/index.js";
import {
  captureSanitizedCdpFailure,
  redactText,
  resolveArtifactDir,
  resolveChromeBinary,
} from "./e2e_failure_capture.mjs";

const SCRIPT_DIR = path.dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = path.resolve(SCRIPT_DIR, "..", "..");
const MEMOS_SERVER_SCRIPT = path.resolve(REPO_ROOT, "verification", "e2e", "sqlite_memos_server.py");
const BUILD_BUNDLE_SCRIPT = path.resolve(REPO_ROOT, "scripts", "build-app-bundle.sh");
const DSH_CLIENT_JS_PATH = path.resolve(REPO_ROOT, "dsh-plugin", "coding-rewind-dsh", "client.js");
const QA_KEYCHAIN_SERVICE = "com.codingrewind.memos.qa";
const QA_USERDEFAULTS_SUITE = "dev.codingrewind.qa.autodsh";
const suiteSecrets = [];

const TARGET_SESSION_ID = "sess-auto-orig";
const TARGET_SESSION_TITLE = "DSH Architecture Verification";
const USER_PROMPT_TEXT = "Explain how DSH closed shadow DOM capture stays isolated from host CSS.";
const ASSISTANT_REPLY_TEXT =
  "Closed shadow root keeps pill styling isolated while bridge watcher persists verbatim text.";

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
    this.listeners = new Set();
    this.closed = false;
  }

  onEvent(fn) {
    this.listeners.add(fn);
    return () => this.listeners.delete(fn);
  }

  async connect(timeoutMs = 10000) {
    await new Promise((resolve, reject) => {
      const ws = new WebSocket(this.wsUrl);
      this.ws = ws;
      let settled = false;
      const timer = setTimeout(() => {
        if (settled) return;
        settled = true;
        try {
          ws.close();
        } catch {
        }
        reject(new Error(`WebSocket connect timeout for ${this.wsUrl}`));
      }, timeoutMs);
      timer.unref?.();

      ws.addEventListener(
        "open",
        () => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          resolve();
        },
        { once: true },
      );
      ws.addEventListener(
        "error",
        (ev) => {
          if (settled) return;
          settled = true;
          clearTimeout(timer);
          reject(new Error(`WebSocket error: ${ev?.message || "connect failed"}`));
        },
        { once: true },
      );
      ws.addEventListener("message", (ev) => {
        let msg;
        try {
          msg = JSON.parse(String(ev.data));
        } catch {
          return;
        }
        if (typeof msg.id === "number" && this.pending.has(msg.id)) {
          const entry = this.pending.get(msg.id);
          this.pending.delete(msg.id);
          clearTimeout(entry.timer);
          if (msg.error) {
            entry.reject(new Error(`CDP ${entry.method} failed: ${msg.error.message || JSON.stringify(msg.error)}`));
          } else {
            entry.resolve(msg.result ?? {});
          }
        } else if (typeof msg.method === "string") {
          for (const fn of Array.from(this.listeners)) {
            try {
              fn(msg);
            } catch {
            }
          }
        }
      });
      ws.addEventListener("close", () => {
        this.closed = true;
        for (const entry of this.pending.values()) {
          clearTimeout(entry.timer);
          entry.reject(new Error(`CDP socket closed during ${entry.method}`));
        }
        this.pending.clear();
      });
    });
  }

  send(method, params = {}, timeoutMs = 15000) {
    if (this.closed || !this.ws || this.ws.readyState !== WebSocket.OPEN) {
      return Promise.reject(new Error(`CDP socket not open for ${method}`));
    }
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`CDP ${method} timed out after ${timeoutMs}ms`));
      }, timeoutMs);
      timer.unref?.();
      this.pending.set(id, { resolve, reject, timer, method });
      try {
        this.ws.send(JSON.stringify({ id, method, params }));
      } catch (err) {
        clearTimeout(timer);
        this.pending.delete(id);
        reject(err);
      }
    });
  }

  async evalValue(expression) {
    const res = await this.send("Runtime.evaluate", {
      expression,
      returnByValue: true,
      awaitPromise: true,
    });
    if (res?.exceptionDetails) {
      const msg = res.exceptionDetails.exception?.description || res.exceptionDetails.text || "Runtime.evaluate error";
      throw new Error(msg);
    }
    return res?.result?.value;
  }

  close() {
    this.closed = true;
    for (const entry of this.pending.values()) {
      clearTimeout(entry.timer);
      entry.reject(new Error(`CDP client closed during ${entry.method}`));
    }
    this.pending.clear();
    try {
      this.ws?.close();
    } catch {
    }
  }
}

function parseArgs(argv) {
  let appBundle = null;
  let jsonOutput = false;
  for (let i = 0; i < argv.length; i += 1) {
    const arg = argv[i];
    if (arg === "--json") {
      jsonOutput = true;
    } else if (arg === "--app-bundle") {
      if (i + 1 >= argv.length) {
        throw new Error("--app-bundle requires a path");
      }
      appBundle = path.resolve(argv[i + 1]);
      i += 1;
    } else if (arg === "--artifact-dir") {
      if (i + 1 >= argv.length) {
        throw new Error("--artifact-dir requires a path");
      }
      i += 1;
    } else if (arg.startsWith("--artifact-dir=")) {
    } else {
      throw new Error(`Unknown argument: ${arg}`);
    }
  }
  const artifactDir = resolveArtifactDir(argv);
  return { appBundle, jsonOutput, artifactDir };
}

function deleteQaKeychainItem() {
  for (let i = 0; i < 5; i += 1) {
    try {
      execFileSync("security", ["delete-generic-password", "-s", QA_KEYCHAIN_SERVICE], { stdio: "ignore" });
    } catch {
      break;
    }
  }
}

function cleanupQaPreferences(suite) {
  try {
    execFileSync("defaults", ["delete", suite], { stdio: "ignore" });
  } catch {
  }
  const plist = path.join(os.homedir(), "Library", "Preferences", `${suite}.plist`);
  for (let i = 0; i < 15; i += 1) {
    if (!fs.existsSync(plist)) break;
    try {
      fs.unlinkSync(plist);
    } catch {
    }
    Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 100);
  }
}

async function stopChildProcess(proc, timeoutMs = 5000) {
  if (!proc || proc.exitCode !== null || proc.killed) return;
  await new Promise((resolve) => {
    let settled = false;
    const finish = () => {
      if (settled) return;
      settled = true;
      resolve();
    };
    proc.once("exit", finish);
    try {
      proc.kill("SIGTERM");
    } catch {
      finish();
      return;
    }
    const timer = setTimeout(() => {
      if (proc.exitCode === null) {
        try {
          proc.kill("SIGKILL");
        } catch {
        }
      }
      setTimeout(finish, 300);
    }, timeoutMs);
    timer.unref?.();
  });
}

function resolveAppBundle(runRoot, providedBundle) {
  if (providedBundle) {
    const appBin = path.join(providedBundle, "Contents", "MacOS", "CodingRewindApp");
    const cliBin = path.join(providedBundle, "Contents", "Helpers", "coding-rewind");
    if (!fs.existsSync(appBin) || !fs.existsSync(cliBin)) {
      throw new Error(`Invalid --app-bundle: ${providedBundle}`);
    }
    return providedBundle;
  }
  const distDir = path.join(runRoot, "app-dist");
  const env = {
    ...process.env,
    SKIP_DEVELOPER_CREDENTIALS: "1",
    CODING_REWIND_QA: "1",
  };
  execFileSync(BUILD_BUNDLE_SCRIPT, [distDir], {
    cwd: REPO_ROOT,
    env,
    stdio: "pipe",
  });
  return path.join(distDir, "CodingRewind.app");
}

async function startMemosServer(runRoot, token) {
  const dbPath = path.join(runRoot, "memos.db");
  const readyFile = path.join(runRoot, "memos-ready.json");
  const proc = spawn(
    "python3",
    ["-B", MEMOS_SERVER_SCRIPT, "--db", dbPath, "--token", token, "--port", "0", "--ready-file", readyFile],
    { stdio: ["ignore", "pipe", "pipe"] },
  );

  const url = await pollUntil("sqlite_memos_server ready", async () => {
    if (proc.exitCode !== null) {
      throw new Error(`sqlite_memos_server exited early with code ${proc.exitCode}`);
    }
    if (!fs.existsSync(readyFile)) return null;
    const payload = JSON.parse(fs.readFileSync(readyFile, "utf8"));
    if (!payload?.url) return null;
    const res = await fetch(`${payload.url}/healthz`);
    return res.ok ? payload.url : null;
  });

  return { proc, url };
}

function runCli(cliBin, dataDir, memosUrl, token, args) {
  const out = execFileSync(cliBin, args, {
    env: {
      ...process.env,
      CODING_REWIND_QA: "1",
      CODING_REWIND_DATA_DIR: dataDir,
      CODING_REWIND_MEMOS_URL: memosUrl,
      CODING_REWIND_MEMOS_TOKEN: token,
    },
    encoding: "utf8",
  });
  return JSON.parse(out);
}

async function fetchJson(url, token) {
  const res = await fetch(url, {
    headers: {
      authorization: `Bearer ${token}`,
      accept: "application/json",
    },
  });
  const text = await res.text();
  if (!res.ok) {
    throw new Error(`HTTP ${res.status} for ${url}: ${text}`);
  }
  return text ? JSON.parse(text) : null;
}

function buildDshHarnessHtml() {
  return `<!doctype html>
<html lang="zh-CN">
<head>
  <meta charset="utf-8">
  <title>DSH Bridge E2E Harness</title>
  <style>
    body {
      margin: 0;
      padding: 28px;
      font: 400 16px/1.6 -apple-system, BlinkMacSystemFont, sans-serif;
      color: #111;
      background: #fafafa;
    }
    #session-bar {
      margin-bottom: 16px;
      padding: 8px 12px;
      background: #eef2f7;
      border-radius: 6px;
    }
    [data-text-interaction-source] {
      padding: 16px 20px;
      margin: 16px 0;
      background: #fff;
      border: 1px solid #ddd;
      border-radius: 8px;
      max-width: 780px;
    }
    #dsh-draft {
      width: 780px;
      height: 120px;
      margin-top: 24px;
      display: block;
    }
  </style>
</head>
<body>
  <div id="session-bar">Active session: <span id="active-session-id">${TARGET_SESSION_ID}</span></div>
  <div id="reply-box" data-text-interaction-source="1">
    <p id="dsh-reply-text">${ASSISTANT_REPLY_TEXT}</p>
  </div>
  <textarea id="dsh-draft" placeholder="DSH draft input"></textarea>
  <script>
    window.__dshRegistered = null;
    window.__ModuleLoader__ = {
      load(reg) {
        window.__dshRegistered = reg;
      }
    };
  </script>
  <script src="/client.js"></script>
  <script>
    (function () {
      const nowIso = new Date().toISOString();
      const sessionsById = {
        "${TARGET_SESSION_ID}": {
          id: "${TARGET_SESSION_ID}",
          displayTitle: "${TARGET_SESSION_TITLE}",
          updatedAt: nowIso,
          retainedBy: { mainView: 1 }
        },
        "sess-auto-handoff": {
          id: "sess-auto-handoff",
          displayTitle: "Handoff Draft Session",
          updatedAt: nowIso,
          retainedBy: { mainView: 0 }
        }
      };
      const listeners = new Set();
      const localeListeners = new Set();
      const state = {
        activeSessionId: "${TARGET_SESSION_ID}",
        openedSessions: [],
        draftCalls: [],
        ready: false
      };
      window.__dshState = state;

      function setActiveSession(sessionId) {
        if (!sessionsById[sessionId]) {
          sessionsById[sessionId] = {
            id: sessionId,
            displayTitle: sessionId,
            updatedAt: new Date().toISOString(),
            retainedBy: { mainView: 0 }
          };
        }
        for (const key of Object.keys(sessionsById)) {
          sessionsById[key].retainedBy = { mainView: key === sessionId ? 1 : 0 };
        }
        state.activeSessionId = sessionId;
        const badge = document.getElementById("active-session-id");
        if (badge) badge.textContent = sessionId;
        for (const fn of listeners) fn();
      }

      const services = {
        sessions: {
          list: {
            getSnapshot: () => ({ byId: { ...sessionsById }, phase: "ready" }),
            subscribe: (fn) => {
              listeners.add(fn);
              return () => listeners.delete(fn);
            }
          },
          binding: (sid) => ({ sessionId: sid }),
          refresh: async () => {}
        },
        workspaces: {
          list: {
            getSnapshot: () => ({
              items: [{ id: "ws-e2e", sessionIds: Object.keys(sessionsById) }],
              defaultWorkspaceId: "ws-e2e",
              phase: "ready"
            })
          }
        },
        uiWorkspace: {
          openWorkspace: async (workspaceId, beforeOpen) => {
            setActiveSession("sess-auto-handoff");
            if (typeof beforeOpen === "function") {
              beforeOpen("sess-auto-handoff");
            }
          },
          openSession: (sessionId) => {
            state.openedSessions.push(sessionId);
            setActiveSession(sessionId);
          }
        },
        conversation: {
          input: {
            requestDraftInitialization: (binding, options) => {
              const draftEl = document.getElementById("dsh-draft");
              if (draftEl) draftEl.value = String(options?.prompt || "");
              state.draftCalls.push({ sessionId: binding?.sessionId || null, prompt: String(options?.prompt || "") });
              return "applied";
            }
          }
        },
        locale: {
          getSnapshot: () => ({ active: "zh" }),
          subscribe: (fn) => {
            localeListeners.add(fn);
            return () => localeListeners.delete(fn);
          }
        }
      };

      const ctx = {
        get: (key) => services[key],
        effect: () => {},
        inject: (keys, cb) => {
          if (keys.every((k) => services[k] !== undefined)) {
            cb(ctx);
          }
        }
      };

      const mod = window.__dshRegistered.factory(() => {
        throw new Error("unexpected require");
      });
      window.__dshClientInstance = mod.apply(ctx, { pollTimeoutMs: 1200 });
      state.ready = true;
    })();
  </script>
</body>
</html>`;
}

async function startDshHostServer(dataDir) {
  const clientSource = fs.readFileSync(DSH_CLIENT_JS_PATH, "utf8");
  const harnessHtml = buildDshHarnessHtml();
  const routes = new Map();
  const cleanups = [];

  const sessionQuery = {
    async readSession(sessionId) {
      if (sessionId === TARGET_SESSION_ID) {
        return {
          events: [
            {
              type: "user/message",
              data: {
                source: { kind: "user" },
                content: [{ type: "text", text: USER_PROMPT_TEXT }],
              },
            },
            {
              type: "assistant/message",
              data: {
                message: {
                  content: [{ type: "text", text: ASSISTANT_REPLY_TEXT }],
                },
              },
            },
          ],
        };
      }
      return { events: [] };
    },
    async readTitleSnapshots(sessionIds) {
      return sessionIds.map((sid) => ({
        status: "fulfilled",
        value: {
          title: {
            title: sid === TARGET_SESSION_ID ? TARGET_SESSION_TITLE : sid,
          },
        },
      }));
    },
  };

  const webServer = {
    register(route) {
      routes.set(route.path, route.handler);
      return () => routes.delete(route.path);
    },
  };

  const hostCtx = {
    webServer,
    sessionQuery,
    get(key) {
      if (key === "webServer") return webServer;
      if (key === "sessionQuery") return sessionQuery;
      return undefined;
    },
    inject(deps, cb) {
      if (deps.includes("webServer")) {
        cb(hostCtx);
      }
    },
    effect(fn) {
      const cleanup = fn();
      if (typeof cleanup === "function") {
        cleanups.push(cleanup);
      }
    },
  };

  dshHostPlugin.apply(hostCtx, { dataDir, scanIntervalMs: 100 });

  const server = http.createServer((req, res) => {
    const reqPath = new URL(req.url || "/", "http://127.0.0.1").pathname;
    if (routes.has(reqPath)) {
      Promise.resolve(routes.get(reqPath)(req, res)).catch((err) => {
        if (!res.writableEnded) {
          res.writeHead(500, { "content-type": "application/json" });
          res.end(JSON.stringify({ ok: false, error: err?.message || "internal_error" }));
        }
      });
      return;
    }
    if (req.method === "GET" && reqPath === "/") {
      res.writeHead(200, { "content-type": "text/html; charset=utf-8", "cache-control": "no-store" });
      res.end(harnessHtml);
      return;
    }
    if (req.method === "GET" && reqPath === "/client.js") {
      res.writeHead(200, { "content-type": "application/javascript; charset=utf-8", "cache-control": "no-store" });
      res.end(clientSource);
      return;
    }
    res.writeHead(404);
    res.end("not found");
  });

  await new Promise((resolve) => server.listen(0, "127.0.0.1", resolve));
  const { port } = server.address();
  return {
    server,
    port,
    origin: `http://127.0.0.1:${port}`,
    async close() {
      for (const fn of cleanups.splice(0)) {
        try {
          fn();
        } catch {
        }
      }
      await new Promise((resolve) => {
        server.closeAllConnections?.();
        server.close(() => resolve());
      });
    },
  };
}

async function launchHeadlessChrome(chromeBin, profileDir, initialUrl, consoleLogs = null) {
  fs.mkdirSync(profileDir, { recursive: true });
  const proc = spawn(
    chromeBin,
    [
      "--headless=new",
      "--remote-debugging-port=0",
      `--user-data-dir=${profileDir}`,
      "--no-first-run",
      "--no-default-browser-check",
      "--disable-background-networking",
      "--disable-sync",
      "--window-size=1280,860",
      initialUrl,
    ],
    { stdio: ["ignore", "pipe", "pipe"] },
  );

  let stderrBuf = "";
  proc.stderr.on("data", (chunk) => {
    stderrBuf += chunk.toString("utf8");
  });

  const wsUrl = await pollUntil("Chrome DevTools listening URL", () => {
    if (proc.exitCode !== null) {
      throw new Error(`Chrome exited early (${proc.exitCode}): ${stderrBuf.slice(-400)}`);
    }
    const match = stderrBuf.match(/DevTools listening on (ws:\/\/127\.0\.0\.1:\d+\/devtools\/browser\/[^\s]+)/);
    return match ? match[1] : null;
  });

  const port = Number(new URL(wsUrl).port);
  const browserCdp = new CdpClient(wsUrl);
  await browserCdp.connect();

  const pageTarget = await pollUntil("Chrome DSH harness page target", async () => {
    const res = await fetch(`http://127.0.0.1:${port}/json/list`);
    const list = await res.json();
    return list.find((t) => t.type === "page" && typeof t.url === "string" && t.url.startsWith(initialUrl)) || null;
  });

  const pageCdp = new CdpClient(pageTarget.webSocketDebuggerUrl);
  if (Array.isArray(consoleLogs)) {
    pageCdp.onEvent((msg) => {
      if (msg?.method === "Runtime.consoleAPICalled") {
        const params = msg.params || {};
        const args = Array.isArray(params.args)
          ? params.args.map((a) => (a?.value !== undefined ? String(a.value) : a?.description || a?.type || "")).join(" ")
          : "";
        consoleLogs.push({ type: params.type || "log", text: args.slice(0, 500) });
        if (consoleLogs.length > 80) consoleLogs.splice(0, consoleLogs.length - 80);
      } else if (msg?.method === "Runtime.exceptionThrown") {
        const detail = msg.params?.exceptionDetails?.exception?.description || msg.params?.exceptionDetails?.text || "exception";
        consoleLogs.push({ type: "exception", text: String(detail).slice(0, 500) });
        if (consoleLogs.length > 80) consoleLogs.splice(0, consoleLogs.length - 80);
      }
    });
  }
  await pageCdp.connect();
  await pageCdp.send("Runtime.enable");
  await pageCdp.send("DOM.enable");
  await pageCdp.send("Page.enable");

  return { proc, port, browserCdp, pageCdp };
}

function getNodeAttr(node, name) {
  const attrs = node?.attributes;
  if (!Array.isArray(attrs)) return null;
  for (let i = 0; i < attrs.length; i += 2) {
    if (attrs[i] === name) return attrs[i + 1];
  }
  return null;
}

function findNodeRecursive(node, predicate) {
  if (!node || typeof node !== "object") return null;
  if (predicate(node)) return node;
  for (const child of node.children || []) {
    const found = findNodeRecursive(child, predicate);
    if (found) return found;
  }
  for (const sr of node.shadowRoots || []) {
    const found = findNodeRecursive(sr, predicate);
    if (found) return found;
  }
  return null;
}

async function findClosedShadowPill(pageCdp) {
  const doc = await pageCdp.send("DOM.getDocument", { depth: -1, pierce: true });
  const host = findNodeRecursive(doc.root, (n) => getNodeAttr(n, "data-coding-rewind-dsh-ui") === "1");
  if (!host) return null;
  const pill = findNodeRecursive(host, (n) => {
    const cls = getNodeAttr(n, "class") || "";
    return n.nodeName === "BUTTON" && cls.split(/\s+/).includes("rw-pill");
  });
  if (!pill) return null;
  return {
    nodeId: pill.nodeId,
    state: getNodeAttr(pill, "data-state") || "",
  };
}

async function quadCenter(pageCdp, nodeId) {
  const model = await pageCdp.send("DOM.getBoxModel", { nodeId });
  const border = model?.model?.border;
  if (!Array.isArray(border) || border.length < 8) {
    throw new Error(`No box model border for nodeId=${nodeId}`);
  }
  const x = (border[0] + border[2] + border[4] + border[6]) / 4;
  const y = (border[1] + border[3] + border[5] + border[7]) / 4;
  return { x, y };
}

async function trustedDragSelect(pageCdp, selector) {
  const rect = await pageCdp.evalValue(`(() => {
    const el = document.querySelector(${JSON.stringify(selector)});
    if (!el) return null;
    const range = document.createRange();
    range.selectNodeContents(el);
    const rects = Array.from(range.getClientRects());
    if (rects.length === 0) return null;
    const first = rects[0];
    const last = rects[rects.length - 1];
    return {
      startX: first.left + 2,
      startY: first.top + first.height / 2,
      endX: last.right - 2,
      endY: last.top + last.height / 2
    };
  })()`);
  if (!rect) {
    throw new Error(`Could not resolve text rect for ${selector}`);
  }
  await pageCdp.send("Input.dispatchMouseEvent", {
    type: "mouseMoved",
    x: rect.startX,
    y: rect.startY,
    button: "none",
    buttons: 0,
  });
  await pageCdp.send("Input.dispatchMouseEvent", {
    type: "mousePressed",
    x: rect.startX,
    y: rect.startY,
    button: "left",
    buttons: 1,
    clickCount: 1,
  });
  const steps = 6;
  for (let i = 1; i <= steps; i += 1) {
    const t = i / steps;
    await pageCdp.send("Input.dispatchMouseEvent", {
      type: "mouseMoved",
      x: rect.startX + (rect.endX - rect.startX) * t,
      y: rect.startY + (rect.endY - rect.startY) * t,
      button: "left",
      buttons: 1,
    });
  }
  await pageCdp.send("Input.dispatchMouseEvent", {
    type: "mouseReleased",
    x: rect.endX,
    y: rect.endY,
    button: "left",
    buttons: 0,
    clickCount: 1,
  });
}

async function trustedClick(pageCdp, x, y) {
  await pageCdp.send("Input.dispatchMouseEvent", {
    type: "mouseMoved",
    x,
    y,
    button: "none",
    buttons: 0,
  });
  await pageCdp.send("Input.dispatchMouseEvent", {
    type: "mousePressed",
    x,
    y,
    button: "left",
    buttons: 1,
    clickCount: 1,
  });
  await pageCdp.send("Input.dispatchMouseEvent", {
    type: "mouseReleased",
    x,
    y,
    button: "left",
    buttons: 0,
    clickCount: 1,
  });
}

async function main() {
  const { appBundle: providedBundle, jsonOutput, artifactDir } = parseArgs(process.argv.slice(2));
  const ts = Math.floor(Date.now() / 1000);
  const runRoot = path.join(REPO_ROOT, ".build", `verify-dsh-e2e-${ts}-${process.pid}`);
  const dataDir = path.join(runRoot, "data");
  const chromeProfileDir = path.join(runRoot, "chrome-profile");
  fs.mkdirSync(dataDir, { recursive: true, mode: 0o700 });
  fs.chmodSync(dataDir, 0o700);

  const runToken = `qa-dsh-${crypto.randomBytes(12).toString("hex")}`;
  suiteSecrets.push(runToken);
  const checks = [];
  const consoleLogs = [];
  const networkFailures = [];

  function record(name, detail) {
    checks.push({ name, status: "pass", detail });
    if (!jsonOutput) {
      console.log(`PASS [${name}]: ${detail}`);
    }
  }

  let memosHandle = null;
  let memosUrl = "";
  let dshServer = null;
  let chromeHandle = null;
  let activePageCdp = null;
  let qaProc = null;

  try {
    const chromeBin = resolveChromeBinary();
    try {
      fs.accessSync(chromeBin, fs.constants.X_OK);
    } catch {
      throw new Error(`Chrome binary not found or not executable: ${chromeBin}`);
    }
    const appBundle = resolveAppBundle(runRoot, providedBundle);
    const appBin = path.join(appBundle, "Contents", "MacOS", "CodingRewindApp");
    const cliBin = path.join(appBundle, "Contents", "Helpers", "coding-rewind");

    deleteQaKeychainItem();
    cleanupQaPreferences(QA_USERDEFAULTS_SUITE);

    memosHandle = await startMemosServer(runRoot, runToken);
    memosUrl = memosHandle.url;

    const seededOrig = runCli(cliBin, dataDir, memosUrl, runToken, [
      "create",
      "--text",
      "Seeded DSH origin snippet for session jump.",
      "--title",
      "DSH Origin Seed",
      "--source",
      "dsh",
      "--source-title",
      TARGET_SESSION_TITLE,
      "--source-url",
      `dsh-session://${TARGET_SESSION_ID}`,
      "--json",
    ]);
    const seededHandoff = runCli(cliBin, dataDir, memosUrl, runToken, [
      "create",
      "--text",
      "Seeded snippet payload for DSH prefillDraft handoff.",
      "--title",
      "DSH Handoff Seed",
      "--json",
    ]);
    record("seed-dsh-memos", `orig=${seededOrig.id} handoff=${seededHandoff.id}`);

    dshServer = await startDshHostServer(dataDir);
    chromeHandle = await launchHeadlessChrome(chromeBin, chromeProfileDir, `${dshServer.origin}/`, consoleLogs);
    const { pageCdp } = chromeHandle;
    activePageCdp = pageCdp;

    await pollUntil("DSH harness client.js ready", async () => {
      return (await pageCdp.evalValue("Boolean(window.__dshState && window.__dshState.ready)")) === true;
    });

    const activeSessionFile = path.join(dataDir, "dsh-active-session.json");
    const activeSnapshot = await pollUntil("dsh-active-session.json written by real DSH plugin", () => {
      if (!fs.existsSync(activeSessionFile)) return null;
      const parsed = JSON.parse(fs.readFileSync(activeSessionFile, "utf8"));
      return parsed?.sessionId === TARGET_SESSION_ID ? parsed : null;
    });
    record(
      "dsh-active-session-handshake",
      `sessionId=${activeSnapshot.sessionId} messages=${activeSnapshot.messages?.length ?? 0}`,
    );

    const qaEnv = {
      ...process.env,
      CODING_REWIND_QA: "1",
      CODING_REWIND_DATA_DIR: dataDir,
      CODING_REWIND_MEMOS_URL: memosUrl,
      CODING_REWIND_MEMOS_TOKEN: runToken,
      CODING_REWIND_SHORTCUTS_SUITE: QA_USERDEFAULTS_SUITE,
    };
    qaProc = spawn(appBin, ["--background"], { env: qaEnv, stdio: ["ignore", "pipe", "pipe"] });
    await sleep(1500);
    if (qaProc.exitCode !== null) {
      throw new Error(`QA CodingRewindApp exited prematurely with code ${qaProc.exitCode}`);
    }

    await trustedDragSelect(pageCdp, "#dsh-reply-text");
    const readyPill = await pollUntil("closed shadow DOM DSH pill ready", async () => {
      const p = await findClosedShadowPill(pageCdp);
      return p && p.state === "ready" ? p : null;
    });
    const pillPos = await quadCenter(pageCdp, readyPill.nodeId);
    await trustedClick(pageCdp, pillPos.x, pillPos.y);

    await pollUntil("DSH pill transitions to saved", async () => {
      const p = await findClosedShadowPill(pageCdp);
      return p && p.state === "saved" ? p : null;
    });

    const capturesReceiptsDir = path.join(dataDir, "dsh-captures", "receipts");
    const captureReceipt = await pollUntil("dsh-captures receipt state=saved", () => {
      if (!fs.existsSync(capturesReceiptsDir)) return null;
      for (const entry of fs.readdirSync(capturesReceiptsDir)) {
        if (!entry.endsWith(".json")) continue;
        const parsed = JSON.parse(fs.readFileSync(path.join(capturesReceiptsDir, entry), "utf8"));
        if (parsed?.state === "saved" && parsed?.clipId) return parsed;
      }
      return null;
    });

    const savedMemo = await fetchJson(`${memosUrl}/api/memos/${encodeURIComponent(captureReceipt.clipId)}`, runToken);
    if (
      !savedMemo.content.includes("#source/dsh") ||
      !savedMemo.content.includes(`dsh-session://${TARGET_SESSION_ID}`) ||
      !savedMemo.content.includes(ASSISTANT_REPLY_TEXT.slice(8, -8))
    ) {
      throw new Error(`Captured DSH memo missing expected wire content: ${savedMemo.content}`);
    }

    const commentsResp = await fetchJson(
      `${memosUrl}/api/memos/${encodeURIComponent(captureReceipt.clipId)}/comments?pageSize=50`,
      runToken,
    );
    const contextComment = (commentsResp?.memos || []).find(
      (c) => typeof c.content === "string" && c.content.includes("<!-- rewind-context-v1 -->"),
    );
    if (!contextComment || !contextComment.content.includes(USER_PROMPT_TEXT)) {
      throw new Error(`Missing expected rewind-context-v1 comment with user prompt: ${JSON.stringify(commentsResp)}`);
    }
    record(
      "dsh-path-a-shadow-pill-capture",
      `captureId=${captureReceipt.captureId} clipId=${captureReceipt.clipId} contextComment=present`,
    );

    const store = new DshPrivateStore(dataDir);
    store.ensureDirectories();
    const handoffId = crypto.randomUUID().toUpperCase();
    const nowApple = unixMsToAppleSec(Date.now());
    const handoffPrompt = `Synthesize clip ${seededHandoff.id}: ${seededHandoff.verbatim_text || "Seeded snippet payload"}`;
    writePrivateJsonAtomic(store.handoffRequestPath(handoffId), {
      version: 1,
      requestId: handoffId,
      createdAt: nowApple,
      expiresAt: nowApple + 30,
      prompt: handoffPrompt,
    });

    const handoffReceipt = await pollUntil("dsh-handoff receipt state=succeeded", () => {
      const res = store.readHandoffReceipt(handoffId);
      if (res.status === "ok" && res.value?.state === "succeeded") return res.value;
      if (res.status === "ok" && ["rejected", "expired", "unknown"].includes(res.value?.state)) {
        throw new Error(`Handoff failed with state=${res.value.state}`);
      }
      return null;
    });

    const draftValue = await pageCdp.evalValue(`document.getElementById("dsh-draft")?.value || ""`);
    const activeAfterHandoff = await pageCdp.evalValue(`document.getElementById("active-session-id")?.textContent || ""`);
    if (draftValue !== handoffPrompt || activeAfterHandoff !== "sess-auto-handoff") {
      throw new Error(`Unexpected DSH draft state: active=${activeAfterHandoff} draft=${draftValue}`);
    }
    record(
      "dsh-path-b-handoff-prefill-draft",
      `requestId=${handoffId} conversationId=${handoffReceipt.conversationId} draftMatched=true`,
    );

    const actionId = `act-${crypto.randomUUID()}`;
    const nowMs = Date.now();
    writePrivateJsonAtomic(store.actionRequestPath(actionId), {
      version: 1,
      requestId: actionId,
      action: "openSession",
      sessionId: TARGET_SESSION_ID,
      createdAtMs: nowMs,
      expiresAtMs: nowMs + 15000,
    });

    const actionReceipt = await pollUntil("dsh-actions receipt state=succeeded", () => {
      const res = store.readActionReceipt(actionId);
      if (res.status === "ok" && res.value?.state === "succeeded") return res.value;
      if (res.status === "ok" && ["failed", "expired"].includes(res.value?.state)) {
        throw new Error(`Action openSession failed: ${JSON.stringify(res.value)}`);
      }
      return null;
    });

    const activeAfterJump = await pollUntil("Chrome switched back to TARGET_SESSION_ID", async () => {
      const cur = await pageCdp.evalValue(`document.getElementById("active-session-id")?.textContent || ""`);
      return cur === TARGET_SESSION_ID ? cur : null;
    });
    const openedSessions = await pageCdp.evalValue(`window.__dshState?.openedSessions || []`);
    if (!Array.isArray(openedSessions) || !openedSessions.includes(TARGET_SESSION_ID)) {
      throw new Error(`openSession not recorded in client UI: ${JSON.stringify(openedSessions)}`);
    }
    record(
      "dsh-path-c-open-session-jump",
      `requestId=${actionId} sessionId=${actionReceipt.sessionId} active=${activeAfterJump}`,
    );

    if (jsonOutput) {
      console.log(JSON.stringify({ ok: true, suite: "dsh-bridge-e2e", checks }, null, 2));
    } else {
      console.log(`ALL PASS (${checks.length} checks): dsh-bridge-e2e`);
    }
  } catch (err) {
    if (artifactDir) {
      try {
        await captureSanitizedCdpFailure({
          pageCdp: activePageCdp,
          outDir: artifactDir,
          suite: "dsh-bridge-e2e",
          error: err,
          extraSecrets: suiteSecrets,
          steps: checks,
          consoleLogs,
          networkFailures,
          memosUrl,
          memosToken: runToken,
        });
      } catch {
      }
    }
    throw err;
  } finally {
    if (chromeHandle) {
      try {
        await chromeHandle.browserCdp.send("Browser.close", {}, 3000);
      } catch {
      }
      chromeHandle.pageCdp.close();
      chromeHandle.browserCdp.close();
      await stopChildProcess(chromeHandle.proc, 5000);
    }
    await stopChildProcess(qaProc, 5000);
    if (dshServer) {
      await dshServer.close();
    }
    if (memosHandle) {
      await stopChildProcess(memosHandle.proc, 5000);
    }
    deleteQaKeychainItem();
    cleanupQaPreferences(QA_USERDEFAULTS_SUITE);
    fs.rmSync(runRoot, { recursive: true, force: true });
  }
}

main().catch((err) => {
  const jsonOutput = process.argv.includes("--json");
  const safeMessage = redactText(err?.message || String(err), suiteSecrets);
  const safeStack = err?.stack ? redactText(err.stack, suiteSecrets) : "";
  const safeError = safeStack || safeMessage;
  if (jsonOutput) {
    console.log(JSON.stringify({ ok: false, suite: "dsh-bridge-e2e", error: safeError }, null, 2));
  } else {
    console.error(`FAIL: ${safeError}`);
  }
  process.exit(1);
});
