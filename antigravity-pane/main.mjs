// SPDX-License-Identifier: MIT

import { realpathSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { startActionQueue } from './lib/action-queue.mjs';
import { startCdpHost } from './lib/cdp-host.mjs';
import {
  createCliBridge,
  extractMessageAnchor,
  extractSnippetColor,
  MAX_PROMPT_BYTES,
  normalizeMessageRole,
  normalizeSnippetColor,
} from './lib/cli-bridge.mjs';
import { createPaneSettingsStore } from './lib/pane-settings.mjs';
import { parseCliArgs, resolveCliBin, resolveDataDir } from './lib/paths.mjs';
import { startWebUi } from './lib/web-ui.mjs';

const CONVERSATION_ID_RE = /^[a-zA-Z0-9][a-zA-Z0-9_-]{0,127}$/;

function collapseWhitespace(value) {
  return String(value ?? '').replace(/\s+/g, ' ').trim();
}

function normalizeRpcSnippetId(raw) {
  const id = typeof raw === 'string' ? raw.trim() : '';
  if (!id || id.includes('\0') || id.startsWith('-') || /\s/.test(id)) {
    throw new Error('Invalid snippet id');
  }
  return id;
}

function normalizeOptionalNonNegInt(value, fieldName) {
  if (value === undefined || value === null) return undefined;
  if (typeof value === 'number' && Number.isInteger(value) && value >= 0) {
    return value;
  }
  throw new Error(`Invalid ${fieldName}`);
}

function buildCompactAnchor(snippet) {
  const anchor = extractMessageAnchor(snippet);
  const compact = {};
  if (anchor.stepIndex !== undefined) compact.stepIndex = anchor.stepIndex;
  if (anchor.turnIndex !== undefined) compact.turnIndex = anchor.turnIndex;
  if (anchor.role !== undefined) compact.role = anchor.role;
  return Object.keys(compact).length > 0 ? compact : null;
}

function projectCanvasSnippet(snippet) {
  return {
    id: String(snippet?.id || ''),
    title: typeof snippet?.title === 'string' ? snippet.title : '',
    sourceTitle: typeof snippet?.sourceTitle === 'string' ? snippet.sourceTitle : '',
    sourceURL: typeof snippet?.sourceURL === 'string' ? snippet.sourceURL : '',
    color: extractSnippetColor(snippet) || null,
    messageAnchor: buildCompactAnchor(snippet),
    verbatimText: String(snippet?.verbatimText || ''),
    createdAt: typeof snippet?.createdAt === 'string' ? snippet.createdAt : '',
  };
}

export async function startAntigravityPane({
  dataDir,
  cliBin,
  portFile,
  webPort,
  webToken,
  allowUnauthenticated = false,
  version = '0.11.1',
  pollIntervalMs = 3500,
  actionPollIntervalMs = 200,
  enableCdp = true,
  onStatus = (msg) => console.error(`[coding-rewind-pane] ${msg}`),
  env = process.env,
} = {}) {
  const resolvedDataDir = resolveDataDir({ cliDataDir: dataDir, env });
  const resolvedCliBin = resolveCliBin({ cliBin, dataDir: resolvedDataDir, env });

  const paneSettings = createPaneSettingsStore({
    dataDir: resolvedDataDir,
  });

  const cliBridge = createCliBridge({
    dataDir: resolvedDataDir,
    cliBin: resolvedCliBin,
    env,
  });

  const listConversationSnippets = async (conversationId, { throwOnError = false } = {}) => {
    const convId = typeof conversationId === 'string' ? conversationId.trim() : '';
    try {
      const result = await cliBridge.listSnippets({
        window: 'all',
        status: 'all',
        limit: 500,
        conversationId: convId || undefined,
      });
      const list = Array.isArray(result?.snippets) ? result.snippets : [];
      return list.map(projectCanvasSnippet);
    } catch (err) {
      if (throwOnError) {
        throw err;
      }
      return [];
    }
  };

  let cdpHost = null;
  let webUi = null;

  const broadcastToCdp = async (eventName, payload) => {
    if (cdpHost && typeof cdpHost.broadcast === 'function') {
      try {
        await cdpHost.broadcast(eventName, payload);
      } catch {
      }
    }
  };

  const broadcastEvent = async (eventName, payload) => {
    await broadcastToCdp(eventName, payload);
    if (webUi && typeof webUi.broadcast === 'function') {
      try {
        webUi.broadcast(eventName, payload);
      } catch {
      }
    }
  };

  const onRpc = async (method, rawParams) => {
    const params =
      rawParams && typeof rawParams === 'object' && !Array.isArray(rawParams) ? rawParams : {};

    switch (method) {
      case 'ping':
        return { ok: true, version };

      case 'init': {
        const conversationId =
          typeof params.conversationId === 'string' ? params.conversationId.trim() : '';
        return {
          version,
          settings: paneSettings.get(),
          readOnly: cliBridge.isReadOnly(),
          snippets: await listConversationSnippets(conversationId),
        };
      }

      case 'snippets.list': {
        const conversationId =
          typeof params.conversationId === 'string' ? params.conversationId.trim() : '';
        return {
          ok: true,
          snippets: await listConversationSnippets(conversationId),
        };
      }

      case 'snippets.stash': {
        if (cliBridge.isReadOnly()) {
          throw new Error('Read-only mode is enabled');
        }
        const conversationId =
          typeof params.conversationId === 'string' ? params.conversationId.trim() : '';
        if (!CONVERSATION_ID_RE.test(conversationId)) {
          throw new Error('Invalid conversationId');
        }
        const text = typeof params.text === 'string' ? params.text : '';
        if (
          !text.trim() ||
          text.includes('\0') ||
          Buffer.byteLength(text, 'utf8') > MAX_PROMPT_BYTES
        ) {
          throw new Error('Snippet text is required');
        }
        const conversationTitle =
          typeof params.conversationTitle === 'string' && params.conversationTitle.trim()
            ? params.conversationTitle.replace(/\0/g, '').trim()
            : 'Antigravity';
        const stepIndex = normalizeOptionalNonNegInt(params.stepIndex, 'stepIndex');
        const turnIndex = normalizeOptionalNonNegInt(params.turnIndex, 'turnIndex');
        let role;
        if (params.role !== undefined && params.role !== null && String(params.role).trim() !== '') {
          role = normalizeMessageRole(params.role);
          if (!role) {
            throw new Error('Invalid role');
          }
        }
        let resolvedColor = '';
        if (params.color === undefined) {
          resolvedColor = paneSettings.get().defaultColor;
        } else if (params.color === null || (typeof params.color === 'string' && params.color.trim() === '')) {
          resolvedColor = '';
        } else if (typeof params.color === 'string') {
          resolvedColor = normalizeSnippetColor(params.color);
          if (!resolvedColor) {
            throw new Error('Invalid color');
          }
        } else {
          throw new Error('Invalid color');
        }

        const existingList = await listConversationSnippets(conversationId, { throwOnError: true });
        const normText = collapseWhitespace(text);
        const existing = existingList.find((item) => {
          const itemStep = item.messageAnchor?.stepIndex;
          const itemRole = item.messageAnchor?.role;
          if (
            stepIndex !== undefined &&
            itemStep !== undefined &&
            itemStep === stepIndex &&
            (!role || !itemRole || itemRole === role)
          ) {
            return true;
          }
          return Boolean(normText && collapseWhitespace(item.verbatimText) === normText);
        });
        if (existing) {
          return { ok: true, snippet: existing, deduplicated: true };
        }

        const createInput = {
          text,
          sourcePlatform: 'antigravity',
          sourceTitle: conversationTitle,
          sourceURL: `conversation://${conversationId}`,
        };
        if (stepIndex !== undefined) createInput.stepIndex = stepIndex;
        if (turnIndex !== undefined) createInput.turnIndex = turnIndex;
        if (role !== undefined) createInput.role = role;
        if (resolvedColor) createInput.color = resolvedColor;

        const created = await cliBridge.createSnippet(createInput);
        const fallbackAnchor =
          stepIndex !== undefined || turnIndex !== undefined || role !== undefined
            ? {
                ...(stepIndex !== undefined ? { stepIndex } : {}),
                ...(turnIndex !== undefined ? { turnIndex } : {}),
                ...(role !== undefined ? { role } : {}),
              }
            : null;
        const snippet = {
          ...projectCanvasSnippet(created),
          color: extractSnippetColor(created) || resolvedColor || null,
          messageAnchor: buildCompactAnchor(created) ?? fallbackAnchor,
        };
        await broadcastEvent('snippets.changed', { conversationId });
        return { ok: true, snippet, deduplicated: false };
      }

      case 'snippets.setColor': {
        if (cliBridge.isReadOnly()) {
          throw new Error('Read-only mode is enabled');
        }
        const id = normalizeRpcSnippetId(params.id);
        let nextColor = null;
        if (params.color === null || (typeof params.color === 'string' && params.color.trim() === '')) {
          nextColor = null;
        } else if (typeof params.color === 'string') {
          const norm = normalizeSnippetColor(params.color);
          if (!norm) {
            throw new Error('Invalid color');
          }
          nextColor = norm;
        } else {
          throw new Error('Invalid color');
        }
        const updated = await cliBridge.updateSnippet(id, { color: nextColor });
        await broadcastEvent('snippets.changed', { id });
        return {
          ok: true,
          snippet: {
            ...projectCanvasSnippet(updated),
            color: extractSnippetColor(updated) || null,
          },
        };
      }

      case 'snippets.delete': {
        if (cliBridge.isReadOnly()) {
          throw new Error('Read-only mode is enabled');
        }
        const id = normalizeRpcSnippetId(params.id);
        const result = await cliBridge.deleteSnippet(id);
        await broadcastEvent('snippets.changed', { id });
        return { ok: true, result };
      }

      default:
        throw new Error(`Unknown RPC method: ${method}`);
    }
  };

  const initialSettings = paneSettings.get();
  cdpHost = enableCdp
    ? startCdpHost({
        version,
        portFile,
        onStatus,
        onRpc,
        pollIntervalMs,
        autoStart: Boolean(initialSettings.canvasButtonsEnabled),
        env,
      })
    : null;

  const onWebUiMutation = async (eventName, payload) => {
    if (
      eventName === 'settings.changed' &&
      cdpHost &&
      typeof cdpHost.setPollingEnabled === 'function'
    ) {
      const enabled = Boolean(payload?.canvasButtonsEnabled);
      if (enabled) {
        await cdpHost.setPollingEnabled(true);
        await broadcastToCdp(eventName, payload);
      } else {
        await broadcastToCdp(eventName, payload);
        await cdpHost.setPollingEnabled(false);
      }
      return;
    }
    await broadcastToCdp(eventName, payload);
  };

  let actionQueue;
  try {
    webUi = await startWebUi({
      port: webPort,
      token: webToken,
      allowUnauthenticated,
      version,
      dataDir: resolvedDataDir,
      cliBridge,
      host: cdpHost,
      paneSettings,
      onMutation: onWebUiMutation,
      env,
    });
    actionQueue = startActionQueue({
      dataDir: resolvedDataDir,
      cdpHost,
      fallbackDispatcher: (req) =>
        webUi && typeof webUi.dispatchPaneAction === 'function'
          ? webUi.dispatchPaneAction(req)
          : Promise.resolve({ ok: false, unavailable: true, error: 'Web UI unavailable' }),
      pollIntervalMs: actionPollIntervalMs,
    });
  } catch (err) {
    try {
      if (webUi) await webUi.close();
      else await cliBridge.close();
    } catch {
    }
    if (cdpHost) {
      try {
        await cdpHost.stop();
      } catch {
      }
    }
    throw err;
  }

  let shutdownPromise = null;
  const shutdown = () => {
    if (shutdownPromise) return shutdownPromise;
    shutdownPromise = (async () => {
      if (webUi && typeof webUi.cancelPendingActions === 'function') {
        webUi.cancelPendingActions('Pane shutting down');
      }
      try {
        await actionQueue.stop();
        await cdpHost?.stop();
      } finally {
        await webUi.close();
      }
    })();
    return shutdownPromise;
  };

  return {
    dataDir: resolvedDataDir,
    cliBin: resolvedCliBin,
    paneSettings,
    cliBridge,
    cdpHost,
    actionQueue,
    webUi,
    shutdown,
  };
}

const isDirectRun = (() => {
  if (!process.argv[1]) return false;
  const normalize = (p) => {
    let resolved = p;
    try {
      resolved = realpathSync(p);
    } catch {
    }
    return process.platform === 'win32' ? resolved.toLowerCase() : resolved;
  };
  return normalize(fileURLToPath(import.meta.url)) === normalize(process.argv[1]);
})();

if (isDirectRun) {
  const parsed = parseCliArgs(process.argv.slice(2), process.env);
  const app = await startAntigravityPane({
    dataDir: parsed.dataDir,
    cliBin: parsed.cliBin,
    portFile: parsed.portFile,
  });

  let signalHandled = false;
  const handleSignal = async () => {
    if (signalHandled) return;
    signalHandled = true;
    try {
      await app.shutdown();
    } finally {
      process.exit(0);
    }
  };

  process.on('SIGINT', handleSignal);
  process.on('SIGTERM', handleSignal);
}
