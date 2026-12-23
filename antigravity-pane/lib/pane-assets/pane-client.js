// SPDX-License-Identifier: MIT
(function (global) {
  'use strict';

  var H = global.__codingRewindPaneHelpers;
  if (!H) return;

  var STANDARD_SOURCES = H.STANDARD_SOURCES;
  var COLOR_ORDER = H.COLOR_ORDER;
  var COLOR_HEX = H.COLOR_HEX;
  var I18N = H.I18N;
  var loadSavedLang = H.loadSavedLang;
  var saveLang = H.saveLang;
  var normalizeColor = H.normalizeColor;
  var extractSnippetColor = H.extractSnippetColor;
  var colorDisplayName = H.colorDisplayName;
  var extractPlaceTags = H.extractPlaceTags;
  var extractEditableCustomTags = H.extractEditableCustomTags;
  var parseCustomTagsText = H.parseCustomTagsText;
  var placeTagOfRecord = H.placeTagOfRecord;
  var extractAnchor = H.extractAnchor;
  var compareByPosition = H.compareByPosition;
  var compareByCreatedAtDesc = H.compareByCreatedAtDesc;
  var formatTime = H.formatTime;
  var resolveEffectiveWindowMode = H.resolveEffectiveWindowMode;
  var buildFilterQueryStringFrom = H.buildFilterQueryString;
  var detectSidecarCapabilities = H.detectSidecarCapabilities;
  var extractSessionIdFromSnippet = H.extractSessionIdFromSnippet;
  var matchWorkspaceToPlace = H.matchWorkspaceToPlace;
  var buildArtifactCommentPayload = H.buildArtifactCommentPayload;
  var invokeSidecarToggleConversation = H.invokeSidecarToggleConversation;
  var invokeSidecarAddArtifactComment = H.invokeSidecarAddArtifactComment;
  var buildEventStreamUrl = H.buildEventStreamUrl;
  var createBoundedIdSet = H.createBoundedIdSet;
  var executePaneAction = H.executePaneAction;
  var createHandoffReceiptPoller = H.createHandoffReceiptPoller;

  var initialLang = loadSavedLang(document.documentElement.lang === 'en' ? 'en' : 'zh-CN');
  document.documentElement.lang = initialLang;

  var state = {
    lang: initialLang,
    scope: 'all',
    windowMode: '72h',
    windowExplicit: false,
    statusFilter: 'active',
    sourceFilter: '',
    placeFilter: '',
    colorFilter: '',
    query: '',
    snippets: [],
    places: [],
    counts: { current: 0, all: 0 },
    health: { cdp: { connected: false }, readOnly: false },
    settings: {
      canvasButtonsEnabled: false,
      showOnUser: true,
      showOnAssistant: true,
      defaultColor: 'amber'
    },
    settingsOpen: false,
    setupOpen: false,
    expandedIds: {},
    detailOpenIds: {},
    detailLoadingIds: {},
    detailsById: {},
    noteDrafts: {},
    editingId: null,
    editDraft: null,
    deletingId: null,
    scopeInitialized: false,
    workspaceUris: [],
    matchedWorkspacePlace: null
  };

  var elReadOnlyBadge = document.getElementById('readOnlyBadge');
  var elStatusBadge = document.getElementById('statusBadge');
  var elStatusText = document.getElementById('statusText');
  var elSettingsBtn = document.getElementById('settingsBtn');
  var elLangBtn = document.getElementById('langBtn');
  var elSettingsPanel = document.getElementById('settingsPanel');
  var elSettingsHeading = document.getElementById('settingsHeading');
  var elSettingCanvasEnabled = document.getElementById('settingCanvasEnabled');
  var elSettingCanvasEnabledLabel = document.getElementById('settingCanvasEnabledLabel');
  var elSettingCanvasHelp = document.getElementById('settingCanvasHelp');
  var elSettingShowUser = document.getElementById('settingShowUser');
  var elSettingShowUserLabel = document.getElementById('settingShowUserLabel');
  var elSettingShowAssistant = document.getElementById('settingShowAssistant');
  var elSettingShowAssistantLabel = document.getElementById('settingShowAssistantLabel');
  var elSettingDefaultColorLabel = document.getElementById('settingDefaultColorLabel');
  var elSettingDefaultColorBar = document.getElementById('settingDefaultColorBar');
  var elSetupCard = document.getElementById('setupCard');
  var elSetupToggle = document.getElementById('setupToggle');
  var elSetupDesc = document.getElementById('setupDesc');
  var elManualCmd = document.getElementById('manualCmd');
  var elCopyCmdBtn = document.getElementById('copyCmdBtn');
  var elTabCurrent = document.getElementById('tabCurrent');
  var elTabAll = document.getElementById('tabAll');
  var elWindowBtn = document.getElementById('windowBtn');
  var elWorkspacePlaceBtn = document.getElementById('workspacePlaceBtn');
  var elSearchInput = document.getElementById('searchInput');
  var elRefreshBtn = document.getElementById('refreshBtn');
  var elPlaceFilter = document.getElementById('placeFilter');
  var elSourceFilter = document.getElementById('sourceFilter');
  var elStatusFilter = document.getElementById('statusFilter');
  var elColorFilterBar = document.getElementById('colorFilterBar');
  var elList = document.getElementById('snippetList');
  var elExportMdBtn = document.getElementById('exportMdBtn');
  var elExportJsonBtn = document.getElementById('exportJsonBtn');
  var elImportJsonBtn = document.getElementById('importJsonBtn');
  var elImportFileInput = document.getElementById('importFileInput');
  var elToast = document.getElementById('toast');
  var toastTimer = null;
  var SEARCH_DEBOUNCE_MS = 180;
  var snippetRequestSeq = 0;
  var metaRequestSeq = 0;
  var foregroundSnippetRequests = 0;
  var backgroundRefreshInFlight = false;
  var newChatSeq = 0;
  var searchDebounceTimer = null;
  var sseRefreshTimer = null;
  var sseRefreshPending = false;
  var pollIntervalId = null;
  var eventSource = null;
  var workspaceUnsubscribe = null;
  var workspaceSyncSeq = 0;
  var handledActionIds = createBoundedIdSet(64);
  var handoffPoller = createHandoffReceiptPoller({
    intervalMs: 250,
    maxAttempts: 128,
    setTimer: setTimeout,
    clearTimer: clearTimeout,
    fetchReceipt: function (requestId) {
      return apiFetch('/api/handoff/' + encodeURIComponent(requestId));
    },
    onSucceeded: function (convId) {
      invokeSidecarToggleConversation(window, convId).then(function (ok) {
        if (ok) showToast(dict().newChatSwitchedOk);
      });
    },
    onTerminalFailure: function () {
      showToast(dict().newChatFailed);
    }
  });

  function getSidecarCaps() {
    return detectSidecarCapabilities(window);
  }

  function renderWorkspacePlaceButton() {
    if (!elWorkspacePlaceBtn) return;
    var m = state.matchedWorkspacePlace;
    if (!m || !m.tag) {
      elWorkspacePlaceBtn.classList.add('hidden');
      elWorkspacePlaceBtn.classList.remove('active');
      elWorkspacePlaceBtn.setAttribute('aria-pressed', 'false');
      elWorkspacePlaceBtn.removeAttribute('data-place-tag');
      return;
    }
    var d = dict();
    var labelName = (m.place && m.place.title) || m.workspaceName || ('#' + m.tag);
    var active = state.placeFilter === m.tag;
    elWorkspacePlaceBtn.textContent = d.workspaceFilterLabel.replace('{name}', labelName);
    elWorkspacePlaceBtn.classList.remove('hidden');
    elWorkspacePlaceBtn.classList.toggle('active', active);
    elWorkspacePlaceBtn.setAttribute('aria-pressed', active ? 'true' : 'false');
    elWorkspacePlaceBtn.setAttribute('data-place-tag', m.tag);
  }

  function recomputeWorkspaceMatch() {
    state.matchedWorkspacePlace = matchWorkspaceToPlace(state.workspaceUris, state.places);
    renderWorkspacePlaceButton();
  }

  function dict() {
    return I18N[state.lang] || I18N['zh-CN'];
  }

  function isReadOnlyMode() {
    return Boolean(state.health && state.health.readOnly);
  }

  function getToken() {
    if (window.__ANTIGRAVITY_SIDECAR_TOKEN__) return String(window.__ANTIGRAVITY_SIDECAR_TOKEN__);
    try {
      return new URLSearchParams(window.location.search).get('token') || '';
    } catch (_) {
      return '';
    }
  }

  function getActiveConversationId() {
    if (state.health && state.health.activeConversationId) {
      return state.health.activeConversationId;
    }
    if (window.sidecar && window.sidecar.conversationId) {
      return String(window.sidecar.conversationId);
    }
    try {
      return new URLSearchParams(window.location.search).get('conversationId') || '';
    } catch (_) {
      return '';
    }
  }

  function apiFetch(path, options) {
    var opts = Object.assign({}, options || {});
    var headers = Object.assign({}, opts.headers || {});
    var token = getToken();
    if (token) headers['X-Sidecar-Token'] = token;
    if (opts.body && !headers['Content-Type']) {
      headers['Content-Type'] = 'application/json';
    }
    opts.headers = headers;
    return fetch(path, opts).then(function (res) {
      return res.json().catch(function () { return {}; }).then(function (data) {
        if (!res.ok) {
          throw new Error(data.error || ('HTTP ' + res.status));
        }
        return data;
      });
    });
  }

  function showToast(msg) {
    elToast.textContent = String(msg || '');
    elToast.classList.add('show');
    if (toastTimer) clearTimeout(toastTimer);
    toastTimer = setTimeout(function () {
      elToast.classList.remove('show');
    }, 2400);
  }

  function copyTextSafe(text) {
    var str = String(text || '');
    if (navigator.clipboard && typeof navigator.clipboard.writeText === 'function') {
      return navigator.clipboard.writeText(str).then(
        function () { return true; },
        function () { return fallbackCopy(str); }
      );
    }
    return Promise.resolve(fallbackCopy(str));
  }

  function fallbackCopy(str) {
    try {
      var ta = document.createElement('textarea');
      ta.value = str;
      ta.style.position = 'fixed';
      ta.style.opacity = '0';
      document.body.appendChild(ta);
      ta.select();
      var ok = document.execCommand('copy');
      ta.remove();
      return Boolean(ok);
    } catch (_) {
      return false;
    }
  }

  function isUserEditing() {
    if (state.editingId !== null || state.deletingId !== null) return true;
    var active = document.activeElement;
    if (!active) return false;
    var tag = String(active.tagName || '').toUpperCase();
    if (tag !== 'INPUT' && tag !== 'TEXTAREA' && tag !== 'SELECT') return false;
    var cur = active;
    while (cur) {
      if (cur === elList) return true;
      cur = cur.parentNode || null;
    }
    return false;
  }

  function buildFilterQueryString(extraParams) {
    return buildFilterQueryStringFrom(state, getActiveConversationId(), extraParams);
  }

  function buildSelectOptionsSig(options) {
    var parts = [];
    for (var i = 0; i < options.length; i += 1) {
      parts.push(String(options[i].value) + '\u0000' + String(options[i].label));
    }
    return parts.join('\u0001');
  }

  function renderSelectOptions(selectEl, options, selectedValue) {
    if (!selectEl) return;
    var sig = buildSelectOptionsSig(options);
    var isFocused = !selectEl._crFlushingBlur && document.activeElement === selectEl;
    if (selectEl.getAttribute('data-cr-opts-sig') === sig) {
      selectEl._crPendingOptions = false;
      if (!isFocused && selectEl.value !== selectedValue) {
        selectEl.value = selectedValue;
      }
      return;
    }
    if (isFocused && selectEl.children && selectEl.children.length > 0) {
      selectEl._crPendingOptions = true;
      if (!selectEl._crBlurBound && typeof selectEl.addEventListener === 'function') {
        selectEl._crBlurBound = true;
        selectEl.addEventListener('blur', function () {
          if (!selectEl._crPendingOptions) return;
          selectEl._crPendingOptions = false;
          selectEl._crFlushingBlur = true;
          try {
            renderFilterOptions();
          } finally {
            selectEl._crFlushingBlur = false;
          }
        });
      }
      return;
    }
    selectEl._crPendingOptions = false;
    selectEl.textContent = '';
    options.forEach(function (opt) {
      var o = document.createElement('option');
      o.value = opt.value;
      o.textContent = opt.label;
      if (opt.value === selectedValue) {
        o.selected = true;
      }
      selectEl.appendChild(o);
    });
    selectEl.setAttribute('data-cr-opts-sig', sig);
    selectEl.value = selectedValue;
  }

  function renderFilterOptions() {
    var d = dict();
    if (elPlaceFilter) {
      var placeOpts = [
        { value: '', label: d.filterAllPlaces },
        { value: '__unplaced__', label: d.filterUnplaced }
      ];
      var seenPlace = {};
      state.places.forEach(function (p) {
        if (p && p.archived) return;
        var tag = placeTagOfRecord(p);
        if (!tag || seenPlace[tag]) return;
        seenPlace[tag] = true;
        var label = p.title ? (p.title + ' (#' + tag + ')') : ('#' + tag);
        placeOpts.push({ value: tag, label: label });
      });
      if (state.placeFilter && state.placeFilter !== '__unplaced__' && !seenPlace[state.placeFilter]) {
        placeOpts.push({ value: state.placeFilter, label: '#' + state.placeFilter });
      }
      renderSelectOptions(elPlaceFilter, placeOpts, state.placeFilter);
    }

    if (elSourceFilter) {
      var sourceOpts = [{ value: '', label: d.filterAllSources }];
      var seenSrc = {};
      STANDARD_SOURCES.forEach(function (s) {
        seenSrc[s] = true;
        sourceOpts.push({ value: s, label: s });
      });
      state.snippets.forEach(function (item) {
        var sp = item && typeof item.sourcePlatform === 'string' ? item.sourcePlatform.trim() : '';
        if (sp && !seenSrc[sp]) {
          seenSrc[sp] = true;
          sourceOpts.push({ value: sp, label: sp });
        }
      });
      if (state.sourceFilter && !seenSrc[state.sourceFilter]) {
        sourceOpts.push({ value: state.sourceFilter, label: state.sourceFilter });
      }
      renderSelectOptions(elSourceFilter, sourceOpts, state.sourceFilter);
    }

    if (elStatusFilter) {
      var statusOpts = [
        { value: 'active', label: d.filterStatusActive },
        { value: 'pending', label: d.filterStatusPending },
        { value: 'ready', label: d.filterStatusReady },
        { value: 'synthesized', label: d.filterStatusSynth },
        { value: 'all', label: d.filterStatusAll }
      ];
      renderSelectOptions(elStatusFilter, statusOpts, state.statusFilter);
    }
  }

  function saveSettingsPatch(patch) {
    return apiFetch('/api/settings', {
      method: 'POST',
      body: JSON.stringify(patch)
    }).then(function (res) {
      if (res && res.settings && typeof res.settings === 'object') {
        state.settings = {
          canvasButtonsEnabled: Boolean(res.settings.canvasButtonsEnabled),
          showOnUser: res.settings.showOnUser !== false,
          showOnAssistant: res.settings.showOnAssistant !== false,
          defaultColor: normalizeColor(res.settings.defaultColor) || 'amber'
        };
      }
      renderSettingsPanel();
      showToast(dict().settingsSaved);
    }).catch(function (err) {
      renderSettingsPanel();
      showToast(err && err.message ? err.message : 'Error');
    });
  }

  function renderColorFilterBar() {
    if (!elColorFilterBar) return;
    var colorFilterSig = state.lang + ':' + state.colorFilter;
    if (elColorFilterBar.getAttribute('data-cr-sig') === colorFilterSig) return;
    var d = dict();
    elColorFilterBar.textContent = '';
    var lbl = document.createElement('span');
    lbl.className = 'color-filter-label';
    lbl.textContent = d.colorFilterLabel;
    elColorFilterBar.appendChild(lbl);

    var dots = document.createElement('div');
    dots.className = 'color-dots';
    COLOR_ORDER.forEach(function (c) {
      var btn = document.createElement('button');
      btn.type = 'button';
      var active = state.colorFilter === c;
      btn.className = 'color-dot-btn' + (active ? ' active' : '');
      btn.setAttribute('data-color-filter', c);
      btn.setAttribute('aria-pressed', active ? 'true' : 'false');
      var cname = colorDisplayName(c, d);
      btn.setAttribute('aria-label', cname);
      btn.setAttribute('title', cname);
      btn.style.backgroundColor = COLOR_HEX[c];
      btn.addEventListener('click', function () {
        state.colorFilter = state.colorFilter === c ? '' : c;
        renderColorFilterBar();
        clearSearchDebounce();
        loadSnippetsOnly();
      });
      dots.appendChild(btn);
    });
    if (state.colorFilter) {
      var clearBtn = document.createElement('button');
      clearBtn.type = 'button';
      clearBtn.className = 'color-dot-btn color-dot-clear';
      clearBtn.setAttribute('data-color-filter-clear', '1');
      clearBtn.textContent = d.colorNone;
      clearBtn.addEventListener('click', function () {
        state.colorFilter = '';
        renderColorFilterBar();
        clearSearchDebounce();
        loadSnippetsOnly();
      });
      dots.appendChild(clearBtn);
    }
    elColorFilterBar.appendChild(dots);
    elColorFilterBar.setAttribute('data-cr-sig', colorFilterSig);
  }

  function renderSettingsPanel() {
    var d = dict();
    if (elSettingsBtn) {
      elSettingsBtn.textContent = d.settings;
      elSettingsBtn.setAttribute('aria-expanded', state.settingsOpen ? 'true' : 'false');
    }
    if (!elSettingsPanel) return;
    elSettingsPanel.classList.toggle('hidden', !state.settingsOpen);
    if (elSettingsHeading) elSettingsHeading.textContent = d.settingsHeading;
    if (elSettingCanvasEnabledLabel) elSettingCanvasEnabledLabel.textContent = d.settingCanvasEnabled;
    if (elSettingCanvasHelp) elSettingCanvasHelp.textContent = d.settingCanvasHelp;
    if (elSettingShowUserLabel) elSettingShowUserLabel.textContent = d.settingShowUser;
    if (elSettingShowAssistantLabel) elSettingShowAssistantLabel.textContent = d.settingShowAssistant;
    if (elSettingDefaultColorLabel) elSettingDefaultColorLabel.textContent = d.settingDefaultColor;
    if (elSettingCanvasEnabled) {
      elSettingCanvasEnabled.checked = Boolean(state.settings.canvasButtonsEnabled);
    }
    if (elSettingShowUser) {
      elSettingShowUser.checked = state.settings.showOnUser !== false;
    }
    if (elSettingShowAssistant) {
      elSettingShowAssistant.checked = state.settings.showOnAssistant !== false;
    }
    if (elSettingDefaultColorBar) {
      var defaultColorSig = state.lang + ':' + state.settings.defaultColor;
      if (elSettingDefaultColorBar.getAttribute('data-cr-sig') !== defaultColorSig) {
        elSettingDefaultColorBar.textContent = '';
        COLOR_ORDER.forEach(function (c) {
          var btn = document.createElement('button');
          btn.type = 'button';
          var active = state.settings.defaultColor === c;
          btn.className = 'color-dot-btn' + (active ? ' active' : '');
          btn.setAttribute('data-setting-default-color', c);
          btn.setAttribute('aria-pressed', active ? 'true' : 'false');
          var cname = colorDisplayName(c, d);
          btn.setAttribute('aria-label', cname);
          btn.setAttribute('title', cname);
          btn.style.backgroundColor = COLOR_HEX[c];
          btn.addEventListener('click', function () {
            state.settings.defaultColor = c;
            renderSettingsPanel();
            saveSettingsPatch({ defaultColor: c });
          });
          elSettingDefaultColorBar.appendChild(btn);
        });
        elSettingDefaultColorBar.setAttribute('data-cr-sig', defaultColorSig);
      }
    }
  }

  function syncSetupCardCopy(d, useSidecarCopy) {
    elSetupToggle.textContent = state.setupOpen
      ? (useSidecarCopy ? d.sidecarSetupToggleOpen : d.setupToggleOpen)
      : (useSidecarCopy ? d.sidecarSetupToggleClosed : d.setupToggleClosed);
    elSetupToggle.setAttribute('aria-expanded', state.setupOpen ? 'true' : 'false');
    elSetupDesc.textContent = useSidecarCopy ? d.sidecarSetupDesc : d.setupDesc;
  }

  function renderLabels() {
    var d = dict();
    var cdpConnected = Boolean(state.health && state.health.cdp && state.health.cdp.connected);
    var sidecarCaps = getSidecarCaps();
    elLangBtn.textContent = d.langSwitch;
    syncSetupCardCopy(d, !cdpConnected && sidecarCaps.hasOfficialUi);
    elCopyCmdBtn.textContent = d.copyCmd;
    var currentCount = Number(state.counts && state.counts.current) || 0;
    var allCount = Number(state.counts && state.counts.all) || 0;
    elTabCurrent.textContent = d.tabCurrent + ' (' + currentCount + ')';
    elTabAll.textContent = d.tabAll + ' (' + allCount + ')';
    elWindowBtn.textContent = resolveEffectiveWindowMode(state) === 'all' ? d.winAll : d.win72h;
    elSearchInput.placeholder = d.searchPlaceholder;
    elSearchInput.setAttribute('aria-label', d.ariaSearchInput);
    if (elPlaceFilter) elPlaceFilter.setAttribute('aria-label', d.ariaPlaceFilter);
    if (elSourceFilter) elSourceFilter.setAttribute('aria-label', d.ariaSourceFilter);
    if (elStatusFilter) elStatusFilter.setAttribute('aria-label', d.ariaStatusFilter);
    elRefreshBtn.textContent = d.refresh;
    elTabCurrent.classList.toggle('active', state.scope === 'current');
    elTabAll.classList.toggle('active', state.scope === 'all');
    if (elExportMdBtn) elExportMdBtn.textContent = d.exportMd;
    if (elExportJsonBtn) elExportJsonBtn.textContent = d.exportJson;
    if (elImportJsonBtn) {
      elImportJsonBtn.textContent = d.importJson;
      elImportJsonBtn.disabled = isReadOnlyMode();
    }
    renderWorkspacePlaceButton();
    renderFilterOptions();
    renderColorFilterBar();
    renderSettingsPanel();
  }

  function renderHealth() {
    var d = dict();
    var cdpConnected = Boolean(state.health && state.health.cdp && state.health.cdp.connected);
    var sidecarCaps = getSidecarCaps();
    var useSidecarUi = !cdpConnected && sidecarCaps.hasOfficialUi;
    var ro = isReadOnlyMode();
    if (elReadOnlyBadge) {
      elReadOnlyBadge.textContent = d.readOnly;
      elReadOnlyBadge.classList.toggle('hidden', !ro);
    }
    if (elImportJsonBtn) {
      elImportJsonBtn.disabled = ro;
    }
    elStatusBadge.className = 'status-badge' + (cdpConnected ? ' connected' : (useSidecarUi ? ' sidecar' : ''));
    syncSetupCardCopy(d, useSidecarUi);
    if (cdpConnected) {
      var title = state.health.activeConversationTitle || '';
      elStatusText.textContent = title ? d.connected + ' · ' + title : d.connected;
      elSetupCard.classList.add('hidden');
      elSetupCard.classList.remove('open');
    } else {
      elStatusText.textContent = useSidecarUi ? d.sidecarUi : d.browseOnly;
      elManualCmd.textContent =
        (state.health && state.health.manualCommand) ||
        'open -a Antigravity --args --remote-debugging-port=0';
      elSetupCard.classList.remove('hidden');
      elSetupCard.classList.toggle('open', state.setupOpen);
    }
  }

  function mergeUpdatedSnippet(updated) {
    if (!updated || !updated.id) return;
    var prev = state.detailsById[updated.id];
    var merged = Object.assign({}, updated);
    if (prev && !merged.conversationContext && prev.conversationContext) {
      merged.conversationContext = prev.conversationContext;
    }
    if (
      prev &&
      (!Array.isArray(merged.notes) || merged.notes.length === 0) &&
      Array.isArray(prev.notes) &&
      prev.notes.length > 0
    ) {
      merged.notes = prev.notes;
    }
    state.detailsById[updated.id] = merged;
    state.snippets = state.snippets.map(function (item) {
      return item && item.id === updated.id ? merged : item;
    });
  }

  function findPlaceRecordByTag(tag) {
    for (var i = 0; i < state.places.length; i += 1) {
      if (placeTagOfRecord(state.places[i]) === tag) return state.places[i];
    }
    return null;
  }

  function renderSnippets() {
    var d = dict();
    var ro = isReadOnlyMode();
    elList.textContent = '';
    var hasFilters = Boolean(
      state.query.trim() ||
      state.placeFilter ||
      state.sourceFilter ||
      state.colorFilter ||
      state.statusFilter !== 'active'
    );
    if (!state.snippets || state.snippets.length === 0) {
      var empty = document.createElement('div');
      empty.className = 'empty';
      var et = document.createElement('div');
      et.className = 'empty-title';
      et.textContent = hasFilters ? d.noMatchTitle : d.emptyTitle;
      var ed = document.createElement('div');
      ed.textContent = hasFilters ? d.noMatchDesc : d.emptyDesc;
      empty.appendChild(et);
      empty.appendChild(ed);
      elList.appendChild(empty);
      return;
    }

    var cdpConnected = Boolean(state.health && state.health.cdp && state.health.cdp.connected);
    var sidecarCaps = getSidecarCaps();
    var activePlaces = state.places.filter(function (p) {
      return p && !p.archived && Boolean(placeTagOfRecord(p));
    });
    var items = state.snippets.slice();
    if (state.scope === 'current') {
      items.sort(compareByPosition);
    } else {
      items.sort(compareByCreatedAtDesc);
    }

    items.forEach(function (s) {
      var anchor = extractAnchor(s);
      var cardColor = extractSnippetColor(s);
      var card = document.createElement('article');
      card.className = cardColor ? 'card card-colored' : 'card';
      if (s.id) card.setAttribute('data-snippet-id', String(s.id));
      if (cardColor) {
        card.setAttribute('data-snippet-color', cardColor);
        card.style.borderLeftColor = COLOR_HEX[cardColor];
        card.style.borderLeftWidth = '4px';
      }

      var meta = document.createElement('div');
      meta.className = 'card-meta';

      var statusPill = document.createElement('span');
      var statusClass =
        s.status === 'pending'
          ? 'pill-pending'
          : (s.status === 'synthesized' ? 'pill-synth' : 'pill-ready');
      statusPill.className = 'pill ' + statusClass;
      statusPill.textContent =
        s.status === 'pending'
          ? d.statusPending
          : (s.status === 'synthesized' ? d.statusSynth : d.statusReady);
      meta.appendChild(statusPill);

      if (cardColor) {
        var colorPill = document.createElement('span');
        colorPill.className = 'pill pill-color';
        colorPill.setAttribute('data-color-pill', cardColor);
        var colorDotSm = document.createElement('span');
        colorDotSm.className = 'color-dot-sm';
        colorDotSm.style.backgroundColor = COLOR_HEX[cardColor];
        var colorTxt = document.createElement('span');
        colorTxt.textContent = colorDisplayName(cardColor, d);
        colorPill.appendChild(colorDotSm);
        colorPill.appendChild(colorTxt);
        meta.appendChild(colorPill);
      }

      if (anchor.role) {
        var rolePill = document.createElement('span');
        rolePill.className = 'pill ' + (anchor.role === 'user' ? 'pill-role-user' : 'pill-role-assistant');
        rolePill.setAttribute('data-role-pill', anchor.role);
        rolePill.textContent = anchor.role === 'user' ? d.roleUser : d.roleAssistant;
        meta.appendChild(rolePill);
      }

      if (s.sourcePlatform) {
        var platPill = document.createElement('span');
        platPill.className = 'pill';
        platPill.textContent = s.sourcePlatform;
        meta.appendChild(platPill);
      }

      var timePill = document.createElement('span');
      timePill.className = 'time-pill';
      timePill.textContent = formatTime(s.createdAt);
      meta.appendChild(timePill);
      card.appendChild(meta);

      var titleEl = document.createElement('div');
      titleEl.className = 'card-title';
      titleEl.textContent = s.title || s.sourceTitle || s.id;
      card.appendChild(titleEl);

      if (s.contextSummary || s.sessionTopic) {
        var ctxEl = document.createElement('div');
        ctxEl.className = 'card-ctx';
        ctxEl.textContent = s.contextSummary || s.sessionTopic;
        card.appendChild(ctxEl);
      }

      var expanded = Boolean(state.expandedIds[s.id]);
      var verbEl = document.createElement('div');
      verbEl.className = 'card-verbatim' + (expanded ? ' expanded' : '');
      verbEl.textContent = s.verbatimText || '';
      card.appendChild(verbEl);

      var actions = document.createElement('div');
      actions.className = 'card-actions';

      var sessionId = extractSessionIdFromSnippet(s);
      if (sessionId && (cdpConnected || sidecarCaps.hasToggleConversation)) {
        var jumpBtn = document.createElement('button');
        jumpBtn.type = 'button';
        jumpBtn.className = 'btn btn-primary';
        jumpBtn.setAttribute('data-action', 'jump');
        jumpBtn.textContent = d.jump;
        jumpBtn.addEventListener('click', function () {
          var fallbackToggle = function () {
            return invokeSidecarToggleConversation(window, sessionId).then(function (ok) {
              showToast(ok ? d.jumpedConversationOk : d.jumpFailed);
            });
          };
          if (!cdpConnected) {
            fallbackToggle();
            return;
          }
          var jumpPayload = { id: s.id };
          if (anchor.stepIndex !== undefined) jumpPayload.stepIndex = anchor.stepIndex;
          if (anchor.turnIndex !== undefined) jumpPayload.turnIndex = anchor.turnIndex;
          if (anchor.role !== undefined) jumpPayload.role = anchor.role;
          apiFetch('/api/jump', {
            method: 'POST',
            body: JSON.stringify(jumpPayload)
          }).then(function (res) {
            if (res && res.pending) showToast(d.jumpedPending);
            else if (res && res.ok) showToast(d.jumpedOk);
            else if ((!res || res.unavailable === true) && getSidecarCaps().hasToggleConversation) fallbackToggle();
            else showToast(d.jumpFailed);
          }).catch(function () {
            if (getSidecarCaps().hasToggleConversation) fallbackToggle();
            else showToast(d.jumpFailed);
          });
        });
        actions.appendChild(jumpBtn);
      }

      var quoteBtn = document.createElement('button');
      quoteBtn.type = 'button';
      quoteBtn.className = 'btn';
      quoteBtn.setAttribute('data-action', 'quote');
      quoteBtn.textContent = d.quote;
      quoteBtn.addEventListener('click', function () {
        var fallbackQuote = function (fallbackText) {
          if (getSidecarCaps().hasAddArtifactComment) {
            invokeSidecarAddArtifactComment(window, buildArtifactCommentPayload(s, fallbackText)).then(function (ok) {
              if (ok) {
                showToast(d.quotedCommentOk);
              } else {
                copyTextSafe(fallbackText).then(function (copied) {
                  showToast(copied ? d.quotedCopied : d.copyFailed);
                });
              }
            });
            return;
          }
          copyTextSafe(fallbackText).then(function (ok) {
            showToast(ok ? d.quotedCopied : d.copyFailed);
          });
        };
        if (!cdpConnected && getSidecarCaps().hasAddArtifactComment) {
          fallbackQuote(s.verbatimText || '');
          return;
        }
        apiFetch('/api/insert-quote', {
          method: 'POST',
          body: JSON.stringify({ id: s.id })
        }).then(function (res) {
          if (res && res.ok && res.inserted) {
            showToast(d.quotedOk);
          } else {
            fallbackQuote((res && res.text) || s.verbatimText || '');
          }
        }).catch(function () {
          fallbackQuote(s.verbatimText || '');
        });
      });
      actions.appendChild(quoteBtn);

      var newChatBtn = document.createElement('button');
      newChatBtn.type = 'button';
      newChatBtn.className = 'btn';
      newChatBtn.setAttribute('data-action', 'new-chat');
      newChatBtn.textContent = d.newChat;
      newChatBtn.addEventListener('click', function () {
        var seq = ++newChatSeq;
        handoffPoller.stop();
        apiFetch('/api/new-conversation', {
          method: 'POST',
          body: JSON.stringify({ id: s.id, language: state.lang })
        }).then(function (res) {
          if (seq !== newChatSeq) return;
          showToast(d.newChatOk);
          if (res && typeof res.requestId === 'string' && res.requestId && getSidecarCaps().hasToggleConversation) {
            handoffPoller.start(res.requestId);
          }
        }).catch(function () {
          if (seq !== newChatSeq) return;
          showToast(d.newChatFailed);
        });
      });
      actions.appendChild(newChatBtn);

      var copyBtn = document.createElement('button');
      copyBtn.type = 'button';
      copyBtn.className = 'btn';
      copyBtn.setAttribute('data-action', 'copy');
      copyBtn.textContent = d.copyVerbatim;
      copyBtn.addEventListener('click', function () {
        copyTextSafe(s.verbatimText || '').then(function (ok) {
          showToast(ok ? d.copied : d.copyFailed);
        });
      });
      actions.appendChild(copyBtn);

      var detailObj = state.detailsById[s.id] || s;
      var noteCount = Array.isArray(detailObj.notes) ? detailObj.notes.length : 0;
      var detailsBtn = document.createElement('button');
      detailsBtn.type = 'button';
      detailsBtn.className = 'btn';
      detailsBtn.setAttribute('data-action', 'details');
      detailsBtn.textContent = noteCount > 0 ? (d.details + ' (' + noteCount + ')') : d.details;
      detailsBtn.addEventListener('click', function () {
        var nextOpen = !state.detailOpenIds[s.id];
        state.detailOpenIds[s.id] = nextOpen;
        if (nextOpen && !state.detailsById[s.id]) {
          state.detailLoadingIds[s.id] = true;
          renderSnippets();
          apiFetch('/api/snippets/' + encodeURIComponent(s.id))
            .then(function (res) {
              if (res && res.snippet) {
                mergeUpdatedSnippet(res.snippet);
              }
            })
            .catch(function (err) {
              showToast(err && err.message ? err.message : 'Error');
            })
            .then(function () {
              delete state.detailLoadingIds[s.id];
              renderSnippets();
            });
        } else {
          renderSnippets();
        }
      });
      actions.appendChild(detailsBtn);

      var editBtn = document.createElement('button');
      editBtn.type = 'button';
      editBtn.className = 'btn';
      editBtn.setAttribute('data-action', 'edit');
      editBtn.textContent = d.edit;
      editBtn.disabled = ro;
      editBtn.addEventListener('click', function () {
        if (isReadOnlyMode()) return;
        if (state.editingId === s.id) {
          state.editingId = null;
          state.editDraft = null;
        } else {
          var initialCustomTags = extractEditableCustomTags(s);
          var initialColor = extractSnippetColor(s);
          state.deletingId = null;
          state.editingId = s.id;
          state.editDraft = {
            title: s.title || '',
            sessionTopic: s.sessionTopic || '',
            contextSummary: s.contextSummary || '',
            keywords: Array.isArray(s.keywords) ? s.keywords.join(', ') : '',
            customTagsText: initialCustomTags.join(' '),
            initialCustomTags: initialCustomTags,
            color: initialColor,
            initialColor: initialColor
          };
        }
        renderSnippets();
      });
      actions.appendChild(editBtn);

      var archiveBtn = document.createElement('button');
      archiveBtn.type = 'button';
      archiveBtn.className = 'btn';
      archiveBtn.setAttribute('data-action', 'toggle-archive');
      var isArchived = s.status === 'synthesized';
      archiveBtn.textContent = isArchived ? d.unarchive : d.archive;
      archiveBtn.disabled = ro;
      archiveBtn.addEventListener('click', function () {
        if (isReadOnlyMode()) return;
        apiFetch('/api/snippets/' + encodeURIComponent(s.id), {
          method: 'PATCH',
          body: JSON.stringify({ archived: !isArchived })
        }).then(function (res) {
          if (res && res.snippet) mergeUpdatedSnippet(res.snippet);
          showToast(isArchived ? d.unarchivedOk : d.archivedOk);
          renderSnippets();
          refreshAfterMutation();
        }).catch(function (err) {
          showToast(err && err.message ? err.message : 'Error');
        });
      });
      actions.appendChild(archiveBtn);

      var deleteBtn = document.createElement('button');
      deleteBtn.type = 'button';
      deleteBtn.className = 'btn';
      deleteBtn.setAttribute('data-action', 'delete');
      deleteBtn.textContent = d.deleteAction;
      deleteBtn.disabled = ro;
      deleteBtn.addEventListener('click', function () {
        if (isReadOnlyMode()) return;
        state.editingId = null;
        state.editDraft = null;
        state.deletingId = state.deletingId === s.id ? null : s.id;
        renderSnippets();
      });
      actions.appendChild(deleteBtn);

      if ((s.verbatimText || '').length > 180) {
        var expandBtn = document.createElement('button');
        expandBtn.type = 'button';
        expandBtn.className = 'btn';
        expandBtn.setAttribute('data-action', 'expand');
        expandBtn.textContent = expanded ? d.collapse : d.expand;
        expandBtn.addEventListener('click', function () {
          state.expandedIds[s.id] = !expanded;
          renderSnippets();
        });
        actions.appendChild(expandBtn);
      }

      card.appendChild(actions);

      var placeTags = extractPlaceTags(s);
      var assignedMap = {};
      placeTags.forEach(function (pt) { assignedMap[pt] = true; });
      var unassignedPlaces = activePlaces.filter(function (p) {
        return !assignedMap[placeTagOfRecord(p)];
      });

      if (placeTags.length > 0 || (!ro && unassignedPlaces.length > 0)) {
        var placesRow = document.createElement('div');
        placesRow.className = 'card-places';

        placeTags.forEach(function (pt) {
          var chip = document.createElement('span');
          chip.className = 'place-chip';
          chip.setAttribute('data-place-chip', pt);
          var rec = findPlaceRecordByTag(pt);
          var chipText = document.createElement('span');
          chipText.textContent = rec && rec.title ? (rec.title + ' · #' + pt) : ('#' + pt);
          chip.appendChild(chipText);
          if (!ro) {
            var rmBtn = document.createElement('button');
            rmBtn.type = 'button';
            rmBtn.className = 'chip-remove';
            rmBtn.setAttribute('data-remove-place', pt);
            rmBtn.textContent = '×';
            rmBtn.addEventListener('click', function () {
              if (isReadOnlyMode()) return;
              apiFetch('/api/snippets/' + encodeURIComponent(s.id), {
                method: 'PATCH',
                body: JSON.stringify({ removeTags: [pt] })
              }).then(function (res) {
                if (res && res.snippet) mergeUpdatedSnippet(res.snippet);
                showToast(d.placeUpdatedOk);
                renderSnippets();
                refreshAfterMutation();
              }).catch(function (err) {
                showToast(err && err.message ? err.message : 'Error');
              });
            });
            chip.appendChild(rmBtn);
          }
          placesRow.appendChild(chip);
        });

        if (!ro && unassignedPlaces.length > 0) {
          var addSelect = document.createElement('select');
          addSelect.className = 'place-add-select';
          addSelect.setAttribute('data-place-add', s.id);
          var placeholderOpt = document.createElement('option');
          placeholderOpt.value = '';
          placeholderOpt.textContent = d.addPlacePlaceholder;
          addSelect.appendChild(placeholderOpt);
          unassignedPlaces.forEach(function (p) {
            var tag = placeTagOfRecord(p);
            var opt = document.createElement('option');
            opt.value = tag;
            opt.textContent = p.title ? (p.title + ' (#' + tag + ')') : ('#' + tag);
            addSelect.appendChild(opt);
          });
          addSelect.addEventListener('change', function () {
            var chosen = addSelect.value;
            if (!chosen || isReadOnlyMode()) return;
            apiFetch('/api/snippets/' + encodeURIComponent(s.id), {
              method: 'PATCH',
              body: JSON.stringify({ addTags: [chosen] })
            }).then(function (res) {
              if (res && res.snippet) mergeUpdatedSnippet(res.snippet);
              showToast(d.placeUpdatedOk);
              renderSnippets();
              refreshAfterMutation();
            }).catch(function (err) {
              showToast(err && err.message ? err.message : 'Error');
            });
          });
          placesRow.appendChild(addSelect);
        }

        card.appendChild(placesRow);
      }

      if (state.deletingId === s.id && !ro) {
        var confirmBar = document.createElement('div');
        confirmBar.className = 'card-confirm-bar';
        confirmBar.setAttribute('data-delete-confirm', s.id);
        var confirmMsg = document.createElement('span');
        confirmMsg.textContent = d.confirmDeletePrompt;
        confirmBar.appendChild(confirmMsg);

        var confirmBtns = document.createElement('div');
        confirmBtns.className = 'confirm-actions';

        var confirmDelBtn = document.createElement('button');
        confirmDelBtn.type = 'button';
        confirmDelBtn.className = 'btn btn-danger';
        confirmDelBtn.setAttribute('data-action', 'confirm-delete');
        confirmDelBtn.textContent = d.confirmDelete;
        confirmDelBtn.addEventListener('click', function () {
          apiFetch('/api/snippets/' + encodeURIComponent(s.id), {
            method: 'DELETE'
          }).then(function () {
            state.deletingId = null;
            delete state.detailsById[s.id];
            delete state.detailOpenIds[s.id];
            state.snippets = state.snippets.filter(function (item) { return !item || item.id !== s.id; });
            showToast(d.deletedOk);
            renderSnippets();
            refreshAfterMutation();
          }).catch(function (err) {
            showToast(err && err.message ? err.message : 'Error');
          });
        });
        confirmBtns.appendChild(confirmDelBtn);

        var cancelDelBtn = document.createElement('button');
        cancelDelBtn.type = 'button';
        cancelDelBtn.className = 'btn';
        cancelDelBtn.setAttribute('data-action', 'cancel-delete');
        cancelDelBtn.textContent = d.cancel;
        cancelDelBtn.addEventListener('click', function () {
          state.deletingId = null;
          renderSnippets();
        });
        confirmBtns.appendChild(cancelDelBtn);

        confirmBar.appendChild(confirmBtns);
        card.appendChild(confirmBar);
      }

      if (state.editingId === s.id && state.editDraft && !ro) {
        var draft = state.editDraft;
        var editPanel = document.createElement('div');
        editPanel.className = 'card-panel';
        editPanel.setAttribute('data-edit-panel', s.id);

        function appendField(labelText, fieldKey, isTextarea) {
          var grp = document.createElement('div');
          grp.className = 'field-group';
          var lbl = document.createElement('label');
          lbl.className = 'field-label';
          lbl.textContent = labelText;
          grp.appendChild(lbl);
          var inp = document.createElement(isTextarea ? 'textarea' : 'input');
          if (!isTextarea) inp.type = 'text';
          inp.className = isTextarea ? 'field-textarea' : 'field-input';
          inp.setAttribute('data-edit-field', fieldKey);
          inp.setAttribute('aria-label', labelText);
          inp.value = draft[fieldKey] || '';
          inp.addEventListener('input', function () {
            draft[fieldKey] = inp.value;
          });
          grp.appendChild(inp);
          editPanel.appendChild(grp);
        }

        appendField(d.fieldTitle, 'title', false);
        appendField(d.fieldSession, 'sessionTopic', false);
        appendField(d.fieldContext, 'contextSummary', true);
        appendField(d.fieldKeywords, 'keywords', false);
        appendField(d.fieldCustomTags, 'customTagsText', false);

        var colorGroup = document.createElement('div');
        colorGroup.className = 'field-group';
        var colorLbl = document.createElement('label');
        colorLbl.className = 'field-label';
        colorLbl.textContent = d.fieldColor;
        colorGroup.appendChild(colorLbl);
        var editColorDots = document.createElement('div');
        editColorDots.className = 'color-dots';
        var editColorBtns = [];
        function syncEditColorBtns() {
          editColorBtns.forEach(function (entry) {
            var isAct = (draft.color || '') === entry.value;
            entry.btn.classList.toggle('active', isAct);
            entry.btn.setAttribute('aria-pressed', isAct ? 'true' : 'false');
          });
        }
        COLOR_ORDER.forEach(function (c) {
          var cBtn = document.createElement('button');
          cBtn.type = 'button';
          cBtn.className = 'color-dot-btn';
          cBtn.setAttribute('data-edit-color', c);
          var cname = colorDisplayName(c, d);
          cBtn.setAttribute('aria-label', cname);
          cBtn.setAttribute('title', cname);
          cBtn.style.backgroundColor = COLOR_HEX[c];
          cBtn.addEventListener('click', function () {
            draft.color = c;
            syncEditColorBtns();
          });
          editColorBtns.push({ value: c, btn: cBtn });
          editColorDots.appendChild(cBtn);
        });
        var clearColorBtn = document.createElement('button');
        clearColorBtn.type = 'button';
        clearColorBtn.className = 'color-dot-btn color-dot-clear';
        clearColorBtn.setAttribute('data-edit-color', '');
        clearColorBtn.textContent = d.colorNone;
        clearColorBtn.addEventListener('click', function () {
          draft.color = '';
          syncEditColorBtns();
        });
        editColorBtns.push({ value: '', btn: clearColorBtn });
        editColorDots.appendChild(clearColorBtn);
        syncEditColorBtns();
        colorGroup.appendChild(editColorDots);
        editPanel.appendChild(colorGroup);

        var editActions = document.createElement('div');
        editActions.className = 'form-actions';

        var cancelEditBtn = document.createElement('button');
        cancelEditBtn.type = 'button';
        cancelEditBtn.className = 'btn';
        cancelEditBtn.setAttribute('data-action', 'cancel-edit');
        cancelEditBtn.textContent = d.cancel;
        cancelEditBtn.addEventListener('click', function () {
          state.editingId = null;
          state.editDraft = null;
          renderSnippets();
        });
        editActions.appendChild(cancelEditBtn);

        var saveEditBtn = document.createElement('button');
        saveEditBtn.type = 'button';
        saveEditBtn.className = 'btn btn-primary';
        saveEditBtn.setAttribute('data-action', 'save-edit');
        saveEditBtn.textContent = d.save;
        saveEditBtn.addEventListener('click', function () {
          var patch = {};
          if (draft.title !== (s.title || '')) {
            patch.title = draft.title;
          }
          if (draft.sessionTopic !== (s.sessionTopic || '')) {
            patch.sessionTopic = draft.sessionTopic;
          }
          if (draft.contextSummary !== (s.contextSummary || '')) {
            patch.contextSummary = draft.contextSummary;
          }
          var nextKeywords = String(draft.keywords || '')
            .split(',')
            .map(function (k) { return k.trim(); })
            .filter(Boolean);
          var origKeywords = Array.isArray(s.keywords) ? s.keywords : [];
          if (JSON.stringify(nextKeywords) !== JSON.stringify(origKeywords)) {
            patch.keywords = nextKeywords;
          }

          var nextCustomTags = parseCustomTagsText(draft.customTagsText);
          var initialCustomTags = Array.isArray(draft.initialCustomTags) ? draft.initialCustomTags : [];
          var initMap = {};
          initialCustomTags.forEach(function (t) { initMap[t.toLowerCase()] = true; });
          var nextMap = {};
          nextCustomTags.forEach(function (t) { nextMap[t.toLowerCase()] = true; });
          var addTags = nextCustomTags.filter(function (t) { return !initMap[t.toLowerCase()]; });
          var removeTags = initialCustomTags.filter(function (t) { return !nextMap[t.toLowerCase()]; });
          if (addTags.length > 0) patch.addTags = addTags;
          if (removeTags.length > 0) patch.removeTags = removeTags;
          if ((draft.color || '') !== (draft.initialColor || '')) {
            patch.color = draft.color ? draft.color : null;
          }

          if (Object.keys(patch).length === 0) {
            state.editingId = null;
            state.editDraft = null;
            renderSnippets();
            return;
          }

          apiFetch('/api/snippets/' + encodeURIComponent(s.id), {
            method: 'PATCH',
            body: JSON.stringify(patch)
          }).then(function (res) {
            if (res && res.snippet) mergeUpdatedSnippet(res.snippet);
            state.editingId = null;
            state.editDraft = null;
            showToast(d.savedOk);
            renderSnippets();
            refreshAfterMutation();
          }).catch(function (err) {
            showToast(err && err.message ? err.message : 'Error');
          });
        });
        editActions.appendChild(saveEditBtn);

        editPanel.appendChild(editActions);
        card.appendChild(editPanel);
      }

      if (state.detailOpenIds[s.id]) {
        var detailPanel = document.createElement('div');
        detailPanel.className = 'card-panel';
        detailPanel.setAttribute('data-details-panel', s.id);

        if (state.detailLoadingIds[s.id]) {
          var loadingEl = document.createElement('div');
          loadingEl.className = 'card-ctx';
          loadingEl.textContent = d.loadingDetails;
          detailPanel.appendChild(loadingEl);
        } else {
          var full = state.detailsById[s.id] || s;
          var cc = full.conversationContext || null;

          var ctxTitle = document.createElement('div');
          ctxTitle.className = 'panel-section-title';
          ctxTitle.textContent = d.contextHeading;
          detailPanel.appendChild(ctxTitle);

          var ctxBlock = document.createElement('div');
          ctxBlock.className = 'ctx-block';
          var hasAnyCtx = false;

          if (cc && cc.sessionOpening) {
            hasAnyCtx = true;
            var openRow = document.createElement('div');
            openRow.className = 'ctx-item';
            var openLbl = document.createElement('span');
            openLbl.className = 'ctx-item-label';
            openLbl.textContent = d.sessionOpeningLabel;
            var openVal = document.createElement('span');
            openVal.textContent = cc.sessionOpening;
            openRow.appendChild(openLbl);
            openRow.appendChild(openVal);
            ctxBlock.appendChild(openRow);
          }
          if (cc && cc.pageLead) {
            hasAnyCtx = true;
            var leadRow = document.createElement('div');
            leadRow.className = 'ctx-item';
            var leadLbl = document.createElement('span');
            leadLbl.className = 'ctx-item-label';
            leadLbl.textContent = d.pageLeadLabel;
            var leadVal = document.createElement('span');
            leadVal.textContent = cc.pageLead;
            leadRow.appendChild(leadLbl);
            leadRow.appendChild(leadVal);
            ctxBlock.appendChild(leadRow);
          }
          if (cc && cc.prompt) {
            hasAnyCtx = true;
            var promptRow = document.createElement('div');
            promptRow.className = 'ctx-item';
            var promptLbl = document.createElement('span');
            promptLbl.className = 'ctx-item-label';
            promptLbl.textContent = d.promptLabel;
            var promptVal = document.createElement('span');
            promptVal.textContent = cc.prompt;
            promptRow.appendChild(promptLbl);
            promptRow.appendChild(promptVal);
            ctxBlock.appendChild(promptRow);
          }
          if (cc && Array.isArray(cc.recentTurns) && cc.recentTurns.length > 0) {
            hasAnyCtx = true;
            var turnsLbl = document.createElement('div');
            turnsLbl.className = 'ctx-item-label';
            turnsLbl.textContent = d.recentTurnsLabel;
            ctxBlock.appendChild(turnsLbl);
            var turnsList = document.createElement('div');
            turnsList.className = 'turn-list';
            cc.recentTurns.forEach(function (turn) {
              var tEl = document.createElement('div');
              tEl.className = 'ctx-item';
              tEl.textContent = (turn.role ? (turn.role + ': ') : '') + (turn.text || '');
              turnsList.appendChild(tEl);
            });
            ctxBlock.appendChild(turnsList);
          }
          if (!hasAnyCtx) {
            var noCtx = document.createElement('div');
            noCtx.className = 'card-ctx';
            noCtx.textContent = d.noContext;
            ctxBlock.appendChild(noCtx);
          }
          detailPanel.appendChild(ctxBlock);

          var notesTitle = document.createElement('div');
          notesTitle.className = 'panel-section-title';
          var notesArr = Array.isArray(full.notes) ? full.notes : [];
          notesTitle.textContent = d.notesHeading + ' (' + notesArr.length + ')';
          detailPanel.appendChild(notesTitle);

          if (notesArr.length === 0) {
            var emptyNote = document.createElement('div');
            emptyNote.className = 'card-ctx';
            emptyNote.textContent = d.noNotes;
            detailPanel.appendChild(emptyNote);
          } else {
            var noteList = document.createElement('div');
            noteList.className = 'note-list';
            notesArr.forEach(function (note) {
              var nEl = document.createElement('div');
              nEl.className = 'note-item';
              var nMeta = document.createElement('div');
              nMeta.className = 'note-meta';
              var nAuthor = document.createElement('span');
              nAuthor.textContent = note.author || 'Note';
              var nTime = document.createElement('span');
              nTime.textContent = formatTime(note.createdAt);
              nMeta.appendChild(nAuthor);
              nMeta.appendChild(nTime);
              var nBody = document.createElement('div');
              nBody.className = 'note-body';
              nBody.textContent = note.content || '';
              nEl.appendChild(nMeta);
              nEl.appendChild(nBody);
              noteList.appendChild(nEl);
            });
            detailPanel.appendChild(noteList);
          }

          var noteInput = document.createElement('textarea');
          noteInput.className = 'field-textarea';
          noteInput.setAttribute('data-note-input', s.id);
          noteInput.placeholder = ro ? d.noteReadOnlyPlaceholder : d.notePlaceholder;
          noteInput.disabled = ro;
          noteInput.value = state.noteDrafts[s.id] || '';
          noteInput.addEventListener('input', function () {
            state.noteDrafts[s.id] = noteInput.value;
          });
          detailPanel.appendChild(noteInput);

          var noteActions = document.createElement('div');
          noteActions.className = 'form-actions';
          var noteSubmitBtn = document.createElement('button');
          noteSubmitBtn.type = 'button';
          noteSubmitBtn.className = 'btn btn-primary';
          noteSubmitBtn.setAttribute('data-action', 'submit-note');
          noteSubmitBtn.textContent = d.addNote;
          noteSubmitBtn.disabled = ro;
          noteSubmitBtn.addEventListener('click', function () {
            if (isReadOnlyMode()) return;
            var text = String(state.noteDrafts[s.id] || noteInput.value || '').trim();
            if (!text) return;
            apiFetch('/api/snippets/' + encodeURIComponent(s.id) + '/notes', {
              method: 'POST',
              body: JSON.stringify({ text: text })
            }).then(function (res) {
              state.noteDrafts[s.id] = '';
              if (res && res.snippet) {
                mergeUpdatedSnippet(res.snippet);
              }
              showToast(d.noteAddedOk);
              renderSnippets();
            }).catch(function (err) {
              showToast(err && err.message ? err.message : 'Error');
            });
          });
          noteActions.appendChild(noteSubmitBtn);
          detailPanel.appendChild(noteActions);
        }

        card.appendChild(detailPanel);
      }

      elList.appendChild(card);
    });
  }

  function triggerExport(format) {
    var d = dict();
    var qs = buildFilterQueryString({ format: format, lang: state.lang });
    var headers = {};
    var token = getToken();
    if (token) headers['X-Sidecar-Token'] = token;
    return fetch('/api/export' + qs, { headers: headers })
      .then(function (res) {
        if (!res.ok) {
          return res.json().catch(function () { return {}; }).then(function (data) {
            throw new Error(data.error || ('HTTP ' + res.status));
          });
        }
        return res.text();
      })
      .then(function (text) {
        var ext = format === 'json' ? 'json' : 'md';
        var mime = format === 'json' ? 'application/json;charset=utf-8' : 'text/markdown;charset=utf-8';
        var filename = 'coding-rewind-export.' + ext;
        if (typeof Blob === 'function' && window.URL && typeof window.URL.createObjectURL === 'function') {
          var blob = new Blob([text], { type: mime });
          var url = window.URL.createObjectURL(blob);
          var link = document.createElement('a');
          link.href = url;
          link.download = filename;
          document.body.appendChild(link);
          link.click();
          link.remove();
          setTimeout(function () {
            try { window.URL.revokeObjectURL(url); } catch (_) {}
          }, 1000);
        }
        showToast(format === 'json' ? d.exportedJsonOk : d.exportedMdOk);
      })
      .catch(function (err) {
        showToast(err && err.message ? err.message : 'Error');
      });
  }

  function handleImportText(rawText) {
    var d = dict();
    var parsed;
    try {
      parsed = JSON.parse(String(rawText || ''));
    } catch (_) {
      showToast(d.importInvalidJson);
      return Promise.resolve();
    }
    return apiFetch('/api/import', {
      method: 'POST',
      body: JSON.stringify(parsed)
    }).then(function (res) {
      var msg = d.importSummary
        .replace('{imported}', String(res.imported || 0))
        .replace('{skipped}', String(res.skipped || 0));
      showToast(msg);
      return refreshAfterMutation();
    }).catch(function (err) {
      showToast(err && err.message ? err.message : 'Error');
    });
  }

  function refreshAfterMutation() {
    if (!eventSource || eventSource.readyState !== 1) return loadAll();
  }

  function clearSearchDebounce() {
    if (searchDebounceTimer !== null) {
      clearTimeout(searchDebounceTimer);
      searchDebounceTimer = null;
    }
  }

  function commitSnippetsResponse(data, isBackground) {
    state.snippets = Array.isArray(data && data.snippets) ? data.snippets : [];
    if (data && typeof data.readOnly === 'boolean') {
      state.health.readOnly = data.readOnly;
    }
    if (data && data.counts && typeof data.counts === 'object') {
      state.counts = {
        current: Number(data.counts.current) || 0,
        all: Number(data.counts.all) || 0
      };
    } else {
      var len = state.snippets.length;
      state.counts = {
        current: state.scope === 'current' ? len : state.counts.current,
        all: state.scope === 'all' ? len : Math.max(state.counts.all, len)
      };
    }
    renderLabels();
    renderHealth();
    if (!(isBackground && isUserEditing())) {
      renderSnippets();
    }
  }

  function loadSnippetsOnly() {
    var seq = ++snippetRequestSeq;
    foregroundSnippetRequests += 1;
    return apiFetch('/api/snippets' + buildFilterQueryString())
      .then(function (data) {
        if (seq === snippetRequestSeq) commitSnippetsResponse(data, false);
      })
      .catch(function (err) {
        if (seq === snippetRequestSeq) showToast(err && err.message ? err.message : 'Error');
      })
      .finally(function () {
        foregroundSnippetRequests -= 1;
        flushSseRefresh();
      });
  }

  function cannotRefreshInBackground() {
    return backgroundRefreshInFlight || foregroundSnippetRequests > 0 || searchDebounceTimer !== null;
  }

  function loadAll(opts) {
    var isBackground = Boolean(opts && opts.background);
    if (isBackground && cannotRefreshInBackground()) return Promise.resolve();
    if (isBackground) backgroundRefreshInFlight = true;
    else foregroundSnippetRequests += 1;
    var seq = ++snippetRequestSeq;
    var mSeq = ++metaRequestSeq;
    var wasScopeInitialized = state.scopeInitialized;
    var prevConvId = getActiveConversationId();
    var convChangedAfterHealth = false;

    function fetchSnippetsForLoadAll() {
      if (isBackground && (foregroundSnippetRequests > 0 || searchDebounceTimer !== null)) {
        return Promise.resolve();
      }
      if (seq !== snippetRequestSeq) return Promise.resolve();
      return apiFetch('/api/snippets' + buildFilterQueryString())
        .then(function (data) {
          if (!data || seq !== snippetRequestSeq) return;
          commitSnippetsResponse(data, isBackground);
        })
        .catch(function (err) {
          if (seq === snippetRequestSeq && !isBackground) showToast(err && err.message ? err.message : 'Error');
        });
    }

    var healthPromise = apiFetch('/api/health')
      .then(function (healthData) {
        if (mSeq !== metaRequestSeq) return;
        state.health = healthData || { cdp: { connected: false }, readOnly: false };
        var nextConvId = getActiveConversationId();
        if (!state.scopeInitialized) {
          var nextScope = nextConvId ? 'current' : 'all';
          var scopeChanged = nextScope !== state.scope;
          state.scope = nextScope;
          state.scopeInitialized = true;
          if (scopeChanged && !isBackground && seq !== snippetRequestSeq) {
            seq = ++snippetRequestSeq;
          }
        } else if (state.scope === 'current' && nextConvId !== prevConvId) {
          convChangedAfterHealth = true;
        }
        if (isReadOnlyMode()) {
          state.editingId = null;
          state.editDraft = null;
          state.deletingId = null;
        }
        renderLabels();
        renderHealth();
      })
      .catch(function () {});

    var placesPromise = apiFetch('/api/places')
      .then(function (placesData) {
        if (mSeq !== metaRequestSeq) return;
        if (placesData && Array.isArray(placesData.places)) {
          state.places = placesData.places;
          renderFilterOptions();
          recomputeWorkspaceMatch();
        }
      })
      .catch(function () {});

    var settingsPromise = apiFetch('/api/settings')
      .then(function (settingsData) {
        if (mSeq !== metaRequestSeq) return;
        if (settingsData && settingsData.settings && typeof settingsData.settings === 'object') {
          state.settings = {
            canvasButtonsEnabled: Boolean(settingsData.settings.canvasButtonsEnabled),
            showOnUser: settingsData.settings.showOnUser !== false,
            showOnAssistant: settingsData.settings.showOnAssistant !== false,
            defaultColor: normalizeColor(settingsData.settings.defaultColor) || 'amber'
          };
          renderSettingsPanel();
        }
      })
      .catch(function () {});

    var snippetsPromise = wasScopeInitialized
      ? fetchSnippetsForLoadAll()
      : healthPromise.then(fetchSnippetsForLoadAll);

    return Promise.all([healthPromise, placesPromise, settingsPromise, snippetsPromise])
      .then(function () {
        if (convChangedAfterHealth && seq === snippetRequestSeq) {
          return fetchSnippetsForLoadAll();
        }
      })
      .finally(function () {
        if (isBackground) backgroundRefreshInFlight = false;
        else foregroundSnippetRequests -= 1;
        flushSseRefresh();
      });
  }

  function flushSseRefresh() {
    if (!sseRefreshPending || sseRefreshTimer !== null || cannotRefreshInBackground()) return;
    sseRefreshPending = false;
    loadAll({ background: true });
  }

  function scheduleSseRefresh() {
    sseRefreshPending = true;
    if (sseRefreshTimer !== null) clearTimeout(sseRefreshTimer);
    sseRefreshTimer = setTimeout(function () {
      sseRefreshTimer = null;
      flushSseRefresh();
    }, 80);
  }

  function isDocumentHidden() {
    return document.hidden === true || document.visibilityState === 'hidden';
  }

  function stopAutoRefreshTimer() {
    if (pollIntervalId !== null) {
      if (typeof clearInterval === 'function') {
        clearInterval(pollIntervalId);
      }
      pollIntervalId = null;
    }
  }

  function startAutoRefreshTimer() {
    if (pollIntervalId !== null || isDocumentHidden()) return;
    pollIntervalId = setInterval(function () {
      if (isDocumentHidden()) {
        stopAutoRefreshTimer();
        return;
      }
      loadAll({ background: true });
    }, 30000);
  }

  function refreshIfVisible() {
    if (isDocumentHidden()) {
      stopAutoRefreshTimer();
      return;
    }
    startAutoRefreshTimer();
    if (document.visibilityState === 'visible' || document.hidden === false) {
      loadAll({ background: true });
    }
  }

  function handlePaneActionEvent(ev) {
    var payload;
    try {
      payload = JSON.parse(String((ev && ev.data) || ''));
    } catch (_) {
      return;
    }
    var requestId = payload && typeof payload.requestId === 'string' ? payload.requestId.trim() : '';
    var dispatchId = payload && typeof payload.dispatchId === 'string' ? payload.dispatchId.trim() : '';
    var dedupKey = dispatchId || requestId;
    if (!requestId || !handledActionIds.claim(dedupKey)) return;
    executePaneAction(window, payload).then(function (result) {
      var body = Object.assign({}, result, { requestId: requestId });
      if (dispatchId) body.dispatchId = dispatchId;
      return apiFetch('/api/action-result', {
        method: 'POST',
        body: JSON.stringify(body)
      });
    }).catch(function () {});
  }

  function connectWorkspaceSync() {
    if (!getSidecarCaps().hasWorkspaceSync) return;
    var sc = window.sidecar;
    if (!sc || typeof sc !== 'object') return;
    var applyUris = function (uris) {
      state.workspaceUris = Array.isArray(uris) ? uris.slice() : [];
      recomputeWorkspaceMatch();
    };
    if (typeof sc.onWorkspaceChange === 'function') {
      try {
        workspaceUnsubscribe = sc.onWorkspaceChange(function (uris) {
          workspaceSyncSeq += 1;
          applyUris(uris);
        });
      } catch (_) {
      }
    }
    if (typeof sc.getWorkspaceUris === 'function') {
      try {
        var initSeq = workspaceSyncSeq;
        Promise.resolve(sc.getWorkspaceUris()).then(function (uris) {
          if (workspaceSyncSeq === initSeq) applyUris(uris);
        }).catch(function () {});
      } catch (_) {
      }
    }
  }

  function connectEventStream() {
    if (typeof EventSource !== 'function') return;
    try {
      eventSource = new EventSource(buildEventStreamUrl(getToken(), getSidecarCaps()));
      eventSource.addEventListener('snippets.changed', scheduleSseRefresh);
      eventSource.addEventListener('settings.changed', scheduleSseRefresh);
      eventSource.addEventListener('pane.action', handlePaneActionEvent);
    } catch (_) {
    }
  }

  elSetupToggle.addEventListener('click', function () {
    state.setupOpen = !state.setupOpen;
    renderHealth();
  });

  elStatusBadge.addEventListener('click', function () {
    if (!(state.health && state.health.cdp && state.health.cdp.connected)) {
      state.setupOpen = !state.setupOpen;
      renderHealth();
    }
  });

  elCopyCmdBtn.addEventListener('click', function () {
    copyTextSafe(elManualCmd.textContent || '').then(function (ok) {
      showToast(ok ? dict().copied : dict().copyFailed);
    });
  });

  if (elSettingsBtn) {
    elSettingsBtn.addEventListener('click', function () {
      state.settingsOpen = !state.settingsOpen;
      renderSettingsPanel();
    });
  }

  if (elSettingCanvasEnabled) {
    elSettingCanvasEnabled.addEventListener('change', function () {
      var nextVal = Boolean(elSettingCanvasEnabled.checked);
      state.settings.canvasButtonsEnabled = nextVal;
      saveSettingsPatch({ canvasButtonsEnabled: nextVal });
    });
  }

  if (elSettingShowUser) {
    elSettingShowUser.addEventListener('change', function () {
      var nextVal = Boolean(elSettingShowUser.checked);
      state.settings.showOnUser = nextVal;
      saveSettingsPatch({ showOnUser: nextVal });
    });
  }

  if (elSettingShowAssistant) {
    elSettingShowAssistant.addEventListener('change', function () {
      var nextVal = Boolean(elSettingShowAssistant.checked);
      state.settings.showOnAssistant = nextVal;
      saveSettingsPatch({ showOnAssistant: nextVal });
    });
  }

  elLangBtn.addEventListener('click', function () {
    state.lang = state.lang === 'zh-CN' ? 'en' : 'zh-CN';
    document.documentElement.lang = state.lang;
    saveLang(state.lang);
    renderLabels();
    renderHealth();
    renderSnippets();
  });

  elTabCurrent.addEventListener('click', function () {
    state.scope = 'current';
    state.scopeInitialized = true;
    renderLabels();
    clearSearchDebounce();
    loadAll();
  });

  elTabAll.addEventListener('click', function () {
    state.scope = 'all';
    state.scopeInitialized = true;
    renderLabels();
    clearSearchDebounce();
    loadSnippetsOnly();
  });

  elWindowBtn.addEventListener('click', function () {
    var activeWindow = resolveEffectiveWindowMode(state);
    state.windowMode = activeWindow === '72h' ? 'all' : '72h';
    state.windowExplicit = true;
    renderLabels();
    clearSearchDebounce();
    loadSnippetsOnly();
  });

  elRefreshBtn.addEventListener('click', function () {
    clearSearchDebounce();
    loadAll();
  });

  elSearchInput.addEventListener('input', function () {
    var prevHasQuery = Boolean(String(state.query || '').trim());
    state.query = elSearchInput.value;
    var nextHasQuery = Boolean(String(state.query || '').trim());
    if (!prevHasQuery && nextHasQuery) {
      state.windowExplicit = false;
    }
    renderLabels();
    snippetRequestSeq += 1;
    clearSearchDebounce();
    searchDebounceTimer = setTimeout(function () {
      searchDebounceTimer = null;
      loadSnippetsOnly();
    }, SEARCH_DEBOUNCE_MS);
  });

  if (elWorkspacePlaceBtn) {
    elWorkspacePlaceBtn.addEventListener('click', function () {
      var m = state.matchedWorkspacePlace;
      if (!m || !m.tag) return;
      var activating = state.placeFilter !== m.tag;
      state.placeFilter = activating ? m.tag : '';
      if (activating) {
        state.windowExplicit = false;
        if (state.scope === 'current') {
          state.scope = 'all';
          state.scopeInitialized = true;
        }
      }
      renderLabels();
      if (elPlaceFilter) {
        elPlaceFilter.value = state.placeFilter;
      }
      clearSearchDebounce();
      loadSnippetsOnly();
    });
  }

  if (elPlaceFilter) {
    elPlaceFilter.addEventListener('change', function () {
      state.placeFilter = elPlaceFilter.value || '';
      if (state.placeFilter && state.placeFilter !== '__unplaced__') {
        state.windowExplicit = false;
      }
      renderLabels();
      clearSearchDebounce();
      loadSnippetsOnly();
    });
  }

  if (elSourceFilter) {
    elSourceFilter.addEventListener('change', function () {
      state.sourceFilter = elSourceFilter.value || '';
      clearSearchDebounce();
      loadSnippetsOnly();
    });
  }

  if (elStatusFilter) {
    elStatusFilter.addEventListener('change', function () {
      state.statusFilter = elStatusFilter.value || 'active';
      clearSearchDebounce();
      loadSnippetsOnly();
    });
  }

  if (elExportMdBtn) {
    elExportMdBtn.addEventListener('click', function () {
      triggerExport('md');
    });
  }

  if (elExportJsonBtn) {
    elExportJsonBtn.addEventListener('click', function () {
      triggerExport('json');
    });
  }

  if (elImportJsonBtn) {
    elImportJsonBtn.addEventListener('click', function () {
      if (isReadOnlyMode() || !elImportFileInput) return;
      elImportFileInput.click();
    });
  }

  if (elImportFileInput) {
    elImportFileInput.addEventListener('change', function () {
      var files = elImportFileInput.files;
      var file = files && files[0];
      if (!file) return;
      var done = function () {
        try { elImportFileInput.value = ''; } catch (_) {}
      };
      if (typeof file.text === 'function') {
        file.text().then(handleImportText).then(done, done);
      } else if (typeof FileReader === 'function') {
        var reader = new FileReader();
        reader.onload = function () {
          handleImportText(reader.result).then(done, done);
        };
        reader.readAsText(file);
      }
    });
  }

  function handleGlobalKeyDown(ev) {
    if (!ev || ev.isComposing) return;
    if (
      ev.metaKey &&
      !ev.ctrlKey &&
      !ev.altKey &&
      !ev.shiftKey &&
      typeof ev.key === 'string' &&
      ev.key.toLowerCase() === 'k'
    ) {
      if (typeof ev.preventDefault === 'function') {
        ev.preventDefault();
      }
      if (elSearchInput && typeof elSearchInput.focus === 'function') {
        elSearchInput.focus();
        if (typeof elSearchInput.select === 'function') {
          elSearchInput.select();
        }
      }
    }
  }

  renderLabels();
  renderHealth();
  connectWorkspaceSync();
  loadAll();
  connectEventStream();
  startAutoRefreshTimer();
  if (typeof document.addEventListener === 'function') {
    document.addEventListener('visibilitychange', refreshIfVisible);
  }
  var keydownTarget =
    typeof window.addEventListener === 'function'
      ? window
      : (typeof document.addEventListener === 'function' ? document : null);
  if (keydownTarget) {
    keydownTarget.addEventListener('keydown', handleGlobalKeyDown);
  }
  if (typeof window.addEventListener === 'function') {
    window.addEventListener('beforeunload', function () {
      handoffPoller.stop();
      sseRefreshPending = false;
      if (typeof document.removeEventListener === 'function') {
        document.removeEventListener('visibilitychange', refreshIfVisible);
      }
      if (keydownTarget && typeof keydownTarget.removeEventListener === 'function') {
        keydownTarget.removeEventListener('keydown', handleGlobalKeyDown);
      }
      stopAutoRefreshTimer();
      if (sseRefreshTimer !== null) {
        clearTimeout(sseRefreshTimer);
        sseRefreshTimer = null;
      }
      clearSearchDebounce();
      if (toastTimer !== null) {
        clearTimeout(toastTimer);
        toastTimer = null;
      }
      if (typeof workspaceUnsubscribe === 'function') {
        try { workspaceUnsubscribe(); } catch (_) {}
      }
      if (eventSource && typeof eventSource.close === 'function') {
        try { eventSource.close(); } catch (_) {}
      }
    });
  }
})(typeof window !== 'undefined' ? window : globalThis);
