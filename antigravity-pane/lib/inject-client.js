// SPDX-License-Identifier: MIT
(function codingRewindBootstrap(global) {
  'use strict';

  var VERSION =
    (global.__CODING_REWIND_BOOTSTRAP__ && global.__CODING_REWIND_BOOTSTRAP__.version) ||
    '0.8.0';
  var STYLE_ID = 'coding-rewind-style';
  var HIGHLIGHT_MS = 1800;
  var PENDING_JUMP_TTL_MS = 12000;
  var RPC_TIMEOUT_MS = 8000;
  var SVG_NS = 'http://www.w3.org/2000/svg';
  var COLOR_ORDER = ['amber', 'blue', 'green', 'purple', 'rose'];
  var COLOR_HEX = {
    amber: '#f59e0b',
    blue: '#3b82f6',
    green: '#10b981',
    purple: '#8b5cf6',
    rose: '#f43f5e',
  };
  var DEFAULT_SAVED_COLOR_HEX = '#3b82f6';
  var DEFAULT_CANVAS_SETTINGS = {
    canvasButtonsEnabled: false,
    showOnUser: true,
    showOnAssistant: true,
    defaultColor: 'amber',
  };

  if (global.__codingRewind && typeof global.__codingRewind.dispose === 'function') {
    try {
      global.__codingRewind.dispose();
    } catch (_) {
    }
  }

  var doc = global.document;
  var win = global.window || global;

  var state = {
    active: true,
    pendingJump: null,
    pendingJumpBusy: false,
    lastUrl: '',
    toastTimer: null,
  };

  var canvasState = {
    settings: {
      canvasButtonsEnabled: false,
      showOnUser: true,
      showOnAssistant: true,
      defaultColor: 'amber',
    },
    readOnly: false,
    snippets: [],
    popover: null,
    popoverSnippetId: '',
    popoverAnchorBtn: null,
    popoverCleanup: null,
    lastConvId: '',
    busyNodes: typeof WeakSet === 'function' ? new WeakSet() : null,
  };

  var rpcSeq = 0;
  var pendingRpc = new Map();
  var observers = [];
  var listeners = [];
  var timers = new Set();
  var scanScheduled = false;
  var disposed = false;
  var booted = false;
  var pendingDomReadyHandler = null;
  var toastEl = null;

  function normalizeWhitespace(text) {
    if (!text) return '';
    return String(text).replace(/\s+/g, ' ').trim();
  }

  function normalizeFingerprint(text) {
    return normalizeWhitespace(text).slice(0, 120);
  }

  function stripMarkdownSyntax(raw) {
    return String(raw || '')
      .replace(/!\[([^\]]*)\]\([^)]*\)/g, '$1')
      .replace(/\[([^\]]+)\]\([^)]*\)/g, '$1')
      .replace(/^#{1,6}\s+/gm, '')
      .replace(/^\s*>\s?/gm, '')
      .replace(/```[^\n]*\n([\s\S]*?)```/g, '$1')
      .replace(/`([^`]+)`/g, '$1')
      .replace(/(\*\*|__|\*|_|~~)/g, '');
  }

  function fnv1aHash(str) {
    var hash = 0x811c9dc5;
    var input = String(str || '');
    for (var i = 0; i < input.length; i += 1) {
      hash ^= input.charCodeAt(i);
      hash = Math.imul(hash, 0x01000193);
    }
    return (hash >>> 0).toString(16).padStart(8, '0');
  }

  function isZh() {
    var lang = (global.navigator && global.navigator.language) || '';
    return String(lang).toLowerCase().indexOf('zh') === 0;
  }

  function t(zhText, enText) {
    return isZh() ? zhText : enText;
  }

  function addListener(target, type, handler, options) {
    if (!target || typeof target.addEventListener !== 'function') return;
    target.addEventListener(type, handler, options);
    listeners.push({ target: target, type: type, handler: handler, options: options });
  }

  function scheduleTimeout(fn, ms) {
    var id = setTimeout(function () {
      timers.delete(id);
      if (!disposed) fn();
    }, ms);
    timers.add(id);
    return id;
  }

  function clearScheduledTimeout(id) {
    if (id != null) {
      clearTimeout(id);
      timers.delete(id);
    }
  }

  function isInsideIgnoredUi(elNode) {
    return Boolean(
      elNode &&
        typeof elNode.closest === 'function' &&
        (elNode.closest('[data-agy-powertools-root]') ||
          elNode.closest('[data-coding-rewind-root]') ||
          elNode.closest('[data-agy-bm-root]'))
    );
  }

  function showToast(message) {
    if (!doc || !doc.body) return;
    if (!toastEl || !toastEl.isConnected) {
      toastEl = doc.createElement('div');
      toastEl.className = 'coding-rewind-toast';
      toastEl.setAttribute('data-coding-rewind-root', '1');
      toastEl.setAttribute('role', 'status');
      doc.body.appendChild(toastEl);
    }
    toastEl.textContent = String(message || '');
    toastEl.classList.add('coding-rewind-toast-visible');
    if (state.toastTimer) clearScheduledTimeout(state.toastTimer);
    state.toastTimer = scheduleTimeout(function () {
      if (toastEl && toastEl.classList) {
        toastEl.classList.remove('coding-rewind-toast-visible');
      }
    }, 2200);
  }

  function copyToClipboard(text) {
    var str = String(text || '');
    if (
      global.navigator &&
      global.navigator.clipboard &&
      typeof global.navigator.clipboard.writeText === 'function'
    ) {
      return global.navigator.clipboard.writeText(str).then(
        function () {
          return true;
        },
        function () {
          return fallbackCopy(str);
        }
      );
    }
    return Promise.resolve(fallbackCopy(str));
  }

  function fallbackCopy(str) {
    if (!doc || !doc.body) return false;
    try {
      var ta = doc.createElement('textarea');
      ta.value = str;
      ta.style.position = 'fixed';
      ta.style.opacity = '0';
      ta.style.pointerEvents = 'none';
      doc.body.appendChild(ta);
      ta.select();
      var ok = typeof doc.execCommand === 'function' ? doc.execCommand('copy') : false;
      ta.remove();
      return Boolean(ok);
    } catch (_) {
      return false;
    }
  }

  function callHost(method, params) {
    return new Promise(function (resolve, reject) {
      if (disposed) {
        reject(new Error('coding-rewind disposed'));
        return;
      }
      if (typeof global.__codingRewindHost !== 'function') {
        reject(new Error('Host binding __codingRewindHost unavailable'));
        return;
      }
      var id = String(++rpcSeq);
      var timer = setTimeout(function () {
        pendingRpc.delete(id);
        reject(new Error('Host RPC timeout: ' + method));
      }, RPC_TIMEOUT_MS);
      pendingRpc.set(id, { resolve: resolve, reject: reject, timer: timer });
      try {
        global.__codingRewindHost(
          JSON.stringify({
            id: id,
            method: method,
            params: params || {},
          })
        );
      } catch (err) {
        clearTimeout(timer);
        pendingRpc.delete(id);
        reject(err);
      }
    });
  }

  global.__codingRewindOnReply = function onReply(id, ok, payload) {
    var key = String(id);
    var entry = pendingRpc.get(key);
    if (!entry) return;
    pendingRpc.delete(key);
    clearTimeout(entry.timer);
    if (ok) {
      entry.resolve(payload);
    } else {
      var msg =
        (payload && (payload.message || payload.error)) ||
        (typeof payload === 'string' ? payload : 'Host RPC failed');
      entry.reject(new Error(msg));
    }
  };

  function hrefMatchesConversation(href, conversationId) {
    if (!href || !conversationId) return false;
    var marker = '/c/' + conversationId;
    var idx = href.indexOf(marker);
    if (idx === -1) return false;
    var nextChar = href.charAt(idx + marker.length);
    return !nextChar || nextChar === '/' || nextChar === '?' || nextChar === '#';
  }

  function getActiveConversation() {
    var pathname = (global.location && global.location.pathname) || '';
    var match = /^\/c\/([a-zA-Z0-9][a-zA-Z0-9_-]{0,127})/.exec(pathname);
    var conversationId = match ? match[1] : '';

    var rawTitle = (doc && doc.title) || '';
    var cleanedTitle = rawTitle.replace(/\s*[-|–—]\s*Antigravity\s*$/i, '').trim();
    if (!cleanedTitle || /^antigravity$/i.test(cleanedTitle)) {
      cleanedTitle = '';
    }

    if (!cleanedTitle && conversationId && doc) {
      try {
        var links = doc.querySelectorAll('a[href*="/c/"]');
        for (var i = 0; i < links.length; i += 1) {
          var href = links[i].getAttribute('href') || '';
          if (hrefMatchesConversation(href, conversationId)) {
            var text = normalizeWhitespace(links[i].textContent || '');
            if (text) {
              cleanedTitle = text;
              break;
            }
          }
        }
      } catch (_) {
      }
    }

    return {
      conversationId: conversationId,
      conversationTitle: cleanedTitle || conversationId || t('当前会话', 'Current Conversation'),
    };
  }

  function findReactFiber(domNode) {
    if (!domNode || typeof domNode !== 'object') return null;
    var keys = Object.keys(domNode);
    for (var i = 0; i < keys.length; i += 1) {
      if (keys[i].indexOf('__reactFiber$') === 0) {
        return domNode[keys[i]];
      }
    }
    return null;
  }

  function parseNonNegativeInt(raw) {
    if (typeof raw === 'number' && Number.isInteger(raw) && raw >= 0) return raw;
    if (typeof raw === 'string' && /^\d+$/.test(raw.trim())) {
      var n = Number(raw.trim());
      if (Number.isInteger(n) && n >= 0) return n;
    }
    return null;
  }

  function findTurnIndexForStep(turns, stepIndex) {
    if (!Array.isArray(turns) || turns.length === 0 || stepIndex == null) return -1;
    var best = -1;
    for (var i = 0; i < turns.length; i += 1) {
      var turn = turns[i];
      if (!turn) continue;
      var start = parseNonNegativeInt(turn.startStepIndex);
      if (start === null) continue;
      if (start === stepIndex) return i;
      var end = parseNonNegativeInt(turn.endStepIndex);
      if (end !== null && stepIndex >= start && stepIndex <= end) {
        return i;
      }
      if (start <= stepIndex) {
        best = i;
      } else if (best >= 0) {
        break;
      }
    }
    return best;
  }

  function readStepIndexFromDom(domNode, role) {
    if (!domNode || typeof domNode.getAttribute !== 'function') return null;
    var direct = parseNonNegativeInt(domNode.getAttribute('data-step-index'));
    if (direct !== null) return direct;
    if (typeof domNode.closest === 'function') {
      var anc = domNode.closest('[data-step-index]');
      if (anc) {
        var ancIdx = parseNonNegativeInt(anc.getAttribute('data-step-index'));
        if (ancIdx !== null) return ancIdx;
      }
    }
    if (role === 'assistant' && typeof domNode.querySelectorAll === 'function') {
      var stepNodes = domNode.querySelectorAll('[data-step-index]');
      for (var i = stepNodes.length - 1; i >= 0; i -= 1) {
        var childIdx = parseNonNegativeInt(stepNodes[i].getAttribute('data-step-index'));
        if (childIdx !== null) return childIdx;
      }
    }
    return null;
  }

  function findReactContextByPredicate(predicate) {
    if (!doc) return null;
    var roots = [];
    var sample =
      doc.querySelector('[data-testid="agent-response"]') ||
      doc.querySelector('[data-testid="user-input-step"]') ||
      doc.querySelector('main') ||
      doc.querySelector('#root');
    if (sample) roots.push(sample);
    if (doc.body && doc.body.firstElementChild) roots.push(doc.body.firstElementChild);

    var visited = new Set();
    for (var r = 0; r < roots.length; r += 1) {
      var fiber = findReactFiber(roots[r]);
      if (!fiber) continue;

      var topFiber = fiber;
      var upSteps = 0;
      while (topFiber && upSteps < 200) {
        var val = topFiber.memoizedProps && topFiber.memoizedProps.value;
        if (val && predicate(val)) return val;
        if (!topFiber.return) break;
        topFiber = topFiber.return;
        upSteps += 1;
      }

      var queue = [topFiber];
      var scanned = 0;
      while (queue.length > 0 && scanned < 2500) {
        var cur = queue.shift();
        if (!cur || visited.has(cur)) continue;
        visited.add(cur);
        scanned += 1;
        var v = cur.memoizedProps && cur.memoizedProps.value;
        if (v && predicate(v)) return v;
        if (cur.child) queue.push(cur.child);
        if (cur.sibling) queue.push(cur.sibling);
      }
    }
    return null;
  }

  function extractFiberIndices(domNode, role) {
    var stepIndex = readStepIndexFromDom(domNode, role);
    var turnIndex = null;
    var containerSteps = null;
    var trajectorySlice = null;
    var navTurns = null;
    var curEl = domNode;
    var domDepth = 0;

    while (curEl && domDepth < 4) {
      var fiber = findReactFiber(curEl);
      var fiberDepth = 0;
      while (fiber && fiberDepth < 45) {
        var props = fiber.memoizedProps;
        if (props && typeof props === 'object') {
          if (stepIndex === null) {
            var candidates = [
              props.userStepIndex,
              props.stepIndex,
              props.startStepIndex,
              props.metadata && props.metadata.stepIndex,
              props.turn && props.turn.startStepIndex,
            ];
            for (var c = 0; c < candidates.length; c += 1) {
              var parsed = parseNonNegativeInt(candidates[c]);
              if (parsed !== null) {
                stepIndex = parsed;
                break;
              }
            }
            if (stepIndex === null && role === 'user') {
              var keyIdx = parseNonNegativeInt(fiber.key);
              if (keyIdx !== null && (props.cascadeId || props.step || props.metadata)) {
                stepIndex = keyIdx;
              }
            }
          }
          if (turnIndex === null) {
            var turnCandidates = [
              props.turnIndex,
              props.turn && props.turn.turnIndex,
              props.turn && props.turn.index,
            ];
            for (var tc = 0; tc < turnCandidates.length; tc += 1) {
              var parsedTurn = parseNonNegativeInt(turnCandidates[tc]);
              if (parsedTurn !== null) {
                turnIndex = parsedTurn;
                break;
              }
            }
          }
          if (
            !containerSteps &&
            props.container &&
            Array.isArray(props.container.steps) &&
            props.container.steps.length > 0
          ) {
            containerSteps = props.container.steps;
          }
          if (
            !trajectorySlice &&
            props.trajectorySlice &&
            Array.isArray(props.trajectorySlice.stepsInSlice)
          ) {
            trajectorySlice = props.trajectorySlice;
          }
          if (
            !navTurns &&
            props.value &&
            typeof props.value.jumpTo === 'function' &&
            Array.isArray(props.value.turns)
          ) {
            navTurns = props.value.turns;
          }
        }
        fiber = fiber.return;
        fiberDepth += 1;
      }
      curEl = curEl.parentElement;
      domDepth += 1;
    }

    if (stepIndex === null && containerSteps && trajectorySlice) {
      var sliceList = trajectorySlice.stepsInSlice;
      var baseIdx = parseNonNegativeInt(
        trajectorySlice.stepsSlice && trajectorySlice.stepsSlice.startIndex
      );
      if (baseIdx === null) baseIdx = 0;
      for (var s = containerSteps.length - 1; s >= 0; s -= 1) {
        var pos = sliceList.indexOf(containerSteps[s]);
        if (pos >= 0) {
          stepIndex = baseIdx + pos;
          break;
        }
      }
    }

    if (
      stepIndex === null &&
      role === 'assistant' &&
      domNode &&
      typeof domNode.closest === 'function'
    ) {
      var turnRoot = domNode.closest('[data-turn-content]');
      if (turnRoot && typeof turnRoot.querySelector === 'function') {
        var peerUser = turnRoot.querySelector('[data-testid="user-input-step"]');
        if (peerUser && peerUser !== domNode) {
          var peerIndices = extractFiberIndices(peerUser, 'user');
          if (peerIndices.stepIndex !== null) {
            stepIndex = peerIndices.stepIndex;
          }
          if (turnIndex === null && peerIndices.turnIndex !== null) {
            turnIndex = peerIndices.turnIndex;
          }
        }
      }
    }

    if (turnIndex === null && stepIndex !== null) {
      if (!navTurns) {
        var navCtx = findReactContextByPredicate(function (v) {
          return typeof v.jumpTo === 'function' && Array.isArray(v.turns);
        });
        if (navCtx && Array.isArray(navCtx.turns)) {
          navTurns = navCtx.turns;
        }
      }
      if (navTurns) {
        var resolvedTurn = findTurnIndexForStep(navTurns, stepIndex);
        if (resolvedTurn >= 0) {
          turnIndex = resolvedTurn;
        }
      }
    }

    return { stepIndex: stepIndex, turnIndex: turnIndex };
  }

  function shouldSkipTextElement(node) {
    if (!node || node.nodeType !== 1) return false;
    var tag = (node.tagName || '').toUpperCase();
    if (tag === 'SCRIPT' || tag === 'STYLE' || tag === 'SVG' || tag === 'BUTTON') return true;
    if (typeof node.hasAttribute === 'function') {
      if (
        node.hasAttribute('data-coding-rewind-root') ||
        node.hasAttribute('data-coding-rewind-btn') ||
        node.hasAttribute('data-coding-rewind-inline-actions') ||
        node.hasAttribute('data-agy-powertools-root') ||
        node.hasAttribute('data-agy-bm-root') ||
        node.hasAttribute('data-agy-bm-btn') ||
        node.hasAttribute('data-agy-bm-inline-actions')
      ) {
        return true;
      }
      var testId = node.getAttribute('data-testid');
      if (testId === 'user-message-actions') return true;
    }
    return false;
  }

  function extractMessageText(domNode) {
    if (!domNode) return '';
    var parts = [];
    function walk(node) {
      if (!node) return;
      if (node.nodeType === 3) {
        var txt = node.nodeValue || '';
        if (txt) parts.push(txt);
        return;
      }
      if (node.nodeType === 1) {
        if (shouldSkipTextElement(node)) return;
        var tag = (node.tagName || '').toUpperCase();
        var isBlock =
          tag === 'P' ||
          tag === 'DIV' ||
          tag === 'LI' ||
          tag === 'PRE' ||
          tag === 'BLOCKQUOTE' ||
          tag === 'BR' ||
          /^H[1-6]$/.test(tag);
        if (tag === 'BR') {
          parts.push('\n');
          return;
        }
        var children = Array.from(node.childNodes || []);
        if (children.length > 0) {
          for (var i = 0; i < children.length; i += 1) {
            walk(children[i]);
          }
        } else if (typeof node.textContent === 'string' && node.textContent) {
          parts.push(node.textContent);
        }
        if (isBlock) parts.push('\n');
      }
    }
    if (domNode.childNodes && domNode.childNodes.length > 0) {
      walk(domNode);
    } else if (typeof domNode.textContent === 'string') {
      parts.push(domNode.textContent);
    }
    return parts
      .join('')
      .replace(/[ \t]+\n/g, '\n')
      .replace(/\n{3,}/g, '\n\n')
      .trim();
  }

  function extractMessageAnchor(domNode, role, domIndex) {
    var indices = extractFiberIndices(domNode, role);
    var fullText = extractMessageText(domNode);
    var normalizedText = normalizeWhitespace(fullText);
    var fingerprint = normalizeFingerprint(fullText);
    var fingerprintHash = fnv1aHash(role + ':' + fingerprint);
    return {
      role: role,
      stepIndex: indices.stepIndex,
      turnIndex: indices.turnIndex,
      domIndex: domIndex,
      fullText: fullText,
      normalizedText: normalizedText,
      fingerprint: fingerprint,
      fingerprintHash: fingerprintHash,
    };
  }

  function collectMessageNodes() {
    if (!doc || typeof doc.querySelectorAll !== 'function') return [];
    var result = [];

    var userNodes = doc.querySelectorAll('[data-testid="user-input-step"]');
    var uIdx = 0;
    for (var i = 0; i < userNodes.length; i += 1) {
      var uNode = userNodes[i];
      if (isInsideIgnoredUi(uNode)) continue;
      result.push({
        el: uNode,
        role: 'user',
        domIndex: uIdx,
        anchor: extractMessageAnchor(uNode, 'user', uIdx),
      });
      uIdx += 1;
    }

    var assistantNodes = doc.querySelectorAll('[data-testid="agent-response"]');
    var aIdx = 0;
    for (var j = 0; j < assistantNodes.length; j += 1) {
      var aNode = assistantNodes[j];
      if (isInsideIgnoredUi(aNode)) continue;
      result.push({
        el: aNode,
        role: 'assistant',
        domIndex: aIdx,
        anchor: extractMessageAnchor(aNode, 'assistant', aIdx),
      });
      aIdx += 1;
    }

    return result;
  }

  function isStrongFingerprintMatch(fpA, fpB) {
    if (!fpA || !fpB) return false;
    if (fpA === fpB) return true;
    if (fpA.length >= 40 && fpB.length >= 40) {
      return fpA.indexOf(fpB) !== -1 || fpB.indexOf(fpA) !== -1;
    }
    return false;
  }

  function locateMessageInDom(target) {
    if (!target || typeof target !== 'object') return null;
    var nodes = collectMessageNodes();
    var targetRole = target.role || '';
    var roleFiltered = targetRole
      ? nodes.filter(function (n) {
          return n.role === targetRole;
        })
      : nodes;
    var pool = roleFiltered.length > 0 ? roleFiltered : nodes;

    if (target.stepIndex != null) {
      for (var i = 0; i < pool.length; i += 1) {
        if (pool[i].anchor.stepIndex === target.stepIndex) {
          return { el: pool[i].el, strategy: 'stepIndex' };
        }
      }
    }

    var targetFp = normalizeFingerprint(target.fingerprint || target.text || '');
    if (targetFp) {
      var fpMatches = [];
      for (var j = 0; j < pool.length; j += 1) {
        var fp = pool[j].anchor.fingerprint;
        if (!fp) continue;
        if (
          isStrongFingerprintMatch(fp, targetFp) ||
          (target.fingerprintHash && pool[j].anchor.fingerprintHash === target.fingerprintHash)
        ) {
          fpMatches.push(pool[j]);
        }
      }
      if (fpMatches.length === 1) {
        return { el: fpMatches[0].el, strategy: 'fingerprint' };
      }
      if (fpMatches.length > 1) {
        var fullTargetText = normalizeWhitespace(target.text || target.fingerprint || '');
        if (fullTargetText) {
          for (var fm = 0; fm < fpMatches.length; fm += 1) {
            if (
              fpMatches[fm].anchor.normalizedText &&
              fpMatches[fm].anchor.normalizedText.indexOf(fullTargetText) !== -1
            ) {
              return { el: fpMatches[fm].el, strategy: 'fingerprint' };
            }
          }
        }
        if (target.turnIndex != null) {
          for (var ft = 0; ft < fpMatches.length; ft += 1) {
            if (fpMatches[ft].anchor.turnIndex === target.turnIndex) {
              return { el: fpMatches[ft].el, strategy: 'fingerprint' };
            }
          }
        }
        return { el: fpMatches[0].el, strategy: 'fingerprint' };
      }
    }

    if (target.turnIndex != null) {
      var turnMatches = [];
      for (var tIdx = 0; tIdx < pool.length; tIdx += 1) {
        if (pool[tIdx].anchor.turnIndex === target.turnIndex) {
          turnMatches.push(pool[tIdx]);
        }
      }
      if (turnMatches.length === 1 || (!targetFp && turnMatches.length > 0)) {
        return { el: turnMatches[0].el, strategy: 'turnIndex' };
      }
    }

    var rawQuery = target.text || target.fingerprint || '';
    var needle = normalizeWhitespace(rawQuery);
    var strippedNeedle = normalizeWhitespace(stripMarkdownSyntax(rawQuery));
    var candidates = [];
    if (needle.length >= 6) candidates.push(needle);
    if (strippedNeedle.length >= 6 && strippedNeedle !== needle) candidates.push(strippedNeedle);
    if (needle.length > 160) {
      candidates.push(needle.slice(0, 120));
      candidates.push(needle.slice(-120));
    }
    if (strippedNeedle.length > 160) {
      candidates.push(strippedNeedle.slice(0, 120));
      candidates.push(strippedNeedle.slice(-120));
    }

    for (var c = 0; c < candidates.length; c += 1) {
      var sub = candidates[c];
      if (!sub || sub.length < 6) continue;
      var subMatches = [];
      for (var m = 0; m < pool.length; m += 1) {
        var normBody = pool[m].anchor.normalizedText;
        if (!normBody) continue;
        if (normBody.indexOf(sub) !== -1) {
          subMatches.push(pool[m]);
        } else {
          var strippedBody = normalizeWhitespace(stripMarkdownSyntax(normBody));
          if (strippedBody && strippedBody.indexOf(sub) !== -1) {
            subMatches.push(pool[m]);
          }
        }
      }
      if (subMatches.length === 1 || (subMatches.length > 1 && sub.length >= 24)) {
        return { el: subMatches[0].el, strategy: 'substring' };
      }
    }

    return null;
  }

  var activeJumpToken = 0;
  var activeScrollLockCleanup = null;

  function cancelActiveScrollLock() {
    if (typeof activeScrollLockCleanup === 'function') {
      var fn = activeScrollLockCleanup;
      activeScrollLockCleanup = null;
      try {
        fn();
      } catch (_) {
      }
    }
  }

  function findConversationInternals() {
    if (!doc) return { stopAutoScroll: null, pagination: null };
    var sample =
      doc.querySelector('[data-testid="agent-response"]') ||
      doc.querySelector('[data-testid="user-input-step"]') ||
      doc.querySelector('[data-testid="autoscroll-viewport"]');
    if (!sample) return { stopAutoScroll: null, pagination: null };
    var fiber = findReactFiber(sample);
    var stopAutoScroll = null;
    var pagination = null;
    var depth = 0;
    while (fiber && depth < 60 && (!stopAutoScroll || !pagination)) {
      var props = fiber.memoizedProps;
      if (props && typeof props === 'object') {
        if (!stopAutoScroll && typeof props.stopAutoScroll === 'function') {
          stopAutoScroll = props.stopAutoScroll;
        }
        if (
          !pagination &&
          props.paginationRef &&
          props.paginationRef.current &&
          typeof props.paginationRef.current.navigateTo === 'function'
        ) {
          pagination = props.paginationRef.current;
        }
      }
      fiber = fiber.return;
      depth += 1;
    }
    return { stopAutoScroll: stopAutoScroll, pagination: pagination };
  }

  function stopNativeAutoScroll() {
    try {
      var internals = findConversationInternals();
      if (internals.stopAutoScroll) {
        internals.stopAutoScroll();
      }
    } catch (_) {
    }
  }

  function findScrollViewport(targetEl) {
    if (doc && typeof doc.querySelector === 'function') {
      var known = doc.querySelector('[data-testid="autoscroll-viewport"]');
      if (known) return known;
    }
    for (var p = targetEl && targetEl.parentElement; p; p = p.parentElement) {
      try {
        if (typeof win.getComputedStyle === 'function') {
          var st = win.getComputedStyle(p);
          if (st && /(auto|scroll)/.test(st.overflowY || '') && p.scrollHeight > p.clientHeight + 20) {
            return p;
          }
        }
      } catch (_) {
      }
    }
    return null;
  }

  function tryVirtualListJump(target) {
    stopNativeAutoScroll();
    var nav = findReactContextByPredicate(function (v) {
      return typeof v.jumpTo === 'function' && Array.isArray(v.turns);
    });
    var jumped = false;

    if (nav) {
      var targetIdx = -1;
      if (target.stepIndex != null) {
        targetIdx = findTurnIndexForStep(nav.turns, target.stepIndex);
      }
      if (
        targetIdx < 0 &&
        typeof target.turnIndex === 'number' &&
        target.turnIndex >= 0 &&
        target.turnIndex < nav.turns.length
      ) {
        targetIdx = target.turnIndex;
      }

      if (targetIdx >= 0) {
        try {
          nav.jumpTo(targetIdx);
          jumped = true;
        } catch (_) {
          jumped = false;
        }
      }
    }

    if (!jumped && target.stepIndex != null) {
      try {
        var internals = findConversationInternals();
        if (internals.pagination && typeof internals.pagination.navigateTo === 'function') {
          internals.pagination.navigateTo(target.stepIndex);
          jumped = true;
        }
      } catch (_) {
      }
    }

    return jumped;
  }

  function applyHighlightPulse(targetEl) {
    if (!targetEl || !targetEl.classList) return;
    targetEl.classList.remove('coding-rewind-highlight');
    void targetEl.offsetWidth;
    targetEl.classList.add('coding-rewind-highlight');
    scheduleTimeout(function () {
      if (targetEl.classList) targetEl.classList.remove('coding-rewind-highlight');
    }, HIGHLIGHT_MS);
  }

  function alignElementInViewport(targetEl, viewport) {
    if (!targetEl) return { aligned: false, drift: 0 };
    if (
      viewport &&
      typeof viewport.getBoundingClientRect === 'function' &&
      typeof targetEl.getBoundingClientRect === 'function' &&
      typeof viewport.scrollTop === 'number'
    ) {
      var vpRect = viewport.getBoundingClientRect();
      var elRect = targetEl.getBoundingClientRect();
      if (vpRect && elRect && vpRect.height > 0) {
        var desiredOffset = Math.max(72, Math.min(160, Math.round(vpRect.height * 0.24)));
        var drift = elRect.top - (vpRect.top + desiredOffset);
        if (Math.abs(drift) > 4) {
          var maxScroll = Math.max(
            0,
            (viewport.scrollHeight || 0) - (viewport.clientHeight || vpRect.height)
          );
          var nextTop = Math.max(
            0,
            Math.min(maxScroll > 0 ? maxScroll : Infinity, viewport.scrollTop + drift)
          );
          viewport.scrollTop = nextTop;
        }
        return { aligned: true, drift: drift };
      }
    }
    if (typeof targetEl.scrollIntoView === 'function') {
      try {
        targetEl.scrollIntoView({ behavior: 'auto', block: 'center' });
      } catch (_) {
        targetEl.scrollIntoView();
      }
    }
    return { aligned: true, drift: 0 };
  }

  function lockScrollToTarget(target, initialEl, token) {
    cancelActiveScrollLock();
    var targetEl = initialEl;
    var viewport = findScrollViewport(targetEl);

    stopNativeAutoScroll();
    alignElementInViewport(targetEl, viewport);
    applyHighlightPulse(targetEl);

    if (
      !viewport ||
      typeof viewport.getBoundingClientRect !== 'function' ||
      typeof targetEl.getBoundingClientRect !== 'function'
    ) {
      return;
    }

    var lockStart = Date.now();
    var lastCorrectionAt = lockStart;
    var MAX_LOCK_MS = 2800;
    var QUIET_RELEASE_MS = 650;
    var DRIFT_THRESHOLD_PX = 16;
    var rafId = null;
    var fallbackTimer = null;
    var released = false;
    var userEvents = ['wheel', 'pointerdown', 'touchstart'];

    function releaseLock() {
      if (released) return;
      released = true;
      if (activeScrollLockCleanup === releaseLock) {
        activeScrollLockCleanup = null;
      }
      if (rafId !== null && typeof global.cancelAnimationFrame === 'function') {
        global.cancelAnimationFrame(rafId);
        rafId = null;
      }
      if (fallbackTimer !== null) {
        clearTimeout(fallbackTimer);
        fallbackTimer = null;
      }
      for (var i = 0; i < userEvents.length; i += 1) {
        try {
          viewport.removeEventListener(userEvents[i], onUserInteract, { passive: true });
        } catch (_) {
        }
      }
      if (win && typeof win.removeEventListener === 'function') {
        try {
          win.removeEventListener('keydown', onUserKeyDown, true);
        } catch (_) {
        }
      }
    }

    function onUserInteract() {
      releaseLock();
    }

    function onUserKeyDown(e) {
      var key = e && e.key;
      if (
        key === 'ArrowUp' ||
        key === 'ArrowDown' ||
        key === 'PageUp' ||
        key === 'PageDown' ||
        key === 'Home' ||
        key === 'End' ||
        key === ' '
      ) {
        releaseLock();
      }
    }

    for (var u = 0; u < userEvents.length; u += 1) {
      try {
        viewport.addEventListener(userEvents[u], onUserInteract, { passive: true });
      } catch (_) {
      }
    }
    if (win && typeof win.addEventListener === 'function') {
      try {
        win.addEventListener('keydown', onUserKeyDown, true);
      } catch (_) {
      }
    }

    activeScrollLockCleanup = releaseLock;

    function tick() {
      if (released || disposed || token !== activeJumpToken) {
        releaseLock();
        return;
      }
      var now = Date.now();
      if (now - lockStart >= MAX_LOCK_MS || now - lastCorrectionAt >= QUIET_RELEASE_MS) {
        releaseLock();
        return;
      }

      if (!targetEl || !targetEl.isConnected) {
        var reFound = locateMessageInDom(target);
        if (reFound && reFound.el) {
          targetEl = reFound.el;
          viewport = findScrollViewport(targetEl) || viewport;
          applyHighlightPulse(targetEl);
        } else {
          scheduleNextTick();
          return;
        }
      }

      var vpRect = viewport.getBoundingClientRect();
      var elRect = targetEl.getBoundingClientRect();
      if (vpRect && elRect && vpRect.height > 0) {
        var desiredOffset = Math.max(72, Math.min(160, Math.round(vpRect.height * 0.24)));
        var drift = elRect.top - (vpRect.top + desiredOffset);
        if (Math.abs(drift) > DRIFT_THRESHOLD_PX) {
          stopNativeAutoScroll();
          var maxScroll = Math.max(
            0,
            (viewport.scrollHeight || 0) - (viewport.clientHeight || vpRect.height)
          );
          viewport.scrollTop = Math.max(
            0,
            Math.min(maxScroll > 0 ? maxScroll : Infinity, viewport.scrollTop + drift)
          );
          lastCorrectionAt = now;
        }
      }

      scheduleNextTick();
    }

    function scheduleNextTick() {
      if (released || disposed) return;
      if (typeof global.requestAnimationFrame === 'function') {
        rafId = global.requestAnimationFrame(tick);
      } else {
        fallbackTimer = setTimeout(tick, 40);
      }
    }

    scheduleNextTick();
  }

  function waitForTargetInDom(target, token, maxWaitMs) {
    var deadline = Date.now() + (maxWaitMs || 5500);
    return new Promise(function (resolve) {
      function attempt() {
        if (disposed || token !== activeJumpToken) {
          resolve(null);
          return;
        }
        var found = locateMessageInDom(target);
        if (found && found.el) {
          resolve(found);
          return;
        }
        if (Date.now() >= deadline) {
          resolve(null);
          return;
        }
        scheduleTimeout(attempt, 120);
      }
      scheduleTimeout(attempt, 100);
    });
  }

  function navigateToConversation(conversationId) {
    var targetPath = '/c/' + encodeURIComponent(conversationId);

    var router = findReactContextByPredicate(function (v) {
      return typeof v.navigate === 'function';
    });
    if (router) {
      try {
        router.navigate(targetPath);
        return 'router';
      } catch (_) {
      }
    }

    if (doc && typeof doc.querySelectorAll === 'function') {
      var links = doc.querySelectorAll('a[href*="/c/"]');
      for (var i = 0; i < links.length; i += 1) {
        var href = links[i].getAttribute('href') || '';
        if (hrefMatchesConversation(href, conversationId)) {
          links[i].click();
          return 'sidebar';
        }
      }
    }

    if (global.history && typeof global.history.pushState === 'function') {
      global.history.pushState({}, '', targetPath);
      if (typeof global.dispatchEvent === 'function' && typeof global.PopStateEvent === 'function') {
        global.dispatchEvent(new global.PopStateEvent('popstate'));
      }
      return 'history';
    }

    return 'none';
  }

  function jumpToSnippet(target) {
    if (!target || typeof target !== 'object') {
      return Promise.resolve({ ok: false, jumped: false, reason: 'invalid_target' });
    }
    var targetConvId =
      (typeof target.sessionId === 'string' && target.sessionId.trim()) ||
      (typeof target.conversationId === 'string' && target.conversationId.trim()) ||
      '';
    var activeConv = getActiveConversation();

    if (
      targetConvId &&
      targetConvId !== 'local' &&
      targetConvId !== activeConv.conversationId
    ) {
      cancelActiveScrollLock();
      state.pendingJump = {
        target: Object.assign({}, target, { sessionId: targetConvId }),
        expiresAt: Date.now() + PENDING_JUMP_TTL_MS,
      };
      var navMethod = navigateToConversation(targetConvId);
      showToast(t('正在切换到目标会话…', 'Switching conversation…'));
      schedulePendingJumpPoll();
      return Promise.resolve({
        ok: true,
        jumped: false,
        pending: true,
        strategy: 'cross_conversation:' + navMethod,
      });
    }

    activeJumpToken += 1;
    var token = activeJumpToken;
    cancelActiveScrollLock();
    stopNativeAutoScroll();

    var immediate = locateMessageInDom(target);
    if (immediate && immediate.el) {
      lockScrollToTarget(target, immediate.el, token);
      return Promise.resolve({
        ok: true,
        jumped: true,
        strategy: immediate.strategy,
      });
    }

    var usedVirtual = tryVirtualListJump(target);
    if (usedVirtual) {
      showToast(t('正在加载历史消息并锁定位置…', 'Loading history and locking position…'));
      return waitForTargetInDom(target, token, 5500).then(function (loaded) {
        if (disposed || token !== activeJumpToken) {
          return { ok: false, jumped: false, reason: 'cancelled' };
        }
        if (loaded && loaded.el) {
          lockScrollToTarget(target, loaded.el, token);
          return {
            ok: true,
            jumped: true,
            strategy: 'nav+' + loaded.strategy,
          };
        }
        return { ok: false, jumped: false, reason: 'not_found' };
      });
    }

    return Promise.resolve({ ok: false, jumped: false, reason: 'not_found' });
  }

  function schedulePendingJumpPoll() {
    if (!state.pendingJump || disposed) return;
    scheduleTimeout(function () {
      if (!state.pendingJump || disposed) return;
      checkPendingJump();
      if (state.pendingJump) {
        schedulePendingJumpPoll();
      }
    }, 250);
  }

  function checkPendingJump() {
    if (!state.pendingJump || state.pendingJumpBusy) return;
    if (Date.now() > state.pendingJump.expiresAt) {
      state.pendingJump = null;
      return;
    }
    var targetConvId =
      state.pendingJump.target.sessionId || state.pendingJump.target.conversationId || '';
    var conv = getActiveConversation();
    if (targetConvId && conv.conversationId !== targetConvId) return;

    var nodes = collectMessageNodes();
    if (nodes.length === 0) return;

    var target = state.pendingJump.target;
    state.pendingJumpBusy = true;
    jumpToSnippet(target).then(
      function (res) {
        state.pendingJumpBusy = false;
        if (res && res.jumped) {
          state.pendingJump = null;
        }
      },
      function () {
        state.pendingJumpBusy = false;
      }
    );
  }

  function collapseSelectionToEnd(elNode) {
    try {
      if (typeof win.getSelection !== 'function' || !doc || typeof doc.createRange !== 'function') {
        return;
      }
      var sel = win.getSelection();
      if (!sel) return;
      var range = doc.createRange();
      range.selectNodeContents(elNode);
      range.collapse(false);
      sel.removeAllRanges();
      sel.addRange(range);
    } catch (_) {
    }
  }

  function tryPasteInsert(input, text) {
    try {
      if (typeof global.ClipboardEvent !== 'function' || typeof global.DataTransfer !== 'function') {
        return false;
      }
      var dt = new global.DataTransfer();
      dt.setData('text/plain', text);
      var ev = new global.ClipboardEvent('paste', {
        bubbles: true,
        cancelable: true,
        clipboardData: dt,
      });
      input.dispatchEvent(ev);
      return Boolean(ev.defaultPrevented);
    } catch (_) {
      return false;
    }
  }

  function insertQuote(text) {
    var quote = String(text || '');
    if (!quote) return Promise.resolve({ ok: false, inserted: false });

    var input =
      doc &&
      doc.querySelector(
        '[aria-label="Message input"], [data-agy-original-aria-label="Message input"], [contenteditable="true"][role="textbox"], textarea[aria-label*="Message" i]'
      );

    if (input) {
      try {
        if (typeof input.focus === 'function') input.focus();
        var tag = (input.tagName || '').toUpperCase();
        if (tag === 'TEXTAREA' || tag === 'INPUT') {
          var prev = input.value || '';
          input.value = prev ? prev + '\n' + quote : quote;
          input.dispatchEvent(new global.Event('input', { bubbles: true }));
          showToast(t('已插入引用到输入框', 'Quote inserted'));
          return Promise.resolve({ ok: true, inserted: true, method: 'textarea', strategy: 'textarea' });
        }

        collapseSelectionToEnd(input);
        if (tryPasteInsert(input, quote)) {
          showToast(t('已插入引用到输入框', 'Quote inserted'));
          return Promise.resolve({ ok: true, inserted: true, method: 'paste', strategy: 'paste' });
        }
        var ok = typeof doc.execCommand === 'function' ? doc.execCommand('insertText', false, quote) : false;
        if (ok) {
          showToast(t('已插入引用到输入框', 'Quote inserted'));
          return Promise.resolve({ ok: true, inserted: true, method: 'editor', strategy: 'editor' });
        }
      } catch (_) {
      }
    }

    return copyToClipboard(quote).then(function (copied) {
      showToast(
        copied
          ? t('已复制引用到剪贴板，请直接粘贴', 'Quote copied — press Cmd/Ctrl+V to paste')
          : t('无法插入引用', 'Unable to insert quote')
      );
      return {
        ok: copied,
        inserted: false,
        copied: copied,
        method: 'clipboard',
        strategy: 'clipboard',
      };
    });
  }

  function normalizeCanvasColor(raw) {
    if (typeof raw !== 'string') return '';
    var cleaned = raw.replace(/\0/g, '').trim().replace(/^#+/, '').toLowerCase();
    var candidate = cleaned.indexOf('color/') === 0 ? cleaned.slice(6) : cleaned;
    return Object.prototype.hasOwnProperty.call(COLOR_HEX, candidate) ? candidate : '';
  }

  function extractSnippetColor(snippet) {
    if (!snippet || typeof snippet !== 'object') return '';
    var direct = normalizeCanvasColor(snippet.color);
    if (direct) return direct;
    if (Array.isArray(snippet.tags)) {
      for (var i = 0; i < snippet.tags.length; i += 1) {
        var tag = snippet.tags[i];
        if (typeof tag === 'string') {
          var lowered = tag.trim().replace(/^#+/, '').toLowerCase();
          if (lowered.indexOf('color/') === 0) {
            var fromTag = normalizeCanvasColor(lowered);
            if (fromTag) return fromTag;
          }
        }
      }
    }
    return '';
  }

  function normalizeCanvasSettings(raw, fallback) {
    var baseSrc =
      fallback && typeof fallback === 'object' && !Array.isArray(fallback)
        ? fallback
        : DEFAULT_CANVAS_SETTINGS;
    var baseColor =
      normalizeCanvasColor(baseSrc.defaultColor) || DEFAULT_CANVAS_SETTINGS.defaultColor;
    var base = {
      canvasButtonsEnabled:
        typeof baseSrc.canvasButtonsEnabled === 'boolean' ? baseSrc.canvasButtonsEnabled : false,
      showOnUser:
        typeof baseSrc.showOnUser === 'boolean'
          ? baseSrc.showOnUser
          : DEFAULT_CANVAS_SETTINGS.showOnUser,
      showOnAssistant:
        typeof baseSrc.showOnAssistant === 'boolean'
          ? baseSrc.showOnAssistant
          : DEFAULT_CANVAS_SETTINGS.showOnAssistant,
      defaultColor: baseColor,
    };
    if (!raw || typeof raw !== 'object' || Array.isArray(raw)) {
      return base;
    }
    return {
      canvasButtonsEnabled:
        typeof raw.canvasButtonsEnabled === 'boolean'
          ? raw.canvasButtonsEnabled
          : base.canvasButtonsEnabled,
      showOnUser: typeof raw.showOnUser === 'boolean' ? raw.showOnUser : base.showOnUser,
      showOnAssistant:
        typeof raw.showOnAssistant === 'boolean' ? raw.showOnAssistant : base.showOnAssistant,
      defaultColor: normalizeCanvasColor(raw.defaultColor) || base.defaultColor,
    };
  }

  function nodeContains(container, target) {
    if (!container || !target) return false;
    if (container === target) return true;
    if (typeof container.contains === 'function') {
      try {
        return Boolean(container.contains(target));
      } catch (_) {
      }
    }
    for (var cur = target; cur; cur = cur.parentElement) {
      if (cur === container) return true;
    }
    return false;
  }

  function closePopover() {
    if (typeof canvasState.popoverCleanup === 'function') {
      var cleanup = canvasState.popoverCleanup;
      canvasState.popoverCleanup = null;
      try {
        cleanup();
      } catch (_) {
      }
    }
    if (canvasState.popover && typeof canvasState.popover.remove === 'function') {
      try {
        canvasState.popover.remove();
      } catch (_) {
      }
    }
    canvasState.popover = null;
    canvasState.popoverSnippetId = '';
    canvasState.popoverAnchorBtn = null;
  }

  function removeAllCanvasButtons() {
    closePopover();
    if (!doc || typeof doc.querySelectorAll !== 'function') return;
    var btns = doc.querySelectorAll('[data-coding-rewind-btn]');
    for (var i = 0; i < btns.length; i += 1) {
      if (btns[i] && typeof btns[i].remove === 'function') {
        try {
          btns[i].remove();
        } catch (_) {
        }
      }
    }
    var containers = doc.querySelectorAll('[data-coding-rewind-inline-actions]');
    for (var j = 0; j < containers.length; j += 1) {
      if (containers[j] && typeof containers[j].remove === 'function') {
        try {
          containers[j].remove();
        } catch (_) {
        }
      }
    }
  }

  function upsertCanvasSnippet(snippet) {
    if (!snippet || typeof snippet !== 'object' || !snippet.id) return;
    var id = String(snippet.id);
    var updated = false;
    var next = [];
    for (var i = 0; i < canvasState.snippets.length; i += 1) {
      var item = canvasState.snippets[i];
      if (item && String(item.id) === id) {
        var merged = Object.assign({}, item, snippet);
        if (!merged.verbatimText && item.verbatimText) merged.verbatimText = item.verbatimText;
        if (!merged.messageAnchor && item.messageAnchor) merged.messageAnchor = item.messageAnchor;
        if (
          Object.prototype.hasOwnProperty.call(snippet, 'color') &&
          !Array.isArray(snippet.tags) &&
          Array.isArray(merged.tags)
        ) {
          var cleanTags = merged.tags.filter(function (tag) {
            var lowered = String(tag || '').trim().replace(/^#+/, '').toLowerCase();
            return lowered !== 'color' && lowered.indexOf('color/') !== 0;
          });
          var nc = normalizeCanvasColor(snippet.color);
          if (nc) cleanTags.push('color/' + nc);
          merged.tags = cleanTags;
        }
        next.push(merged);
        updated = true;
      } else {
        next.push(item);
      }
    }
    if (!updated) next.push(snippet);
    canvasState.snippets = next;
  }

  function updateLocalSnippetColor(snippetId, color) {
    var id = String(snippetId || '');
    var nextColor = color ? normalizeCanvasColor(color) : '';
    canvasState.snippets = canvasState.snippets.map(function (item) {
      if (!item || String(item.id) !== id) return item;
      var copy = Object.assign({}, item);
      copy.color = nextColor || null;
      if (Array.isArray(copy.tags)) {
        var filtered = copy.tags.filter(function (tag) {
          var lowered = String(tag || '').trim().replace(/^#+/, '').toLowerCase();
          return lowered !== 'color' && lowered.indexOf('color/') !== 0;
        });
        if (nextColor) filtered.push('color/' + nextColor);
        copy.tags = filtered;
      }
      return copy;
    });
  }

  function removeLocalSnippet(snippetId) {
    var id = String(snippetId || '');
    canvasState.snippets = canvasState.snippets.filter(function (item) {
      return !item || String(item.id) !== id;
    });
  }

  function snippetRoleCompatible(snippet, role) {
    var sRole =
      snippet &&
      snippet.messageAnchor &&
      typeof snippet.messageAnchor.role === 'string'
        ? snippet.messageAnchor.role.trim().toLowerCase()
        : '';
    return !sRole || !role || sRole === role;
  }

  function findMatchingSnippet(anchor) {
    if (!anchor || !Array.isArray(canvasState.snippets) || canvasState.snippets.length === 0) {
      return null;
    }
    if (anchor.stepIndex != null) {
      for (var i = 0; i < canvasState.snippets.length; i += 1) {
        var s1 = canvasState.snippets[i];
        if (!s1 || !snippetRoleCompatible(s1, anchor.role)) continue;
        var sStep =
          s1.messageAnchor && typeof s1.messageAnchor.stepIndex === 'number'
            ? s1.messageAnchor.stepIndex
            : null;
        if (sStep !== null && sStep === anchor.stepIndex) {
          return s1;
        }
      }
    }
    if (anchor.fingerprint) {
      for (var j = 0; j < canvasState.snippets.length; j += 1) {
        var s2 = canvasState.snippets[j];
        if (!s2 || !snippetRoleCompatible(s2, anchor.role)) continue;
        var sFp = normalizeFingerprint(s2.verbatimText || '');
        if (sFp && isStrongFingerprintMatch(sFp, anchor.fingerprint)) {
          return s2;
        }
      }
    }
    if (anchor.normalizedText) {
      for (var k = 0; k < canvasState.snippets.length; k += 1) {
        var s3 = canvasState.snippets[k];
        if (!s3 || !snippetRoleCompatible(s3, anchor.role)) continue;
        var sNorm = normalizeWhitespace(s3.verbatimText || '');
        if (!sNorm) continue;
        if (sNorm === anchor.normalizedText) {
          return s3;
        }
        if (
          sNorm.length >= 16 &&
          anchor.normalizedText.length >= 16 &&
          (anchor.normalizedText.indexOf(sNorm) !== -1 ||
            sNorm.indexOf(anchor.normalizedText) !== -1)
        ) {
          return s3;
        }
      }
    }
    return null;
  }

  function findAssistantBarInRoot(root) {
    if (!root || typeof root.querySelectorAll !== 'function') return null;
    var primary = root.querySelectorAll('[aria-label="Bad response"], [aria-label="Good response"]');
    for (var i = 0; i < primary.length; i += 1) {
      var btn = primary[i];
      if (!btn || isInsideIgnoredUi(btn)) continue;
      if (btn.parentElement && !isInsideIgnoredUi(btn.parentElement)) {
        return btn.parentElement;
      }
    }
    var copies = root.querySelectorAll('[aria-label="Copy"]');
    for (var j = 0; j < copies.length; j += 1) {
      var copyBtn = copies[j];
      if (!copyBtn || isInsideIgnoredUi(copyBtn)) continue;
      if (typeof copyBtn.closest === 'function' && copyBtn.closest('pre')) continue;
      if (copyBtn.parentElement && !isInsideIgnoredUi(copyBtn.parentElement)) {
        return copyBtn.parentElement;
      }
    }
    return null;
  }

  function findNativeActionBar(domNode, role) {
    if (!domNode || typeof domNode.querySelectorAll !== 'function') return null;
    if (role === 'user') {
      var inside = domNode.querySelectorAll('[data-testid="user-message-actions"]');
      for (var i = 0; i < inside.length; i += 1) {
        if (!isInsideIgnoredUi(inside[i])) return inside[i];
      }
      var parent = domNode.parentElement;
      if (parent && typeof parent.querySelectorAll === 'function' && !isInsideIgnoredUi(parent)) {
        var siblingUsers = parent.querySelectorAll('[data-testid="user-input-step"]');
        if (siblingUsers.length <= 1) {
          var siblingBars = parent.querySelectorAll('[data-testid="user-message-actions"]');
          for (var j = 0; j < siblingBars.length; j += 1) {
            if (!isInsideIgnoredUi(siblingBars[j])) return siblingBars[j];
          }
        }
      }
      return null;
    }
    var directBar = findAssistantBarInRoot(domNode);
    if (directBar) return directBar;
    var aParent = domNode.parentElement;
    if (aParent && typeof aParent.querySelectorAll === 'function' && !isInsideIgnoredUi(aParent)) {
      var siblingAgents = aParent.querySelectorAll('[data-testid="agent-response"]');
      if (siblingAgents.length <= 1) {
        return findAssistantBarInRoot(aParent);
      }
    }
    return null;
  }

  function buildBookmarkSvg(isSaved, colorHex) {
    var svg =
      typeof doc.createElementNS === 'function'
        ? doc.createElementNS(SVG_NS, 'svg')
        : doc.createElement('svg');
    svg.setAttribute('viewBox', '0 0 24 24');
    svg.setAttribute('width', '15');
    svg.setAttribute('height', '15');
    svg.setAttribute('aria-hidden', 'true');
    svg.setAttribute('fill', isSaved ? colorHex : 'none');
    svg.setAttribute('stroke', isSaved ? colorHex : 'currentColor');
    svg.setAttribute('stroke-width', '1.9');
    svg.setAttribute('stroke-linecap', 'round');
    svg.setAttribute('stroke-linejoin', 'round');
    var pathEl =
      typeof doc.createElementNS === 'function'
        ? doc.createElementNS(SVG_NS, 'path')
        : doc.createElement('path');
    pathEl.setAttribute('d', 'M6 3h12a1 1 0 0 1 1 1v17l-7-4-7 4V4a1 1 0 0 1 1-1z');
    svg.appendChild(pathEl);
    return svg;
  }

  function updateMessageButton(btn, matched) {
    var snippetColor = matched ? extractSnippetColor(matched) : '';
    var sig =
      (matched ? '1:' + String(matched.id || '') + ':' + snippetColor : '0') +
      ':' +
      (canvasState.readOnly ? 'ro' : 'rw');
    if (btn.dataset && btn.dataset.crSig === sig) {
      return;
    }
    var colorHex = matched
      ? snippetColor
        ? COLOR_HEX[snippetColor]
        : DEFAULT_SAVED_COLOR_HEX
      : '';
    btn.className = 'coding-rewind-msg-btn' + (matched ? ' coding-rewind-msg-btn-saved' : '');
    btn.setAttribute('data-coding-rewind-btn', '1');
    btn.setAttribute('data-coding-rewind-root', '1');
    var label = matched
      ? t('已收藏到 Coding Rewind（点击改色或取消）', 'Saved to Coding Rewind (click to change color or remove)')
      : t('收藏到 Coding Rewind', 'Stash to Coding Rewind');
    btn.setAttribute('aria-label', label);
    btn.setAttribute('title', label);
    if (matched) {
      btn.setAttribute('data-coding-rewind-saved', '1');
      btn.setAttribute('data-coding-rewind-color', snippetColor);
      btn.style.color = colorHex;
    } else {
      btn.removeAttribute('data-coding-rewind-saved');
      btn.removeAttribute('data-coding-rewind-color');
      btn.style.color = '';
    }
    btn.textContent = '';
    btn.appendChild(buildBookmarkSvg(Boolean(matched), colorHex));
    if (btn.dataset) {
      btn.dataset.crSig = sig;
    }
  }

  function openColorPopover(anchorBtn, snippet) {
    if (disposed || !doc || !doc.body || !snippet || !snippet.id) return;
    closePopover();

    var currentColor = extractSnippetColor(snippet);
    var popover = doc.createElement('div');
    popover.className = 'coding-rewind-popover';
    popover.setAttribute('data-coding-rewind-root', '1');
    popover.setAttribute('data-coding-rewind-popover', '1');
    popover.setAttribute('role', 'dialog');

    var dotsRow = doc.createElement('div');
    dotsRow.className = 'coding-rewind-popover-dots';

    COLOR_ORDER.forEach(function (colorName) {
      var dotBtn = doc.createElement('button');
      dotBtn.type = 'button';
      dotBtn.className =
        'coding-rewind-color-dot' + (currentColor === colorName ? ' coding-rewind-color-dot-active' : '');
      dotBtn.setAttribute('data-coding-rewind-color-opt', colorName);
      dotBtn.setAttribute('aria-label', colorName);
      dotBtn.setAttribute('title', colorName);
      dotBtn.style.backgroundColor = COLOR_HEX[colorName];
      dotBtn.addEventListener('click', function (ev) {
        if (ev && typeof ev.stopPropagation === 'function') ev.stopPropagation();
        if (ev && typeof ev.preventDefault === 'function') ev.preventDefault();
        if (canvasState.readOnly) {
          showToast(t('只读模式已开启', 'Read-only mode enabled'));
          closePopover();
          return;
        }
        callHost('snippets.setColor', { id: snippet.id, color: colorName }).then(
          function (res) {
            if (disposed) return;
            if (res && res.snippet && res.snippet.id) {
              upsertCanvasSnippet(res.snippet);
            } else {
              updateLocalSnippetColor(snippet.id, colorName);
            }
            closePopover();
            syncCanvasButtons();
            showToast(t('已更新色标', 'Color updated'));
          },
          function (err) {
            if (disposed) return;
            showToast((err && err.message) || t('更新色标失败', 'Failed to update color'));
          }
        );
      });
      dotsRow.appendChild(dotBtn);
    });

    var clearBtn = doc.createElement('button');
    clearBtn.type = 'button';
    clearBtn.className =
      'coding-rewind-color-dot coding-rewind-color-clear' +
      (!currentColor ? ' coding-rewind-color-dot-active' : '');
    clearBtn.setAttribute('data-coding-rewind-color-clear', '1');
    clearBtn.setAttribute('aria-label', t('清除色标', 'Clear color'));
    clearBtn.setAttribute('title', t('清除色标', 'Clear color'));
    clearBtn.textContent = '×';
    clearBtn.addEventListener('click', function (ev) {
      if (ev && typeof ev.stopPropagation === 'function') ev.stopPropagation();
      if (ev && typeof ev.preventDefault === 'function') ev.preventDefault();
      if (canvasState.readOnly) {
        showToast(t('只读模式已开启', 'Read-only mode enabled'));
        closePopover();
        return;
      }
      callHost('snippets.setColor', { id: snippet.id, color: null }).then(
        function (res) {
          if (disposed) return;
          if (res && res.snippet && res.snippet.id) {
            upsertCanvasSnippet(res.snippet);
          } else {
            updateLocalSnippetColor(snippet.id, null);
          }
          closePopover();
          syncCanvasButtons();
          showToast(t('已清除色标', 'Color cleared'));
        },
        function (err) {
          if (disposed) return;
          showToast((err && err.message) || t('清除色标失败', 'Failed to clear color'));
        }
      );
    });
    dotsRow.appendChild(clearBtn);
    popover.appendChild(dotsRow);

    var divider = doc.createElement('div');
    divider.className = 'coding-rewind-popover-divider';
    popover.appendChild(divider);

    var removeBtn = doc.createElement('button');
    removeBtn.type = 'button';
    removeBtn.className = 'coding-rewind-popover-remove';
    removeBtn.setAttribute('data-coding-rewind-remove', '1');
    removeBtn.textContent = t('取消收藏', 'Remove');
    removeBtn.addEventListener('click', function (ev) {
      if (ev && typeof ev.stopPropagation === 'function') ev.stopPropagation();
      if (ev && typeof ev.preventDefault === 'function') ev.preventDefault();
      if (canvasState.readOnly) {
        showToast(t('只读模式已开启', 'Read-only mode enabled'));
        closePopover();
        return;
      }
      callHost('snippets.delete', { id: snippet.id }).then(
        function () {
          if (disposed) return;
          removeLocalSnippet(snippet.id);
          closePopover();
          syncCanvasButtons();
          showToast(t('已取消收藏', 'Removed from Coding Rewind'));
        },
        function (err) {
          if (disposed) return;
          showToast((err && err.message) || t('取消收藏失败', 'Failed to remove'));
        }
      );
    });
    popover.appendChild(removeBtn);

    var rect =
      anchorBtn && typeof anchorBtn.getBoundingClientRect === 'function'
        ? anchorBtn.getBoundingClientRect()
        : { top: 80, left: 80, bottom: 104, right: 104, width: 24, height: 24 };
    var vw = typeof win.innerWidth === 'number' && win.innerWidth > 0 ? win.innerWidth : 1024;
    var vh = typeof win.innerHeight === 'number' && win.innerHeight > 0 ? win.innerHeight : 768;
    var estWidth = 224;
    var estHeight = 42;
    var left = Math.max(8, Math.min(vw - estWidth - 8, Math.round(rect.left || 0)));
    var top =
      (rect.top || 0) > estHeight + 14
        ? Math.round((rect.top || 0) - estHeight - 6)
        : Math.round((rect.bottom || 0) + 6);
    top = Math.max(8, Math.min(vh - estHeight - 8, top));
    popover.style.left = left + 'px';
    popover.style.top = top + 'px';

    doc.body.appendChild(popover);
    canvasState.popover = popover;
    canvasState.popoverSnippetId = String(snippet.id);
    canvasState.popoverAnchorBtn = anchorBtn;

    var onOutsideMouseDown = function (ev) {
      var target = ev && ev.target;
      if (nodeContains(popover, target) || nodeContains(anchorBtn, target)) return;
      closePopover();
    };
    var onKeyDown = function (ev) {
      if (ev && (ev.key === 'Escape' || ev.key === 'Esc')) {
        closePopover();
      }
    };

    if (typeof doc.addEventListener === 'function') {
      doc.addEventListener('mousedown', onOutsideMouseDown, true);
      doc.addEventListener('keydown', onKeyDown, true);
    }
    if (win && win !== doc && typeof win.addEventListener === 'function') {
      win.addEventListener('keydown', onKeyDown, true);
    }

    canvasState.popoverCleanup = function () {
      if (typeof doc.removeEventListener === 'function') {
        try {
          doc.removeEventListener('mousedown', onOutsideMouseDown, true);
          doc.removeEventListener('keydown', onKeyDown, true);
        } catch (_) {
        }
      }
      if (win && win !== doc && typeof win.removeEventListener === 'function') {
        try {
          win.removeEventListener('keydown', onKeyDown, true);
        } catch (_) {
        }
      }
    };
  }

  function handleMessageButtonClick(btn, ev) {
    if (ev && typeof ev.stopPropagation === 'function') ev.stopPropagation();
    if (ev && typeof ev.preventDefault === 'function') ev.preventDefault();
    if (disposed || !btn || !btn._crState) return;
    if (canvasState.readOnly) {
      showToast(t('只读模式已开启', 'Read-only mode enabled'));
      return;
    }

    var info = btn._crState;
    if (info.matched) {
      if (canvasState.popover && canvasState.popoverSnippetId === String(info.matched.id)) {
        closePopover();
      } else {
        openColorPopover(btn, info.matched);
      }
      return;
    }

    closePopover();
    if (canvasState.busyNodes && canvasState.busyNodes.has(info.el)) return;
    var anchor = extractMessageAnchor(info.el, info.role, info.domIndex);
    var conv = getActiveConversation();
    if (!anchor.fullText) {
      showToast(t('无法提取消息内容', 'Unable to extract message text'));
      return;
    }
    if (!conv.conversationId) {
      showToast(t('请先打开具体会话后再收藏', 'Open a conversation before stashing'));
      return;
    }

    if (canvasState.busyNodes) canvasState.busyNodes.add(info.el);
    var payload = {
      conversationId: conv.conversationId,
      conversationTitle: conv.conversationTitle,
      text: anchor.fullText,
      role: info.role,
      color: canvasState.settings.defaultColor,
    };
    if (anchor.stepIndex != null) payload.stepIndex = anchor.stepIndex;
    if (anchor.turnIndex != null) payload.turnIndex = anchor.turnIndex;

    callHost('snippets.stash', payload).then(
      function (res) {
        if (canvasState.busyNodes) canvasState.busyNodes.delete(info.el);
        if (disposed) return;
        if (res && res.snippet) {
          upsertCanvasSnippet(res.snippet);
        }
        syncCanvasButtons();
        showToast(t('已暂存到 Coding Rewind', 'Stashed to Coding Rewind'));
      },
      function (err) {
        if (canvasState.busyNodes) canvasState.busyNodes.delete(info.el);
        if (disposed) return;
        showToast((err && err.message) || t('暂存失败', 'Failed to stash'));
      }
    );
  }

  function createMessageButton() {
    var btn = doc.createElement('button');
    btn.type = 'button';
    btn.className = 'coding-rewind-msg-btn';
    btn.setAttribute('data-coding-rewind-btn', '1');
    btn.setAttribute('data-coding-rewind-root', '1');
    btn.addEventListener('click', function (ev) {
      handleMessageButtonClick(btn, ev);
    });
    return btn;
  }

  function removeBtnsIn(container, keepBtn) {
    if (!container || typeof container.querySelectorAll !== 'function') return;
    var found = container.querySelectorAll('[data-coding-rewind-btn]');
    for (var i = 0; i < found.length; i += 1) {
      if (found[i] !== keepBtn && typeof found[i].remove === 'function') {
        try {
          found[i].remove();
        } catch (_) {
        }
      }
    }
  }

  function syncCanvasButtons() {
    if (disposed || !doc || !doc.body) return;
    if (!canvasState.settings.canvasButtonsEnabled) {
      removeAllCanvasButtons();
      return;
    }

    var nodes = collectMessageNodes();
    var activeBtns = new Set();

    for (var i = 0; i < nodes.length; i += 1) {
      var item = nodes[i];
      var allowed =
        item.role === 'user'
          ? canvasState.settings.showOnUser
          : canvasState.settings.showOnAssistant;
      var nativeBar = findNativeActionBar(item.el, item.role);
      var fallbacks =
        typeof item.el.querySelectorAll === 'function'
          ? item.el.querySelectorAll('[data-coding-rewind-inline-actions]')
          : [];

      if (!allowed) {
        for (var f = 0; f < fallbacks.length; f += 1) {
          if (typeof fallbacks[f].remove === 'function') fallbacks[f].remove();
        }
        removeBtnsIn(item.el, null);
        if (nativeBar) removeBtnsIn(nativeBar, null);
        continue;
      }

      var targetBar = null;
      if (nativeBar) {
        for (var k = 0; k < fallbacks.length; k += 1) {
          if (typeof fallbacks[k].remove === 'function') fallbacks[k].remove();
        }
        targetBar = nativeBar;
      } else {
        if (fallbacks.length > 0) {
          targetBar = fallbacks[0];
          for (var e = 1; e < fallbacks.length; e += 1) {
            if (typeof fallbacks[e].remove === 'function') fallbacks[e].remove();
          }
        } else {
          targetBar = doc.createElement('div');
          targetBar.className = 'coding-rewind-inline-actions';
          targetBar.setAttribute('data-coding-rewind-inline-actions', '1');
          targetBar.setAttribute('data-coding-rewind-root', '1');
          item.el.appendChild(targetBar);
        }
      }

      var existingInTarget =
        typeof targetBar.querySelectorAll === 'function'
          ? targetBar.querySelectorAll('[data-coding-rewind-btn]')
          : [];
      var btn = existingInTarget.length > 0 ? existingInTarget[0] : null;
      for (var d = 1; d < existingInTarget.length; d += 1) {
        if (typeof existingInTarget[d].remove === 'function') existingInTarget[d].remove();
      }
      if (!btn) {
        btn = createMessageButton();
        targetBar.appendChild(btn);
      }
      removeBtnsIn(item.el, btn);

      var matched = findMatchingSnippet(item.anchor);
      btn._crState = {
        el: item.el,
        role: item.role,
        domIndex: item.domIndex,
        matched: matched,
      };
      updateMessageButton(btn, matched);
      activeBtns.add(btn);
    }

    if (typeof doc.querySelectorAll === 'function') {
      var allBtns = doc.querySelectorAll('[data-coding-rewind-btn]');
      for (var b = 0; b < allBtns.length; b += 1) {
        if (!activeBtns.has(allBtns[b]) && typeof allBtns[b].remove === 'function') {
          try {
            allBtns[b].remove();
          } catch (_) {
          }
        }
      }
    }

    if (
      canvasState.popover &&
      canvasState.popoverAnchorBtn &&
      (!canvasState.popoverAnchorBtn.isConnected || !activeBtns.has(canvasState.popoverAnchorBtn))
    ) {
      closePopover();
    }
  }

  function refreshCanvasSnippets() {
    if (
      disposed ||
      !canvasState.settings.canvasButtonsEnabled ||
      typeof global.__codingRewindHost !== 'function'
    ) {
      return Promise.resolve();
    }
    var conv = getActiveConversation();
    return callHost('snippets.list', { conversationId: conv.conversationId }).then(
      function (res) {
        if (disposed) return;
        if (res && Array.isArray(res.snippets)) {
          canvasState.snippets = res.snippets;
        }
        if (canvasState.popover && canvasState.popoverSnippetId) {
          var stillExists = canvasState.snippets.some(function (s) {
            return s && String(s.id) === canvasState.popoverSnippetId;
          });
          if (!stillExists) closePopover();
        }
        syncCanvasButtons();
      },
      function () {
      }
    );
  }

  function initCanvasFromHost() {
    if (disposed || typeof global.__codingRewindHost !== 'function') {
      return Promise.resolve();
    }
    var conv = getActiveConversation();
    canvasState.lastConvId = conv.conversationId;
    return callHost('init', { conversationId: conv.conversationId }).then(
      function (res) {
        if (disposed) return;
        if (res && typeof res === 'object') {
          if (res.settings) {
            canvasState.settings = normalizeCanvasSettings(res.settings, DEFAULT_CANVAS_SETTINGS);
          }
          if (typeof res.readOnly === 'boolean') {
            canvasState.readOnly = res.readOnly;
          }
          if (Array.isArray(res.snippets)) {
            canvasState.snippets = res.snippets;
          }
        }
        if (canvasState.settings.canvasButtonsEnabled) {
          syncCanvasButtons();
        } else {
          removeAllCanvasButtons();
        }
      },
      function () {
      }
    );
  }

  function onHostEvent(eventName, payload) {
    if (disposed) return;
    if (eventName === 'settings.changed') {
      canvasState.settings = normalizeCanvasSettings(payload, canvasState.settings);
      if (!canvasState.settings.canvasButtonsEnabled) {
        removeAllCanvasButtons();
      } else {
        syncCanvasButtons();
        refreshCanvasSnippets();
      }
      return;
    }
    if (eventName === 'snippets.changed') {
      if (canvasState.settings.canvasButtonsEnabled) {
        refreshCanvasSnippets();
      }
    }
  }

  global.__codingRewindOnEvent = onHostEvent;

  function injectStyles() {
    if (!doc || !doc.head) return;
    var existing = doc.getElementById(STYLE_ID);
    if (existing) existing.remove();

    var style = doc.createElement('style');
    style.id = STYLE_ID;
    style.textContent = [
      '@keyframes coding-rewind-pulse {',
      '  0% { box-shadow: 0 0 0 0 rgba(59,130,246,0.55); background-color: rgba(59,130,246,0.14); }',
      '  50% { box-shadow: 0 0 0 6px rgba(59,130,246,0.25); background-color: rgba(59,130,246,0.09); }',
      '  100% { box-shadow: 0 0 0 0 rgba(59,130,246,0); background-color: transparent; }',
      '}',
      '.coding-rewind-highlight {',
      '  border-radius: 10px !important;',
      '  outline: 2px solid rgba(59,130,246,0.8) !important;',
      '  animation: coding-rewind-pulse 1.8s ease-out !important;',
      '}',
      '.coding-rewind-inline-actions {',
      '  display: inline-flex; align-items: center; gap: 4px; margin-top: 4px;',
      '}',
      '.coding-rewind-msg-btn {',
      '  display: inline-flex; align-items: center; justify-content: center;',
      '  width: 26px; height: 26px; padding: 0; border: none; border-radius: 6px;',
      '  background: transparent; color: var(--muted-foreground, #94a3b8); cursor: pointer;',
      '  transition: background-color .14s ease, color .14s ease, transform .12s ease;',
      '}',
      '.coding-rewind-msg-btn:hover {',
      '  background: rgba(148,163,184,0.16); color: var(--foreground, #f4f4f5);',
      '}',
      '.coding-rewind-msg-btn-saved {',
      '  opacity: 1;',
      '}',
      '.coding-rewind-popover {',
      '  position: fixed; z-index: 2147483008; display: inline-flex; align-items: center; gap: 8px;',
      '  padding: 6px 10px; border-radius: 999px;',
      '  background: var(--card, #1c1c22); color: var(--foreground, #f4f4f5);',
      '  border: 1px solid var(--border, rgba(148,163,184,0.32));',
      '  box-shadow: 0 10px 28px rgba(0,0,0,0.35);',
      '}',
      '.coding-rewind-popover-dots { display: inline-flex; align-items: center; gap: 6px; }',
      '.coding-rewind-color-dot {',
      '  width: 16px; height: 16px; padding: 0; border-radius: 999px;',
      '  border: 2px solid transparent; cursor: pointer;',
      '  display: inline-flex; align-items: center; justify-content: center;',
      '  font-size: 11px; line-height: 1; font-weight: 700;',
      '}',
      '.coding-rewind-color-clear {',
      '  background: transparent; color: var(--muted-foreground, #94a3b8);',
      '  border: 1px dashed rgba(148,163,184,0.6);',
      '}',
      '.coding-rewind-color-dot-active {',
      '  box-shadow: 0 0 0 2px var(--card, #1c1c22), 0 0 0 3.5px var(--foreground, #f4f4f5);',
      '}',
      '.coding-rewind-popover-divider {',
      '  width: 1px; height: 16px; background: rgba(148,163,184,0.3);',
      '}',
      '.coding-rewind-popover-remove {',
      '  padding: 2px 8px; border: none; border-radius: 999px; background: transparent;',
      '  color: #f43f5e; font-size: 12px; font-weight: 600; cursor: pointer; white-space: nowrap;',
      '}',
      '.coding-rewind-popover-remove:hover { background: rgba(244,63,94,0.14); }',
      '.coding-rewind-toast {',
      '  position: fixed; left: 50%; bottom: 26px; z-index: 2147483010;',
      '  transform: translate(-50%, 10px); opacity: 0; pointer-events: none;',
      '  padding: 8px 14px; border-radius: 999px; font-size: 12.5px; font-weight: 500;',
      '  background: var(--card, #1c1c22); color: var(--foreground, #f4f4f5);',
      '  border: 1px solid var(--border, rgba(148,163,184,0.3));',
      '  box-shadow: 0 8px 24px rgba(0,0,0,0.3); transition: opacity .18s ease, transform .18s ease;',
      '}',
      '.coding-rewind-toast-visible { opacity: 1; transform: translate(-50%, 0); }',
    ].join('\n');
    doc.head.appendChild(style);
  }

  function scheduleScan() {
    if (scanScheduled || disposed) return;
    scanScheduled = true;
    scheduleTimeout(function () {
      scanScheduled = false;
      if (disposed) return;
      var href = (global.location && global.location.href) || '';
      if (href !== state.lastUrl) {
        state.lastUrl = href;
        closePopover();
        var nextConv = getActiveConversation();
        if (nextConv.conversationId !== canvasState.lastConvId) {
          canvasState.lastConvId = nextConv.conversationId;
          initCanvasFromHost();
        }
      }
      checkPendingJump();
      if (canvasState.settings.canvasButtonsEnabled) {
        syncCanvasButtons();
      }
    }, 80);
  }

  function setupObservers() {
    if (doc && doc.body && typeof global.MutationObserver === 'function') {
      var mo = new global.MutationObserver(function (mutations) {
        for (var i = 0; i < mutations.length; i += 1) {
          if (isInsideIgnoredUi(mutations[i].target)) continue;
          scheduleScan();
          break;
        }
      });
      mo.observe(doc.body, { childList: true, subtree: true });
      observers.push(mo);
    }
    addListener(win, 'popstate', scheduleScan);
  }

  function dispose() {
    if (disposed) return;
    disposed = true;
    state.active = false;
    state.pendingJump = null;

    if (global.__codingRewindOnEvent === onHostEvent) {
      delete global.__codingRewindOnEvent;
    }

    if (pendingDomReadyHandler && doc && typeof doc.removeEventListener === 'function') {
      try {
        doc.removeEventListener('DOMContentLoaded', pendingDomReadyHandler);
      } catch (_) {
      }
      pendingDomReadyHandler = null;
    }

    for (var i = 0; i < observers.length; i += 1) {
      try {
        observers[i].disconnect();
      } catch (_) {
      }
    }
    observers = [];

    for (var j = 0; j < listeners.length; j += 1) {
      var l = listeners[j];
      try {
        l.target.removeEventListener(l.type, l.handler, l.options);
      } catch (_) {
      }
    }
    listeners = [];

    timers.forEach(function (id) {
      clearTimeout(id);
    });
    timers.clear();

    pendingRpc.forEach(function (entry) {
      clearTimeout(entry.timer);
      entry.reject(new Error('coding-rewind disposed'));
    });
    pendingRpc.clear();

    cancelActiveScrollLock();
    activeJumpToken += 1;
    removeAllCanvasButtons();

    if (toastEl && toastEl.remove) {
      try {
        toastEl.remove();
      } catch (_) {
      }
    }
    toastEl = null;

    if (doc) {
      var style = doc.getElementById(STYLE_ID);
      if (style && style.remove) style.remove();
    }
  }

  function boot() {
    if (disposed || booted) return;
    if (!doc || !doc.head || !doc.body) return;
    booted = true;
    state.lastUrl = (global.location && global.location.href) || '';
    injectStyles();
    setupObservers();
    initCanvasFromHost();
  }

  if (doc && (doc.readyState === 'loading' || !doc.head || !doc.body)) {
    pendingDomReadyHandler = function onDomReady() {
      if (doc && typeof doc.removeEventListener === 'function' && pendingDomReadyHandler) {
        doc.removeEventListener('DOMContentLoaded', pendingDomReadyHandler);
      }
      pendingDomReadyHandler = null;
      if (!disposed) boot();
    };
    if (typeof doc.addEventListener === 'function') {
      doc.addEventListener('DOMContentLoaded', pendingDomReadyHandler);
    }
  } else {
    boot();
  }

  var publicApi = {
    version: VERSION,
    active: true,
    jumpToSnippet: jumpToSnippet,
    insertQuote: insertQuote,
    getActiveConversation: getActiveConversation,
    callHost: callHost,
    syncCanvasButtons: syncCanvasButtons,
    getCanvasState: function () {
      return {
        settings: Object.assign({}, canvasState.settings),
        readOnly: canvasState.readOnly,
        snippets: canvasState.snippets.slice(),
        popoverOpen: Boolean(canvasState.popover),
      };
    },
    dispose: dispose,
    _helpers: {
      normalizeWhitespace: normalizeWhitespace,
      normalizeFingerprint: normalizeFingerprint,
      stripMarkdownSyntax: stripMarkdownSyntax,
      fnv1aHash: fnv1aHash,
      extractMessageText: extractMessageText,
      extractMessageAnchor: extractMessageAnchor,
      locateMessageInDom: locateMessageInDom,
      findTurnIndexForStep: findTurnIndexForStep,
    },
  };

  Object.defineProperty(publicApi, 'status', {
    enumerable: true,
    configurable: true,
    get: function () {
      var conv = getActiveConversation();
      return {
        healthy: !disposed && state.active && booted,
        conversationId: conv.conversationId,
        conversationTitle: conv.conversationTitle,
      };
    },
  });

  global.__codingRewind = publicApi;
})(typeof globalThis !== 'undefined' ? globalThis : window);
