// SPDX-License-Identifier: MIT

import assert from 'node:assert/strict';
import fs from 'node:fs';
import http from 'node:http';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import vm from 'node:vm';
import { writePrivateJsonAtomic } from '../lib/action-queue.mjs';
import { createCliBridge } from '../lib/cli-bridge.mjs';
import { renderAuxPaneHtml, snippetMatchesConversation, startWebUi } from '../lib/web-ui.mjs';
import { startAntigravityPane } from '../main.mjs';

const PANE_HELPERS_SOURCE = fs.readFileSync(
  new URL('../lib/pane-assets/pane-helpers.js', import.meta.url),
  'utf8'
);

function makeTempDir() {
  return fs.mkdtempSync(join(tmpdir(), 'coding-rewind-zero-cdp-test-'));
}

function waitMs(ms = 30) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function waitUntil(predicate, timeoutMs = 1500, stepMs = 15) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (predicate()) return true;
    await waitMs(stepMs);
  }
  return Boolean(predicate());
}

async function waitForFile(filePath, timeoutMs = 3000) {
  return waitUntil(() => fs.existsSync(filePath), timeoutMs, 20);
}

function loadPaneHelpers() {
  const sandbox = {
    localStorage: { getItem: () => null, setItem: () => {} },
    Object,
    Array,
    Number,
    String,
    Boolean,
    Date,
    JSON,
    RegExp,
    Error,
    isNaN,
    isFinite,
    encodeURIComponent,
    decodeURIComponent,
  };
  sandbox.window = sandbox;
  vm.runInNewContext(PANE_HELPERS_SOURCE, sandbox, { filename: 'pane-helpers.js' });
  return sandbox.__codingRewindPaneHelpers;
}

function createFakeCliScript(dir, snippets = []) {
  const scriptPath = join(dir, 'fake-coding-rewind');
  const dataPath = join(dir, 'fake-snippets.json');
  fs.writeFileSync(dataPath, JSON.stringify(snippets), 'utf8');
  const script = `#!/usr/bin/env node
import fs from 'node:fs';
const args = process.argv.slice(2);
const items = JSON.parse(fs.readFileSync(${JSON.stringify(dataPath)}, 'utf8'));
const cmd = args[0];
if (cmd === 'list' || cmd === 'search') {
  console.log(JSON.stringify({ snippets: items, resolution: { online: {} }, pendingOutboxCount: 0 }));
} else if (cmd === 'get') {
  const found = items.find((s) => s.id === args[1]);
  if (!found) {
    console.error('Snippet not found');
    process.exit(1);
  }
  console.log(JSON.stringify(found));
} else if (cmd === 'place' && args[1] === 'list') {
  console.log(JSON.stringify({ places: [], resolution: { online: {} } }));
} else {
  process.exit(2);
}
`;
  fs.writeFileSync(scriptPath, script, { mode: 0o755 });
  fs.chmodSync(scriptPath, 0o755);
  return scriptPath;
}

function findElementsByAttr(root, attrName, attrValue) {
  const matches = [];
  const walk = (node) => {
    if (!node) return;
    if (typeof node.getAttribute === 'function') {
      const val = node.getAttribute(attrName);
      if (attrValue === undefined ? val !== null : val === attrValue) {
        matches.push(node);
      }
    }
    const kids = Array.from(node.children || []);
    for (let i = 0; i < kids.length; i += 1) {
      walk(kids[i]);
    }
  };
  walk(root);
  return matches;
}

function createPaneClientHarness({
  fetchImpl,
  sidecar,
  language = 'zh-CN',
  clipboardWriteText,
  EventSourceCtor,
} = {}) {
  const html = renderAuxPaneHtml({ version: '0.12.0', language });
  const scriptMatch = html.match(/<script>\s*([\s\S]*?)<\/script>/);
  assert.ok(scriptMatch);
  const inlineScript = scriptMatch[1];

  function makeElement(tag, id = '') {
    const classes = new Set();
    const attrs = new Map();
    const listeners = new Map();
    const children = [];
    const el = {
      tagName: tag.toUpperCase(),
      id,
      value: '',
      checked: false,
      disabled: false,
      selected: false,
      placeholder: '',
      style: {},
      children,
      parentNode: null,
      _text: '',
      get textContent() {
        if (children.length === 0) return this._text;
        let out = '';
        for (let i = 0; i < children.length; i += 1) {
          out += children[i].textContent;
        }
        return out;
      },
      set textContent(v) {
        for (let i = 0; i < children.length; i += 1) {
          children[i].parentNode = null;
        }
        children.length = 0;
        this._text = String(v ?? '');
      },
      get className() {
        return [...classes].join(' ');
      },
      set className(v) {
        classes.clear();
        for (const cls of String(v || '').split(/\s+/).filter(Boolean)) classes.add(cls);
      },
      classList: {
        add: (...cls) => cls.forEach((c) => classes.add(c)),
        remove: (...cls) => cls.forEach((c) => classes.delete(c)),
        toggle: (c, force) => {
          if (force === undefined) {
            if (classes.has(c)) classes.delete(c);
            else classes.add(c);
          } else if (force) {
            classes.add(c);
          } else {
            classes.delete(c);
          }
        },
        contains: (c) => classes.has(c),
      },
      setAttribute(k, v) {
        attrs.set(k, String(v));
      },
      getAttribute(k) {
        return attrs.has(k) ? attrs.get(k) : null;
      },
      removeAttribute(k) {
        attrs.delete(k);
      },
      appendChild(child) {
        child.parentNode = el;
        children.push(child);
        return child;
      },
      remove() {
        if (el.parentNode) {
          const idx = el.parentNode.children.indexOf(el);
          if (idx >= 0) el.parentNode.children.splice(idx, 1);
          el.parentNode = null;
        }
      },
      addEventListener(type, fn) {
        if (!listeners.has(type)) listeners.set(type, []);
        listeners.get(type).push(fn);
      },
      dispatchEvent(ev) {
        const list = listeners.get(ev.type) || [];
        for (const fn of [...list]) fn(ev);
        return !ev.defaultPrevented;
      },
      click() {
        el.dispatchEvent({ type: 'click', target: el, currentTarget: el });
      },
    };
    return el;
  }

  const byId = new Map();
  const ids = [
    'readOnlyBadge',
    'statusBadge',
    'statusText',
    'settingsBtn',
    'langBtn',
    'settingsPanel',
    'settingsHeading',
    'settingCanvasEnabled',
    'settingCanvasEnabledLabel',
    'settingCanvasHelp',
    'settingShowUser',
    'settingShowUserLabel',
    'settingShowAssistant',
    'settingShowAssistantLabel',
    'settingDefaultColorLabel',
    'settingDefaultColorBar',
    'setupCard',
    'setupToggle',
    'setupBody',
    'setupDesc',
    'manualCmd',
    'copyCmdBtn',
    'tabCurrent',
    'tabAll',
    'windowBtn',
    'workspacePlaceBtn',
    'searchInput',
    'refreshBtn',
    'placeFilter',
    'sourceFilter',
    'statusFilter',
    'colorFilterBar',
    'snippetList',
    'exportMdBtn',
    'exportJsonBtn',
    'importJsonBtn',
    'importFileInput',
    'toast',
  ];
  for (const id of ids) {
    const tag = id.endsWith('Filter')
      ? 'select'
      : id === 'searchInput' ||
          id === 'importFileInput' ||
          id === 'settingCanvasEnabled' ||
          id === 'settingShowUser' ||
          id === 'settingShowAssistant'
        ? 'input'
        : id === 'workspacePlaceBtn'
          ? 'button'
          : 'div';
    const element = makeElement(tag, id);
    if (id === 'workspacePlaceBtn' || id === 'readOnlyBadge' || id === 'settingsPanel') {
      element.classList.add('hidden');
    }
    byId.set(id, element);
  }

  const doc = {
    documentElement: { lang: language },
    body: makeElement('body'),
    activeElement: null,
    getElementById: (id) => byId.get(id) || null,
    createElement: (tag) => makeElement(tag),
    execCommand: () => true,
  };

  const fetchCalls = [];
  const clipboardWrites = [];
  const intervalCallbacks = [];
  const activeTimeouts = new Set();
  const windowListeners = new Map();

  const sandbox = {
    document: doc,
    localStorage: { getItem: () => null, setItem: () => {} },
    location: { search: '?token=vm-zero-cdp-token' },
    navigator: {
      clipboard: {
        writeText: async (text) => {
          clipboardWrites.push(String(text));
          if (typeof clipboardWriteText === 'function') {
            return clipboardWriteText(text);
          }
        },
      },
    },
    sidecar,
    ...(typeof EventSourceCtor === 'function' ? { EventSource: EventSourceCtor } : {}),
    URL,
    URLSearchParams,
    AbortController,
    Object,
    Array,
    Number,
    String,
    Boolean,
    Date,
    JSON,
    RegExp,
    Math,
    Set,
    Map,
    Promise,
    Error,
    isNaN,
    isFinite,
    encodeURIComponent,
    decodeURIComponent,
    addEventListener: (type, fn) => {
      if (!windowListeners.has(type)) windowListeners.set(type, []);
      windowListeners.get(type).push(fn);
    },
    removeEventListener: (type, fn) => {
      const list = windowListeners.get(type);
      if (!list) return;
      const idx = list.indexOf(fn);
      if (idx >= 0) list.splice(idx, 1);
    },
    setTimeout: (fn, ms) => {
      const id = setTimeout(() => {
        activeTimeouts.delete(id);
        fn();
      }, ms);
      activeTimeouts.add(id);
      return id;
    },
    clearTimeout: (id) => {
      activeTimeouts.delete(id);
      clearTimeout(id);
    },
    setInterval: (fn, ms) => {
      const entry = { fn, ms, cleared: false };
      intervalCallbacks.push(entry);
      return intervalCallbacks.length;
    },
    clearInterval: (id) => {
      const entry = intervalCallbacks[id - 1];
      if (entry) entry.cleared = true;
    },
    fetch: async (url, opts) => {
      fetchCalls.push({ url, opts, at: Date.now() });
      return fetchImpl(url, opts);
    },
  };
  sandbox.window = sandbox;
  vm.runInNewContext(inlineScript, sandbox, { filename: 'pane-client-zero-cdp-vm.js' });

  return {
    html,
    byId,
    doc,
    sandbox,
    fetchCalls,
    clipboardWrites,
    intervalCallbacks,
    activeTimeouts,
    dispatchWindowEvent(type, extra = {}) {
      const ev = { type, ...extra };
      const list = windowListeners.get(type) || [];
      for (const fn of [...list]) fn(ev);
      return ev;
    },
    dispose() {
      for (const id of activeTimeouts) {
        clearTimeout(id);
      }
      activeTimeouts.clear();
    },
  };
}

function openSseConnection(urlString, { headers = {}, onFrame = null } = {}) {
  return new Promise((resolve, reject) => {
    const req = http.get(urlString, { headers, agent: false }, (res) => {
      const frames = [];
      let buf = '';
      res.on('error', () => {});
      res.setEncoding('utf8');
      res.on('data', (chunk) => {
        buf += chunk;
        const parts = buf.split(/\r?\n\r?\n/);
        buf = parts.pop() || '';
        for (const block of parts) {
          const lines = block.split(/\r?\n/);
          let event = 'message';
          const dataLines = [];
          for (const line of lines) {
            if (!line || line.startsWith(':')) continue;
            if (line.startsWith('event:')) event = line.slice(6).trim();
            else if (line.startsWith('data:')) dataLines.push(line.slice(5).trimStart());
          }
          if (dataLines.length > 0 || event !== 'message') {
            const frame = { event, data: dataLines.join('\n') };
            frames.push(frame);
            if (typeof onFrame === 'function') {
              onFrame(frame);
            }
          }
        }
      });
      resolve({
        statusCode: res.statusCode,
        headers: res.headers,
        frames,
        close() {
          req.destroy();
          res.destroy();
        },
      });
    });
    req.on('error', reject);
  });
}

test('pane-helpers detectSidecarCapabilities accurately reports official window.sidecar capabilities', () => {
  const helpers = loadPaneHelpers();
  assert.equal(typeof helpers.detectSidecarCapabilities, 'function');

  assert.deepEqual(helpers.detectSidecarCapabilities({}), {
    hasToggleConversation: false,
    hasAddArtifactComment: false,
    hasWorkspaceSync: false,
    hasOfficialUi: false,
  });

  assert.deepEqual(helpers.detectSidecarCapabilities(null), {
    hasToggleConversation: false,
    hasAddArtifactComment: false,
    hasWorkspaceSync: false,
    hasOfficialUi: false,
  });

  assert.deepEqual(
    helpers.detectSidecarCapabilities({
      sidecar: { ui: { toggleConversation() {} } },
    }),
    {
      hasToggleConversation: true,
      hasAddArtifactComment: false,
      hasWorkspaceSync: false,
      hasOfficialUi: true,
    }
  );

  assert.deepEqual(
    helpers.detectSidecarCapabilities({
      sidecar: { ui: { addArtifactComment() {} } },
    }),
    {
      hasToggleConversation: false,
      hasAddArtifactComment: true,
      hasWorkspaceSync: false,
      hasOfficialUi: true,
    }
  );

  assert.deepEqual(
    helpers.detectSidecarCapabilities({
      sidecar: {
        onWorkspaceChange() {},
        getWorkspaceUris() {},
      },
    }),
    {
      hasToggleConversation: false,
      hasAddArtifactComment: false,
      hasWorkspaceSync: true,
      hasOfficialUi: false,
    }
  );

  assert.deepEqual(
    helpers.detectSidecarCapabilities({
      sidecar: {
        onWorkspaceChange() {},
        ui: {
          toggleConversation() {},
          addArtifactComment() {},
        },
      },
    }),
    {
      hasToggleConversation: true,
      hasAddArtifactComment: true,
      hasWorkspaceSync: true,
      hasOfficialUi: true,
    }
  );

  const standaloneTopWindow = {
    sidecar: {
      onWorkspaceChange() {},
      getWorkspaceUris() {},
      ui: {
        toggleConversation() {},
        addArtifactComment() {},
      },
    },
  };
  standaloneTopWindow.parent = standaloneTopWindow;
  assert.deepEqual(helpers.detectSidecarCapabilities(standaloneTopWindow), {
    hasToggleConversation: false,
    hasAddArtifactComment: false,
    hasWorkspaceSync: false,
    hasOfficialUi: false,
  });

  const embeddedIframeWindow = {
    parent: {},
    sidecar: {
      onWorkspaceChange() {},
      ui: {
        toggleConversation() {},
        addArtifactComment() {},
      },
    },
  };
  assert.deepEqual(helpers.detectSidecarCapabilities(embeddedIframeWindow), {
    hasToggleConversation: true,
    hasAddArtifactComment: true,
    hasWorkspaceSync: true,
    hasOfficialUi: true,
  });
});

test('pane-helpers extractSessionIdFromSnippet extracts conversation URL or context sessionID and ignores https URLs', () => {
  const helpers = loadPaneHelpers();
  assert.equal(typeof helpers.extractSessionIdFromSnippet, 'function');

  assert.equal(
    helpers.extractSessionIdFromSnippet({ sourceURL: 'conversation://conv-alpha-1' }),
    'conv-alpha-1'
  );
  assert.equal(
    helpers.extractSessionIdFromSnippet({ sourceURL: '  conversation://conv-trimmed/  ' }),
    'conv-trimmed'
  );
  assert.equal(
    helpers.extractSessionIdFromSnippet({
      conversationContext: { sessionID: 'conv-from-ctx-2' },
    }),
    'conv-from-ctx-2'
  );
  assert.equal(
    helpers.extractSessionIdFromSnippet({
      sourceURL: 'conversation://conv-primary',
      conversationContext: { sessionID: 'conv-secondary' },
    }),
    'conv-primary'
  );
  assert.equal(
    helpers.extractSessionIdFromSnippet({
      sourceURL: 'https://example.com/conversations/not-antigravity',
    }),
    ''
  );
  assert.equal(
    helpers.extractSessionIdFromSnippet({
      sourceURL: 'https://chatgpt.com/c/abc-123',
    }),
    ''
  );
  assert.equal(helpers.extractSessionIdFromSnippet(null), '');
});

test('pane-helpers matchWorkspaceToPlace resolves externalRef, slug/aliases basename fallback, ignores archived, and returns null on miss', () => {
  const helpers = loadPaneHelpers();
  assert.equal(typeof helpers.matchWorkspaceToPlace, 'function');

  const exactExternalRefPlace = {
    ref: { kind: 'project', slug: 'cr-main' },
    title: 'Coding Rewind Main',
    aliases: [],
    externalRef: '/Users/dev/coding-rewind',
    archived: false,
  };
  const slugOnlyPlace = {
    ref: { kind: 'project', slug: 'coding-rewind' },
    title: 'Coding Rewind Slug',
    aliases: [],
    archived: false,
  };
  const fileSchemeExternalRefPlace = {
    ref: { kind: 'project', slug: 'cr-uri' },
    title: 'Coding Rewind URI',
    aliases: [],
    externalRef: 'file:///Users/dev/coding-rewind/',
    archived: false,
  };
  const aliasPlace = {
    ref: { kind: 'project', slug: 'rewind-workspace' },
    title: 'Rewind Alias Place',
    aliases: ['coding-rewind', 'cr'],
    archived: false,
  };
  const archivedExternalRefPlace = {
    ref: { kind: 'project', slug: 'old-cr' },
    title: 'Archived Coding Rewind',
    aliases: ['coding-rewind'],
    externalRef: '/Users/dev/coding-rewind',
    archived: true,
  };

  const exactMatch = helpers.matchWorkspaceToPlace(
    ['file:///Users/dev/coding-rewind'],
    [slugOnlyPlace, exactExternalRefPlace]
  );
  assert.ok(exactMatch);
  assert.equal(helpers.placeTagOfRecord(exactMatch), 'project/cr-main');

  const fileUriMatch = helpers.matchWorkspaceToPlace(
    ['file:///Users/dev/coding-rewind'],
    [fileSchemeExternalRefPlace]
  );
  assert.ok(fileUriMatch);
  assert.equal(helpers.placeTagOfRecord(fileUriMatch), 'project/cr-uri');

  const slugMatch = helpers.matchWorkspaceToPlace(
    ['file:///Users/dev/other-root/coding-rewind'],
    [slugOnlyPlace]
  );
  assert.ok(slugMatch);
  assert.equal(helpers.placeTagOfRecord(slugMatch), 'project/coding-rewind');

  const aliasMatch = helpers.matchWorkspaceToPlace(
    ['file:///Users/dev/other-root/coding-rewind'],
    [aliasPlace]
  );
  assert.ok(aliasMatch);
  assert.equal(helpers.placeTagOfRecord(aliasMatch), 'project/rewind-workspace');

  assert.equal(
    helpers.matchWorkspaceToPlace(['file:///Users/dev/coding-rewind'], [archivedExternalRefPlace]),
    null
  );

  const activeOverArchived = helpers.matchWorkspaceToPlace(
    ['file:///Users/dev/coding-rewind'],
    [archivedExternalRefPlace, slugOnlyPlace]
  );
  assert.ok(activeOverArchived);
  assert.equal(helpers.placeTagOfRecord(activeOverArchived), 'project/coding-rewind');

  assert.equal(
    helpers.matchWorkspaceToPlace(['file:///Users/dev/unrelated-repo'], [exactExternalRefPlace, slugOnlyPlace]),
    null
  );
  assert.equal(helpers.matchWorkspaceToPlace([], [exactExternalRefPlace]), null);
});

test('pane-client renders sidecar status and Jump button without CDP and calls window.sidecar.ui.toggleConversation directly', async () => {
  const toggleCalls = [];
  const snippetsPayload = [
    {
      id: 'sn-sidecar-1',
      status: 'ready',
      sourcePlatform: 'antigravity',
      sourceURL: 'conversation://conv-sidecar-1',
      title: 'Zero-CDP Jump Card',
      verbatimText: 'Jump directly via official sidecar API',
      createdAt: '2026-12-01T10:00:00Z',
    },
  ];

  const env = createPaneClientHarness({
    sidecar: {
      ui: {
        toggleConversation(convId, opts) {
          toggleCalls.push({ convId, opts });
        },
      },
    },
    fetchImpl: async (url) => {
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            readOnly: false,
            cdp: { connected: false },
            activeConversationId: '',
          }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: [] }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      if (url.startsWith('/api/snippets')) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            snippets: snippetsPayload,
            counts: { current: 0, all: 1 },
          }),
        };
      }
      if (url === '/api/jump') {
        return {
          ok: true,
          status: 200,
          json: async () => ({ ok: false, jumped: false, unavailable: true }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  try {
    assert.equal(
      await waitUntil(
        () => findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-sidecar-1').length === 1,
        800
      ),
      true
    );

    const statusBadge = env.byId.get('statusBadge');
    const statusText = env.byId.get('statusText');
    assert.equal(statusBadge.classList.contains('sidecar'), true);
    assert.ok(statusText.textContent.trim().length > 0);
    assert.notEqual(statusText.textContent, '仅浏览');
    assert.notEqual(statusText.textContent, 'Browse Only');

    const card = findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-sidecar-1')[0];
    const jumpBtns = findElementsByAttr(card, 'data-action', 'jump');
    assert.equal(jumpBtns.length, 1);

    jumpBtns[0].click();
    await waitUntil(() => toggleCalls.length > 0, 200);

    assert.equal(toggleCalls.length, 1);
    assert.equal(toggleCalls[0].convId, 'conv-sidecar-1');
    assert.equal(env.fetchCalls.filter((c) => c.url === '/api/jump').length, 0);
  } finally {
    env.dispose();
  }
});

test('pane-client Quote button without CDP calls window.sidecar.ui.addArtifactComment with verbatim selection instead of clipboard fallback', async () => {
  const commentCalls = [];
  const verbatimText = 'First verbatim line\nSecond verbatim line';
  const snippetsPayload = [
    {
      id: 'sn-quote-1',
      status: 'ready',
      sourcePlatform: 'antigravity',
      sourceURL: 'conversation://conv-quote-1',
      sourceTitle: 'Architecture Discussion',
      title: 'Zero-CDP Quote Card',
      verbatimText,
      createdAt: '2026-12-01T11:00:00Z',
    },
  ];

  const env = createPaneClientHarness({
    sidecar: {
      ui: {
        addArtifactComment(payload) {
          commentCalls.push(payload);
        },
      },
    },
    fetchImpl: async (url) => {
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            readOnly: false,
            cdp: { connected: false },
            activeConversationId: '',
          }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: [] }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      if (url.startsWith('/api/snippets')) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            snippets: snippetsPayload,
            counts: { current: 0, all: 1 },
          }),
        };
      }
      if (url === '/api/insert-quote') {
        return {
          ok: true,
          status: 200,
          json: async () => ({ ok: false, inserted: false, unavailable: true, text: verbatimText }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  try {
    assert.equal(
      await waitUntil(
        () => findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-quote-1').length === 1,
        800
      ),
      true
    );

    const card = findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-quote-1')[0];
    const quoteBtns = findElementsByAttr(card, 'data-action', 'quote');
    assert.equal(quoteBtns.length, 1);

    quoteBtns[0].click();
    await waitUntil(() => commentCalls.length > 0, 200);

    assert.equal(commentCalls.length, 1);
    const arg = commentCalls[0];
    assert.equal(typeof arg, 'object');
    assert.equal(arg.selection, verbatimText);
    assert.equal(typeof arg.uri, 'string');
    assert.ok(arg.uri.length > 0);
    assert.equal(typeof arg.comment, 'string');
    assert.equal(typeof arg.pageTitle, 'string');
    assert.ok(arg.pageTitle.length > 0);
    assert.equal(env.clipboardWrites.length, 0);
  } finally {
    env.dispose();
  }
});

test('pane-client falls back to window.sidecar.ui.toggleConversation when CDP is connected but POST /api/jump reports unavailable', async () => {
  const toggleCalls = [];
  const snippetsPayload = [
    {
      id: 'sn-fallback-1',
      status: 'ready',
      sourcePlatform: 'antigravity',
      sourceURL: 'conversation://conv-cdp-fallback',
      title: 'CDP Fallback Card',
      verbatimText: 'Fallback body text',
      createdAt: '2026-12-01T12:00:00Z',
      messageAnchor: { stepIndex: 6, turnIndex: 1, role: 'assistant' },
    },
  ];

  const env = createPaneClientHarness({
    sidecar: {
      ui: {
        toggleConversation(convId, opts) {
          toggleCalls.push({ convId, opts });
        },
      },
    },
    fetchImpl: async (url) => {
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            readOnly: false,
            cdp: { connected: true },
            activeConversationId: 'conv-cdp-fallback',
          }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: [] }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      if (url.startsWith('/api/snippets')) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            snippets: snippetsPayload,
            counts: { current: 1, all: 1 },
          }),
        };
      }
      if (url === '/api/jump') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: false,
            jumped: false,
            unavailable: true,
            state: 'unavailable',
            error: 'No connected Antigravity window',
          }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  try {
    assert.equal(
      await waitUntil(
        () => findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-fallback-1').length === 1,
        800
      ),
      true
    );

    const card = findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-fallback-1')[0];
    const jumpBtn = findElementsByAttr(card, 'data-action', 'jump')[0];
    assert.ok(jumpBtn);

    jumpBtn.click();
    await waitUntil(() => toggleCalls.length > 0, 250);

    assert.equal(env.fetchCalls.filter((c) => c.url === '/api/jump').length, 1);
    assert.equal(toggleCalls.length, 1);
    assert.equal(toggleCalls[0].convId, 'conv-cdp-fallback');
  } finally {
    env.dispose();
  }
});

test('pane-client reveals #workspacePlaceBtn when onWorkspaceChange matches an active place and toggles placeFilter on click', async () => {
  let workspaceListener = null;
  let currentWorkspaceUris = [];

  const placesPayload = [
    {
      ref: { kind: 'project', slug: 'coding-rewind' },
      title: 'Coding Rewind',
      aliases: [],
      externalRef: '/Users/dev/coding-rewind',
      archived: false,
    },
  ];

  const env = createPaneClientHarness({
    sidecar: {
      getWorkspaceUris: async () => [...currentWorkspaceUris],
      onWorkspaceChange(fn) {
        workspaceListener = fn;
        return () => {
          if (workspaceListener === fn) workspaceListener = null;
        };
      },
      ui: {
        toggleConversation() {},
      },
    },
    fetchImpl: async (url) => {
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            readOnly: false,
            cdp: { connected: false },
            activeConversationId: '',
          }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: placesPayload }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      if (url.startsWith('/api/snippets')) {
        return {
          ok: true,
          status: 200,
          json: async () => ({ ok: true, snippets: [], counts: { current: 0, all: 0 } }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  try {
    assert.equal(env.html.includes('id="workspacePlaceBtn"'), true);
    assert.equal(
      await waitUntil(() => env.fetchCalls.some((c) => c.url === '/api/places'), 800),
      true
    );
    assert.equal(typeof workspaceListener, 'function');

    const workspaceBtn = env.byId.get('workspacePlaceBtn');
    const placeFilter = env.byId.get('placeFilter');
    assert.equal(workspaceBtn.classList.contains('hidden'), true);

    currentWorkspaceUris = ['file:///Users/dev/coding-rewind'];
    workspaceListener([...currentWorkspaceUris]);

    assert.equal(
      await waitUntil(() => workspaceBtn.classList.contains('hidden') === false, 300),
      true
    );

    env.fetchCalls.length = 0;
    workspaceBtn.click();
    assert.equal(
      await waitUntil(() => env.fetchCalls.some((c) => c.url.startsWith('/api/snippets')), 300),
      true
    );
    assert.equal(placeFilter.value, 'project/coding-rewind');
    const filteredCall = env.fetchCalls.find((c) => c.url.startsWith('/api/snippets'));
    assert.equal(
      new URL(filteredCall.url, 'http://127.0.0.1').searchParams.get('place'),
      'project/coding-rewind'
    );
    assert.equal(
      new URL(filteredCall.url, 'http://127.0.0.1').searchParams.get('window'),
      'all'
    );

    env.fetchCalls.length = 0;
    workspaceBtn.click();
    assert.equal(
      await waitUntil(() => env.fetchCalls.some((c) => c.url.startsWith('/api/snippets')), 300),
      true
    );
    assert.equal(placeFilter.value, '');
    const clearedCall = env.fetchCalls.find((c) => c.url.startsWith('/api/snippets'));
    assert.equal(new URL(clearedCall.url, 'http://127.0.0.1').searchParams.get('place'), null);
  } finally {
    env.dispose();
  }
});

test('pane-client New Chat polls GET /api/handoff/<requestId> and auto-switches via window.sidecar.ui.toggleConversation on succeeded receipt', async () => {
  const toggleCalls = [];
  const requestId = '11111111-2222-4333-8444-555555555555';
  let handoffPolls = 0;

  const snippetsPayload = [
    {
      id: 'sn-newchat-1',
      status: 'ready',
      sourcePlatform: 'antigravity',
      sourceURL: 'conversation://conv-origin',
      title: 'Launch Follow-up Card',
      verbatimText: 'Start new conversation from this highlight',
      createdAt: '2026-12-01T13:00:00Z',
    },
  ];

  const env = createPaneClientHarness({
    sidecar: {
      ui: {
        toggleConversation(convId, opts) {
          toggleCalls.push({ convId, opts });
        },
      },
    },
    fetchImpl: async (url) => {
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            readOnly: false,
            cdp: { connected: false },
            activeConversationId: '',
          }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: [] }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      if (url.startsWith('/api/snippets')) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            snippets: snippetsPayload,
            counts: { current: 0, all: 1 },
          }),
        };
      }
      if (url === '/api/new-conversation') {
        return {
          ok: true,
          status: 200,
          json: async () => ({ ok: true, requestId }),
        };
      }
      if (url === `/api/handoff/${requestId}`) {
        handoffPolls += 1;
        if (handoffPolls === 1) {
          return {
            ok: true,
            status: 200,
            json: async () => ({ ok: true, pending: true }),
          };
        }
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            receipt: {
              requestId,
              state: 'succeeded',
              conversationId: 'conv-launched-99',
              updatedAt: 817000000,
            },
          }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  try {
    assert.equal(
      await waitUntil(
        () => findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-newchat-1').length === 1,
        800
      ),
      true
    );

    const card = findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-newchat-1')[0];
    const newChatBtn = findElementsByAttr(card, 'data-action', 'new-chat')[0];
    assert.ok(newChatBtn);

    newChatBtn.click();
    assert.equal(await waitUntil(() => toggleCalls.length > 0, 2000), true);

    assert.equal(env.fetchCalls.filter((c) => c.url === '/api/new-conversation').length, 1);
    assert.ok(handoffPolls >= 2);
    assert.equal(toggleCalls.length, 1);
    assert.equal(toggleCalls[0].convId, 'conv-launched-99');
  } finally {
    env.dispose();
  }
});

test('startWebUi dispatchPaneAction checks SSE capabilities, streams pane.action, resolves via POST /api/action-result, and drops on disconnect', async () => {
  const token = 'zero-cdp-sse-token';
  const ui = await startWebUi({ port: 0, token, host: null });
  const openClients = [];

  try {
    assert.equal(typeof ui.dispatchPaneAction, 'function');

    const startedAt = Date.now();
    const noClientRes = await ui.dispatchPaneAction(
      { requestId: 'r0', action: 'jumpToSnippet', sessionId: 'conv-a' },
      { timeoutMs: 2500 }
    );
    assert.equal(noClientRes.ok, false);
    assert.equal(noClientRes.unavailable, true);
    assert.ok(Date.now() - startedAt < 1000);

    const plainClient = await openSseConnection(
      `${ui.url}/api/events?token=${encodeURIComponent(token)}`
    );
    openClients.push(plainClient);
    assert.equal(plainClient.statusCode, 200);
    await waitMs(30);

    const noCapRes = await ui.dispatchPaneAction(
      { requestId: 'r0-nocap', action: 'jumpToSnippet', sessionId: 'conv-a' },
      { timeoutMs: 2500 }
    );
    assert.equal(noCapRes.ok, false);
    assert.equal(noCapRes.unavailable, true);
    plainClient.close();

    const capClient = await openSseConnection(
      `${ui.url}/api/events?token=${encodeURIComponent(token)}&toggleConversation=1&addArtifactComment=1`
    );
    openClients.push(capClient);
    assert.equal(capClient.statusCode, 200);
    await waitMs(30);

    const pending = ui.dispatchPaneAction(
      { requestId: 'r1', action: 'jumpToSnippet', sessionId: 'conv-a' },
      { timeoutMs: 3000 }
    );

    assert.equal(
      await waitUntil(() => capClient.frames.some((f) => f.event === 'pane.action'), 1000),
      true
    );
    const actionFrame = capClient.frames.find((f) => f.event === 'pane.action');
    const actionPayload = JSON.parse(actionFrame.data);
    assert.equal(actionPayload.requestId, 'r1');
    assert.equal(actionPayload.action, 'jumpToSnippet');
    assert.equal(actionPayload.sessionId, 'conv-a');

    const postRes = await fetch(`${ui.url}/api/action-result`, {
      method: 'POST',
      headers: {
        'X-Sidecar-Token': token,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        requestId: 'r1',
        ok: true,
        strategy: 'sidecar:toggleConversation',
      }),
    });
    assert.equal(postRes.status, 200);
    assert.equal((await postRes.json()).ok, true);

    const resolved = await pending;
    assert.equal(resolved.ok, true);
    assert.equal(resolved.strategy, 'sidecar:toggleConversation');

    capClient.close();
    await waitMs(50);

    const disconnectStart = Date.now();
    const afterDisconnect = await ui.dispatchPaneAction(
      { requestId: 'r2', action: 'jumpToSnippet', sessionId: 'conv-b' },
      { timeoutMs: 2500 }
    );
    assert.equal(afterDisconnect.ok, false);
    assert.equal(afterDisconnect.unavailable, true);
    assert.ok(Date.now() - disconnectStart < 1000);
  } finally {
    for (const c of openClients) {
      try {
        c.close();
      } catch {
      }
    }
    await ui.close();
  }
});

test('GET /api/handoff/<requestId> validates UUID, reports pending when absent, and returns valid 0600 receipt', async () => {
  const dir = makeTempDir();
  const dataDir = join(dir, 'data');
  fs.mkdirSync(dataDir, { recursive: true, mode: 0o700 });
  const cliBin = createFakeCliScript(dir, []);
  const cliBridge = createCliBridge({ dataDir, cliBin });
  const token = 'handoff-receipt-token';
  const ui = await startWebUi({ port: 0, token, dataDir, cliBridge, host: null });
  const headers = { 'X-Sidecar-Token': token };

  try {
    const badUuidRes = await fetch(`${ui.url}/api/handoff/not-a-valid-uuid`, { headers });
    assert.equal(badUuidRes.status, 400);
    assert.equal((await badUuidRes.json()).ok, false);

    const reqId = 'AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE';
    const pendingRes = await fetch(`${ui.url}/api/handoff/${reqId}`, { headers });
    assert.equal(pendingRes.status, 200);
    const pendingJson = await pendingRes.json();
    assert.equal(pendingJson.ok, true);
    assert.equal(pendingJson.pending, true);

    const handoffDir = join(dataDir, 'handoff');
    const receiptsDir = join(handoffDir, 'receipts');
    fs.mkdirSync(handoffDir, { mode: 0o700 });
    fs.mkdirSync(receiptsDir, { mode: 0o700 });
    const receiptPath = join(receiptsDir, `${reqId}.json`);
    writePrivateJsonAtomic(receiptPath, {
      requestId: reqId,
      state: 'succeeded',
      updatedAt: 817000000,
      conversationId: 'conv-handoff-77',
    });
    assert.equal(fs.statSync(receiptPath).mode & 0o777, 0o600);

    const readyRes = await fetch(`${ui.url}/api/handoff/${reqId}`, { headers });
    assert.equal(readyRes.status, 200);
    const readyJson = await readyRes.json();
    assert.equal(readyJson.ok, true);
    assert.equal(readyJson.receipt.requestId, reqId);
    assert.equal(readyJson.receipt.state, 'succeeded');
    assert.equal(readyJson.receipt.conversationId, 'conv-handoff-77');
  } finally {
    await ui.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('startAntigravityPane with enableCdp: false executes desktop jumpToSnippet and insertQuote requests via SSE pane.action bridge', async () => {
  const dir = makeTempDir();
  const dataDir = join(dir, 'data');
  fs.mkdirSync(dataDir, { recursive: true, mode: 0o700 });
  const cliBin = createFakeCliScript(dir, []);
  const token = 'zero-cdp-e2e-token';

  const pane = await startAntigravityPane({
    dataDir,
    cliBin,
    enableCdp: false,
    webPort: 0,
    webToken: token,
    version: '0.12.0',
    pollIntervalMs: 0,
    actionPollIntervalMs: 40,
  });

  const receivedActions = [];
  let sseClient = null;

  try {
    assert.equal(pane.cdpHost, null);

    sseClient = await openSseConnection(
      `${pane.webUi.url}/api/events?token=${encodeURIComponent(token)}&toggleConversation=1&addArtifactComment=1`,
      {
        onFrame(frame) {
          if (frame.event !== 'pane.action') return;
          const action = JSON.parse(frame.data);
          receivedActions.push(action);
          const strategy =
            action.action === 'jumpToSnippet'
              ? 'sidecar:toggleConversation'
              : 'sidecar:addArtifactComment';
          void fetch(`${pane.webUi.url}/api/action-result`, {
            method: 'POST',
            headers: {
              'X-Sidecar-Token': token,
              'Content-Type': 'application/json',
            },
            body: JSON.stringify({
              requestId: action.requestId,
              ok: true,
              strategy,
            }),
          }).catch(() => {});
        },
      }
    );
    assert.equal(sseClient.statusCode, 200);
    await waitMs(40);

    const nowMs = Date.now();
    const jumpReqId = 'req-zero-cdp-jump';
    const jumpReqPath = join(pane.actionQueue.requestsDir, `${jumpReqId}.json`);
    const jumpReceiptPath = join(pane.actionQueue.receiptsDir, `${jumpReqId}.json`);
    writePrivateJsonAtomic(jumpReqPath, {
      version: 1,
      requestId: jumpReqId,
      action: 'jumpToSnippet',
      sessionId: 'conv-zero-cdp-1',
      fingerprint: 'Zero CDP jump target',
      createdAtMs: nowMs,
      expiresAtMs: nowMs + 10_000,
    });

    assert.equal(await waitForFile(jumpReceiptPath, 3000), true);
    assert.equal(fs.existsSync(jumpReqPath), false);
    const jumpReceipt = JSON.parse(fs.readFileSync(jumpReceiptPath, 'utf8'));
    assert.equal(jumpReceipt.requestId, jumpReqId);
    assert.equal(jumpReceipt.state, 'succeeded');
    assert.equal(jumpReceipt.strategy, 'sidecar:toggleConversation');

    const quoteReqId = 'req-zero-cdp-quote';
    const quoteReqPath = join(pane.actionQueue.requestsDir, `${quoteReqId}.json`);
    const quoteReceiptPath = join(pane.actionQueue.receiptsDir, `${quoteReqId}.json`);
    writePrivateJsonAtomic(quoteReqPath, {
      version: 1,
      requestId: quoteReqId,
      action: 'insertQuote',
      text: '> Zero CDP quoted highlight',
      createdAtMs: Date.now(),
      expiresAtMs: Date.now() + 10_000,
    });

    assert.equal(await waitForFile(quoteReceiptPath, 3000), true);
    assert.equal(fs.existsSync(quoteReqPath), false);
    const quoteReceipt = JSON.parse(fs.readFileSync(quoteReceiptPath, 'utf8'));
    assert.equal(quoteReceipt.requestId, quoteReqId);
    assert.equal(quoteReceipt.state, 'succeeded');
    assert.equal(quoteReceipt.strategy, 'sidecar:addArtifactComment');

    assert.equal(receivedActions.length, 2);
    assert.equal(receivedActions[0].requestId, jumpReqId);
    assert.equal(receivedActions[0].sessionId, 'conv-zero-cdp-1');
    assert.equal(receivedActions[1].requestId, quoteReqId);
    assert.equal(receivedActions[1].text, '> Zero CDP quoted highlight');
  } finally {
    if (sseClient) {
      try {
        sseClient.close();
      } catch {
      }
    }
    await pane.shutdown();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('N1 dispatchPaneAction delivers to a single SSE client, fails over on failure or disconnect, ignores stale dispatchId, and pane-client dedups by dispatchId', async () => {
  const token = 'n1-single-target-token';
  const ui = await startWebUi({ port: 0, token, host: null });
  const openClients = [];

  try {
    const clientA = await openSseConnection(
      `${ui.url}/api/events?token=${encodeURIComponent(token)}&toggleConversation=1&addArtifactComment=1`
    );
    openClients.push(clientA);
    await waitMs(25);

    const clientB = await openSseConnection(
      `${ui.url}/api/events?token=${encodeURIComponent(token)}&toggleConversation=1&addArtifactComment=1`
    );
    openClients.push(clientB);
    await waitMs(25);

    const pendingFailover = ui.dispatchPaneAction(
      { requestId: 'n1-req-1', action: 'jumpToSnippet', sessionId: 'conv-n1' },
      { timeoutMs: 2500 }
    );

    assert.equal(
      await waitUntil(() => clientB.frames.some((f) => f.event === 'pane.action'), 800),
      true
    );
    await waitMs(40);
    assert.equal(clientB.frames.filter((f) => f.event === 'pane.action').length, 1);
    assert.equal(clientA.frames.filter((f) => f.event === 'pane.action').length, 0);

    const firstPayload = JSON.parse(clientB.frames[0].data);
    assert.equal(firstPayload.requestId, 'n1-req-1');
    assert.equal(typeof firstPayload.dispatchId, 'string');
    assert.ok(firstPayload.dispatchId.length > 0);

    const staleRes = await fetch(`${ui.url}/api/action-result`, {
      method: 'POST',
      headers: { 'X-Sidecar-Token': token, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        requestId: 'n1-req-1',
        dispatchId: 'wrong-dispatch-id',
        ok: true,
        strategy: 'sidecar:toggleConversation',
      }),
    });
    assert.equal(staleRes.status, 200);
    assert.equal((await staleRes.json()).matched, false);

    const failFirstRes = await fetch(`${ui.url}/api/action-result`, {
      method: 'POST',
      headers: { 'X-Sidecar-Token': token, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        requestId: 'n1-req-1',
        dispatchId: firstPayload.dispatchId,
        ok: false,
        error: 'first client failed',
      }),
    });
    assert.equal(failFirstRes.status, 200);
    assert.equal((await failFirstRes.json()).matched, true);

    assert.equal(
      await waitUntil(() => clientA.frames.some((f) => f.event === 'pane.action'), 800),
      true
    );
    const secondPayload = JSON.parse(clientA.frames[0].data);
    assert.equal(secondPayload.requestId, 'n1-req-1');
    assert.equal(typeof secondPayload.dispatchId, 'string');
    assert.notEqual(secondPayload.dispatchId, firstPayload.dispatchId);

    const okSecondRes = await fetch(`${ui.url}/api/action-result`, {
      method: 'POST',
      headers: { 'X-Sidecar-Token': token, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        requestId: 'n1-req-1',
        dispatchId: secondPayload.dispatchId,
        ok: true,
        strategy: 'sidecar:toggleConversation',
      }),
    });
    assert.equal(okSecondRes.status, 200);
    assert.equal((await okSecondRes.json()).matched, true);

    const outcome1 = await pendingFailover;
    assert.equal(outcome1.ok, true);
    assert.equal(outcome1.strategy, 'sidecar:toggleConversation');

    clientA.frames.length = 0;
    clientB.frames.length = 0;

    const pendingDisconnectFailover = ui.dispatchPaneAction(
      { requestId: 'n1-req-2', action: 'jumpToSnippet', sessionId: 'conv-n1-disc' },
      { timeoutMs: 2500 }
    );
    assert.equal(
      await waitUntil(() => clientB.frames.some((f) => f.event === 'pane.action'), 800),
      true
    );
    assert.equal(clientA.frames.filter((f) => f.event === 'pane.action').length, 0);

    clientB.close();
    assert.equal(
      await waitUntil(() => clientA.frames.some((f) => f.event === 'pane.action'), 800),
      true
    );
    const discPayload = JSON.parse(clientA.frames[0].data);
    await fetch(`${ui.url}/api/action-result`, {
      method: 'POST',
      headers: { 'X-Sidecar-Token': token, 'Content-Type': 'application/json' },
      body: JSON.stringify({
        requestId: 'n1-req-2',
        dispatchId: discPayload.dispatchId,
        ok: true,
        strategy: 'sidecar:toggleConversation',
      }),
    });
    const outcome2 = await pendingDisconnectFailover;
    assert.equal(outcome2.ok, true);
    assert.equal(outcome2.strategy, 'sidecar:toggleConversation');

    const toggleCalls = [];
    const postedActionResults = [];
    let mockEs = null;
    class MockEventSource {
      constructor(url) {
        this.url = url;
        this.listeners = new Map();
        this.closed = false;
        mockEs = this;
      }
      addEventListener(type, fn) {
        if (!this.listeners.has(type)) this.listeners.set(type, []);
        this.listeners.get(type).push(fn);
      }
      emit(type, data) {
        const list = this.listeners.get(type) || [];
        for (const fn of list) fn({ data: JSON.stringify(data) });
      }
      close() {
        this.closed = true;
      }
    }

    const env = createPaneClientHarness({
      EventSourceCtor: MockEventSource,
      sidecar: {
        ui: {
          toggleConversation(convId) {
            toggleCalls.push(convId);
            return true;
          },
        },
      },
      fetchImpl: async (url, opts) => {
        if (url === '/api/action-result') {
          postedActionResults.push(JSON.parse(opts.body));
          return { ok: true, status: 200, json: async () => ({ ok: true, matched: true }) };
        }
        if (url === '/api/health') {
          return {
            ok: true,
            status: 200,
            json: async () => ({ ok: true, readOnly: false, cdp: { connected: false } }),
          };
        }
        if (url === '/api/places') {
          return { ok: true, status: 200, json: async () => ({ ok: true, places: [] }) };
        }
        if (url === '/api/settings') {
          return {
            ok: true,
            status: 200,
            json: async () => ({
              ok: true,
              settings: {
                canvasButtonsEnabled: false,
                showOnUser: true,
                showOnAssistant: true,
                defaultColor: 'amber',
              },
            }),
          };
        }
        if (url.startsWith('/api/snippets')) {
          return {
            ok: true,
            status: 200,
            json: async () => ({ ok: true, snippets: [], counts: { current: 0, all: 0 } }),
          };
        }
        return { ok: true, status: 200, json: async () => ({ ok: true }) };
      },
    });

    try {
      assert.ok(mockEs);
      mockEs.emit('pane.action', {
        requestId: 'req-superseded',
        dispatchId: 'disp-1',
        action: 'jumpToSnippet',
        sessionId: 'conv-sup-1',
      });
      mockEs.emit('pane.action', {
        requestId: 'req-superseded',
        dispatchId: 'disp-1',
        action: 'jumpToSnippet',
        sessionId: 'conv-sup-1',
      });
      mockEs.emit('pane.action', {
        requestId: 'req-superseded',
        dispatchId: 'disp-2',
        action: 'jumpToSnippet',
        sessionId: 'conv-sup-2',
      });
      assert.equal(await waitUntil(() => postedActionResults.length === 2, 500), true);
      assert.deepEqual(toggleCalls, ['conv-sup-1', 'conv-sup-2']);
      assert.equal(postedActionResults[0].requestId, 'req-superseded');
      assert.equal(postedActionResults[0].dispatchId, 'disp-1');
      assert.equal(postedActionResults[1].requestId, 'req-superseded');
      assert.equal(postedActionResults[1].dispatchId, 'disp-2');
    } finally {
      env.dispose();
    }
  } finally {
    for (const c of openClients) {
      try {
        c.close();
      } catch {
      }
    }
    await ui.close();
  }
});

test('N2 cancelPendingActions stops accepting new dispatches immediately and concurrent pane.shutdown() awaits shared promise', async () => {
  const token = 'n2-shutdown-token';
  const ui = await startWebUi({ port: 0, token, host: null });
  let sseClient = null;

  try {
    sseClient = await openSseConnection(
      `${ui.url}/api/events?token=${encodeURIComponent(token)}&toggleConversation=1`
    );
    await waitMs(25);

    ui.cancelPendingActions('Pane shutting down');

    const startedAt = Date.now();
    const res = await ui.dispatchPaneAction(
      { requestId: 'n2-after-cancel', action: 'jumpToSnippet', sessionId: 'conv-late' },
      { timeoutMs: 2500 }
    );
    const elapsed = Date.now() - startedAt;
    assert.equal(res.ok, false);
    assert.equal(res.unavailable, true);
    assert.equal(res.error, 'Pane shutting down');
    assert.ok(elapsed < 50, `Expected immediate resolution, took ${elapsed}ms`);
  } finally {
    if (sseClient) {
      try {
        sseClient.close();
      } catch {
      }
    }
    await ui.close();
  }

  const dir = makeTempDir();
  const dataDir = join(dir, 'data');
  fs.mkdirSync(dataDir, { recursive: true, mode: 0o700 });
  const cliBin = createFakeCliScript(dir, []);
  const pane = await startAntigravityPane({
    dataDir,
    cliBin,
    enableCdp: false,
    webPort: 0,
    webToken: 'n2-pane-token',
    pollIntervalMs: 0,
    actionPollIntervalMs: 50,
  });

  try {
    let secondResolvedBeforeFirst = false;
    const p1 = pane.shutdown();
    const p2 = pane.shutdown();
    assert.equal(p1, p2);
    let p1Done = false;
    p1.then(() => {
      p1Done = true;
    });
    await p2.then(() => {
      if (!p1Done) secondResolvedBeforeFirst = true;
    });
    await p1;
    assert.equal(secondResolvedBeforeFirst, false);
    assert.equal(pane.webUi.server.listening, false);
  } finally {
    await pane.shutdown();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('N3 handoffPoller retries transient errors, invokes onTerminalFailure, and pane-client guards rapid out-of-order New Chat clicks', async () => {
  const helpers = loadPaneHelpers();
  const succeeded = [];
  const terminalFailures = [];
  let transientAttempts = 0;

  const poller = helpers.createHandoffReceiptPoller({
    intervalMs: 10,
    maxAttempts: 10,
    setTimer: setTimeout,
    clearTimer: clearTimeout,
    fetchReceipt: async () => {
      transientAttempts += 1;
      if (transientAttempts <= 2) {
        throw new Error('transient network error');
      }
      return {
        ok: true,
        receipt: {
          requestId: 'req-transient',
          state: 'succeeded',
          conversationId: 'conv-recovered',
        },
      };
    },
    onSucceeded: (convId) => succeeded.push(convId),
    onTerminalFailure: (receipt) => terminalFailures.push(receipt),
  });

  poller.start('req-transient');
  assert.equal(await waitUntil(() => succeeded.length === 1, 600), true);
  assert.equal(transientAttempts, 3);
  assert.deepEqual(succeeded, ['conv-recovered']);
  assert.equal(terminalFailures.length, 0);
  poller.stop();

  for (const terminalState of ['rejected', 'expired', 'unknown']) {
    const caught = [];
    let polls = 0;
    const termPoller = helpers.createHandoffReceiptPoller({
      intervalMs: 10,
      maxAttempts: 5,
      setTimer: setTimeout,
      clearTimer: clearTimeout,
      fetchReceipt: async () => {
        polls += 1;
        return {
          ok: true,
          receipt: { requestId: `req-${terminalState}`, state: terminalState },
        };
      },
      onSucceeded: () => assert.fail('Should not succeed on terminal failure'),
      onTerminalFailure: (receipt) => caught.push(receipt),
    });
    termPoller.start(`req-${terminalState}`);
    assert.equal(await waitUntil(() => caught.length === 1, 400), true);
    await waitMs(30);
    assert.equal(polls, 1);
    assert.equal(caught[0].state, terminalState);
    termPoller.stop();
  }

  const toggleCalls = [];
  let resolveReqA = null;
  let resolveReqB = null;
  const reqIdA = '11111111-1111-4111-8111-111111111111';
  const reqIdB = '22222222-2222-4222-8222-222222222222';
  const reqIdC = '33333333-3333-4333-8333-333333333333';

  const snippetsPayload = [
    {
      id: 'sn-a',
      status: 'ready',
      sourcePlatform: 'antigravity',
      title: 'Snippet A',
      verbatimText: 'Body A',
      createdAt: '2026-12-01T14:00:00Z',
    },
    {
      id: 'sn-b',
      status: 'ready',
      sourcePlatform: 'antigravity',
      title: 'Snippet B',
      verbatimText: 'Body B',
      createdAt: '2026-12-01T13:00:00Z',
    },
    {
      id: 'sn-c',
      status: 'ready',
      sourcePlatform: 'antigravity',
      title: 'Snippet C',
      verbatimText: 'Body C',
      createdAt: '2026-12-01T12:00:00Z',
    },
  ];

  const env = createPaneClientHarness({
    language: 'en',
    sidecar: {
      ui: {
        toggleConversation(convId) {
          toggleCalls.push(convId);
          return true;
        },
      },
    },
    fetchImpl: async (url, opts) => {
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({ ok: true, readOnly: false, cdp: { connected: false } }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: [] }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      if (url.startsWith('/api/snippets')) {
        return {
          ok: true,
          status: 200,
          json: async () => ({ ok: true, snippets: snippetsPayload, counts: { current: 0, all: 3 } }),
        };
      }
      if (url === '/api/new-conversation') {
        const body = JSON.parse(opts.body);
        if (body.id === 'sn-a') {
          return new Promise((resolve) => {
            resolveReqA = resolve;
          });
        }
        if (body.id === 'sn-b') {
          return new Promise((resolve) => {
            resolveReqB = resolve;
          });
        }
        return { ok: true, status: 200, json: async () => ({ ok: true, requestId: reqIdC }) };
      }
      if (url === `/api/handoff/${reqIdA}`) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            receipt: { requestId: reqIdA, state: 'succeeded', conversationId: 'conv-stale-a' },
          }),
        };
      }
      if (url === `/api/handoff/${reqIdB}`) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            receipt: { requestId: reqIdB, state: 'succeeded', conversationId: 'conv-winner-b' },
          }),
        };
      }
      if (url === `/api/handoff/${reqIdC}`) {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            receipt: { requestId: reqIdC, state: 'rejected', error: 'quota' },
          }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  try {
    assert.equal(
      await waitUntil(
        () => findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-c').length === 1,
        800
      ),
      true
    );

    const cardA = findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-a')[0];
    const cardB = findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-b')[0];
    const cardC = findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-c')[0];
    const btnA = findElementsByAttr(cardA, 'data-action', 'new-chat')[0];
    const btnB = findElementsByAttr(cardB, 'data-action', 'new-chat')[0];
    const btnC = findElementsByAttr(cardC, 'data-action', 'new-chat')[0];

    btnA.click();
    assert.equal(await waitUntil(() => typeof resolveReqA === 'function', 300), true);
    btnB.click();
    assert.equal(await waitUntil(() => typeof resolveReqB === 'function', 300), true);

    resolveReqB({ ok: true, status: 200, json: async () => ({ ok: true, requestId: reqIdB }) });
    assert.equal(await waitUntil(() => toggleCalls.includes('conv-winner-b'), 1000), true);

    resolveReqA({ ok: true, status: 200, json: async () => ({ ok: true, requestId: reqIdA }) });
    await waitMs(350);
    assert.deepEqual(toggleCalls, ['conv-winner-b']);

    btnC.click();
    assert.equal(
      await waitUntil(() => env.byId.get('toast').textContent === 'Failed to start conversation', 1000),
      true
    );
  } finally {
    env.dispose();
  }
});

test('N4 hardens workspace matching (CJK, NFD/NFC, ~/ anchor, explicit externalRef, URI parsing, Windows), sessionID platform guard, and artifact comments', async () => {
  const helpers = loadPaneHelpers();

  const placeContract = {
    ref: { kind: 'project', slug: 'contract-02' },
    title: '合同02',
    aliases: [],
    archived: false,
  };
  const placePaper = {
    ref: { kind: 'project', slug: 'paper-02' },
    title: '论文02',
    aliases: [],
    archived: false,
  };
  assert.equal(
    helpers.matchWorkspaceToPlace(['file:///Users/dev/%E8%AE%BA%E6%96%8702'], [placeContract]),
    null
  );
  const paperMatch = helpers.matchWorkspaceToPlace(
    ['file:///Users/dev/%E8%AE%BA%E6%96%8702'],
    [placeContract, placePaper]
  );
  assert.ok(paperMatch);
  assert.equal(paperMatch.tag, 'project/paper-02');
  const sepCjkMatch = helpers.matchWorkspaceToPlace(
    ['file:///Users/dev/%E5%90%88%E5%90%8C%2002'],
    [{ ref: { kind: 'project', slug: 'c2' }, title: '合同-02', aliases: [], archived: false }]
  );
  assert.ok(sepCjkMatch);
  assert.equal(sepCjkMatch.tag, 'project/c2');

  const nfcCafePlace = {
    ref: { kind: 'project', slug: 'cafe-app' },
    title: 'Caf\u00e9',
    aliases: [],
    archived: false,
  };
  const nfdMatch = helpers.matchWorkspaceToPlace(
    ['file:///Users/dev/Cafe%CC%81'],
    [nfcCafePlace]
  );
  assert.ok(nfdMatch);
  assert.equal(nfdMatch.tag, 'project/cafe-app');
  const nfdExtRefPlace = {
    ref: { kind: 'project', slug: 'cafe-ext' },
    title: 'Cafe Ext',
    externalRef: '/Users/dev/Caf\u00e9',
    aliases: [],
    archived: false,
  };
  const nfdExtMatch = helpers.matchWorkspaceToPlace(
    ['file:///Users/dev/Cafe%CC%81'],
    [nfdExtRefPlace]
  );
  assert.ok(nfdExtMatch);
  assert.equal(nfdExtMatch.tag, 'project/cafe-ext');

  const homeSrcPlace = {
    ref: { kind: 'project', slug: 'src-home' },
    title: 'Home Src',
    externalRef: '~/src',
    aliases: [],
    archived: false,
  };
  const homeMatch = helpers.matchWorkspaceToPlace(['file:///Users/dev/src'], [homeSrcPlace]);
  assert.ok(homeMatch);
  assert.equal(homeMatch.tag, 'project/src-home');
  assert.equal(
    helpers.matchWorkspaceToPlace(['file:///Users/dev/other-project/nested/src'], [homeSrcPlace]),
    null
  );

  const clientYApp = {
    ref: { kind: 'project', slug: 'app' },
    title: 'app',
    aliases: ['app'],
    externalRef: 'file:///Users/dev/client-y/app',
    archived: false,
  };
  assert.equal(
    helpers.matchWorkspaceToPlace(['file:///Users/dev/client-x/app'], [clientYApp]),
    null
  );

  const parsedMalformed = helpers.normalizeWorkspacePath(
    'file:///Users/dev/100%ZZ/My%20App/sub/..?tab=1#section'
  );
  assert.ok(parsedMalformed);
  assert.equal(parsedMalformed.path, '/Users/dev/100%ZZ/My App');
  assert.equal(parsedMalformed.basename, 'My App');

  const parsedEncodedSlash = helpers.normalizeWorkspacePath('file:///Users/dev/foo%2Fbar');
  assert.ok(parsedEncodedSlash);
  assert.equal(parsedEncodedSlash.basename, 'foo/bar');

  const parsedWin = helpers.normalizeWorkspacePath('file:///C:/Users/dev/a/./b/../app?x=1#y');
  assert.ok(parsedWin);
  assert.equal(parsedWin.path, 'C:/Users/dev/a/app');
  assert.equal(parsedWin.basename, 'app');
  const winPlace = {
    ref: { kind: 'project', slug: 'win-app' },
    title: 'Win App',
    externalRef: 'C:\\Users\\dev\\a\\app',
    aliases: [],
    archived: false,
  };
  const winMatch = helpers.matchWorkspaceToPlace(
    ['file:///C:/Users/dev/a/./b/../app?x=1#y'],
    [winPlace]
  );
  assert.ok(winMatch);
  assert.equal(winMatch.tag, 'project/win-app');

  assert.equal(
    helpers.extractSessionIdFromSnippet({
      sourcePlatform: 'dsh',
      conversationContext: { sessionID: 'dsh-sess-1' },
    }),
    ''
  );
  assert.equal(
    helpers.extractSessionIdFromSnippet({
      sourcePlatform: 'chatgpt',
      conversationContext: { sessionID: 'gpt-sess-2' },
    }),
    ''
  );
  assert.equal(
    helpers.extractSessionIdFromSnippet({
      sourcePlatform: 'antigravity',
      conversationContext: { sessionID: 'agy-sess-3' },
    }),
    'agy-sess-3'
  );
  assert.equal(
    helpers.extractSessionIdFromSnippet({
      conversationContext: { sessionID: 'agy-sess-default' },
    }),
    'agy-sess-default'
  );

  const safeHttp = helpers.buildArtifactCommentPayload({
    id: 'sn-1',
    sourceURL: 'https://example.com/doc',
    verbatimText: 'body',
  });
  assert.equal(safeHttp.uri, 'https://example.com/doc');
  assert.equal(safeHttp.comment, 'Coding Rewind quote');

  const blockedJs = helpers.buildArtifactCommentPayload({
    id: 'sn-js',
    sourceURL: 'javascript:alert(1)',
    title: 'Fallback Title',
    verbatimText: 'body',
  });
  assert.equal(blockedJs.uri, 'coding-rewind://snippet/sn-js');
  assert.equal(blockedJs.comment, 'Fallback Title');

  const blockedCtrl = helpers.buildArtifactCommentPayload({
    id: 'sn-ctrl',
    sourceURL: 'https://example.com/a\r\nb',
    sourceTitle: 'Fallback Source Title',
    verbatimText: 'body',
  });
  assert.equal(blockedCtrl.uri, 'coding-rewind://snippet/sn-ctrl');
  assert.equal(blockedCtrl.comment, 'Fallback Source Title');

  const execComments = [];
  const execWin = {
    parent: {},
    sidecar: {
      ui: {
        addArtifactComment(payload) {
          execComments.push(payload);
          return true;
        },
      },
    },
  };
  const execRes = await helpers.executePaneAction(execWin, {
    requestId: 'req-q-1',
    dispatchId: 'disp-q-1',
    action: 'insertQuote',
    text: 'Quoted line',
  });
  assert.equal(execRes.ok, true);
  assert.equal(execRes.dispatchId, 'disp-q-1');
  assert.equal(execComments.length, 1);
  assert.equal(execComments[0].comment, 'Coding Rewind quote');
  assert.equal(execComments[0].uri, 'coding-rewind://quote/req-q-1');
});

test('N5 validates handoff receipt requestId mismatch, case-insensitive conversation matching, same-site without Origin CSRF rejection, CDP not_found honesty, workspace scope switch, foreground protection, and beforeunload cleanup', async () => {
  assert.equal(
    snippetMatchesConversation(
      { sourceURL: 'conversation://AABBCCDD-1111-4222-8333-444455556666' },
      'aabbccdd-1111-4222-8333-444455556666'
    ),
    true
  );
  assert.equal(
    snippetMatchesConversation(
      { conversationContext: { sessionID: 'aabbccdd-1111-4222-8333-444455556666' } },
      'AABBCCDD-1111-4222-8333-444455556666'
    ),
    true
  );

  const dir = makeTempDir();
  const dataDir = join(dir, 'data');
  fs.mkdirSync(dataDir, { recursive: true, mode: 0o700 });
  const cliBin = createFakeCliScript(dir, []);
  const cliBridge = createCliBridge({ dataDir, cliBin });
  const token = 'n5-security-token';
  const ui = await startWebUi({ port: 0, token, dataDir, cliBridge, host: null });

  try {
    const reqId = '12121212-3434-4567-8901-abcdefabcdef';
    const otherId = '99999999-3434-4567-8901-abcdefabcdef';
    const handoffDir = join(dataDir, 'handoff');
    const receiptsDir = join(handoffDir, 'receipts');
    fs.mkdirSync(handoffDir, { mode: 0o700 });
    fs.mkdirSync(receiptsDir, { mode: 0o700 });
    writePrivateJsonAtomic(join(receiptsDir, `${reqId.toUpperCase()}.json`), {
      requestId: otherId,
      state: 'succeeded',
      conversationId: 'conv-wrong',
      updatedAt: 817000000,
    });

    const mismatchRes = await fetch(`${ui.url}/api/handoff/${reqId}`, {
      headers: { 'X-Sidecar-Token': token },
    });
    assert.equal(mismatchRes.status, 502);
    const mismatchJson = await mismatchRes.json();
    assert.equal(mismatchJson.ok, false);
    assert.equal(mismatchJson.receipt, undefined);

    const sameSiteNoOriginRes = await fetch(`${ui.url}/api/settings`, {
      method: 'POST',
      headers: {
        'X-Sidecar-Token': token,
        'Content-Type': 'application/json',
        'Sec-Fetch-Site': 'same-site',
      },
      body: JSON.stringify({ canvasButtonsEnabled: false }),
    });
    assert.equal(sameSiteNoOriginRes.status, 403);
    assert.equal((await sameSiteNoOriginRes.json()).ok, false);
  } finally {
    await ui.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }

  const toggleCalls = [];
  let workspaceListener = null;
  let workspaceUnsubscribed = false;
  let mockEs = null;
  let resolveSlowForeground = null;
  let slowForegroundStarted = false;

  class MockEventSource {
    constructor(url) {
      this.url = url;
      this.listeners = new Map();
      this.closed = false;
      mockEs = this;
    }
    addEventListener(type, fn) {
      if (!this.listeners.has(type)) this.listeners.set(type, []);
      this.listeners.get(type).push(fn);
    }
    emit(type, data) {
      const list = this.listeners.get(type) || [];
      for (const fn of list) fn({ data: JSON.stringify(data) });
    }
    close() {
      this.closed = true;
    }
  }

  const snippetCdp = {
    id: 'sn-cdp-not-found',
    status: 'ready',
    sourcePlatform: 'antigravity',
    sourceURL: 'conversation://conv-active-1',
    title: 'CDP Not Found Card',
    verbatimText: 'Body for not_found test',
    createdAt: '2026-12-01T12:00:00Z',
  };
  const placesPayload = [
    {
      ref: { kind: 'project', slug: 'coding-rewind' },
      title: 'Coding Rewind',
      externalRef: '/Users/dev/coding-rewind',
      archived: false,
    },
  ];

  const env = createPaneClientHarness({
    language: 'en',
    EventSourceCtor: MockEventSource,
    sidecar: {
      getWorkspaceUris: async () => ['file:///Users/dev/coding-rewind'],
      onWorkspaceChange(fn) {
        workspaceListener = fn;
        return () => {
          workspaceUnsubscribed = true;
          if (workspaceListener === fn) workspaceListener = null;
        };
      },
      ui: {
        toggleConversation(convId) {
          toggleCalls.push(convId);
          return true;
        },
      },
    },
    fetchImpl: async (url) => {
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            readOnly: false,
            cdp: { connected: true },
            activeConversationId: 'conv-active-1',
          }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: placesPayload }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      if (url.startsWith('/api/snippets')) {
        const parsed = new URL(url, 'http://127.0.0.1');
        if (parsed.searchParams.get('q') === 'slow-fg') {
          slowForegroundStarted = true;
          return new Promise((resolve) => {
            resolveSlowForeground = resolve;
          });
        }
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            snippets: [snippetCdp],
            counts: { current: 1, all: 2 },
          }),
        };
      }
      if (url === '/api/jump') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: false,
            jumped: false,
            state: 'failed',
            reason: 'not_found',
            error: 'Message not found',
          }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true }) };
    },
  });

  try {
    assert.equal(
      await waitUntil(
        () =>
          findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-cdp-not-found').length === 1 &&
          env.byId.get('workspacePlaceBtn').classList.contains('hidden') === false,
        800
      ),
      true
    );

    assert.equal(env.byId.get('tabCurrent').classList.contains('active'), true);

    const card = findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-cdp-not-found')[0];
    const jumpBtn = findElementsByAttr(card, 'data-action', 'jump')[0];
    assert.ok(jumpBtn);
    jumpBtn.click();
    assert.equal(
      await waitUntil(
        () => env.byId.get('toast').textContent === 'Window unavailable or message not found',
        400
      ),
      true
    );
    assert.equal(toggleCalls.length, 0);

    env.fetchCalls.length = 0;
    env.byId.get('workspacePlaceBtn').click();
    assert.equal(
      await waitUntil(() => env.fetchCalls.some((c) => c.url.startsWith('/api/snippets')), 400),
      true
    );
    assert.equal(env.byId.get('tabAll').classList.contains('active'), true);
    assert.equal(env.byId.get('tabCurrent').classList.contains('active'), false);
    const wsSnippetCall = env.fetchCalls.find((c) => c.url.startsWith('/api/snippets'));
    const wsParams = new URL(wsSnippetCall.url, 'http://127.0.0.1').searchParams;
    assert.equal(wsParams.get('scope'), 'all');
    assert.equal(wsParams.get('place'), 'project/coding-rewind');
    assert.equal(wsParams.get('window'), 'all');

    env.fetchCalls.length = 0;
    const searchInput = env.byId.get('searchInput');
    searchInput.value = 'slow-fg';
    searchInput.dispatchEvent({ type: 'input', target: searchInput });
    assert.equal(await waitUntil(() => slowForegroundStarted, 600), true);

    const healthBeforeBg = env.fetchCalls.filter((c) => c.url === '/api/health').length;
    for (const entry of env.intervalCallbacks) {
      if (!entry.cleared) entry.fn();
    }
    await waitMs(40);
    assert.equal(env.fetchCalls.filter((c) => c.url === '/api/health').length, healthBeforeBg);

    resolveSlowForeground({
      ok: true,
      status: 200,
      json: async () => ({
        ok: true,
        snippets: [
          {
            id: 'sn-slow-fg-result',
            status: 'ready',
            sourcePlatform: 'antigravity',
            title: 'Slow Foreground Result',
            verbatimText: 'Foreground survived background poll',
            createdAt: '2026-12-01T15:00:00Z',
          },
        ],
        counts: { current: 0, all: 1 },
      }),
    });
    assert.equal(
      await waitUntil(
        () => findElementsByAttr(env.byId.get('snippetList'), 'data-snippet-id', 'sn-slow-fg-result').length === 1,
        400
      ),
      true
    );

    mockEs.emit('snippets.changed', {});
    searchInput.value = 'pending-debounce';
    searchInput.dispatchEvent({ type: 'input', target: searchInput });
    assert.ok(env.activeTimeouts.size > 0);
    assert.equal(env.intervalCallbacks.some((i) => !i.cleared), true);

    env.dispatchWindowEvent('beforeunload');
    assert.equal(env.intervalCallbacks.every((i) => i.cleared), true);
    assert.equal(env.activeTimeouts.size, 0);
    assert.equal(workspaceUnsubscribed, true);
    assert.equal(mockEs.closed, true);
  } finally {
    env.dispose();
  }
});

test('pane-client Cmd+K focuses and selects #searchInput, ignores composing/modified combos, and place/search filters default to window=all while allowing explicit window toggle', async () => {
  let workspaceListener = null;
  const placesPayload = [
    {
      ref: { kind: 'project', slug: 'paper-cross-mac' },
      title: 'Cross-Mac Paper',
      aliases: [],
      externalRef: '/Users/dev/paper-cross-mac',
      archived: false,
    },
  ];
  const env = createPaneClientHarness({
    language: 'en',
    sidecar: {
      getWorkspaceUris: async () => ['file:///Users/dev/paper-cross-mac'],
      onWorkspaceChange(fn) {
        workspaceListener = fn;
        return () => {
          if (workspaceListener === fn) workspaceListener = null;
        };
      },
      ui: { toggleConversation() {} },
    },
    fetchImpl: async (url) => {
      if (url === '/api/health') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            readOnly: false,
            cdp: { connected: false },
            activeConversationId: '',
          }),
        };
      }
      if (url === '/api/places') {
        return { ok: true, status: 200, json: async () => ({ ok: true, places: placesPayload }) };
      }
      if (url === '/api/settings') {
        return {
          ok: true,
          status: 200,
          json: async () => ({
            ok: true,
            settings: {
              canvasButtonsEnabled: false,
              showOnUser: true,
              showOnAssistant: true,
              defaultColor: 'amber',
            },
          }),
        };
      }
      return { ok: true, status: 200, json: async () => ({ ok: true, snippets: [], counts: { current: 0, all: 0 } }) };
    },
  });

  try {
    const searchInput = env.byId.get('searchInput');
    const windowBtn = env.byId.get('windowBtn');
    const workspaceBtn = env.byId.get('workspacePlaceBtn');

    let focusCount = 0;
    let selectCount = 0;
    searchInput.focus = () => {
      focusCount += 1;
      env.doc.activeElement = searchInput;
    };
    searchInput.select = () => {
      selectCount += 1;
    };

    assert.equal(
      await waitUntil(() => workspaceBtn.classList.contains('hidden') === false, 800),
      true
    );

    // 1. Cmd+K focuses and selects searchInput and calls preventDefault
    let prevented = false;
    env.dispatchWindowEvent('keydown', {
      metaKey: true,
      key: 'k',
      preventDefault: () => {
        prevented = true;
      },
    });
    assert.equal(prevented, true);
    assert.equal(focusCount, 1);
    assert.equal(selectCount, 1);

    // Uppercase 'K' with metaKey works too
    let preventedUpper = false;
    env.dispatchWindowEvent('keydown', {
      metaKey: true,
      key: 'K',
      preventDefault: () => {
        preventedUpper = true;
      },
    });
    assert.equal(preventedUpper, true);
    assert.equal(focusCount, 2);

    // Composing IME or extra modifier keys do not trigger Cmd+K
    for (const ignored of [
      { metaKey: true, key: 'k', isComposing: true },
      { metaKey: true, shiftKey: true, key: 'k' },
      { metaKey: true, ctrlKey: true, key: 'k' },
      { ctrlKey: true, key: 'k' },
      { metaKey: true, key: 'p' },
    ]) {
      let ignoredPrevented = false;
      env.dispatchWindowEvent('keydown', {
        ...ignored,
        preventDefault: () => {
          ignoredPrevented = true;
        },
      });
      assert.equal(ignoredPrevented, false);
    }
    assert.equal(focusCount, 2);

    // 2. Clicking matched workspace place switches to window=all and updates button label
    assert.equal(windowBtn.textContent, 'Last 72h');
    env.fetchCalls.length = 0;
    workspaceBtn.click();
    assert.equal(
      await waitUntil(() => env.fetchCalls.some((c) => c.url.startsWith('/api/snippets')), 400),
      true
    );
    const placeParams = new URL(
      env.fetchCalls.find((c) => c.url.startsWith('/api/snippets')).url,
      'http://127.0.0.1'
    ).searchParams;
    assert.equal(placeParams.get('place'), 'project/paper-cross-mac');
    assert.equal(placeParams.get('window'), 'all');
    assert.equal(windowBtn.textContent, 'All Time');

    // 3. Explicit click on windowBtn narrows back to 72h even with place active
    env.fetchCalls.length = 0;
    windowBtn.click();
    assert.equal(
      await waitUntil(() => env.fetchCalls.some((c) => c.url.startsWith('/api/snippets')), 400),
      true
    );
    const narrowedParams = new URL(
      env.fetchCalls.find((c) => c.url.startsWith('/api/snippets')).url,
      'http://127.0.0.1'
    ).searchParams;
    assert.equal(narrowedParams.get('place'), 'project/paper-cross-mac');
    assert.equal(narrowedParams.get('window'), '72h');
    assert.equal(windowBtn.textContent, 'Last 72h');

    // 4. Clearing place filter and typing search query defaults to window=all
    workspaceBtn.click();
    await waitUntil(() => env.fetchCalls.length >= 2, 400);
    env.fetchCalls.length = 0;
    searchInput.value = 'methodology';
    searchInput.dispatchEvent({ type: 'input', target: searchInput });
    assert.equal(
      await waitUntil(() => env.fetchCalls.some((c) => c.url.startsWith('/api/snippets')), 500),
      true
    );
    const searchParams = new URL(
      env.fetchCalls.find((c) => c.url.startsWith('/api/snippets')).url,
      'http://127.0.0.1'
    ).searchParams;
    assert.equal(searchParams.get('q'), 'methodology');
    assert.equal(searchParams.get('window'), 'all');
    assert.equal(windowBtn.textContent, 'All Time');

    // 5. beforeunload unregisters keydown handler cleanly
    env.dispatchWindowEvent('beforeunload');
    env.dispatchWindowEvent('keydown', { metaKey: true, key: 'k', preventDefault: () => {} });
    assert.equal(focusCount, 2);
  } finally {
    env.dispose();
  }
});
