// SPDX-License-Identifier: MIT

import { readFileSync } from 'node:fs';
import { loadInjectScriptSource } from './inject-bundle.mjs';
import { devToolsPortFile } from './paths.mjs';

const BINDING_NAME = '__codingRewindHost';
const MAX_PAYLOAD_BYTES = 262144;
const LOOPBACK_HOSTS = new Set(['127.0.0.1', 'localhost', '[::1]', '::1']);
const HUB_PATH_RE = /^\/(?:c\/[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}|customizations|automations|powertools)?(?:\/|$)/;
const DEVTOOLS_TITLE_RE = /^DevTools\b/i;

export function isLoopbackHttpsPage(target) {
  if (!target || target.type !== 'page' || typeof target.url !== 'string') return false;
  if (DEVTOOLS_TITLE_RE.test(String(target.title || ''))) return false;
  try {
    const parsed = new URL(target.url);
    return parsed.protocol === 'https:' && LOOPBACK_HOSTS.has(parsed.hostname);
  } catch {
    return false;
  }
}

export function isHubTarget(target) {
  if (!isLoopbackHttpsPage(target)) return false;
  try {
    const parsed = new URL(target.url);
    if (HUB_PATH_RE.test(parsed.pathname)) return true;
    const title = String(target.title || '');
    return title.includes('Antigravity');
  } catch {
    return false;
  }
}

export function connectCdp(wsUrl, { timeoutMs = 4000 } = {}) {
  return new Promise((resolve, reject) => {
    const socket = new WebSocket(wsUrl);
    const pending = new Map();
    const listeners = new Set();
    let seq = 0;
    let settled = false;

    const connectTimer = setTimeout(() => {
      if (settled) return;
      settled = true;
      try {
        socket.close();
      } catch {
      }
      reject(new Error('CDP connection timeout'));
    }, timeoutMs);

    const rejectAllPending = (reason) => {
      for (const entry of pending.values()) {
        clearTimeout(entry.timer);
        entry.reject(new Error(reason));
      }
      pending.clear();
    };

    socket.addEventListener('error', () => {
      if (!settled) {
        settled = true;
        clearTimeout(connectTimer);
        reject(new Error('CDP connection error'));
      }
    });

    socket.addEventListener('close', () => {
      rejectAllPending('CDP connection closed');
    });

    socket.addEventListener('message', (event) => {
      let message;
      try {
        message = JSON.parse(typeof event.data === 'string' ? event.data : String(event.data));
      } catch {
        return;
      }
      if (message && message.id !== undefined && pending.has(message.id)) {
        const entry = pending.get(message.id);
        clearTimeout(entry.timer);
        pending.delete(message.id);
        if (message.error) {
          entry.reject(new Error(message.error.message || 'CDP command failed'));
        } else {
          entry.resolve(message.result);
        }
        return;
      }
      for (const listener of listeners) {
        try {
          listener(message);
        } catch {
        }
      }
    });

    socket.addEventListener('open', () => {
      if (settled) return;
      settled = true;
      clearTimeout(connectTimer);
      resolve({
        socket,
        onEvent(fn) {
          listeners.add(fn);
          return () => listeners.delete(fn);
        },
        send(method, params = {}, sendOptions = {}) {
          if (socket.readyState !== WebSocket.OPEN) {
            return Promise.reject(new Error('CDP socket is not open'));
          }
          const callTimeout =
            sendOptions.timeoutMs ??
            (method === 'Runtime.evaluate' ? Math.max(timeoutMs, 15000) : Math.max(timeoutMs, 5000));
          return new Promise((res, rej) => {
            const id = ++seq;
            const timer = setTimeout(() => {
              pending.delete(id);
              rej(new Error(`CDP timeout: ${method}`));
            }, callTimeout);
            pending.set(id, { resolve: res, reject: rej, timer });
            try {
              socket.send(JSON.stringify({ id, method, params }));
            } catch (err) {
              clearTimeout(timer);
              pending.delete(id);
              rej(err);
            }
          });
        },
        close() {
          rejectAllPending('CDP connection closed');
          try {
            socket.close();
          } catch {
          }
        },
      });
    });
  });
}

function buildInjectSource({ origin, version, rawScript }) {
  const bootstrap = JSON.stringify({ version, origin });
  return `(function(){
if(location.origin!==${JSON.stringify(origin)}||window!==window.top)return;
if(globalThis.__codingRewind?.version===${JSON.stringify(version)}&&globalThis.__codingRewind?.status?.healthy!==false)return;
if(globalThis.__codingRewindBootPending)return;
globalThis.__codingRewindBootPending=true;
try{
  globalThis.__CODING_REWIND_BOOTSTRAP__=${bootstrap};
  try{globalThis.__codingRewind?.dispose?.();}catch{}
  delete globalThis.__codingRewindError;
${rawScript}
}catch(err){
  globalThis.__codingRewindError=err&&err.message?String(err.message):String(err);
}finally{
  delete globalThis.__codingRewindBootPending;
}
})();`;
}

function parseDebugPort(portFilePath) {
  const content = readFileSync(portFilePath, 'utf8');
  const firstLine = content.split(/\r?\n/)[0]?.trim() || '';
  const port = Number.parseInt(firstLine, 10);
  if (!Number.isInteger(port) || port <= 0 || port > 65535) {
    throw new Error('Invalid DevToolsActivePort content');
  }
  return port;
}

function closeClientSafely(client) {
  try {
    if (typeof client.close === 'function') {
      client.close();
    } else {
      client.socket?.close?.();
    }
  } catch {
  }
}

export function startCdpHost({
  version = '0.11.1',
  portFile,
  injectScriptPath,
  onStatus = () => {},
  onRpc,
  connect = connectCdp,
  fetchImpl = fetch,
  pollIntervalMs = 3500,
  autoStart = true,
  env = process.env,
} = {}) {
  const activePortFile = devToolsPortFile({ portFile, env });
  const clients = new Map();
  let stopped = false;
  let polling = false;
  let activePollPromise = null;
  let autoPollEnabled = Boolean(autoStart);
  let timer = null;
  let debugPortFound = false;
  let lastError = '';
  let lastStatus = '';

  const reportStatus = (message) => {
    if (message !== lastStatus) {
      lastStatus = message;
      try {
        onStatus(message);
      } catch {
      }
    }
  };

  const readWrappedSource = (origin) => {
    const rawScript =
      typeof injectScriptPath === 'string' && injectScriptPath.trim()
        ? readFileSync(injectScriptPath, 'utf8')
        : loadInjectScriptSource();
    return buildInjectSource({ origin, version, rawScript });
  };

  const dispatchRpc = async (method, params) => {
    if (typeof onRpc === 'function') {
      return onRpc(method, params);
    }
    switch (method) {
      case 'ping':
        return { ok: true, version };
      case 'init':
        return { version };
      default:
        throw new Error(`Unknown RPC method: ${method}`);
    }
  };

  const attach = async (target) => {
    const client = await connect(target.webSocketDebuggerUrl);
    if (stopped) {
      closeClientSafely(client);
      return;
    }

    const origin = new URL(target.url).origin;
    const validContexts = new Set();
    let mainFrame = '';

    client.targetId = target.id;
    client.origin = origin;
    client.endpoint = target.webSocketDebuggerUrl;
    client.url = target.url;
    client.title = String(target.title || '');
    client.scriptId = '';

    clients.set(target.id, client);

    const onSocketClose = () => {
      if (clients.get(target.id) === client) {
        clients.delete(target.id);
      }
    };
    if (typeof client.socket?.addEventListener === 'function') {
      client.socket.addEventListener('close', onSocketClose);
    }

    client.onEvent(async (event) => {
      if (!event || typeof event !== 'object') return;

      if (event.method === 'Runtime.executionContextCreated') {
        const ctx = event.params?.context;
        if (
          ctx &&
          ctx.origin === origin &&
          ctx.auxData?.isDefault === true &&
          mainFrame &&
          ctx.auxData?.frameId === mainFrame
        ) {
          validContexts.add(ctx.id);
        }
        return;
      }

      if (event.method === 'Runtime.executionContextDestroyed') {
        validContexts.delete(event.params?.executionContextId);
        return;
      }

      if (event.method === 'Runtime.executionContextsCleared') {
        validContexts.clear();
        return;
      }

      if (event.method !== 'Runtime.bindingCalled') return;
      if (event.params?.name !== BINDING_NAME) return;
      if (!validContexts.has(event.params?.executionContextId)) return;

      const payload = event.params?.payload;
      if (
        typeof payload !== 'string' ||
        payload.length > MAX_PAYLOAD_BYTES ||
        Buffer.byteLength(payload, 'utf8') > MAX_PAYLOAD_BYTES
      ) {
        return;
      }

      let req;
      try {
        req = JSON.parse(payload);
      } catch {
        return;
      }
      if (!req || typeof req !== 'object') return;
      const validId =
        Number.isInteger(req.id) ||
        (typeof req.id === 'string' && req.id.length > 0 && req.id.length <= 64);
      if (!validId || typeof req.method !== 'string') return;

      let ok = true;
      let replyPayload;
      try {
        replyPayload = await dispatchRpc(req.method, req.params);
      } catch (err) {
        ok = false;
        replyPayload = { message: err?.message || String(err) };
      }

      if (stopped || clients.get(target.id) !== client) return;
      try {
        await client.send('Runtime.evaluate', {
          expression: `globalThis.__codingRewindOnReply?.(${JSON.stringify(req.id)},${JSON.stringify(ok)},${JSON.stringify(replyPayload)})`,
          contextId: event.params.executionContextId,
        });
      } catch {
      }
    });

    try {
      await client.send('Page.enable');
      const frameTree = await client.send('Page.getFrameTree');
      mainFrame = frameTree?.frameTree?.frame?.id || '';

      await client.send('Runtime.enable');
      await client.send('Runtime.addBinding', { name: BINDING_NAME });

      const source = readWrappedSource(origin);
      const installed = await client.send('Page.addScriptToEvaluateOnNewDocument', { source });
      client.scriptId = installed?.identifier || '';

      const evalRes = await client.send('Runtime.evaluate', { expression: source });
      if (evalRes?.exceptionDetails) {
        throw new Error(evalRes.exceptionDetails.text || 'Inject script evaluation failed');
      }
      reportStatus(`attached:${target.id}`);
    } catch (error) {
      if (clients.get(target.id) === client) {
        clients.delete(target.id);
      }
      closeClientSafely(client);
      throw error;
    }
  };

  const poll = () => {
    if (stopped) return Promise.resolve();
    if (polling && activePollPromise) return activePollPromise;
    polling = true;
    activePollPromise = (async () => {
      try {
        let port;
        try {
          port = parseDebugPort(activePortFile);
        } catch (err) {
          debugPortFound = false;
          lastError = err?.message || 'DevToolsActivePort not found';
          reportStatus('waiting-debug-port');
          return;
        }

        const res = await fetchImpl(`http://127.0.0.1:${port}/json/list`, {
          signal: AbortSignal.timeout(4000),
        });
        if (!res || res.ok === false) {
          throw new Error(`CDP list request failed (${res?.status ?? 'unknown'})`);
        }
        const targets = await res.json();
        if (!Array.isArray(targets)) {
          throw new Error('Invalid CDP targets payload');
        }

        debugPortFound = true;
        lastError = '';

        const hubs = targets.filter(
          (t) =>
            isHubTarget(t) ||
            (isLoopbackHttpsPage(t) && clients.get(t.id)?.origin === new URL(t.url).origin)
        );

        for (const target of hubs) {
          if (stopped) break;
          let client = clients.get(target.id);
          try {
            const targetOrigin = new URL(target.url).origin;
            if (client && (client.origin !== targetOrigin || client.endpoint !== target.webSocketDebuggerUrl)) {
              closeClientSafely(client);
              clients.delete(target.id);
              client = null;
            }
            if (!client) {
              await attach(target);
            } else {
              client.title = String(target.title || client.title || '');
              client.url = target.url || client.url;
              const checkRes = await client.send('Runtime.evaluate', {
                expression: `location.origin===${JSON.stringify(client.origin)}&&(!globalThis.__codingRewind||globalThis.__codingRewind.version!==${JSON.stringify(version)}||globalThis.__codingRewind.status?.healthy===false)&&!globalThis.__codingRewindBootPending&&document.readyState!=='loading'`,
                returnByValue: true,
              });
              if (checkRes?.result?.value === true) {
                const source = readWrappedSource(client.origin);
                const reinject = await client.send('Runtime.evaluate', { expression: source });
                if (reinject?.exceptionDetails) {
                  throw new Error(reinject.exceptionDetails.text || 'Reinject failed');
                }
                reportStatus(`reinjected:${target.id}`);
              }
            }
          } catch (err) {
            lastError = err?.message || String(err);
            const stale = clients.get(target.id);
            if (stale) {
              closeClientSafely(stale);
              clients.delete(target.id);
            }
          }
        }

        const activeIds = new Set(hubs.map((t) => t.id));
        for (const [id, client] of clients) {
          if (!activeIds.has(id)) {
            closeClientSafely(client);
            clients.delete(id);
          }
        }

        if (hubs.length === 0) {
          reportStatus('waiting-window');
        }
      } catch (err) {
        lastError = err?.message || String(err);
        if (clients.size === 0) {
          debugPortFound = false;
        }
        reportStatus('waiting-debug-port');
      } finally {
        polling = false;
        activePollPromise = null;
      }
    })();
    return activePollPromise;
  };

  const startPollTimer = () => {
    if (stopped || timer || pollIntervalMs <= 0) return;
    timer = setInterval(() => {
      if (!stopped && autoPollEnabled) void poll();
    }, pollIntervalMs);
    if (typeof timer.unref === 'function') {
      timer.unref();
    }
  };

  const stopPollTimer = () => {
    if (timer) {
      clearInterval(timer);
      timer = null;
    }
  };

  const setPollingEnabled = async (enabled) => {
    const next = Boolean(enabled);
    autoPollEnabled = next;
    if (stopped) return;
    if (next) {
      startPollTimer();
      await poll();
    } else {
      stopPollTimer();
    }
  };

  let initialPoll = Promise.resolve();
  if (autoPollEnabled) {
    startPollTimer();
    initialPoll = poll();
  }

  const stop = async () => {
    stopped = true;
    autoPollEnabled = false;
    stopPollTimer();
    const snapshot = [...clients.values()];
    clients.clear();
    await Promise.all(
      snapshot.map(async (client) => {
        try {
          if (client.scriptId) {
            await client.send('Page.removeScriptToEvaluateOnNewDocument', {
              identifier: client.scriptId,
            });
          }
        } catch {
        }
        try {
          await client.send('Runtime.evaluate', {
            expression: 'globalThis.__codingRewind?.dispose?.()',
          });
        } catch {
        }
        closeClientSafely(client);
      })
    );
  };

  const ensureConnectedOnDemand = async () => {
    await initialPoll;
    if (stopped) return;
    if (clients.size === 0) {
      await poll();
    }
  };

  const health = async ({ probe = false } = {}) => {
    if (probe && !stopped) {
      await poll();
    } else {
      await initialPoll;
    }
    if (stopped) {
      return {
        connected: false,
        healthy: false,
        windowCount: 0,
        activeConversationId: '',
        activeConversationTitle: '',
        portFile: activePortFile,
        debugPortFound: false,
        lastError,
        windows: [],
      };
    }

    const windows = [];
    let anyHealthy = false;
    let activeConversationId = '';
    let activeConversationTitle = '';

    for (const client of clients.values()) {
      try {
        const res = await client.send('Runtime.evaluate', {
          expression: `({version:globalThis.__codingRewind?.version||'',healthy:Boolean(globalThis.__codingRewind?.status?.healthy),conversationId:globalThis.__codingRewind?.status?.conversationId||'',conversationTitle:globalThis.__codingRewind?.status?.conversationTitle||document.title||'',focused:typeof document!=='undefined'&&typeof document.hasFocus==='function'?Boolean(document.hasFocus()):false,error:globalThis.__codingRewindError||''})`,
          returnByValue: true,
        });
        const v = res?.result?.value || {};
        const winHealthy = v.version === version && v.healthy === true;
        if (winHealthy) anyHealthy = true;
        const convId = String(v.conversationId || '');
        const convTitle = String(v.conversationTitle || client.title || '');
        if (convId && (!activeConversationId || v.focused)) {
          activeConversationId = convId;
          activeConversationTitle = convTitle;
        }
        windows.push({
          targetId: client.targetId,
          origin: client.origin,
          healthy: winHealthy,
          version: String(v.version || ''),
          conversationId: convId,
          conversationTitle: convTitle,
          error: String(v.error || ''),
        });
      } catch (err) {
        windows.push({
          targetId: client.targetId,
          origin: client.origin,
          healthy: false,
          version: '',
          conversationId: '',
          conversationTitle: client.title || '',
          error: err?.message || String(err),
        });
      }
    }

    return {
      connected: clients.size > 0,
      healthy: anyHealthy,
      windowCount: clients.size,
      activeConversationId,
      activeConversationTitle,
      portFile: activePortFile,
      debugPortFound,
      lastError,
      windows,
    };
  };

  const orderClientsForRouting = async (preferredConversationId = '') => {
    const snapshot = [...clients.values()];
    if (snapshot.length <= 1) return snapshot;

    const probed = await Promise.all(
      snapshot.map(async (client, index) => {
        let conversationId = '';
        let hasFocus = false;
        try {
          const res = await client.send('Runtime.evaluate', {
            expression: `({conversationId:globalThis.__codingRewind?.status?.conversationId||'',hasFocus:typeof document!=='undefined'&&typeof document.hasFocus==='function'?Boolean(document.hasFocus()):false})`,
            returnByValue: true,
          });
          const v = res?.result?.value;
          if (v && typeof v === 'object') {
            conversationId = String(v.conversationId || '');
            hasFocus = Boolean(v.hasFocus);
          }
        } catch {
        }

        const matchesConversation = Boolean(
          preferredConversationId && conversationId === preferredConversationId
        );
        let priority = 3;
        if (matchesConversation) {
          priority = hasFocus ? 0 : 1;
        } else if (hasFocus) {
          priority = 2;
        }
        return { client, index, priority };
      })
    );

    probed.sort((a, b) => a.priority - b.priority || a.index - b.index);
    return probed.map((entry) => entry.client);
  };

  const jumpToSnippet = async (target) => {
    await ensureConnectedOnDemand();
    if (stopped || clients.size === 0) {
      return { ok: false, jumped: false, unavailable: true, error: 'No connected Antigravity window' };
    }
    const preferredConv =
      typeof target?.sessionId === 'string' && target.sessionId
        ? target.sessionId
        : (typeof target?.conversationId === 'string' ? target.conversationId : '');
    const ordered = await orderClientsForRouting(preferredConv);
    let lastErr = 'Failed to jump to snippet';
    for (const client of ordered) {
      try {
        const res = await client.send('Runtime.evaluate', {
          expression: `globalThis.__codingRewind?.jumpToSnippet?.(${JSON.stringify(target)})`,
          awaitPromise: true,
          returnByValue: true,
        });
        if (res?.exceptionDetails) {
          lastErr =
            res.exceptionDetails.exception?.description ||
            res.exceptionDetails.text ||
            lastErr;
          continue;
        }
        const value = res?.result?.value;
        if (value && typeof value === 'object') {
          if (value.ok === true) return value;
          if (value.error || value.reason) lastErr = String(value.error || value.reason);
        } else if (value === true) {
          return { ok: true, jumped: true };
        }
      } catch (err) {
        lastErr = err?.message || String(err);
      }
    }
    return { ok: false, jumped: false, error: lastErr };
  };

  const insertQuote = async (text) => {
    await ensureConnectedOnDemand();
    if (stopped || clients.size === 0) {
      return { ok: false, inserted: false, unavailable: true, error: 'No connected Antigravity window' };
    }
    const ordered = await orderClientsForRouting('');
    let lastErr = 'Failed to insert quote';
    for (const client of ordered) {
      try {
        const res = await client.send('Runtime.evaluate', {
          expression: `globalThis.__codingRewind?.insertQuote?.(${JSON.stringify(String(text ?? ''))})`,
          awaitPromise: true,
          returnByValue: true,
        });
        if (res?.exceptionDetails) {
          lastErr =
            res.exceptionDetails.exception?.description ||
            res.exceptionDetails.text ||
            lastErr;
          continue;
        }
        const value = res?.result?.value;
        if (value && typeof value === 'object') {
          if (value.ok === true) return value;
          if (value.error || value.reason) lastErr = String(value.error || value.reason);
        } else if (value === true) {
          return { ok: true, inserted: true };
        }
      } catch (err) {
        lastErr = err?.message || String(err);
      }
    }
    return { ok: false, inserted: false, error: lastErr };
  };

  const getActiveConversation = async () => {
    await initialPoll;
    let fallback = { conversationId: '', conversationTitle: '' };
    if (stopped) return fallback;
    for (const client of clients.values()) {
      try {
        const res = await client.send('Runtime.evaluate', {
          expression: `({conversationId:globalThis.__codingRewind?.status?.conversationId||'',conversationTitle:globalThis.__codingRewind?.status?.conversationTitle||document.title||'',focused:typeof document!=='undefined'&&typeof document.hasFocus==='function'?Boolean(document.hasFocus()):false})`,
          returnByValue: true,
        });
        const v = res?.result?.value;
        if (!v || typeof v !== 'object') continue;
        const conv = {
          conversationId: String(v.conversationId || ''),
          conversationTitle: String(v.conversationTitle || client.title || ''),
        };
        if (conv.conversationId && v.focused) return conv;
        if (conv.conversationId && !fallback.conversationId) fallback = conv;
        else if (!fallback.conversationTitle && conv.conversationTitle) fallback = conv;
      } catch {
      }
    }
    return fallback;
  };

  const broadcast = async (eventName, payload = null) => {
    if (stopped || clients.size === 0) {
      return { delivered: 0, failed: 0 };
    }
    let serializedEvent;
    let serializedPayload;
    try {
      serializedEvent = JSON.stringify(String(eventName ?? ''));
      serializedPayload = JSON.stringify(payload === undefined ? null : payload);
    } catch {
      return { delivered: 0, failed: 0 };
    }
    const expression = `globalThis.__codingRewindOnEvent&&globalThis.__codingRewindOnEvent(${serializedEvent},${serializedPayload})`;
    const snapshot = [...clients.values()];
    let delivered = 0;
    let failed = 0;
    await Promise.allSettled(
      snapshot.map(async (client) => {
        try {
          const res = await client.send(
            'Runtime.evaluate',
            { expression },
            { timeoutMs: 3000 }
          );
          if (res?.exceptionDetails) {
            failed += 1;
          } else {
            delivered += 1;
          }
        } catch {
          failed += 1;
        }
      })
    );
    return { delivered, failed };
  };

  return {
    stop,
    check: poll,
    setPollingEnabled,
    isPollingEnabled: () => autoPollEnabled,
    health,
    jumpToSnippet,
    insertQuote,
    getActiveConversation,
    broadcast,
    ready: initialPoll,
  };
}
