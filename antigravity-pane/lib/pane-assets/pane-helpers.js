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
      connected: '已连接主窗口',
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
      jumpedPending: '正在切换到目标会话…',
      jumpFailed: '未连接主窗口或消息暂未定位',
      quotedOk: '已插入引用到输入框',
      quotedCopied: '已复制引用，请按 Cmd+V 粘贴',
      newChatOk: '已提交新对话请求',
      newChatFailed: '新开对话失败',
      langSwitch: 'En'
    },
    en: {
      connected: 'CDP Connected',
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
      jumpedPending: 'Switching conversation…',
      jumpFailed: 'Window unavailable or message not found',
      quotedOk: 'Quote inserted',
      quotedCopied: 'Quote copied — press Cmd+V to paste',
      newChatOk: 'New conversation queued',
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

  function buildFilterQueryString(filters, conversationId, extraParams) {
    var f = filters || {};
    var parts = [];
    parts.push('q=' + encodeURIComponent(String(f.query || '').trim()));
    parts.push('scope=' + encodeURIComponent(f.scope || 'all'));
    parts.push('window=' + encodeURIComponent(f.windowMode || '72h'));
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
    buildFilterQueryString: buildFilterQueryString
  };
})(typeof window !== 'undefined' ? window : globalThis);
