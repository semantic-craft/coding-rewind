// SPDX-License-Identifier: MIT
(function codingRewindCanvasOverlay(global) {
  'use strict';

  var core = global.__codingRewindCore;
  if (!core || core.isDisposed()) return;

  var doc = core.doc;
  var win = core.win;
  var SVG_NS = 'http://www.w3.org/2000/svg';
  var COLOR_ORDER = core.COLOR_ORDER;
  var COLOR_HEX = core.COLOR_HEX;
  var DEFAULT_SAVED_COLOR_HEX = core.DEFAULT_SAVED_COLOR_HEX;
  var DEFAULT_CANVAS_SETTINGS = core.DEFAULT_CANVAS_SETTINGS;
  var normalizeWhitespace = core.normalizeWhitespace;
  var normalizeFingerprint = core.normalizeFingerprint;
  var isStrongFingerprintMatch = core.isStrongFingerprintMatch;
  var t = core.t;
  var isInsideIgnoredUi = core.isInsideIgnoredUi;
  var showToast = core.showToast;
  var callHost = core.callHost;
  var getActiveConversation = core.getActiveConversation;
  var extractMessageAnchor = core.extractMessageAnchor;
  var collectMessageNodes = core.collectMessageNodes;
  var isDisposed = core.isDisposed;

  var COLOR_LABELS = {
    amber: { zh: '琥珀', en: 'Amber' },
    blue: { zh: '蓝色', en: 'Blue' },
    green: { zh: '绿色', en: 'Green' },
    purple: { zh: '紫色', en: 'Purple' },
    rose: { zh: '玫红', en: 'Rose' },
  };

  function getColorLabel(colorName) {
    var entry = COLOR_LABELS[colorName];
    if (!entry) return colorName;
    return t(entry.zh, entry.en);
  }

  var CANVAS_STYLES = [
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
  ].join('\n');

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
    var primary = root.querySelectorAll(
      '[aria-label="Bad response"], [aria-label="Good response"], [data-agy-original-aria-label="Bad response"], [data-agy-original-aria-label="Good response"]'
    );
    for (var i = 0; i < primary.length; i += 1) {
      var btn = primary[i];
      if (!btn || isInsideIgnoredUi(btn)) continue;
      if (btn.parentElement && !isInsideIgnoredUi(btn.parentElement)) {
        return btn.parentElement;
      }
    }
    var copies = root.querySelectorAll('[aria-label="Copy"], [data-agy-original-aria-label="Copy"]');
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
    if (isDisposed() || !doc || !doc.body || !snippet || !snippet.id) return;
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
      var colorLabel = getColorLabel(colorName);
      dotBtn.type = 'button';
      dotBtn.className =
        'coding-rewind-color-dot' + (currentColor === colorName ? ' coding-rewind-color-dot-active' : '');
      dotBtn.setAttribute('data-coding-rewind-color-opt', colorName);
      dotBtn.setAttribute('aria-label', colorLabel);
      dotBtn.setAttribute('title', colorLabel);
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
            if (isDisposed()) return;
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
            if (isDisposed()) return;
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
          if (isDisposed()) return;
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
          if (isDisposed()) return;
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
          if (isDisposed()) return;
          removeLocalSnippet(snippet.id);
          closePopover();
          syncCanvasButtons();
          showToast(t('已取消收藏', 'Removed from Coding Rewind'));
        },
        function (err) {
          if (isDisposed()) return;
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
    if (isDisposed() || !btn || !btn._crState) return;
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
        if (isDisposed()) return;
        if (res && res.snippet) {
          upsertCanvasSnippet(res.snippet);
        }
        syncCanvasButtons();
        showToast(t('已暂存到 Coding Rewind', 'Stashed to Coding Rewind'));
      },
      function (err) {
        if (canvasState.busyNodes) canvasState.busyNodes.delete(info.el);
        if (isDisposed()) return;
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
    if (isDisposed() || !doc || !doc.body) return;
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
      isDisposed() ||
      !canvasState.settings.canvasButtonsEnabled ||
      typeof global.__codingRewindHost !== 'function'
    ) {
      return Promise.resolve();
    }
    var conv = getActiveConversation();
    return callHost('snippets.list', { conversationId: conv.conversationId }).then(
      function (res) {
        if (isDisposed()) return;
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
    if (isDisposed() || typeof global.__codingRewindHost !== 'function') {
      return Promise.resolve();
    }
    var conv = getActiveConversation();
    canvasState.lastConvId = conv.conversationId;
    return callHost('init', { conversationId: conv.conversationId }).then(
      function (res) {
        if (isDisposed()) return;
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
    if (isDisposed()) return;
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

  function getCanvasState() {
    return {
      settings: Object.assign({}, canvasState.settings),
      readOnly: canvasState.readOnly,
      snippets: canvasState.snippets.slice(),
      popoverOpen: Boolean(canvasState.popover),
    };
  }

  global.__codingRewindOnEvent = onHostEvent;
  core.publicApi.syncCanvasButtons = syncCanvasButtons;
  core.publicApi.getCanvasState = getCanvasState;

  core.registerExtension({
    styles: CANVAS_STYLES,
    onBoot: initCanvasFromHost,
    onUrlChange: function () {
      closePopover();
      var nextConv = getActiveConversation();
      if (nextConv.conversationId !== canvasState.lastConvId) {
        canvasState.lastConvId = nextConv.conversationId;
        initCanvasFromHost();
      }
    },
    onScan: function () {
      if (canvasState.settings.canvasButtonsEnabled) {
        syncCanvasButtons();
      }
    },
    onDispose: function () {
      if (global.__codingRewindOnEvent === onHostEvent) {
        delete global.__codingRewindOnEvent;
      }
      removeAllCanvasButtons();
    },
  });
})(typeof globalThis !== 'undefined' ? globalThis : window);
