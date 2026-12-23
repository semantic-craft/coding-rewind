// SPDX-License-Identifier: MIT
(function (global) {
  'use strict';

  var LANG_STORAGE_KEY = 'coding-rewind-pane-lang';
  var STANDARD_SOURCES = ['antigravity', 'web', 'agent', 'claude', 'chatgpt', 'cursor', 'dsh'];
  var COLOR_ORDER = ['amber', 'blue', 'green', 'purple', 'rose'];
  var COLOR_HEX = {
    amber: '#f59e0b',
    blue: '#3b82f6',
    green: '#10b981',
    purple: '#8b5cf6',
    rose: '#f43f5e'
  };

  var I18N = {
    'zh-CN': {
      ariaSearchInput: '搜索片段',
      ariaPlaceFilter: '按位置筛选',
      ariaSourceFilter: '按来源筛选',
      ariaStatusFilter: '按状态筛选',
      connected: '已连接主窗口',
      sidecarUi: '官方侧栏',
      browseOnly: '仅浏览',
      readOnly: '只读',
      settings: '设置',
      settingsHeading: '画布收藏按钮与默认色标',
      settingCanvasEnabled: '画布消息旁显示一键收藏按钮',
      settingCanvasHelp: '默认关闭；需开启 Antigravity 调试端口，收藏与改色直接同步至 Memos。',
      settingShowUser: '用户提问',
      settingShowAssistant: 'AI 回答',
      settingDefaultColor: '默认色标',
      settingsSaved: '设置已保存',
      colorFilterLabel: '色标',
      fieldColor: '色标',
      colorNone: '无',
      colorAmber: '琥珀',
      colorBlue: '蓝色',
      colorGreen: '绿色',
      colorPurple: '紫色',
      colorRose: '玫瑰',
      setupToggleClosed: '▸ 如何开启精准跳转与插入输入框？',
      setupToggleOpen: '▾ 如何开启精准跳转与插入输入框？',
      setupDesc: '未检测到 Antigravity 调试端口时可正常浏览、复制或发起新对话。该调试端口可与 agy-powertools 自动共享，无需额外配置。如需“跳到原消息”与直接写入输入框，请以此命令启动：',
      sidecarSetupToggleClosed: '▸ 可选：开启调试端口以解锁精准定位与画布收藏',
      sidecarSetupToggleOpen: '▾ 可选：开启调试端口以解锁精准定位与画布收藏',
      sidecarSetupDesc: '当前已通过 Antigravity 官方侧栏接入，无需调试端口即可切换对话、引用片段与同步工作区。如需消息级滚动定位、直接写入输入框或画布收藏按钮，可以此命令启动：',
      workspaceFilterLabel: '当前工作区：{name}',
      copyCmd: '复制命令',
      copied: '已复制到剪贴板',
      copyFailed: '复制失败',
      tabCurrent: '本会话',
      tabAll: '全部',
      win72h: '近 72h',
      winAll: '全部时间',
      searchPlaceholder: '搜索标题、关键词、上下文或原文…',
      refresh: '刷新',
      filterAllPlaces: '全部位置',
      filterUnplaced: '未落位',
      filterAllSources: '全部来源',
      filterStatusActive: '活跃',
      filterStatusPending: '待整理',
      filterStatusReady: '已就绪',
      filterStatusSynth: '已归档',
      filterStatusAll: '全部',
      addPlacePlaceholder: '+ 位置',
      jump: '跳到原消息',
      quote: '引用到输入框',
      newChat: '新开对话',
      copyVerbatim: '复制原文',
      details: '详情/笔记',
      edit: '编辑',
      archive: '归档',
      unarchive: '取消归档',
      deleteAction: '删除',
      confirmDeletePrompt: '确认永久删除此片段？',
      confirmDelete: '确认删除',
      cancel: '取消',
      save: '保存',
      expand: '展开全文',
      collapse: '收起',
      contextHeading: '完整上下文',
      sessionOpeningLabel: '会话开场：',
      pageLeadLabel: '页面导语：',
      promptLabel: '触发提问：',
      recentTurnsLabel: '最近轮次：',
      noContext: '暂无捕获上下文',
      notesHeading: '笔记',
      noNotes: '暂无笔记',
      notePlaceholder: '追加一条笔记…',
      noteReadOnlyPlaceholder: '当前为只读模式，无法添加笔记',
      addNote: '添加笔记',
      loadingDetails: '正在加载详情…',
      fieldTitle: '标题',
      fieldSession: '会话主题',
      fieldContext: '上下文摘要',
      fieldKeywords: '关键词（逗号分隔）',
      fieldCustomTags: '普通标签（空格或逗号分隔，不影响位置标签）',
      savedOk: '已保存修改',
      noteAddedOk: '已添加笔记',
      placeUpdatedOk: '已更新位置',
      archivedOk: '已归档',
      unarchivedOk: '已取消归档',
      deletedOk: '已删除片段',
      exportMd: '导出 MD',
      exportJson: '导出 JSON',
      importJson: '导入 JSON',
      exportedMdOk: '已导出 Markdown',
      exportedJsonOk: '已导出 JSON',
      importInvalidJson: '所选文件不是有效的 JSON',
      importSummary: '导入完成：新增 {imported} 条，跳过 {skipped} 条重复',
      emptyTitle: '暂无片段',
      emptyDesc: '在浏览器或桌面端划词暂存片段后将在此处显示。',
      noMatchTitle: '未找到匹配片段',
      noMatchDesc: '尝试切换时间窗、筛选条件或调整搜索关键词。',
      statusReady: '已就绪',
      statusPending: '待整理',
      statusSynth: '已归档',
      roleUser: '我',
      roleAssistant: 'AI',
      jumpedOk: '已定位到原消息',
      jumpedConversationOk: '已切换到原会话',
      jumpedPending: '正在切换到目标会话…',
      jumpFailed: '未连接主窗口或消息暂未定位',
      quotedOk: '已插入引用到输入框',
      quotedCommentOk: '已将片段作为引用发送至 Antigravity',
      quotedCopied: '已复制引用，请按 Cmd+V 粘贴',
      newChatOk: '已提交新对话请求',
      newChatSwitchedOk: '已创建并切换到新对话',
      newChatFailed: '新开对话失败',
      langSwitch: 'En'
    },
    en: {
      ariaSearchInput: 'Search snippets',
      ariaPlaceFilter: 'Filter by place',
      ariaSourceFilter: 'Filter by source',
      ariaStatusFilter: 'Filter by status',
      connected: 'CDP Connected',
      sidecarUi: 'Sidecar UI',
      browseOnly: 'Browse Only',
      readOnly: 'Read-only',
      settings: 'Settings',
      settingsHeading: 'Canvas Stash Buttons & Color Defaults',
      settingCanvasEnabled: 'Show one-click stash buttons on chat messages',
      settingCanvasHelp: 'Off by default; requires Antigravity debug port and syncs directly with Memos.',
      settingShowUser: 'User messages',
      settingShowAssistant: 'AI responses',
      settingDefaultColor: 'Default color',
      settingsSaved: 'Settings saved',
      colorFilterLabel: 'Color',
      fieldColor: 'Color Tag',
      colorNone: 'None',
      colorAmber: 'Amber',
      colorBlue: 'Blue',
      colorGreen: 'Green',
      colorPurple: 'Purple',
      colorRose: 'Rose',
      setupToggleClosed: '▸ Enable jump & quote via debug port?',
      setupToggleOpen: '▾ Enable jump & quote via debug port?',
      setupDesc: 'Browse, copy, and start new chats anytime. This debug port is automatically shared with agy-powertools. To enable Jump to Message and direct input insertion, launch Antigravity with:',
      sidecarSetupToggleClosed: '▸ Optional: enable debug port for message scroll & canvas buttons',
      sidecarSetupToggleOpen: '▾ Optional: enable debug port for message scroll & canvas buttons',
      sidecarSetupDesc: 'Connected via Antigravity official Sidecar UI: switch conversations, quote snippets, and sync workspaces without a debug port. To unlock message-level scroll, direct input insertion, or canvas buttons, launch Antigravity with:',
      workspaceFilterLabel: 'Workspace: {name}',
      copyCmd: 'Copy',
      copied: 'Copied to clipboard',
      copyFailed: 'Copy failed',
      tabCurrent: 'This Chat',
      tabAll: 'All',
      win72h: 'Last 72h',
      winAll: 'All Time',
      searchPlaceholder: 'Search title, keywords, context, or text…',
      refresh: 'Refresh',
      filterAllPlaces: 'All Places',
      filterUnplaced: 'Unplaced',
      filterAllSources: 'All Sources',
      filterStatusActive: 'Active',
      filterStatusPending: 'Pending',
      filterStatusReady: 'Ready',
      filterStatusSynth: 'Archived',
      filterStatusAll: 'All',
      addPlacePlaceholder: '+ Place',
      jump: 'Jump',
      quote: 'Insert Quote',
      newChat: 'New Chat',
      copyVerbatim: 'Copy Verbatim',
      details: 'Details',
      edit: 'Edit',
      archive: 'Archive',
      unarchive: 'Unarchive',
      deleteAction: 'Delete',
      confirmDeletePrompt: 'Delete this snippet permanently?',
      confirmDelete: 'Confirm Delete',
      cancel: 'Cancel',
      save: 'Save',
      expand: 'Expand',
      collapse: 'Collapse',
      contextHeading: 'Full Context',
      sessionOpeningLabel: 'Session Opening: ',
      pageLeadLabel: 'Page Lead: ',
      promptLabel: 'Prompt: ',
      recentTurnsLabel: 'Recent Turns:',
      noContext: 'No captured context',
      notesHeading: 'Notes',
      noNotes: 'No notes yet',
      notePlaceholder: 'Add a note…',
      noteReadOnlyPlaceholder: 'Read-only mode: adding notes is disabled',
      addNote: 'Add Note',
      loadingDetails: 'Loading details…',
      fieldTitle: 'Title',
      fieldSession: 'Session Topic',
      fieldContext: 'Context Summary',
      fieldKeywords: 'Keywords (comma-separated)',
      fieldCustomTags: 'Custom Tags (space/comma-separated; places stay untouched)',
      savedOk: 'Saved changes',
      noteAddedOk: 'Note added',
      placeUpdatedOk: 'Place updated',
      archivedOk: 'Archived',
      unarchivedOk: 'Unarchived',
      deletedOk: 'Snippet deleted',
      exportMd: 'Export MD',
      exportJson: 'Export JSON',
      importJson: 'Import JSON',
      exportedMdOk: 'Exported Markdown',
      exportedJsonOk: 'Exported JSON',
      importInvalidJson: 'Selected file is not valid JSON',
      importSummary: 'Imported {imported}, skipped {skipped} duplicates',
      emptyTitle: 'No snippets yet',
      emptyDesc: 'Clip highlights from your browser or desktop chats to see them here.',
      noMatchTitle: 'No matching snippets',
      noMatchDesc: 'Try expanding the time window, filters, or changing your search.',
      statusReady: 'Ready',
      statusPending: 'Pending',
      statusSynth: 'Archived',
      roleUser: 'You',
      roleAssistant: 'AI',
      jumpedOk: 'Jumped to message',
      jumpedConversationOk: 'Switched to conversation',
      jumpedPending: 'Switching conversation…',
      jumpFailed: 'Window unavailable or message not found',
      quotedOk: 'Quote inserted',
      quotedCommentOk: 'Sent snippet quote to Antigravity',
      quotedCopied: 'Quote copied — press Cmd+V to paste',
      newChatOk: 'New conversation queued',
      newChatSwitchedOk: 'Started and switched to new conversation',
      newChatFailed: 'Failed to start conversation',
      langSwitch: '中文'
    }
  };

  function loadSavedLang(fallbackLang) {
    try {
      var stored = global.localStorage && global.localStorage.getItem(LANG_STORAGE_KEY);
      if (stored === 'zh-CN' || stored === 'en') return stored;
    } catch (_) {
    }
    return fallbackLang;
  }

  function saveLang(lang) {
    try {
      if (global.localStorage) {
        global.localStorage.setItem(LANG_STORAGE_KEY, lang);
      }
    } catch (_) {
    }
  }

  function normalizeRole(value) {
    if (typeof value !== 'string') return undefined;
    var norm = value.trim().toLowerCase();
    return norm === 'user' || norm === 'assistant' ? norm : undefined;
  }

  function normalizeNonNegInt(value) {
    return typeof value === 'number' && Number.isInteger(value) && value >= 0 ? value : undefined;
  }

  function isPlaceTag(raw) {
    var cleaned = String(raw || '').trim().replace(/^#+/, '').toLowerCase();
    return (
      cleaned.indexOf('project/') === 0 ||
      cleaned.indexOf('topic/') === 0 ||
      cleaned.indexOf('person/') === 0
    );
  }

  function isColorTag(raw) {
    var cleaned = String(raw || '').trim().replace(/^#+/, '').toLowerCase();
    return cleaned === 'color' || cleaned.indexOf('color/') === 0;
  }

  function normalizeColor(raw) {
    if (typeof raw !== 'string') return '';
    var cleaned = raw.trim().replace(/^#+/, '').toLowerCase();
    var candidate = cleaned.indexOf('color/') === 0 ? cleaned.slice(6) : cleaned;
    return Object.prototype.hasOwnProperty.call(COLOR_HEX, candidate) ? candidate : '';
  }

  function extractSnippetColor(snippet) {
    if (!snippet || typeof snippet !== 'object') return '';
    var direct = normalizeColor(snippet.color);
    if (direct) return direct;
    if (Array.isArray(snippet.tags)) {
      for (var i = 0; i < snippet.tags.length; i += 1) {
        if (isColorTag(snippet.tags[i])) {
          var fromTag = normalizeColor(snippet.tags[i]);
          if (fromTag) return fromTag;
        }
      }
    }
    return '';
  }

  function colorDisplayName(colorKey, d) {
    if (colorKey === 'amber') return d.colorAmber;
    if (colorKey === 'blue') return d.colorBlue;
    if (colorKey === 'green') return d.colorGreen;
    if (colorKey === 'purple') return d.colorPurple;
    if (colorKey === 'rose') return d.colorRose;
    return d.colorNone;
  }

  function isReservedTag(raw) {
    var cleaned = String(raw || '').trim().replace(/^#+/, '').toLowerCase();
    return (
      cleaned === 'rewind' ||
      cleaned.indexOf('rewind/') === 0 ||
      cleaned === 'source' ||
      cleaned.indexOf('source/') === 0 ||
      cleaned === 'role' ||
      cleaned.indexOf('role/') === 0 ||
      cleaned === 'color' ||
      cleaned.indexOf('color/') === 0
    );
  }

  function extractPlaceTags(snippet) {
    var seen = {};
    var out = [];
    function add(raw) {
      var cleaned = String(raw || '').trim().replace(/^#+/, '').toLowerCase();
      if (!isPlaceTag(cleaned) || seen[cleaned]) return;
      seen[cleaned] = true;
      out.push(cleaned);
    }
    if (snippet && Array.isArray(snippet.places)) {
      snippet.places.forEach(function (p) {
        if (typeof p === 'string') add(p);
        else if (p && typeof p === 'object' && p.kind && p.slug) add(p.kind + '/' + p.slug);
      });
    }
    if (snippet && Array.isArray(snippet.tags)) {
      snippet.tags.forEach(function (t) {
        if (typeof t === 'string') add(t);
      });
    }
    return out;
  }

  function extractEditableCustomTags(snippet) {
    var seen = {};
    var out = [];
    if (!snippet || !Array.isArray(snippet.tags)) return out;
    snippet.tags.forEach(function (t) {
      if (typeof t !== 'string') return;
      var cleaned = t.trim().replace(/^#+/, '');
      if (!cleaned || isReservedTag(cleaned) || isPlaceTag(cleaned)) return;
      var key = cleaned.toLowerCase();
      if (!seen[key]) {
        seen[key] = true;
        out.push(cleaned);
      }
    });
    return out;
  }

  function parseCustomTagsText(raw) {
    var seen = {};
    var out = [];
    String(raw || '').split(/[\s,]+/).forEach(function (tok) {
      var cleaned = tok.trim().replace(/^#+/, '');
      if (!cleaned || isReservedTag(cleaned) || isPlaceTag(cleaned)) return;
      var key = cleaned.toLowerCase();
      if (!seen[key]) {
        seen[key] = true;
        out.push(cleaned);
      }
    });
    return out;
  }

  function placeTagOfRecord(place) {
    if (!place || typeof place !== 'object') return '';
    if (place.ref && place.ref.kind && place.ref.slug) {
      return String(place.ref.kind).toLowerCase() + '/' + String(place.ref.slug).toLowerCase();
    }
    if (typeof place.tag === 'string') {
      return place.tag.trim().replace(/^#+/, '').toLowerCase();
    }
    return '';
  }

  function extractAnchor(snippet) {
    if (!snippet || typeof snippet !== 'object') {
      return { stepIndex: undefined, turnIndex: undefined, role: undefined };
    }
    var primary = snippet.messageAnchor && typeof snippet.messageAnchor === 'object'
      ? snippet.messageAnchor
      : null;
    var fallback =
      snippet.conversationContext &&
      snippet.conversationContext.messageAnchor &&
      typeof snippet.conversationContext.messageAnchor === 'object'
        ? snippet.conversationContext.messageAnchor
        : null;
    var stepIndex = normalizeNonNegInt(primary && primary.stepIndex);
    if (stepIndex === undefined) stepIndex = normalizeNonNegInt(fallback && fallback.stepIndex);
    var turnIndex = normalizeNonNegInt(primary && primary.turnIndex);
    if (turnIndex === undefined) turnIndex = normalizeNonNegInt(fallback && fallback.turnIndex);
    var role = normalizeRole(primary && primary.role);
    if (role === undefined) role = normalizeRole(fallback && fallback.role);
    return { stepIndex: stepIndex, turnIndex: turnIndex, role: role };
  }

  function parseCreatedAtMs(snippet, fallbackMs) {
    var raw = snippet && typeof snippet.createdAt === 'string' ? Date.parse(snippet.createdAt) : NaN;
    return isFinite(raw) ? raw : fallbackMs;
  }

  function compareByPosition(a, b) {
    var aa = extractAnchor(a);
    var ba = extractAnchor(b);
    var ga = aa.stepIndex !== undefined ? 0 : (aa.turnIndex !== undefined ? 1 : 2);
    var gb = ba.stepIndex !== undefined ? 0 : (ba.turnIndex !== undefined ? 1 : 2);
    if (ga !== gb) return ga - gb;
    var sa = aa.stepIndex !== undefined ? aa.stepIndex : Number.MAX_SAFE_INTEGER;
    var sb = ba.stepIndex !== undefined ? ba.stepIndex : Number.MAX_SAFE_INTEGER;
    if (sa !== sb) return sa - sb;
    var ta = aa.turnIndex !== undefined ? aa.turnIndex : Number.MAX_SAFE_INTEGER;
    var tb = ba.turnIndex !== undefined ? ba.turnIndex : Number.MAX_SAFE_INTEGER;
    if (ta !== tb) return ta - tb;
    var ca = parseCreatedAtMs(a, Number.MAX_SAFE_INTEGER);
    var cb = parseCreatedAtMs(b, Number.MAX_SAFE_INTEGER);
    if (ca !== cb) return ca - cb;
    var ia = String((a && a.id) || '');
    var ib = String((b && b.id) || '');
    if (ia < ib) return -1;
    if (ia > ib) return 1;
    return 0;
  }

  function compareByCreatedAtDesc(a, b) {
    var ca = parseCreatedAtMs(a, -Infinity);
    var cb = parseCreatedAtMs(b, -Infinity);
    if (ca !== cb) return cb - ca;
    var ia = String((a && a.id) || '');
    var ib = String((b && b.id) || '');
    if (ia < ib) return -1;
    if (ia > ib) return 1;
    return 0;
  }

  function formatTime(iso) {
    if (!iso) return '';
    var d = new Date(iso);
    if (isNaN(d.getTime())) return '';
    var mm = String(d.getMonth() + 1).padStart(2, '0');
    var dd = String(d.getDate()).padStart(2, '0');
    var hh = String(d.getHours()).padStart(2, '0');
    var mi = String(d.getMinutes()).padStart(2, '0');
    return mm + '-' + dd + ' ' + hh + ':' + mi;
  }

  function resolveEffectiveWindowMode(filters) {
    var f = filters || {};
    if (f.windowExplicit) {
      return f.windowMode || '72h';
    }
    var queryText = String(f.query || '').trim();
    var hasPlace = Boolean(f.placeFilter && f.placeFilter !== '__unplaced__');
    if (queryText || hasPlace) {
      return 'all';
    }
    return f.windowMode || '72h';
  }

  function buildFilterQueryString(filters, conversationId, extraParams) {
    var f = filters || {};
    var parts = [];
    parts.push('q=' + encodeURIComponent(String(f.query || '').trim()));
    parts.push('scope=' + encodeURIComponent(f.scope || 'all'));
    parts.push('window=' + encodeURIComponent(resolveEffectiveWindowMode(f)));
    if (f.statusFilter && f.statusFilter !== 'active') {
      parts.push('status=' + encodeURIComponent(f.statusFilter));
    }
    if (f.sourceFilter) {
      parts.push('source=' + encodeURIComponent(f.sourceFilter));
    }
    if (f.placeFilter === '__unplaced__') {
      parts.push('unplaced=1');
    } else if (f.placeFilter) {
      parts.push('place=' + encodeURIComponent(f.placeFilter));
    }
    if (f.colorFilter) {
      parts.push('color=' + encodeURIComponent(f.colorFilter));
    }
    if (conversationId) {
      parts.push('conversationId=' + encodeURIComponent(conversationId));
    }
    if (extraParams) {
      Object.keys(extraParams).forEach(function (k) {
        if (extraParams[k] !== undefined && extraParams[k] !== '') {
          parts.push(encodeURIComponent(k) + '=' + encodeURIComponent(String(extraParams[k])));
        }
      });
    }
    return '?' + parts.join('&');
  }

  function makePlainResult(entries) {
    var out = new Object();
    for (var i = 0; i < entries.length; i += 1) {
      out[entries[i][0]] = entries[i][1];
    }
    return out;
  }

  function detectSidecarCapabilities(win) {
    var hasToggleConversation = false;
    var hasAddArtifactComment = false;
    var hasWorkspaceSync = false;
    if (win && typeof win === 'object') {
      try {
        var isStandaloneTopWindow = Boolean(win.parent && win.parent === win);
        var sc = isStandaloneTopWindow ? null : win.sidecar;
        if (sc && typeof sc === 'object') {
          var ui = sc.ui && typeof sc.ui === 'object' ? sc.ui : null;
          hasToggleConversation = Boolean(ui && typeof ui.toggleConversation === 'function');
          hasAddArtifactComment = Boolean(ui && typeof ui.addArtifactComment === 'function');
          hasWorkspaceSync = Boolean(
            typeof sc.onWorkspaceChange === 'function' || typeof sc.getWorkspaceUris === 'function'
          );
        }
      } catch (_) {
        hasToggleConversation = false;
        hasAddArtifactComment = false;
        hasWorkspaceSync = false;
      }
    }
    return makePlainResult([
      ['hasToggleConversation', hasToggleConversation],
      ['hasAddArtifactComment', hasAddArtifactComment],
      ['hasWorkspaceSync', hasWorkspaceSync],
      ['hasOfficialUi', hasToggleConversation || hasAddArtifactComment]
    ]);
  }

  var ALLOWED_ARTIFACT_URI_SCHEME_RE = /^(?:https?|conversation|dsh-session|file|coding-rewind):/i;

  function normalizeNfc(value) {
    var str = String(value || '');
    return typeof str.normalize === 'function' ? str.normalize('NFC') : str;
  }

  function hasNonAsciiChar(value) {
    return /[^\x00-\x7f]/.test(String(value || ''));
  }

  function extractSessionIdFromSnippet(snippet) {
    if (!snippet || typeof snippet !== 'object') return '';
    if (typeof snippet.sourceURL === 'string') {
      var cleaned = snippet.sourceURL.replace(/\0/g, '').trim();
      if (cleaned) {
        if (cleaned.toLowerCase().indexOf('conversation://') === 0) {
          return cleaned.slice('conversation://'.length).replace(/^\/+|\/+$/g, '').trim();
        }
        return '';
      }
    }
    var platform = typeof snippet.sourcePlatform === 'string'
      ? snippet.sourcePlatform.trim().toLowerCase()
      : '';
    if (platform && platform !== 'antigravity') {
      return '';
    }
    var ctx = snippet.conversationContext;
    if (ctx && typeof ctx === 'object' && typeof ctx.sessionID === 'string') {
      return ctx.sessionID.replace(/\0/g, '').trim();
    }
    return '';
  }

  function safeDecodeUriSegment(raw) {
    try {
      return decodeURIComponent(raw);
    } catch (_) {
      return raw;
    }
  }

  function normalizeSlugToken(raw) {
    return normalizeNfc(raw)
      .trim()
      .toLowerCase()
      .replace(/[^a-z0-9]+/g, '-')
      .replace(/^-+|-+$/g, '');
  }

  function normalizeUnicodeToken(raw) {
    return normalizeNfc(raw)
      .trim()
      .toLowerCase()
      .replace(/[\s_.-]+/g, '-')
      .replace(/^-+|-+$/g, '');
  }

  function normalizePathSegments(rawPath, decodeSegments) {
    var cleaned = String(rawPath || '').replace(/\\/g, '/');
    var hasLeadingSlash = cleaned.charAt(0) === '/';
    var rawSegments = cleaned.split('/');
    var decodedSegments = [];
    for (var i = 0; i < rawSegments.length; i += 1) {
      var part = rawSegments[i];
      if (!part) continue;
      decodedSegments.push(decodeSegments ? safeDecodeUriSegment(part) : part);
    }
    if (hasLeadingSlash && decodedSegments.length > 0 && /^[A-Za-z]:$/.test(decodedSegments[0])) {
      hasLeadingSlash = false;
    }
    var isWindowsDrive =
      !hasLeadingSlash && decodedSegments.length > 0 && /^[A-Za-z]:$/.test(decodedSegments[0]);
    var resolved = [];
    for (var j = 0; j < decodedSegments.length; j += 1) {
      var seg = normalizeNfc(decodedSegments[j]);
      if (!seg || seg === '.') continue;
      if (seg === '..') {
        if (resolved.length > (isWindowsDrive ? 1 : 0)) {
          resolved.pop();
        }
        continue;
      }
      resolved.push(seg);
    }
    var fullPath = (hasLeadingSlash ? '/' : '') + resolved.join('/');
    if (isWindowsDrive && resolved.length === 1) {
      fullPath = resolved[0] + '/';
    }
    fullPath = normalizeNfc(fullPath);
    var basename = resolved.length > (isWindowsDrive ? 1 : 0) ? resolved[resolved.length - 1] : '';
    return {
      path: fullPath,
      basename: basename
    };
  }

  function normalizeWorkspacePath(raw) {
    var str = '';
    if (typeof raw === 'string') {
      str = raw.trim();
    } else if (raw && typeof raw === 'object') {
      str = String(raw.uri || raw.path || '').trim();
    }
    if (!str) return null;
    var isFileUri = /^file:\/\//i.test(str);
    if (isFileUri) {
      str = str.replace(/[?#][\s\S]*$/, '');
      str = str.replace(/^file:\/\/localhost(?=\/)/i, '').replace(/^file:\/\//i, '');
    }
    if (!str) return null;
    var parsed = normalizePathSegments(str, isFileUri);
    if (!parsed.path) return null;
    return {
      path: parsed.path,
      lowerPath: parsed.path.toLowerCase(),
      basename: parsed.basename,
      lowerBase: parsed.basename.toLowerCase(),
      slugBase: normalizeSlugToken(parsed.basename)
    };
  }

  function hasExplicitExternalRef(place) {
    return Boolean(place && typeof place.externalRef === 'string' && place.externalRef.trim());
  }

  function externalRefMatchesWorkspace(externalRef, ws) {
    if (typeof externalRef !== 'string') return false;
    var raw = normalizeNfc(externalRef.trim());
    if (!raw) return false;
    if (/^file:\/\//i.test(raw)) {
      var fromFile = normalizeWorkspacePath(raw);
      return Boolean(fromFile && fromFile.lowerPath === ws.lowerPath);
    }
    var norm = raw.replace(/\\/g, '/');
    if (norm.length > 1) {
      norm = norm.replace(/\/+$/, '');
    }
    if (norm.indexOf('~/') === 0) {
      var rawRelParts = norm.slice(2).split('/');
      var homeSegs = [];
      for (var h = 0; h < rawRelParts.length; h += 1) {
        var hPart = normalizeNfc(rawRelParts[h]);
        if (!hPart || hPart === '.') continue;
        if (hPart === '..') {
          if (homeSegs.length === 0) return false;
          homeSegs.pop();
          continue;
        }
        homeSegs.push(hPart);
      }
      if (homeSegs.length === 0) return false;
      var homeSuffix = '/' + homeSegs.join('/').toLowerCase();
      var homeRootMatch = /^(?:\/(?:users|home)\/[^/]+|[a-z]:\/users\/[^/]+)(\/.*)$/i.exec(ws.lowerPath);
      return Boolean(homeRootMatch && homeRootMatch[1] === homeSuffix);
    }
    if (norm.charAt(0) === '/' || /^[A-Za-z]:\//.test(norm)) {
      var fromAbs = normalizeWorkspacePath(norm);
      return Boolean(fromAbs && fromAbs.lowerPath === ws.lowerPath);
    }
    var repoTail = norm;
    if (/^(?:https?|ssh):\/\//i.test(repoTail)) {
      repoTail = repoTail.replace(/[?#][\s\S]*$/, '').replace(/^(?:https?|ssh):\/\/[^/]+\/?/i, '');
    } else if (/^[^/\s]+@[^:\s]+:/.test(repoTail)) {
      repoTail = repoTail.replace(/^[^/\s]+@[^:\s]+:/, '');
    }
    repoTail = normalizeNfc(repoTail).replace(/\.git$/i, '').replace(/^\/+|\/+$/g, '').toLowerCase();
    if (repoTail.indexOf('/') > 0) {
      var suffix = '/' + repoTail;
      return ws.lowerPath === suffix || ws.lowerPath.slice(-suffix.length) === suffix;
    }
    return false;
  }

  function candidateMatchesBasename(candidate, ws) {
    if (typeof candidate !== 'string') return false;
    var trimmed = normalizeNfc(candidate).trim();
    if (!trimmed) return false;
    var lowerCand = trimmed.toLowerCase();
    if (lowerCand === ws.lowerBase) return true;
    if (hasNonAsciiChar(lowerCand) || hasNonAsciiChar(ws.lowerBase)) {
      var uCand = normalizeUnicodeToken(lowerCand);
      var uBase = normalizeUnicodeToken(ws.lowerBase);
      return Boolean(uCand && uBase && uCand === uBase);
    }
    var candSlug = normalizeSlugToken(trimmed);
    return Boolean(candSlug && ws.slugBase && candSlug === ws.slugBase);
  }

  function matchWorkspaceToPlace(workspaceUris, places) {
    if (!Array.isArray(workspaceUris) || workspaceUris.length === 0) return null;
    if (!Array.isArray(places) || places.length === 0) return null;

    var normalizedWorkspaces = [];
    for (var i = 0; i < workspaceUris.length; i += 1) {
      var ws = normalizeWorkspacePath(workspaceUris[i]);
      if (ws) normalizedWorkspaces.push(ws);
    }
    if (normalizedWorkspaces.length === 0) return null;

    var activePlaces = [];
    for (var pIdx = 0; pIdx < places.length; pIdx += 1) {
      var place = places[pIdx];
      if (!place || typeof place !== 'object' || place.archived) continue;
      var tag = placeTagOfRecord(place);
      if (!tag) continue;
      activePlaces.push({ place: place, tag: tag });
    }
    if (activePlaces.length === 0) return null;

    var makeMatch = function (item, wsItem) {
      return makePlainResult([
        ['place', item.place],
        ['tag', item.tag],
        ['workspaceName', wsItem.basename || item.place.title || '']
      ]);
    };

    for (var w = 0; w < normalizedWorkspaces.length; w += 1) {
      var curWs = normalizedWorkspaces[w];
      for (var a = 0; a < activePlaces.length; a += 1) {
        if (externalRefMatchesWorkspace(activePlaces[a].place.externalRef, curWs)) {
          return makeMatch(activePlaces[a], curWs);
        }
      }
    }

    for (var w2 = 0; w2 < normalizedWorkspaces.length; w2 += 1) {
      var curWs2 = normalizedWorkspaces[w2];
      if (!curWs2.lowerBase) continue;
      for (var b = 0; b < activePlaces.length; b += 1) {
        var entry = activePlaces[b];
        if (hasExplicitExternalRef(entry.place)) continue;
        var slug =
          entry.place.ref && typeof entry.place.ref.slug === 'string'
            ? entry.place.ref.slug
            : entry.tag.split('/')[1] || '';
        if (candidateMatchesBasename(slug, curWs2)) {
          return makeMatch(entry, curWs2);
        }
      }
      for (var c = 0; c < activePlaces.length; c += 1) {
        var entry2 = activePlaces[c];
        if (hasExplicitExternalRef(entry2.place)) continue;
        if (Array.isArray(entry2.place.aliases)) {
          for (var al = 0; al < entry2.place.aliases.length; al += 1) {
            if (candidateMatchesBasename(entry2.place.aliases[al], curWs2)) {
              return makeMatch(entry2, curWs2);
            }
          }
        }
        if (candidateMatchesBasename(entry2.place.title, curWs2)) {
          return makeMatch(entry2, curWs2);
        }
      }
    }

    return null;
  }

  function sanitizeArtifactUri(rawUri, snippet) {
    var candidate = typeof rawUri === 'string' ? rawUri.trim() : '';
    if (
      candidate &&
      !/[\x00-\x1f\x7f]/.test(candidate) &&
      ALLOWED_ARTIFACT_URI_SCHEME_RE.test(candidate)
    ) {
      return candidate;
    }
    if (snippet && snippet.id) {
      return 'coding-rewind://snippet/' + encodeURIComponent(String(snippet.id));
    }
    return 'coding-rewind://quote/snippet';
  }

  function buildArtifactCommentPayload(snippet, fallbackText) {
    var s = snippet && typeof snippet === 'object' ? snippet : null;
    var selection = '';
    if (s && typeof s.verbatimText === 'string' && s.verbatimText.length > 0) {
      selection = s.verbatimText;
    } else if (typeof fallbackText === 'string') {
      selection = fallbackText;
    }
    var uri = sanitizeArtifactUri(s && s.sourceURL, s);
    var pageTitle =
      (s && typeof s.title === 'string' && s.title.trim()) ||
      (s && typeof s.sourceTitle === 'string' && s.sourceTitle.trim()) ||
      'Coding Rewind';
    var comment =
      (s && typeof s.contextSummary === 'string' && s.contextSummary.trim()) ||
      (s && typeof s.title === 'string' && s.title.trim()) ||
      (s && typeof s.sourceTitle === 'string' && s.sourceTitle.trim()) ||
      'Coding Rewind quote';
    return makePlainResult([
      ['uri', uri],
      ['comment', comment],
      ['selection', selection],
      ['pageTitle', pageTitle]
    ]);
  }

  function invokeSidecarToggleConversation(win, sessionId) {
    if (!sessionId) return Promise.resolve(false);
    try {
      var ui = win && win.sidecar && win.sidecar.ui;
      if (!ui || typeof ui.toggleConversation !== 'function') return Promise.resolve(false);
      return Promise.resolve(ui.toggleConversation(sessionId)).then(
        function (res) { return res !== false; },
        function () { return false; }
      );
    } catch (_) {
      return Promise.resolve(false);
    }
  }

  function invokeSidecarAddArtifactComment(win, payload) {
    try {
      var ui = win && win.sidecar && win.sidecar.ui;
      if (!ui || typeof ui.addArtifactComment !== 'function') return Promise.resolve(false);
      return Promise.resolve(ui.addArtifactComment(payload)).then(
        function (res) { return res !== false; },
        function () { return false; }
      );
    } catch (_) {
      return Promise.resolve(false);
    }
  }

  function buildEventStreamUrl(token, caps) {
    var qs = [];
    if (token) qs.push('token=' + encodeURIComponent(token));
    if (caps && caps.hasToggleConversation) qs.push('toggleConversation=1');
    if (caps && caps.hasAddArtifactComment) qs.push('addArtifactComment=1');
    return qs.length > 0 ? ('/api/events?' + qs.join('&')) : '/api/events';
  }

  function createBoundedIdSet(maxSize) {
    var limit = typeof maxSize === 'number' && maxSize > 0 ? maxSize : 64;
    var order = [];
    var seen = {};
    return {
      claim: function (id) {
        if (!id || seen[id]) return false;
        seen[id] = true;
        order.push(id);
        if (order.length > limit) {
          var oldest = order.shift();
          delete seen[oldest];
        }
        return true;
      }
    };
  }

  function executePaneAction(win, payload) {
    var requestId = payload && typeof payload.requestId === 'string' ? payload.requestId.trim() : '';
    var dispatchId = payload && typeof payload.dispatchId === 'string' ? payload.dispatchId.trim() : '';
    var withIds = function (obj) {
      var out = Object.assign({ requestId: requestId }, obj);
      if (dispatchId) out.dispatchId = dispatchId;
      return out;
    };
    var caps = detectSidecarCapabilities(win);
    if (payload && payload.action === 'jumpToSnippet') {
      var sid = typeof payload.sessionId === 'string' ? payload.sessionId.trim() : '';
      if (!sid || !caps.hasToggleConversation) {
        return Promise.resolve(withIds({
          ok: false,
          unavailable: true,
          error: 'toggleConversation unavailable'
        }));
      }
      return invokeSidecarToggleConversation(win, sid).then(function (ok) {
        return ok
          ? withIds({ ok: true, strategy: 'sidecar:toggleConversation' })
          : withIds({ ok: false, error: 'toggleConversation failed' });
      });
    }
    if (payload && payload.action === 'insertQuote') {
      var text = typeof payload.text === 'string' ? payload.text : '';
      if (!text.trim() || !caps.hasAddArtifactComment) {
        return Promise.resolve(withIds({
          ok: false,
          unavailable: true,
          error: 'addArtifactComment unavailable'
        }));
      }
      return invokeSidecarAddArtifactComment(win, {
        uri: 'coding-rewind://quote/' + encodeURIComponent(requestId),
        comment: 'Coding Rewind quote',
        selection: text,
        pageTitle: 'Coding Rewind'
      }).then(function (ok) {
        return ok
          ? withIds({ ok: true, strategy: 'sidecar:addArtifactComment' })
          : withIds({ ok: false, error: 'addArtifactComment failed' });
      });
    }
    return Promise.resolve(withIds({ ok: false, error: 'Unsupported action' }));
  }

  function createHandoffReceiptPoller(opts) {
    var timer = null;
    var seq = 0;
    var intervalMs = (opts && opts.intervalMs) || 200;
    var maxAttempts = (opts && opts.maxAttempts) || 20;
    var stop = function () {
      seq += 1;
      if (timer !== null) {
        opts.clearTimer(timer);
        timer = null;
      }
    };
    var start = function (requestId) {
      if (!requestId) return;
      stop();
      var activeSeq = seq;
      var attempts = 0;
      var scheduleNext = function () {
        if (activeSeq !== seq || attempts >= maxAttempts) {
          timer = null;
          return;
        }
        timer = opts.setTimer(function () {
          timer = null;
          if (activeSeq !== seq) return;
          attempts += 1;
          var reqPromise;
          try {
            reqPromise = Promise.resolve(opts.fetchReceipt(requestId));
          } catch (_) {
            scheduleNext();
            return;
          }
          reqPromise.then(function (data) {
            if (activeSeq !== seq) return;
            var receipt = data && data.receipt && typeof data.receipt === 'object' ? data.receipt : null;
            if (receipt) {
              if (receipt.state === 'succeeded') {
                var convId =
                  typeof receipt.conversationId === 'string' ? receipt.conversationId.trim() : '';
                if (convId) opts.onSucceeded(convId);
                return;
              }
              if (receipt.state === 'rejected' || receipt.state === 'expired' || receipt.state === 'unknown') {
                if (typeof opts.onTerminalFailure === 'function') {
                  opts.onTerminalFailure(receipt);
                }
                return;
              }
              if (receipt.state !== 'dispatching' && receipt.state !== 'pending') {
                if (typeof opts.onTerminalFailure === 'function') {
                  opts.onTerminalFailure(receipt);
                }
                return;
              }
            }
            scheduleNext();
          }).catch(function () {
            if (activeSeq !== seq) return;
            scheduleNext();
          });
        }, intervalMs);
      };
      scheduleNext();
    };
    return { start: start, stop: stop };
  }

  global.__codingRewindPaneHelpers = {
    LANG_STORAGE_KEY: LANG_STORAGE_KEY,
    STANDARD_SOURCES: STANDARD_SOURCES,
    COLOR_ORDER: COLOR_ORDER,
    COLOR_HEX: COLOR_HEX,
    I18N: I18N,
    loadSavedLang: loadSavedLang,
    saveLang: saveLang,
    normalizeRole: normalizeRole,
    normalizeNonNegInt: normalizeNonNegInt,
    isPlaceTag: isPlaceTag,
    isColorTag: isColorTag,
    normalizeColor: normalizeColor,
    extractSnippetColor: extractSnippetColor,
    colorDisplayName: colorDisplayName,
    isReservedTag: isReservedTag,
    extractPlaceTags: extractPlaceTags,
    extractEditableCustomTags: extractEditableCustomTags,
    parseCustomTagsText: parseCustomTagsText,
    placeTagOfRecord: placeTagOfRecord,
    extractAnchor: extractAnchor,
    parseCreatedAtMs: parseCreatedAtMs,
    compareByPosition: compareByPosition,
    compareByCreatedAtDesc: compareByCreatedAtDesc,
    formatTime: formatTime,
    resolveEffectiveWindowMode: resolveEffectiveWindowMode,
    buildFilterQueryString: buildFilterQueryString,
    detectSidecarCapabilities: detectSidecarCapabilities,
    extractSessionIdFromSnippet: extractSessionIdFromSnippet,
    normalizeWorkspacePath: normalizeWorkspacePath,
    matchWorkspaceToPlace: matchWorkspaceToPlace,
    buildArtifactCommentPayload: buildArtifactCommentPayload,
    invokeSidecarToggleConversation: invokeSidecarToggleConversation,
    invokeSidecarAddArtifactComment: invokeSidecarAddArtifactComment,
    buildEventStreamUrl: buildEventStreamUrl,
    createBoundedIdSet: createBoundedIdSet,
    executePaneAction: executePaneAction,
    createHandoffReceiptPoller: createHandoffReceiptPoller
  };
})(typeof window !== 'undefined' ? window : globalThis);
