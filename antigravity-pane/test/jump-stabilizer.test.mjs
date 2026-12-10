// SPDX-License-Identifier: MIT

import assert from 'node:assert/strict';
import test from 'node:test';
import vm from 'node:vm';
import { loadInjectScriptSource } from '../lib/inject-bundle.mjs';

const injectSource = loadInjectScriptSource();

class MiniTextNode {
  constructor(value) {
    this.nodeType = 3;
    this.nodeValue = String(value ?? '');
    this.parentElement = null;
    this.childNodes = [];
  }
  get textContent() {
    return this.nodeValue;
  }
  set textContent(v) {
    this.nodeValue = String(v ?? '');
  }
}

class MiniElement {
  constructor(tagName, ownerDocument) {
    this.tagName = String(tagName || 'DIV').toUpperCase();
    this.nodeType = 1;
    this.ownerDocument = ownerDocument;
    this.attrs = new Map();
    this.dataset = {};
    this.style = {};
    this.childNodes = [];
    this.parentElement = null;
    this.listeners = new Map();
    this.scrollTop = 0;
    this.scrollHeight = 4000;
    this.clientHeight = 700;
    this._rectTop = 0;
    this.value = '';
    this.focused = false;
    this.offsetWidth = 100;
    this.clickedCount = 0;
    this.scrolledIntoViewCount = 0;
    this.classList = {
      _set: new Set(),
      add: (...cls) => cls.forEach((c) => this.classList._set.add(c)),
      remove: (...cls) => cls.forEach((c) => this.classList._set.delete(c)),
      toggle: (c, f) =>
        f === undefined
          ? (this.classList._set.has(c) ? this.classList._set.delete(c) : this.classList._set.add(c))
          : f
            ? this.classList._set.add(c)
            : this.classList._set.delete(c),
      contains: (c) => this.classList._set.has(c),
    };
  }
  get isConnected() {
    let cur = this;
    while (cur) {
      if (
        cur === this.ownerDocument.documentElement ||
        cur === this.ownerDocument.body ||
        cur === this.ownerDocument.head
      ) {
        return true;
      }
      cur = cur.parentElement;
    }
    return false;
  }
  get id() {
    return this.attrs.get('id') || '';
  }
  set id(val) {
    this.attrs.set('id', String(val));
  }
  get children() {
    return this.childNodes.filter((n) => n.nodeType === 1);
  }
  get firstElementChild() {
    return this.children[0] || null;
  }
  get textContent() {
    return this.childNodes.map((n) => (n.nodeType === 3 ? n.nodeValue : n.textContent)).join('');
  }
  set textContent(val) {
    this.childNodes = [];
    if (val !== '' && val != null) {
      this.appendChild(new MiniTextNode(val));
    }
  }
  get className() {
    return [...this.classList._set].join(' ');
  }
  set className(val) {
    this.classList._set = new Set(String(val || '').split(/\s+/).filter(Boolean));
  }
  setAttribute(name, value) {
    const v = String(value);
    this.attrs.set(name, v);
    if (name === 'class') this.className = v;
  }
  getAttribute(name) {
    return this.attrs.has(name) ? this.attrs.get(name) : null;
  }
  hasAttribute(name) {
    return this.attrs.has(name);
  }
  removeAttribute(name) {
    this.attrs.delete(name);
  }
  appendChild(child) {
    if (child.parentElement) child.parentElement.removeChild(child);
    child.parentElement = this;
    this.childNodes.push(child);
    return child;
  }
  removeChild(child) {
    const idx = this.childNodes.indexOf(child);
    if (idx >= 0) {
      this.childNodes.splice(idx, 1);
      child.parentElement = null;
    }
    return child;
  }
  remove() {
    if (this.parentElement) this.parentElement.removeChild(this);
  }
  addEventListener(type, fn) {
    if (!this.listeners.has(type)) this.listeners.set(type, new Set());
    this.listeners.get(type).add(fn);
  }
  removeEventListener(type, fn) {
    this.listeners.get(type)?.delete(fn);
  }
  dispatchEvent(ev) {
    const set = this.listeners.get(ev.type);
    if (set) for (const fn of [...set]) fn(ev);
    return !ev.defaultPrevented;
  }
  click() {
    this.clickedCount += 1;
    this.dispatchEvent({ type: 'click', target: this, currentTarget: this, preventDefault() {} });
  }
  focus() {
    this.focused = true;
  }
  select() {}
  scrollIntoView() {
    this.scrolledIntoViewCount += 1;
  }
  getBoundingClientRect() {
    return { top: this._rectTop, left: 0, width: 600, height: 120, bottom: this._rectTop + 120, right: 600 };
  }
  matches(selector) {
    return selector.split(',').some((part) => {
      let rest = part.trim();
      if (!rest) return false;
      const attrChecks = [];
      rest = rest.replace(/\[([^\]=*]+)(?:(\*?=)"([^"]*)"(?:\s+i)?)?\]/g, (full, name, op, val) => {
        attrChecks.push({ name: name.trim(), op, val, ci: /\s+i\]$/.test(full) });
        return '';
      });
      const idMatch = rest.match(/#([a-zA-Z0-9_-]+)/);
      if (idMatch) {
        if (this.id !== idMatch[1]) return false;
        rest = rest.replace(idMatch[0], '');
      }
      const tag = rest.trim().toUpperCase();
      if (tag && tag !== '*' && this.tagName !== tag) return false;
      for (const chk of attrChecks) {
        const actual = this.getAttribute(chk.name);
        if (!chk.op) {
          if (actual === null) return false;
        } else if (chk.op === '=') {
          if (actual !== chk.val) return false;
        } else if (chk.op === '*=') {
          if (actual === null) return false;
          const a = chk.ci ? actual.toLowerCase() : actual;
          const b = chk.ci ? chk.val.toLowerCase() : chk.val;
          if (!a.includes(b)) return false;
        }
      }
      return true;
    });
  }
  closest(selector) {
    for (let cur = this; cur; cur = cur.parentElement) {
      if (cur.matches(selector)) return cur;
    }
    return null;
  }
  querySelectorAll(selector) {
    const out = [];
    const walk = (node) => {
      for (const ch of node.children) {
        if (ch.matches(selector)) out.push(ch);
        walk(ch);
      }
    };
    walk(this);
    return out;
  }
  querySelector(selector) {
    return this.querySelectorAll(selector)[0] || null;
  }
}

class MockDataTransfer {
  constructor() {
    this._data = new Map();
  }
  setData(type, val) {
    this._data.set(type, String(val));
  }
  getData(type) {
    return this._data.get(type) || '';
  }
}

class MockClipboardEvent {
  constructor(type, init = {}) {
    this.type = type;
    this.bubbles = Boolean(init.bubbles);
    this.cancelable = Boolean(init.cancelable);
    this.clipboardData = init.clipboardData || null;
    this.defaultPrevented = false;
  }
  preventDefault() {
    this.defaultPrevented = true;
  }
}

function createFakeClock(startMs = 1_700_000_000_000) {
  let now = startMs;
  let nextId = 1;
  const tasks = new Map();

  class FakeDate extends Date {
    constructor(...args) {
      super(...(args.length === 0 ? [now] : args));
    }
    static now() {
      return now;
    }
  }

  function setTimeoutFake(fn, delay = 0) {
    const id = nextId;
    nextId += 1;
    tasks.set(id, { id, fn, due: now + Math.max(0, Number(delay) || 0) });
    return id;
  }

  function clearTimeoutFake(id) {
    tasks.delete(id);
  }

  async function advance(ms) {
    const target = now + ms;
    while (true) {
      let earliest = null;
      for (const task of tasks.values()) {
        if (
          task.due <= target &&
          (!earliest || task.due < earliest.due || (task.due === earliest.due && task.id < earliest.id))
        ) {
          earliest = task;
        }
      }
      if (!earliest) break;
      now = earliest.due;
      tasks.delete(earliest.id);
      earliest.fn();
      for (let m = 0; m < 6; m += 1) {
        await Promise.resolve();
      }
    }
    now = target;
  }

  return {
    Date: FakeDate,
    setTimeout: setTimeoutFake,
    clearTimeout: clearTimeoutFake,
    advance,
    now: () => now,
  };
}

function createHarness({
  pathname = '/c/conv-long',
  readyState = 'complete',
  withHeadBody = true,
  withViewport = true,
  execCommandResult = true,
  clock = null,
} = {}) {
  const docListeners = new Map();
  const winListeners = new Map();
  const copiedTexts = [];
  const selectionRanges = [];
  const mutationObservers = [];

  const doc = {
    readyState,
    title: 'Long Chat - Antigravity',
    documentElement: null,
    head: null,
    body: null,
    execCommandCalls: [],
    createElement(tag) {
      return new MiniElement(tag, doc);
    },
    createElementNS(_ns, tag) {
      return new MiniElement(tag, doc);
    },
    createTextNode(text) {
      return new MiniTextNode(text);
    },
    createRange() {
      return {
        selected: null,
        collapsedToEnd: false,
        selectNodeContents(node) {
          this.selected = node;
        },
        collapse(toStart) {
          this.collapsedToEnd = toStart === false;
        },
      };
    },
    getElementById(id) {
      return doc.documentElement.querySelector('#' + id);
    },
    querySelectorAll(sel) {
      return doc.documentElement.querySelectorAll(sel);
    },
    querySelector(sel) {
      return doc.documentElement.querySelector(sel);
    },
    addEventListener(type, fn) {
      if (!docListeners.has(type)) docListeners.set(type, new Set());
      docListeners.get(type).add(fn);
    },
    removeEventListener(type, fn) {
      docListeners.get(type)?.delete(fn);
    },
    dispatchEvent(ev) {
      const set = docListeners.get(ev.type);
      if (set) for (const fn of [...set]) fn(ev);
      return !ev.defaultPrevented;
    },
    execCommand(cmd, showUi, val) {
      doc.execCommandCalls.push({ cmd, showUi, val });
      return cmd === 'insertText' ? execCommandResult : false;
    },
  };

  doc.documentElement = new MiniElement('html', doc);
  if (withHeadBody) {
    doc.head = doc.documentElement.appendChild(new MiniElement('head', doc));
    doc.body = doc.documentElement.appendChild(new MiniElement('body', doc));
  }

  let viewport = null;
  if (withHeadBody && withViewport) {
    viewport = doc.body.appendChild(new MiniElement('div', doc));
    viewport.setAttribute('data-testid', 'autoscroll-viewport');
    viewport.getBoundingClientRect = () => ({ top: 0, left: 0, width: 900, height: 700, bottom: 700, right: 900 });
  }

  const sandbox = {
    console,
    setTimeout: clock ? clock.setTimeout : setTimeout,
    clearTimeout: clock ? clock.clearTimeout : clearTimeout,
    Date: clock ? clock.Date : Date,
    Math,
    JSON,
    Object,
    Array,
    Number,
    String,
    Boolean,
    RegExp,
    Promise,
    Set,
    Map,
    Error,
    encodeURIComponent,
    decodeURIComponent,
    document: doc,
    location: { pathname, href: 'https://127.0.0.1:59839' + pathname },
    navigator: {
      language: 'zh-CN',
      clipboard: {
        writeText: async (text) => {
          copiedTexts.push(text);
        },
      },
    },
    getSelection() {
      return {
        removeAllRanges() {
          selectionRanges.length = 0;
        },
        addRange(r) {
          selectionRanges.push(r);
        },
      };
    },
    history: {
      pushState(_s, _t, nextUrl) {
        sandbox.location.pathname = nextUrl;
        sandbox.location.href = 'https://127.0.0.1:59839' + nextUrl;
      },
    },
    DataTransfer: MockDataTransfer,
    ClipboardEvent: MockClipboardEvent,
    PopStateEvent: class PopStateEvent {
      constructor(type) {
        this.type = type;
      }
    },
    Event: class Event {
      constructor(type) {
        this.type = type;
      }
    },
    addEventListener(type, fn) {
      if (!winListeners.has(type)) winListeners.set(type, new Set());
      winListeners.get(type).add(fn);
    },
    removeEventListener(type, fn) {
      winListeners.get(type)?.delete(fn);
    },
    dispatchEvent(ev) {
      const set = winListeners.get(ev.type);
      if (set) for (const fn of [...set]) fn(ev);
    },
    MutationObserver: class {
      constructor(cb) {
        this._cb = cb;
        this._active = false;
        mutationObservers.push(this);
      }
      observe() {
        this._active = true;
      }
      disconnect() {
        this._active = false;
      }
    },
    __CODING_REWIND_BOOTSTRAP__: { version: '0.10.0' },
  };
  sandbox.window = sandbox;
  sandbox.globalThis = sandbox;
  vm.runInNewContext(injectSource, sandbox, { filename: 'inject-client.js' });
  const triggerDomMutation = (target = doc.body) => {
    for (const obs of mutationObservers) {
      if (obs._active && typeof obs._cb === 'function') {
        obs._cb([{ target }]);
      }
    }
  };
  return {
    doc,
    viewport,
    sandbox,
    api: sandbox.__codingRewind,
    copiedTexts,
    selectionRanges,
    triggerDomMutation,
  };
}

test('inject-client.js is valid JS without unsafe HTML sinks, FAB clutter, or 600-char truncation', () => {
  assert.doesNotThrow(() => new vm.Script(injectSource, { filename: 'inject-client.js' }));
  assert.equal(/\binnerHTML\b|\bouterHTML\b|\binsertAdjacentHTML\b|\bdocument\.write\b|\beval\s*\(/.test(injectSource), false);
  assert.equal(injectSource.includes('agy-bm-fab'), false);
  assert.equal(injectSource.includes('.slice(0, 600)'), false);
});

test('4-tier locator resolves stepIndex, fingerprint, turnIndex, and full-length substring beyond 600 chars', async () => {
  const { doc, viewport, api } = createHarness();
  try {
    const turns = [{ startStepIndex: 0 }, { startStepIndex: 141 }, { startStepIndex: 8913 }, { startStepIndex: 8950 }];
    const stepObj = { type: 132 };
    const navFiber = { memoizedProps: { value: { turns, jumpTo() {} } }, return: null };
    const sliceFiber = {
      memoizedProps: {
        trajectorySlice: { stepsSlice: { startIndex: 8880 }, stepsInSlice: [{}, {}, stepObj] },
      },
      return: navFiber,
    };

    const userEl = viewport.appendChild(doc.createElement('div'));
    userEl.setAttribute('data-testid', 'user-input-step');
    userEl.textContent = 'Check cross-session navigation stability';
    userEl.__reactFiber$test = { memoizedProps: { userStepIndex: 8913 }, return: sliceFiber };

    const longBody = 'A'.repeat(700) + ' middle unique architectural invariant with Markdown ';
    const agentEl = viewport.appendChild(doc.createElement('div'));
    agentEl.setAttribute('data-testid', 'agent-response');
    const stepChild = agentEl.appendChild(doc.createElement('div'));
    stepChild.setAttribute('data-step-index', '8936');
    stepChild.textContent = longBody;
    agentEl.__reactFiber$test = { memoizedProps: {}, return: sliceFiber };

    const edgeEl = viewport.appendChild(doc.createElement('div'));
    edgeEl.setAttribute('data-testid', 'agent-response');
    edgeEl.textContent = 'Edge slice response with unique fingerprint prefix that exceeds forty characters easily';
    edgeEl.__reactFiber$test = { memoizedProps: { container: { steps: [stepObj] } }, return: sliceFiber };

    const fullExtracted = api._helpers.extractMessageText(agentEl);
    assert.ok(fullExtracted.length > 700);

    assert.equal(api._helpers.locateMessageInDom({ stepIndex: 8936 }).strategy, 'stepIndex');
    assert.equal(
      api._helpers.locateMessageInDom({
        fingerprint: 'Edge slice response with unique fingerprint prefix that exceeds forty characters easily',
      }).strategy,
      'fingerprint'
    );
    assert.equal(api._helpers.locateMessageInDom({ turnIndex: 1, role: 'assistant' }).strategy, 'turnIndex');

    const subMatch = api._helpers.locateMessageInDom({
      fingerprint: '**middle unique architectural invariant**',
    });
    assert.equal(subMatch.el, agentEl);
    assert.equal(subMatch.strategy, 'substring');
  } finally {
    api.dispose();
  }
});

test('2.8s anti-drift scroll lock recovers async layout shift and yields immediately on user interaction', async () => {
  const { doc, viewport, sandbox, api } = createHarness();
  try {
    const turns = [{ startStepIndex: 0 }, { startStepIndex: 500 }, { startStepIndex: 1000 }];
    let stopAutoScrollCalls = 0;
    const jumpedToTurnIndices = [];
    let loadedTarget = null;

    const navFiber = {
      memoizedProps: {
        value: {
          turns,
          jumpTo(idx) {
            jumpedToTurnIndices.push(idx);
            setTimeout(() => {
              const histEl = viewport.appendChild(doc.createElement('div'));
              histEl.setAttribute('data-testid', 'agent-response');
              const s = histEl.appendChild(doc.createElement('div'));
              s.setAttribute('data-step-index', '520');
              s.textContent = 'Historical architecture invariant recovered after slice load';
              histEl.__reactFiber$test = { memoizedProps: {}, return: containerFiber };
              histEl._yInContent = 1200;
              histEl.getBoundingClientRect = () => ({
                top: histEl._yInContent - viewport.scrollTop,
                left: 0,
                width: 600,
                height: 120,
                bottom: histEl._yInContent - viewport.scrollTop + 120,
                right: 600,
              });
              loadedTarget = histEl;
            }, 150);
            return true;
          },
        },
      },
      return: null,
    };
    const containerFiber = {
      memoizedProps: {
        stopAutoScroll() {
          stopAutoScrollCalls += 1;
        },
      },
      return: navFiber,
    };

    const latestEl = viewport.appendChild(doc.createElement('div'));
    latestEl.setAttribute('data-testid', 'agent-response');
    const latestStep = latestEl.appendChild(doc.createElement('div'));
    latestStep.setAttribute('data-step-index', '1005');
    latestStep.textContent = 'Latest message';
    latestEl.__reactFiber$test = { memoizedProps: {}, return: containerFiber };
    viewport.scrollTop = 2600;

    const res = await api.jumpToSnippet({
      sessionId: 'conv-long',
      stepIndex: 520,
      turnIndex: 1,
      fingerprint: 'Historical architecture invariant recovered',
    });

    assert.equal(res.ok, true);
    assert.equal(res.jumped, true);
    assert.equal(res.strategy, 'nav+stepIndex');
    assert.deepEqual(jumpedToTurnIndices, [1]);
    assert.ok(stopAutoScrollCalls >= 1);
    assert.ok(loadedTarget);
    assert.equal(loadedTarget.classList.contains('coding-rewind-highlight'), true);

    const initialTop = loadedTarget.getBoundingClientRect().top;
    assert.ok(Math.abs(initialTop - 160) <= 16);

    loadedTarget._yInContent += 650;
    await new Promise((r) => setTimeout(r, 120));
    const recoveredTop = loadedTarget.getBoundingClientRect().top;
    assert.ok(Math.abs(recoveredTop - 160) <= 16);

    sandbox.dispatchEvent({ type: 'keydown', key: 'ArrowDown' });
    const scrollAfterKey = viewport.scrollTop;
    loadedTarget._yInContent += 400;
    await new Promise((r) => setTimeout(r, 120));
    assert.equal(viewport.scrollTop, scrollAfterKey);
  } finally {
    api.dispose();
  }
});

test('3-tier conversation navigation (router -> sidebar -> history) and Lexical-safe insertQuote', async () => {
  const { doc, sandbox, api, copiedTexts, selectionRanges } = createHarness({
    pathname: '/',
    withViewport: false,
    execCommandResult: false,
  });

  try {
    const navigateCalls = [];
    const routerBranchFiber = {
      memoizedProps: {
        value: {
          navigate: (to) => {
            navigateCalls.push(to);
            sandbox.location.pathname = to;
          },
        },
      },
      child: null,
      sibling: null,
    };
    const topFiber = { memoizedProps: {}, return: null, child: null, sibling: routerBranchFiber };
    const main = doc.createElement('main');
    main['__reactFiber$mock'] = { memoizedProps: {}, return: topFiber, child: null, sibling: null };
    doc.body.appendChild(main);

    const msgInput = doc.createElement('div');
    msgInput.setAttribute('aria-label', 'Message input');
    msgInput.setAttribute('contenteditable', 'true');
    doc.body.appendChild(msgInput);

    const clipRes = await api.insertQuote('> fallback quote');
    assert.equal(selectionRanges.length, 1);
    assert.equal(selectionRanges[0].collapsedToEnd, true);
    assert.equal(msgInput.childNodes.length, 0);
    assert.equal(clipRes.method, 'clipboard');
    assert.equal(copiedTexts[0], '> fallback quote');

    let pastedText = '';
    msgInput.addEventListener('paste', (ev) => {
      pastedText = ev.clipboardData.getData('text/plain');
      ev.preventDefault();
    });
    const pasteRes = await api.insertQuote('> pasted quote');
    assert.equal(pasteRes.ok, true);
    assert.equal(pasteRes.inserted, true);
    assert.equal(pasteRes.method, 'paste');
    assert.equal(pastedText, '> pasted quote');

    const navRes = await api.jumpToSnippet({ sessionId: 'conv-beta', fingerprint: 'Delayed target text' });
    assert.equal(navRes.ok, true);
    assert.equal(navRes.pending, true);
    assert.equal(navRes.strategy, 'cross_conversation:router');
    assert.equal(navigateCalls[0], '/c/conv-beta');

    const delayedMsg = doc.createElement('div');
    delayedMsg.setAttribute('data-testid', 'agent-response');
    delayedMsg.textContent = 'Delayed target text loaded asynchronously';
    main.appendChild(delayedMsg);

    await new Promise((r) => setTimeout(r, 340));
    assert.equal(delayedMsg.scrolledIntoViewCount, 1);
    assert.equal(delayedMsg.classList.contains('coding-rewind-highlight'), true);
  } finally {
    api.dispose();
  }

  const sidebarEnv = createHarness({ pathname: '/c/conv-1', withViewport: false });
  try {
    const sidebarLink = sidebarEnv.doc.createElement('a');
    sidebarLink.setAttribute('href', '/c/conv-sidebar');
    sidebarLink.addEventListener('click', () => {
      sidebarEnv.sandbox.location.pathname = '/c/conv-sidebar';
    });
    sidebarEnv.doc.body.appendChild(sidebarLink);

    const resSidebar = await sidebarEnv.api.jumpToSnippet({ sessionId: 'conv-sidebar', fingerprint: 'hi' });
    assert.equal(resSidebar.strategy, 'cross_conversation:sidebar');
    assert.equal(sidebarLink.clickedCount, 1);
  } finally {
    sidebarEnv.api.dispose();
  }

  const historyEnv = createHarness({ pathname: '/c/conv-1', withViewport: false });
  try {
    const resHistory = await historyEnv.api.jumpToSnippet({ sessionId: 'conv-history', fingerprint: 'hi' });
    assert.equal(resHistory.strategy, 'cross_conversation:history');
    assert.equal(historyEnv.sandbox.location.pathname, '/c/conv-history');
  } finally {
    historyEnv.api.dispose();
  }
});

test('document_start defers boot until DOMContentLoaded and dispose cancels pending mount', () => {
  const envA = createHarness({ readyState: 'loading', withHeadBody: false });
  assert.equal(envA.api.status.healthy, false);
  envA.doc.head = envA.doc.documentElement.appendChild(envA.doc.createElement('head'));
  envA.doc.body = envA.doc.documentElement.appendChild(envA.doc.createElement('body'));
  envA.doc.readyState = 'interactive';
  envA.doc.dispatchEvent({ type: 'DOMContentLoaded' });
  assert.equal(envA.api.status.healthy, true);
  assert.ok(envA.doc.getElementById('coding-rewind-style'));
  envA.api.dispose();
  assert.equal(envA.api.status.healthy, false);

  const envB = createHarness({ readyState: 'loading', withHeadBody: false });
  envB.api.dispose();
  envB.doc.head = envB.doc.documentElement.appendChild(envB.doc.createElement('head'));
  envB.doc.body = envB.doc.documentElement.appendChild(envB.doc.createElement('body'));
  envB.doc.dispatchEvent({ type: 'DOMContentLoaded' });
  assert.equal(envB.doc.getElementById('coding-rewind-style'), null);
});

test('deep sibling React Fiber subtree BFS finds navigate from homepage /', async () => {
  const { doc, sandbox, api } = createHarness({
    pathname: '/',
    withViewport: false,
  });

  try {
    const navigated = [];
    const deepRouterProvider = {
      memoizedProps: {
        value: {
          navigate(to) {
            navigated.push(to);
            sandbox.location.pathname = to;
          },
        },
      },
      child: null,
      sibling: null,
    };
    const routerBranchFiber = {
      memoizedProps: {},
      child: deepRouterProvider,
      sibling: null,
    };
    const topFiber = {
      memoizedProps: {},
      return: null,
      child: null,
      sibling: null,
    };
    const mainFiber = {
      memoizedProps: {},
      return: topFiber,
      child: null,
      sibling: routerBranchFiber,
    };
    topFiber.child = mainFiber;

    const main = doc.createElement('main');
    main['__reactFiber$deep'] = mainFiber;
    doc.body.appendChild(main);

    const res = await api.jumpToSnippet({
      sessionId: 'conv-deep-bfs',
      stepIndex: 5,
      fingerprint: 'Deep BFS target',
    });

    assert.equal(res.ok, true);
    assert.equal(res.pending, true);
    assert.equal(res.strategy, 'cross_conversation:router');
    assert.deepEqual(navigated, ['/c/conv-deep-bfs']);
  } finally {
    api.dispose();
  }
});

test('pendingJump ignores unrelated inserted message stepIndex 1 and later hits target stepIndex 9', async () => {
  const { doc, sandbox, api } = createHarness({
    pathname: '/c/conv-origin',
    withViewport: false,
  });

  try {
    const main = doc.body.appendChild(doc.createElement('main'));
    const navRes = await api.jumpToSnippet({
      sessionId: 'conv-dest',
      stepIndex: 9,
      fingerprint: 'Final step nine architecture note',
    });
    assert.equal(navRes.ok, true);
    assert.equal(navRes.pending, true);
    assert.equal(sandbox.location.pathname, '/c/conv-dest');

    const unrelated = doc.createElement('div');
    unrelated.setAttribute('data-testid', 'agent-response');
    unrelated.setAttribute('data-step-index', '1');
    unrelated.textContent = 'Unrelated first message loaded before target';
    main.appendChild(unrelated);

    await new Promise((r) => setTimeout(r, 320));
    assert.equal(unrelated.scrolledIntoViewCount, 0);
    assert.equal(unrelated.classList.contains('coding-rewind-highlight'), false);

    const target = doc.createElement('div');
    target.setAttribute('data-testid', 'agent-response');
    target.setAttribute('data-step-index', '9');
    target.textContent = 'Final step nine architecture note';
    main.appendChild(target);

    await new Promise((r) => setTimeout(r, 320));
    assert.equal(target.scrolledIntoViewCount, 1);
    assert.equal(target.classList.contains('coding-rewind-highlight'), true);
    assert.equal(unrelated.scrolledIntoViewCount, 0);
  } finally {
    api.dispose();
  }
});

test('multi-message shared-prefix disambiguation hits second assistant reply instead of first', async () => {
  const { doc, viewport, api } = createHarness({ pathname: '/c/conv-prefix' });

  try {
    const sharedPrefix25 = 'Shared assistant prefix: ';
    assert.equal(sharedPrefix25.length, 25);

    const firstBody =
      sharedPrefix25 +
      'analysis of alpha storage engine locking semantics with write-ahead journal checkpoints and flush ordering.';
    const secondBody =
      sharedPrefix25 +
      'migration guide for beta query planner indexes with deterministic pagination cursors and snapshot isolation.';

    const firstEl = viewport.appendChild(doc.createElement('div'));
    firstEl.setAttribute('data-testid', 'agent-response');
    firstEl.textContent = firstBody;

    const secondEl = viewport.appendChild(doc.createElement('div'));
    secondEl.setAttribute('data-testid', 'agent-response');
    secondEl.textContent = secondBody;

    const match = api._helpers.locateMessageInDom({
      role: 'assistant',
      fingerprint: secondBody.slice(0, 120),
      text: secondBody,
    });
    assert.ok(match);
    assert.equal(match.el, secondEl);
    assert.notEqual(match.el, firstEl);

    const jumpRes = await api.jumpToSnippet({
      sessionId: 'conv-prefix',
      role: 'assistant',
      fingerprint: secondBody.slice(0, 120),
      text: secondBody,
    });
    assert.equal(jumpRes.ok, true);
    assert.equal(jumpRes.jumped, true);
    assert.equal(secondEl.classList.contains('coding-rewind-highlight'), true);
    assert.equal(firstEl.classList.contains('coding-rewind-highlight'), false);

    const longSharedPrefix = 'L'.repeat(140) + ' ';
    const longFirst = viewport.appendChild(doc.createElement('div'));
    longFirst.setAttribute('data-testid', 'agent-response');
    longFirst.textContent = longSharedPrefix + 'ending alpha branch';

    const longSecond = viewport.appendChild(doc.createElement('div'));
    longSecond.setAttribute('data-testid', 'agent-response');
    longSecond.textContent = longSharedPrefix + 'ending beta branch';

    const longMatch = api._helpers.locateMessageInDom({
      role: 'assistant',
      fingerprint: (longSharedPrefix + 'ending beta branch').slice(0, 120),
      text: longSharedPrefix + 'ending beta branch',
    });
    assert.ok(longMatch);
    assert.equal(longMatch.el, longSecond);
  } finally {
    api.dispose();
  }
});

test('wheel and pointerdown user input events immediately release the 2.8s anti-drift scroll lock', async () => {
  for (const eventType of ['wheel', 'pointerdown']) {
    const { doc, viewport, api } = createHarness({ pathname: '/c/conv-lock' });
    try {
      const msgEl = viewport.appendChild(doc.createElement('div'));
      msgEl.setAttribute('data-testid', 'agent-response');
      msgEl.setAttribute('data-step-index', '33');
      msgEl.textContent = 'Scroll lock target message';
      msgEl._yInContent = 1100;
      msgEl.getBoundingClientRect = () => ({
        top: msgEl._yInContent - viewport.scrollTop,
        left: 0,
        width: 600,
        height: 120,
        bottom: msgEl._yInContent - viewport.scrollTop + 120,
        right: 600,
      });

      const res = await api.jumpToSnippet({
        sessionId: 'conv-lock',
        stepIndex: 33,
      });
      assert.equal(res.ok, true);
      assert.equal(res.jumped, true);

      msgEl._yInContent += 500;
      await new Promise((r) => setTimeout(r, 110));
      assert.ok(Math.abs(msgEl.getBoundingClientRect().top - 160) <= 16);

      viewport.dispatchEvent({ type: eventType });
      const lockedScrollTop = viewport.scrollTop;
      msgEl._yInContent += 450;
      await new Promise((r) => setTimeout(r, 120));
      assert.equal(viewport.scrollTop, lockedScrollTop, `${eventType} should release scroll lock immediately`);
    } finally {
      api.dispose();
    }
  }
});

test('DOM isolation ignores fake message nodes inside data-agy-powertools-root and data-agy-bm-root', async () => {
  const { doc, viewport, api } = createHarness({ pathname: '/c/conv-iso' });

  try {
    const ptRoot = doc.body.appendChild(doc.createElement('div'));
    ptRoot.setAttribute('data-agy-powertools-root', '1');
    const ptFakeAgent = ptRoot.appendChild(doc.createElement('div'));
    ptFakeAgent.setAttribute('data-testid', 'agent-response');
    ptFakeAgent.setAttribute('data-step-index', '77');
    ptFakeAgent.textContent = 'Fake powertools shadow response';

    const bmRoot = doc.body.appendChild(doc.createElement('div'));
    bmRoot.setAttribute('data-agy-bm-root', '1');
    const bmFakeUser = bmRoot.appendChild(doc.createElement('div'));
    bmFakeUser.setAttribute('data-testid', 'user-input-step');
    bmFakeUser.setAttribute('data-step-index', '88');
    bmFakeUser.textContent = 'Fake bookmark drawer user message';

    assert.equal(
      api._helpers.locateMessageInDom({ stepIndex: 77, fingerprint: 'Fake powertools shadow response' }),
      null
    );
    assert.equal(
      api._helpers.locateMessageInDom({ stepIndex: 88, fingerprint: 'Fake bookmark drawer user message' }),
      null
    );

    const missRes = await api.jumpToSnippet({
      sessionId: 'conv-iso',
      stepIndex: 77,
      fingerprint: 'Fake powertools shadow response',
    });
    assert.equal(missRes.ok, false);
    assert.equal(missRes.reason, 'not_found');

    const realAgent = viewport.appendChild(doc.createElement('div'));
    realAgent.setAttribute('data-testid', 'agent-response');
    realAgent.setAttribute('data-step-index', '77');
    const realText = realAgent.appendChild(doc.createElement('p'));
    realText.textContent = 'Real conversation response';
    const nestedPt = realAgent.appendChild(doc.createElement('div'));
    nestedPt.setAttribute('data-agy-powertools-root', '1');
    nestedPt.textContent = 'Ignored overlay text';

    const hit = api._helpers.locateMessageInDom({ stepIndex: 77 });
    assert.ok(hit);
    assert.equal(hit.el, realAgent);
    assert.equal(api._helpers.extractMessageText(realAgent), 'Real conversation response');
  } finally {
    api.dispose();
  }
});

test('getActiveConversation strips Antigravity title suffix and falls back to exact sidebar anchor text', () => {
  const { doc, api } = createHarness({ pathname: '/c/conv-9', withViewport: false });

  try {
    doc.title = 'Memory Leak Investigation - Antigravity';
    assert.deepEqual({ ...api.getActiveConversation() }, {
      conversationId: 'conv-9',
      conversationTitle: 'Memory Leak Investigation',
    });

    doc.title = 'Antigravity';
    const wrongLink = doc.body.appendChild(doc.createElement('a'));
    wrongLink.setAttribute('href', '/c/conv-99');
    wrongLink.textContent = 'Wrong Prefix Conversation';

    const exactLink = doc.body.appendChild(doc.createElement('a'));
    exactLink.setAttribute('href', '/c/conv-9');
    exactLink.textContent = '  Sidebar   Fallback   Title  ';

    assert.deepEqual({ ...api.getActiveConversation() }, {
      conversationId: 'conv-9',
      conversationTitle: 'Sidebar Fallback Title',
    });

    exactLink.remove();
    assert.deepEqual({ ...api.getActiveConversation() }, {
      conversationId: 'conv-9',
      conversationTitle: 'conv-9',
    });
  } finally {
    api.dispose();
  }
});

test('cross-conversation jumpToSnippet invokes virtual-list jumpTo at most once when target step never mounts', async () => {
  const clock = createFakeClock();
  const { doc, viewport, sandbox, api, triggerDomMutation } = createHarness({
    pathname: '/c/conv-origin',
    clock,
  });

  try {
    const turns = [{ startStepIndex: 0 }, { startStepIndex: 500 }];
    const jumpToCalls = [];
    const navFiber = {
      memoizedProps: {
        value: {
          turns,
          jumpTo(idx) {
            jumpToCalls.push(idx);
            return true;
          },
        },
      },
      return: null,
      child: null,
      sibling: null,
    };
    const routerFiber = {
      memoizedProps: {
        value: {
          navigate(to) {
            sandbox.location.pathname = to;
            sandbox.location.href = 'https://127.0.0.1:59839' + to;
          },
        },
      },
      return: navFiber,
      child: null,
      sibling: null,
    };
    viewport.__reactFiber$test = { memoizedProps: {}, return: routerFiber, child: null, sibling: null };

    const navRes = await api.jumpToSnippet({
      sessionId: 'conv-missing',
      stepIndex: 520,
      turnIndex: 1,
      fingerprint: 'Deleted historical step that never mounts',
    });
    assert.equal(navRes.ok, true);
    assert.equal(navRes.pending, true);
    assert.equal(navRes.strategy, 'cross_conversation:router');
    assert.equal(sandbox.location.pathname, '/c/conv-missing');

    const unrelatedEl = viewport.appendChild(doc.createElement('div'));
    unrelatedEl.setAttribute('data-testid', 'agent-response');
    unrelatedEl.setAttribute('data-step-index', '10');
    unrelatedEl.textContent = 'Unrelated rendered message in target conversation';
    unrelatedEl.__reactFiber$test = { memoizedProps: {}, return: routerFiber, child: null, sibling: null };

    await clock.advance(6200);
    triggerDomMutation(viewport);
    await clock.advance(6300);

    assert.equal(
      jumpToCalls.length,
      1,
      `Expected virtual-list jumpTo at most once for missing step, observed ${jumpToCalls.length} calls`
    );
    assert.deepEqual(jumpToCalls, [1]);
  } finally {
    api.dispose();
  }
});

test('anti-drift scroll lock still corrects a 500px layout shift occurring at 750ms after jump', async () => {
  const clock = createFakeClock();
  const { doc, viewport, api } = createHarness({
    pathname: '/c/conv-late-shift',
    clock,
  });

  try {
    const msgEl = viewport.appendChild(doc.createElement('div'));
    msgEl.setAttribute('data-testid', 'agent-response');
    msgEl.setAttribute('data-step-index', '42');
    msgEl.textContent = 'Target message subject to late async layout shift';
    msgEl._yInContent = 1200;
    msgEl.getBoundingClientRect = () => ({
      top: msgEl._yInContent - viewport.scrollTop,
      left: 0,
      width: 600,
      height: 120,
      bottom: msgEl._yInContent - viewport.scrollTop + 120,
      right: 600,
    });

    const res = await api.jumpToSnippet({
      sessionId: 'conv-late-shift',
      stepIndex: 42,
    });
    assert.equal(res.ok, true);
    assert.equal(res.jumped, true);
    assert.ok(Math.abs(msgEl.getBoundingClientRect().top - 160) <= 16);

    await clock.advance(750);
    assert.ok(Math.abs(msgEl.getBoundingClientRect().top - 160) <= 16);

    msgEl._yInContent += 500;
    await clock.advance(160);

    const topAfterShift = msgEl.getBoundingClientRect().top;
    assert.ok(
      Math.abs(topAfterShift - 160) <= 16,
      `Expected scroll lock to correct 500px shift at 750ms back near 160px, got ${topAfterShift}px`
    );
  } finally {
    api.dispose();
  }
});

test('rapid cross-conversation jumpToSnippet cancels in-flight virtual wait, does not block conv-2 for 5.5s, and does not hijack unrelated step 500', async () => {
  const clock = createFakeClock();
  const { doc, viewport, sandbox, api } = createHarness({
    pathname: '/c/conv-0',
    clock,
  });

  try {
    const turns = [{ startStepIndex: 0 }, { startStepIndex: 500 }];
    const jumpToCalls = [];
    const navFiber = {
      memoizedProps: {
        value: {
          turns,
          jumpTo(idx) {
            jumpToCalls.push(idx);
            return true;
          },
        },
      },
      return: null,
      child: null,
      sibling: null,
    };
    const routerFiber = {
      memoizedProps: {
        value: {
          navigate(to) {
            sandbox.location.pathname = to;
            sandbox.location.href = 'https://127.0.0.1:59839' + to;
          },
        },
      },
      return: navFiber,
      child: null,
      sibling: null,
    };
    viewport.__reactFiber$test = { memoizedProps: {}, return: routerFiber, child: null, sibling: null };

    const nav1 = await api.jumpToSnippet({
      sessionId: 'conv-1',
      stepIndex: 500,
      turnIndex: 1,
      fingerprint: 'Conv 1 deep history step 500',
    });
    assert.equal(nav1.ok, true);
    assert.equal(nav1.pending, true);
    assert.equal(sandbox.location.pathname, '/c/conv-1');

    const conv1Stub = viewport.appendChild(doc.createElement('div'));
    conv1Stub.setAttribute('data-testid', 'agent-response');
    conv1Stub.setAttribute('data-step-index', '10');
    conv1Stub.textContent = 'Conv 1 recent message';
    conv1Stub.__reactFiber$test = { memoizedProps: {}, return: routerFiber, child: null, sibling: null };

    await clock.advance(260);
    assert.deepEqual(jumpToCalls, [1]);

    const nav2 = await api.jumpToSnippet({
      sessionId: 'conv-2',
      stepIndex: 2,
      fingerprint: 'Conv 2 target step 2',
    });
    assert.equal(nav2.ok, true);
    assert.equal(nav2.pending, true);
    assert.equal(sandbox.location.pathname, '/c/conv-2');

    conv1Stub.remove();

    const unrelatedStep500 = viewport.appendChild(doc.createElement('div'));
    unrelatedStep500.setAttribute('data-testid', 'agent-response');
    unrelatedStep500.setAttribute('data-step-index', '500');
    unrelatedStep500.textContent = 'Unrelated step 500 in conv-2';
    unrelatedStep500.__reactFiber$test = { memoizedProps: {}, return: routerFiber, child: null, sibling: null };
    unrelatedStep500._yInContent = 3200;
    unrelatedStep500.getBoundingClientRect = () => ({
      top: unrelatedStep500._yInContent - viewport.scrollTop,
      left: 0,
      width: 600,
      height: 120,
      bottom: unrelatedStep500._yInContent - viewport.scrollTop + 120,
      right: 600,
    });

    const targetStep2 = viewport.appendChild(doc.createElement('div'));
    targetStep2.setAttribute('data-testid', 'agent-response');
    targetStep2.setAttribute('data-step-index', '2');
    targetStep2.textContent = 'Conv 2 target step 2';
    targetStep2.__reactFiber$test = { memoizedProps: {}, return: routerFiber, child: null, sibling: null };
    targetStep2._yInContent = 500;
    targetStep2.getBoundingClientRect = () => ({
      top: targetStep2._yInContent - viewport.scrollTop,
      left: 0,
      width: 600,
      height: 120,
      bottom: targetStep2._yInContent - viewport.scrollTop + 120,
      right: 600,
    });

    await clock.advance(300);

    assert.equal(targetStep2.classList.contains('coding-rewind-highlight'), true);
    assert.ok(Math.abs(targetStep2.getBoundingClientRect().top - 160) <= 16);
    assert.equal(unrelatedStep500.classList.contains('coding-rewind-highlight'), false);
    assert.equal(unrelatedStep500.scrolledIntoViewCount, 0);

    await clock.advance(6000);
    assert.equal(unrelatedStep500.classList.contains('coding-rewind-highlight'), false);
    assert.equal(unrelatedStep500.scrolledIntoViewCount, 0);
  } finally {
    api.dispose();
  }
});

test('same-conversation jumpToSnippet cancels pending cross-conversation jump so old target does not hijack scroll', async () => {
  const clock = createFakeClock();
  const { doc, viewport, sandbox, api, triggerDomMutation } = createHarness({
    pathname: '/c/conv-0',
    clock,
  });

  try {
    const routerFiber = {
      memoizedProps: {
        value: {
          navigate(to) {
            sandbox.location.pathname = to;
            sandbox.location.href = 'https://127.0.0.1:59839' + to;
          },
        },
      },
      return: null,
      child: null,
      sibling: null,
    };
    viewport.__reactFiber$test = { memoizedProps: {}, return: routerFiber, child: null, sibling: null };

    const crossRes = await api.jumpToSnippet({
      sessionId: 'conv-1',
      stepIndex: 10,
      fingerprint: 'Earlier step 10 in conv-1',
    });
    assert.equal(crossRes.ok, true);
    assert.equal(crossRes.pending, true);
    assert.equal(sandbox.location.pathname, '/c/conv-1');

    const step20El = viewport.appendChild(doc.createElement('div'));
    step20El.setAttribute('data-testid', 'agent-response');
    step20El.setAttribute('data-step-index', '20');
    step20El.textContent = 'Newer step 20 in conv-1';
    step20El._yInContent = 2200;
    step20El.getBoundingClientRect = () => ({
      top: step20El._yInContent - viewport.scrollTop,
      left: 0,
      width: 600,
      height: 120,
      bottom: step20El._yInContent - viewport.scrollTop + 120,
      right: 600,
    });

    const sameRes = await api.jumpToSnippet({
      sessionId: 'conv-1',
      stepIndex: 20,
      fingerprint: 'Newer step 20 in conv-1',
    });
    assert.equal(sameRes.ok, true);
    assert.equal(sameRes.jumped, true);
    assert.equal(sameRes.strategy, 'stepIndex');
    assert.equal(step20El.classList.contains('coding-rewind-highlight'), true);
    const scrollAtStep20 = viewport.scrollTop;
    assert.ok(Math.abs(step20El.getBoundingClientRect().top - 160) <= 16);

    const step10El = viewport.appendChild(doc.createElement('div'));
    step10El.setAttribute('data-testid', 'agent-response');
    step10El.setAttribute('data-step-index', '10');
    step10El.textContent = 'Earlier step 10 in conv-1';
    step10El._yInContent = 300;
    step10El.getBoundingClientRect = () => ({
      top: step10El._yInContent - viewport.scrollTop,
      left: 0,
      width: 600,
      height: 120,
      bottom: step10El._yInContent - viewport.scrollTop + 120,
      right: 600,
    });
    triggerDomMutation(viewport);

    await clock.advance(600);

    assert.equal(step10El.classList.contains('coding-rewind-highlight'), false);
    assert.equal(step10El.scrolledIntoViewCount, 0);
    assert.equal(viewport.scrollTop, scrollAtStep20);
  } finally {
    api.dispose();
  }
});
