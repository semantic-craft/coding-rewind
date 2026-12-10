// SPDX-License-Identifier: MIT
(function codingRewindCoreBootstrap(global) {
  'use strict';

  var VERSION =
    (global.__CODING_REWIND_BOOTSTRAP__ && global.__CODING_REWIND_BOOTSTRAP__.version) ||
    '0.10.0';
  var STYLE_ID = 'coding-rewind-style';
  var HIGHLIGHT_MS = 1800;
  var PENDING_JUMP_TTL_MS = 12000;
  var RPC_TIMEOUT_MS = 8000;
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

  var CORE_STYLES = [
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

  var rpcSeq = 0;
  var pendingRpc = new Map();
  var observers = [];
  var listeners = [];
  var timers = new Set();
  var extensions = [];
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
  var pendingJumpPollTimer = null;

  function cancelPendingJumpPoll() {
    if (pendingJumpPollTimer !== null) {
      clearScheduledTimeout(pendingJumpPollTimer);
      pendingJumpPollTimer = null;
    }
  }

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
    var hadCorrection = false;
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
      if (
        now - lockStart >= MAX_LOCK_MS ||
        (hadCorrection && now - lastCorrectionAt >= QUIET_RELEASE_MS)
      ) {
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
          hadCorrection = true;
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
    var expectedConvId =
      (target && typeof target.sessionId === 'string' && target.sessionId.trim()) ||
      (target && typeof target.conversationId === 'string' && target.conversationId.trim()) ||
      '';
    return new Promise(function (resolve) {
      function attempt() {
        if (disposed || token !== activeJumpToken) {
          resolve(null);
          return;
        }
        if (expectedConvId && expectedConvId !== 'local') {
          var activeConv = getActiveConversation();
          if (activeConv.conversationId && activeConv.conversationId !== expectedConvId) {
            resolve(null);
            return;
          }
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

  function executeSameConversationJump(target, token) {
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
        return { ok: false, jumped: false, reason: 'not_found', triedVirtual: true };
      });
    }

    return Promise.resolve({ ok: false, jumped: false, reason: 'not_found' });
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
      activeJumpToken += 1;
      cancelActiveScrollLock();
      cancelPendingJumpPoll();
      state.pendingJumpBusy = false;
      state.pendingJump = {
        target: Object.assign({}, target, { sessionId: targetConvId }),
        expiresAt: Date.now() + PENDING_JUMP_TTL_MS,
        nextAttemptAt: 0,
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

    cancelPendingJumpPoll();
    state.pendingJump = null;
    state.pendingJumpBusy = false;
    activeJumpToken += 1;
    var token = activeJumpToken;
    cancelActiveScrollLock();
    stopNativeAutoScroll();
    return executeSameConversationJump(target, token);
  }

  function schedulePendingJumpPoll() {
    cancelPendingJumpPoll();
    if (!state.pendingJump || disposed) return;
    pendingJumpPollTimer = scheduleTimeout(function () {
      pendingJumpPollTimer = null;
      if (!state.pendingJump || disposed) return;
      checkPendingJump();
      if (state.pendingJump) {
        schedulePendingJumpPoll();
      }
    }, 250);
  }

  function checkPendingJump() {
    if (!state.pendingJump || state.pendingJumpBusy) return;
    var now = Date.now();
    if (now > state.pendingJump.expiresAt) {
      state.pendingJump = null;
      cancelPendingJumpPoll();
      return;
    }
    if (now < state.pendingJump.nextAttemptAt) return;
    var targetConvId =
      state.pendingJump.target.sessionId || state.pendingJump.target.conversationId || '';
    var conv = getActiveConversation();
    if (targetConvId && conv.conversationId !== targetConvId) return;

    var nodes = collectMessageNodes();
    if (nodes.length === 0) return;

    var currentPending = state.pendingJump;
    var target = currentPending.target;
    state.pendingJumpBusy = true;
    activeJumpToken += 1;
    var token = activeJumpToken;
    cancelActiveScrollLock();
    stopNativeAutoScroll();
    executeSameConversationJump(target, token).then(
      function (res) {
        if (state.pendingJump !== currentPending) return;
        state.pendingJumpBusy = false;
        if (res && res.jumped) {
          state.pendingJump = null;
          cancelPendingJumpPoll();
        } else if (res && res.triedVirtual) {
          state.pendingJump = null;
          cancelPendingJumpPoll();
        } else {
          currentPending.nextAttemptAt = Date.now() + 200;
        }
      },
      function () {
        if (state.pendingJump !== currentPending) return;
        state.pendingJumpBusy = false;
        currentPending.nextAttemptAt = Date.now() + 200;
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

  function injectStyles() {
    if (!doc || !doc.head) return;
    var existing = doc.getElementById(STYLE_ID);
    if (existing) existing.remove();

    var cssParts = [CORE_STYLES];
    for (var i = 0; i < extensions.length; i += 1) {
      if (extensions[i] && typeof extensions[i].styles === 'string' && extensions[i].styles) {
        cssParts.push(extensions[i].styles);
      }
    }

    var style = doc.createElement('style');
    style.id = STYLE_ID;
    style.textContent = cssParts.join('\n');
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
        for (var i = 0; i < extensions.length; i += 1) {
          if (extensions[i] && typeof extensions[i].onUrlChange === 'function') {
            try {
              extensions[i].onUrlChange(href);
            } catch (_) {
            }
          }
        }
      }
      checkPendingJump();
      for (var j = 0; j < extensions.length; j += 1) {
        if (extensions[j] && typeof extensions[j].onScan === 'function') {
          try {
            extensions[j].onScan();
          } catch (_) {
          }
        }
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

  function registerExtension(ext) {
    if (disposed || !ext || typeof ext !== 'object') return;
    extensions.push(ext);
    if (booted) {
      if (typeof ext.styles === 'string' && ext.styles) {
        injectStyles();
      }
      if (typeof ext.onBoot === 'function') {
        try {
          ext.onBoot();
        } catch (_) {
        }
      }
    }
  }

  function dispose() {
    if (disposed) return;
    disposed = true;
    state.active = false;
    state.pendingJump = null;
    state.pendingJumpBusy = false;
    cancelPendingJumpPoll();

    var exts = extensions.slice();
    extensions = [];
    for (var e = 0; e < exts.length; e += 1) {
      if (exts[e] && typeof exts[e].onDispose === 'function') {
        try {
          exts[e].onDispose();
        } catch (_) {
        }
      }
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

    if (global.__codingRewindCore === coreApi) {
      delete global.__codingRewindCore;
    }
  }

  function boot() {
    if (disposed || booted) return;
    if (!doc || !doc.head || !doc.body) return;
    booted = true;
    state.lastUrl = (global.location && global.location.href) || '';
    injectStyles();
    setupObservers();
    for (var i = 0; i < extensions.length; i += 1) {
      if (extensions[i] && typeof extensions[i].onBoot === 'function') {
        try {
          extensions[i].onBoot();
        } catch (_) {
        }
      }
    }
  }

  var publicApi = {
    version: VERSION,
    active: true,
    jumpToSnippet: jumpToSnippet,
    insertQuote: insertQuote,
    getActiveConversation: getActiveConversation,
    callHost: callHost,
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

  var coreApi = {
    doc: doc,
    win: win,
    publicApi: publicApi,
    COLOR_ORDER: COLOR_ORDER,
    COLOR_HEX: COLOR_HEX,
    DEFAULT_SAVED_COLOR_HEX: DEFAULT_SAVED_COLOR_HEX,
    DEFAULT_CANVAS_SETTINGS: DEFAULT_CANVAS_SETTINGS,
    isDisposed: function () {
      return disposed;
    },
    isBooted: function () {
      return booted;
    },
    normalizeWhitespace: normalizeWhitespace,
    normalizeFingerprint: normalizeFingerprint,
    stripMarkdownSyntax: stripMarkdownSyntax,
    isStrongFingerprintMatch: isStrongFingerprintMatch,
    isZh: isZh,
    t: t,
    addListener: addListener,
    scheduleTimeout: scheduleTimeout,
    clearScheduledTimeout: clearScheduledTimeout,
    isInsideIgnoredUi: isInsideIgnoredUi,
    showToast: showToast,
    callHost: callHost,
    getActiveConversation: getActiveConversation,
    extractMessageAnchor: extractMessageAnchor,
    collectMessageNodes: collectMessageNodes,
    registerExtension: registerExtension,
  };

  global.__codingRewind = publicApi;
  global.__codingRewindCore = coreApi;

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
})(typeof globalThis !== 'undefined' ? globalThis : window);
