// SPDX-License-Identifier: MIT

import assert from 'node:assert/strict';
import fs from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import vm from 'node:vm';
import {
  buildCreateArgs,
  buildUpdateArgs,
  createCliBridge,
  exportSnippetsJson,
  exportSnippetsMarkdown,
  importSnippets,
  isReadOnlyError,
  parseImportPayload,
  resolveAIAccessMode,
} from '../lib/cli-bridge.mjs';
import { renderAuxPaneHtml, startWebUi } from '../lib/web-ui.mjs';

function makeTempDir() {
  return fs.mkdtempSync(join(tmpdir(), 'coding-rewind-p1-test-'));
}

function createStatefulFakeCli(dir, { snippets = [], places = [] } = {}) {
  const scriptPath = join(dir, 'fake-coding-rewind-p1');
  const statePath = join(dir, 'state.json');
  const logPath = join(dir, 'calls.jsonl');
  fs.writeFileSync(statePath, JSON.stringify({ snippets, places, nextId: 100 }), 'utf8');

  const script = `#!/usr/bin/env node
import fs from 'node:fs';
const args = process.argv.slice(2);
const stdinText = args.includes('--stdin') ? fs.readFileSync(0, 'utf8') : '';
fs.appendFileSync(
  ${JSON.stringify(logPath)},
  JSON.stringify({
    args,
    stdinText,
    hasSidecarToken: Object.hasOwn(process.env, 'SIDECAR_TOKEN'),
    hasUiToken: Object.hasOwn(process.env, 'ANTIGRAVITY_SIDECAR_UI_TOKEN'),
    aiAccess: process.env.CODING_REWIND_AI_ACCESS || '',
  }) + '\\n'
);

const state = JSON.parse(fs.readFileSync(${JSON.stringify(statePath)}, 'utf8'));
const save = () => fs.writeFileSync(${JSON.stringify(statePath)}, JSON.stringify(state), 'utf8');
const fail = (msg, code = 1) => { console.error(msg); process.exit(code); };

const readOnly = String(process.env.CODING_REWIND_AI_ACCESS || '').trim().toLowerCase() === 'read_only';
const cmd = args[0];

function getFlag(name) {
  const prefix = name + '=';
  for (let i = 0; i < args.length; i += 1) {
    if (args[i].startsWith(prefix)) return args[i].slice(prefix.length);
    if (args[i] === name && i + 1 < args.length) return args[i + 1];
  }
  return undefined;
}

function getMultiFlag(name) {
  const prefix = name + '=';
  const out = [];
  for (let i = 0; i < args.length; i += 1) {
    if (args[i].startsWith(prefix)) out.push(args[i].slice(prefix.length));
    else if (args[i] === name && i + 1 < args.length) out.push(args[i + 1]);
  }
  return out;
}

function extractPlaces(tags) {
  const out = [];
  for (const t of tags || []) {
    const m = /^#?(project|topic|person)\\/([a-z0-9-]+)$/i.exec(t);
    if (m) out.push({ kind: m[1].toLowerCase(), slug: m[2].toLowerCase() });
  }
  return out;
}

function filterSnippets(items, queryText) {
  const status = getFlag('--status') || 'active';
  const source = getFlag('--source');
  const place = getFlag('--place');
  const conversationId = getFlag('--conversation-id');
  const unplaced = args.includes('--unplaced');
  const limit = Number(getFlag('--limit') || 50);
  let list = items.slice();
  if (conversationId) list = list.filter((s) => s.sourceURL === 'conversation://' + conversationId);
  if (status === 'active') list = list.filter((s) => s.status !== 'synthesized');
  else if (status !== 'all') list = list.filter((s) => s.status === status);
  if (source) list = list.filter((s) => s.sourcePlatform === source);
  if (place) {
    list = list.filter((s) => (s.tags || []).some((t) => t.replace(/^#+/, '').toLowerCase() === place.toLowerCase()));
  } else if (unplaced) {
    list = list.filter((s) => (s.status === 'ready' || s.status === 'synthesized') && extractPlaces(s.tags).length === 0);
  }
  if (queryText) {
    const q = queryText.toLowerCase();
    list = list.filter((s) => [s.title, s.verbatimText, s.contextSummary, s.sessionTopic].filter(Boolean).join('\\n').toLowerCase().includes(q));
  }
  return list.slice(0, limit);
}

if (cmd === 'list') {
  console.log(JSON.stringify({ snippets: filterSnippets(state.snippets, ''), resolution: { online: {} }, pendingOutboxCount: 0 }));
} else if (cmd === 'search') {
  const dd = args.indexOf('--');
  const q = dd !== -1 ? args[dd + 1] : args[1];
  console.log(JSON.stringify({ snippets: filterSnippets(state.snippets, q), resolution: { online: {} }, pendingOutboxCount: 0 }));
} else if (cmd === 'get') {
  const found = state.snippets.find((s) => s.id === args[1]);
  if (!found) fail('Snippet not found: ' + args[1]);
  console.log(JSON.stringify(found));
} else if (cmd === 'place' && args[1] === 'list') {
  const includeArchived = args.includes('--all');
  const places = includeArchived ? state.places : state.places.filter((p) => !p.archived);
  console.log(JSON.stringify({ places, resolution: { online: {} } }));
} else if (cmd === 'update') {
  if (readOnly) fail('AI write access is disabled in read-only mode (read_only).');
  const found = state.snippets.find((s) => s.id === args[1]);
  if (!found) fail('Snippet not found: ' + args[1]);
  const title = getFlag('--title');
  if (title !== undefined) found.title = title || null;
  const session = getFlag('--session');
  if (session !== undefined) found.sessionTopic = session || null;
  const context = getFlag('--context');
  if (context !== undefined) found.contextSummary = context || null;
  const keywords = getFlag('--keywords');
  if (keywords !== undefined) found.keywords = keywords ? keywords.split(',').filter(Boolean) : [];
  const addTags = getMultiFlag('--add-tag');
  const removeTags = getMultiFlag('--remove-tag');
  found.tags = Array.isArray(found.tags) ? found.tags : [];
  for (const t of addTags) {
    if (!found.tags.includes(t)) found.tags.push(t);
  }
  if (removeTags.length > 0) {
    const rm = new Set(removeTags.map((t) => t.toLowerCase()));
    found.tags = found.tags.filter((t) => !rm.has(t.replace(/^#+/, '').toLowerCase()));
  }
  found.places = extractPlaces(found.tags);
  if (args.includes('--archive')) found.status = 'synthesized';
  if (args.includes('--unarchive')) found.status = 'ready';
  save();
  console.log(JSON.stringify(found));
} else if (cmd === 'note') {
  if (readOnly) fail('AI write access is disabled in read-only mode (read_only).');
  const found = state.snippets.find((s) => s.id === args[1]);
  if (!found) fail('Snippet not found: ' + args[1]);
  const author = getFlag('--author') || 'antigravity';
  found.notes = Array.isArray(found.notes) ? found.notes : [];
  found.notes.push({
    id: 'note-' + (found.notes.length + 1),
    author,
    content: stdinText,
    createdAt: '2026-12-01T12:00:00Z',
  });
  save();
  console.log(JSON.stringify(found));
} else if (cmd === 'archive') {
  if (readOnly) fail('AI write access is disabled in read-only mode (read_only).');
  const found = state.snippets.find((s) => s.id === args[1]);
  if (!found) fail('Snippet not found: ' + args[1]);
  found.status = 'synthesized';
  save();
  console.log(JSON.stringify(found));
} else if (cmd === 'delete') {
  if (readOnly) fail('AI write access is disabled in read-only mode (read_only).');
  const idx = state.snippets.findIndex((s) => s.id === args[1]);
  if (idx === -1) fail('Snippet not found: ' + args[1]);
  state.snippets.splice(idx, 1);
  save();
  console.log(JSON.stringify({ id: args[1], deleted: true }));
} else if (cmd === 'create') {
  if (readOnly) fail('AI write access is disabled in read-only mode (read_only).');
  state.nextId += 1;
  const id = 'rw-created-' + state.nextId;
  const tags = getMultiFlag('--tag');
  const sourcePlatform = getFlag('--source') || 'agent';
  const created = {
    id,
    status: 'ready',
    sourcePlatform,
    title: getFlag('--title') || null,
    sessionTopic: getFlag('--session') || null,
    contextSummary: getFlag('--context') || null,
    keywords: (getFlag('--keywords') || '').split(',').filter(Boolean),
    tags: ['rewind/ready', 'source/' + sourcePlatform, ...tags],
    places: extractPlaces(tags),
    sourceTitle: getFlag('--source-title') || 'Imported',
    sourceURL: getFlag('--source-url') || null,
    verbatimText: stdinText,
    createdAt: '2026-12-01T12:05:00Z',
    dataOrigin: 'remote',
    notes: [],
    hasOriginal: false,
  };
  state.snippets.push(created);
  save();
  console.log(JSON.stringify(created));
} else {
  fail('Unknown command: ' + cmd, 2);
}
`;
  fs.writeFileSync(scriptPath, script, { mode: 0o755 });
  fs.chmodSync(scriptPath, 0o755);

  const readCalls = () => {
    if (!fs.existsSync(logPath)) return [];
    const text = fs.readFileSync(logPath, 'utf8').trim();
    return text ? text.split('\n').map((l) => JSON.parse(l)) : [];
  };
  return { scriptPath, logPath, statePath, readCalls };
}

test('resolveAIAccessMode enforces fail-closed precedence and isReadOnlyError detects read-only errors', () => {
  const dir = makeTempDir();
  try {
    assert.equal(resolveAIAccessMode(dir, {}), 'read_write');

    fs.writeFileSync(join(dir, 'config.json'), JSON.stringify({ ai_access_mode: 'read_only' }), 'utf8');
    assert.equal(resolveAIAccessMode(dir, {}), 'read_only');
    assert.equal(resolveAIAccessMode(dir, { CODING_REWIND_AI_ACCESS: '   ' }), 'read_only');
    assert.equal(resolveAIAccessMode(dir, { CODING_REWIND_AI_ACCESS: 'read_write' }), 'read_write');
    assert.equal(resolveAIAccessMode(dir, { CODING_REWIND_AI_ACCESS: 'invalid_mode' }), 'read_only');

    fs.writeFileSync(join(dir, 'config.json'), JSON.stringify({ ai_access_mode: 'read_write' }), 'utf8');
    assert.equal(resolveAIAccessMode(dir, {}), 'read_write');
    assert.equal(resolveAIAccessMode(dir, { CODING_REWIND_AI_ACCESS: 'read_only' }), 'read_only');

    fs.writeFileSync(join(dir, 'config.json'), '{broken json', 'utf8');
    assert.equal(resolveAIAccessMode(dir, {}), 'read_only');

    fs.writeFileSync(join(dir, 'config.json'), JSON.stringify({ ai_access_mode: 'unexpected' }), 'utf8');
    assert.equal(resolveAIAccessMode(dir, {}), 'read_only');

    const realTarget = join(dir, 'target.json');
    fs.writeFileSync(realTarget, JSON.stringify({ ai_access_mode: 'read_write' }), 'utf8');
    fs.unlinkSync(join(dir, 'config.json'));
    fs.symlinkSync(realTarget, join(dir, 'config.json'));
    assert.equal(resolveAIAccessMode(dir, {}), 'read_only');

    assert.equal(isReadOnlyError(new Error('AI write access is disabled in read-only mode (read_only)')), true);
    assert.equal(isReadOnlyError(new Error('RewindError.aiWriteDisabled')), true);
    assert.equal(isReadOnlyError({ stderr: 'AI 写入权限当前处于只读模式' }), true);
    assert.equal(isReadOnlyError({ stderr: '写入已禁用' }), true);
    assert.equal(isReadOnlyError({ statusCode: 403 }), true);
    assert.equal(isReadOnlyError(new Error('Snippet not found')), false);
    assert.equal(isReadOnlyError(null), false);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('cli-bridge formats inline flags safely, pipes stdin cleanly, and strips sidecar tokens from child env', async () => {
  assert.deepEqual(
    buildUpdateArgs('rw-1', {
      title: '-starts-with-dash',
      sessionTopic: '',
      contextSummary: '',
      keywords: [],
      addTags: ['#project/alpha', 'custom-one'],
      removeTags: ['old-tag'],
      archived: true,
    }),
    [
      'update',
      'rw-1',
      '--title=-starts-with-dash',
      '--session=',
      '--context=',
      '--keywords=',
      '--add-tag=project/alpha',
      '--add-tag=custom-one',
      '--remove-tag=old-tag',
      '--archive',
      '--json',
    ]
  );

  assert.deepEqual(buildUpdateArgs('rw-1', { archived: false }), [
    'update',
    'rw-1',
    '--unarchive',
    '--json',
  ]);

  assert.throws(() => buildUpdateArgs('rw-1', {}), (err) => err.statusCode === 400);
  assert.throws(() => buildUpdateArgs('rw-1', { bogus: 1 }), (err) => err.statusCode === 400);
  assert.throws(() => buildUpdateArgs('rw-1', { addTags: ['rewind/ready'] }), (err) => err.statusCode === 400);
  assert.throws(() => buildUpdateArgs('-bad-id', { title: 'ok' }), (err) => err.statusCode === 400);

  const builtCreate = buildCreateArgs({
    text: 'Line 1\n- Line 2\nLine 3',
    title: '-dash-title',
    sessionTopic: 'P1 Session',
    contextSummary: 'Summary text',
    keywords: ['k1', 'k2'],
    tags: ['project/alpha', 'note-tag'],
    sourcePlatform: 'antigravity',
    sourceTitle: 'Antigravity Chat',
    sourceURL: 'conversation://conv-1',
  });
  assert.equal(builtCreate.stdinText, 'Line 1\n- Line 2\nLine 3');
  assert.deepEqual(builtCreate.args, [
    'create',
    '--stdin',
    '--title=-dash-title',
    '--session=P1 Session',
    '--context=Summary text',
    '--keywords=k1,k2',
    '--tag=project/alpha',
    '--tag=note-tag',
    '--source=antigravity',
    '--source-title=Antigravity Chat',
    '--source-url=conversation://conv-1',
    '--json',
  ]);

  const dir = makeTempDir();
  const dataDir = join(dir, 'data');
  fs.mkdirSync(dataDir, { recursive: true });
  const cli = createStatefulFakeCli(dir, {
    snippets: [
      {
        id: 'rw-1',
        status: 'ready',
        sourcePlatform: 'antigravity',
        title: 'Initial',
        tags: ['rewind/ready', 'source/antigravity', 'project/alpha'],
        places: [{ kind: 'project', slug: 'alpha' }],
        sourceTitle: 'Antigravity',
        sourceURL: 'conversation://conv-1',
        verbatimText: 'Original verbatim text',
        createdAt: '2026-12-01T10:00:00Z',
        notes: [],
      },
    ],
    places: [
      { ref: { kind: 'project', slug: 'alpha' }, title: 'Alpha', aliases: [], archived: false },
      { ref: { kind: 'topic', slug: 'old' }, title: 'Old Topic', aliases: [], archived: true },
    ],
  });

  try {
    const bridge = createCliBridge({
      dataDir,
      cliBin: cli.scriptPath,
      env: {
        ...process.env,
        SIDECAR_TOKEN: 'must-not-leak',
        ANTIGRAVITY_SIDECAR_UI_TOKEN: 'must-not-leak-either',
      },
    });

    assert.equal(bridge.isReadOnly(), false);

    const activePlaces = await bridge.listPlaces();
    assert.equal(activePlaces.places.length, 1);
    const allPlaces = await bridge.listPlaces({ includeArchived: true });
    assert.equal(allPlaces.places.length, 2);

    const filtered = await bridge.listSnippets({
      window: 'all',
      status: 'ready',
      source: 'antigravity',
      place: 'project/alpha',
    });
    assert.equal(filtered.snippets.length, 1);

    await assert.rejects(
      () => bridge.listSnippets({ place: 'project/alpha', unplaced: true }),
      (err) => err.statusCode === 400
    );

    await bridge.searchSnippets('-flaglike', { window: '72h', status: 'all', unplaced: true });

    const noted = await bridge.appendNote('rw-1', {
      text: 'First line of note\nSecond line with -dash',
      author: 'xianwei',
    });
    assert.equal(noted.notes.length, 1);
    assert.equal(noted.notes[0].content, 'First line of note\nSecond line with -dash');
    assert.equal(noted.notes[0].author, 'xianwei');

    const created = await bridge.createSnippet({
      text: 'Multi-line\ncreated text',
      title: '-Created Title',
      tags: ['project/alpha'],
    });
    assert.equal(created.verbatimText, 'Multi-line\ncreated text');
    assert.equal(created.title, '-Created Title');

    const archived = await bridge.archiveSnippet('rw-1');
    assert.equal(archived.status, 'synthesized');

    const deleted = await bridge.deleteSnippet(created.id);
    assert.equal(deleted.deleted, true);

    const calls = cli.readCalls();
    for (const call of calls) {
      assert.equal(call.hasSidecarToken, false);
      assert.equal(call.hasUiToken, false);
    }
    const dashSearchCall = calls.find((c) => c.args[0] === 'search');
    assert.deepEqual(dashSearchCall.args, [
      'search',
      '--window',
      '72h',
      '--status=all',
      '--unplaced',
      '--json',
      '--',
      '-flaglike',
    ]);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('exportSnippetsMarkdown, exportSnippetsJson, parseImportPayload, and importSnippets preserve data and deduplicate', async () => {
  const sample = [
    {
      id: 'rw-old-session',
      status: 'ready',
      sourcePlatform: 'web',
      title: 'Web Article Quote',
      sessionTopic: 'Older Research',
      contextSummary: 'Found in RFC',
      tags: ['rewind/ready', 'source/web', 'topic/rfc'],
      sourceTitle: 'RFC 6455',
      sourceURL: 'https://example.com/rfc',
      verbatimText: 'WebSocket framing rule',
      createdAt: '2026-11-28T09:00:00Z',
    },
    {
      id: 'rw-step-9',
      status: 'ready',
      sourcePlatform: 'antigravity',
      title: 'Second Message',
      sessionTopic: 'Wave 2 Architecture',
      contextSummary: 'CLI boundary',
      tags: ['rewind/ready', 'source/antigravity', 'project/alpha', 'important'],
      sourceTitle: 'Wave 2 Chat',
      sourceURL: 'conversation://conv-wave2',
      verbatimText: 'Assistant reply line 1\nAssistant reply line 2',
      createdAt: '2026-12-01T10:00:00Z',
      messageAnchor: { stepIndex: 9, turnIndex: 2, role: 'assistant' },
      notes: [{ id: 'n1', author: 'user', content: 'Verify stdin limit', createdAt: '2026-12-01T10:05:00Z' }],
    },
    {
      id: 'rw-step-2',
      status: 'ready',
      sourcePlatform: 'antigravity',
      title: 'First Message',
      sessionTopic: 'Wave 2 Architecture',
      tags: ['rewind/ready', 'source/antigravity', 'project/alpha'],
      sourceTitle: 'Wave 2 Chat',
      sourceURL: 'conversation://conv-wave2',
      verbatimText: 'User prompt verbatim',
      createdAt: '2026-12-01T11:00:00Z',
      messageAnchor: { stepIndex: 2, turnIndex: 0, role: 'user' },
    },
  ];

  const mdZh = exportSnippetsMarkdown(sample, { language: 'zh-CN' });
  assert.ok(mdZh.indexOf('## Wave 2 Architecture') < mdZh.indexOf('## Older Research'));
  assert.ok(mdZh.indexOf('### First Message') < mdZh.indexOf('### Second Message'));
  assert.match(mdZh, /说话人：我/);
  assert.match(mdZh, /说话人：AI/);
  assert.match(mdZh, /> Assistant reply line 1\n> Assistant reply line 2/);
  assert.match(mdZh, /#project\/alpha #important/);
  assert.match(mdZh, /\[Wave 2 Chat\]\(conversation:\/\/conv-wave2\)/);
  assert.match(mdZh, /Verify stdin limit/);

  const mdEn = exportSnippetsMarkdown(sample, { language: 'en' });
  assert.match(mdEn, /# Coding Rewind Export/);
  assert.match(mdEn, /Speaker: You/);

  const jsonExport = exportSnippetsJson(sample);
  assert.equal(jsonExport.schemaVersion, 1);
  assert.equal(typeof jsonExport.exportedAt, 'string');
  assert.equal(jsonExport.snippets.length, 3);

  assert.equal(parseImportPayload(JSON.stringify(jsonExport)).length, 3);
  assert.equal(parseImportPayload([{ excerpt: 'from excerpt' }])[0].verbatimText, 'from excerpt');
  assert.throws(() => parseImportPayload('{bad'), (err) => err.statusCode === 400);
  assert.throws(() => parseImportPayload({ notSnippets: [] }), (err) => err.statusCode === 400);
  assert.throws(() => parseImportPayload([{ title: 'no text' }]), (err) => err.statusCode === 400);
  assert.throws(
    () => parseImportPayload(Array.from({ length: 501 }, (_, i) => ({ text: `item ${i}` }))),
    (err) => err.statusCode === 400
  );

  const createdPayloads = [];
  const report = await importSnippets(
    {
      snippets: [
        { id: 'rw-step-2', verbatimText: 'Different text but duplicate id' },
        {
          sourceURL: 'https://example.com/rfc',
          verbatimText: '  WebSocket framing rule  ',
        },
        {
          title: 'Fresh Import',
          sessionTopic: 'Imported Topic',
          contextSummary: 'Imported Ctx',
          keywords: ['a', 'b'],
          tags: ['rewind/ready', 'source/web', 'project/alpha', 'custom-tag'],
          sourcePlatform: 'web',
          sourceTitle: 'Docs',
          sourceURL: 'https://example.com/new',
          text: 'Brand new snippet body',
        },
        {
          sourceURL: 'https://example.com/new',
          verbatimText: 'Brand new snippet body',
        },
      ],
    },
    {
      existingSnippets: sample,
      async createSnippet(input) {
        createdPayloads.push(input);
        return { id: `created-${createdPayloads.length}` };
      },
    }
  );

  assert.deepEqual(report, {
    imported: 1,
    skipped: 3,
    createdIds: ['created-1'],
    errors: [],
  });
  assert.deepEqual(createdPayloads[0], {
    text: 'Brand new snippet body',
    title: 'Fresh Import',
    sessionTopic: 'Imported Topic',
    contextSummary: 'Imported Ctx',
    keywords: ['a', 'b'],
    tags: ['project/alpha', 'custom-tag'],
    sourcePlatform: 'web',
    sourceTitle: 'Docs',
    sourceURL: 'https://example.com/new',
  });
});

test('startWebUi exposes workspace read/write routes, counts, filters, export/import, and enforces read-only 403 + auth/CSRF', async () => {
  const dir = makeTempDir();
  const dataDir = join(dir, 'data');
  fs.mkdirSync(dataDir, { recursive: true });

  const initialSnippets = [
    {
      id: 'rw-1',
      status: 'ready',
      sourcePlatform: 'antigravity',
      title: 'Alpha Card',
      sessionTopic: 'Alpha Session',
      contextSummary: 'First card context',
      keywords: ['alpha'],
      tags: ['rewind/ready', 'source/antigravity', 'project/alpha', 'keep-me'],
      places: [{ kind: 'project', slug: 'alpha' }],
      sourceTitle: 'Antigravity',
      sourceURL: 'conversation://conv-active',
      verbatimText: 'Alpha verbatim text',
      createdAt: '2026-12-01T10:00:00Z',
      messageAnchor: { stepIndex: 4, turnIndex: 1, role: 'user' },
      conversationContext: {
        sessionTitle: 'Alpha Session',
        sessionID: 'conv-active',
        sessionOpening: 'Let us design P1',
        prompt: 'How should notes work?',
        recentTurns: [{ role: 'user', text: 'How should notes work?' }],
      },
      notes: [],
    },
    {
      id: 'rw-2',
      status: 'ready',
      sourcePlatform: 'web',
      title: 'Unplaced Web Card',
      sessionTopic: 'Web Docs',
      tags: ['rewind/ready', 'source/web'],
      places: [],
      sourceTitle: 'Docs Page',
      sourceURL: 'https://example.com/page',
      verbatimText: 'Second card verbatim text',
      createdAt: '2026-12-01T11:00:00Z',
      notes: [],
    },
  ];
  const initialPlaces = [
    { ref: { kind: 'project', slug: 'alpha' }, title: 'Alpha Project', aliases: [], archived: false },
    { ref: { kind: 'topic', slug: 'perf' }, title: 'Performance', aliases: [], archived: false },
    { ref: { kind: 'project', slug: 'legacy' }, title: 'Legacy', aliases: [], archived: true },
  ];

  const cli = createStatefulFakeCli(dir, { snippets: initialSnippets, places: initialPlaces });
  const cliEnv = { ...process.env };
  const cliBridge = createCliBridge({ dataDir, cliBin: cli.scriptPath, env: cliEnv });

  const host = {
    async health() {
      return {
        connected: true,
        healthy: true,
        windowCount: 1,
        activeConversationId: 'conv-active',
        activeConversationTitle: 'Alpha Session',
      };
    },
    async getActiveConversation() {
      return { conversationId: 'conv-active', conversationTitle: 'Alpha Session' };
    },
  };

  const token = 'p1-test-token';
  const ui = await startWebUi({ port: 0, token, cliBridge, host });
  const headers = { 'X-Sidecar-Token': token, 'Content-Type': 'application/json' };

  try {
    const health1 = await (await fetch(`${ui.url}/api/health`, { headers })).json();
    assert.equal(health1.readOnly, false);

    const placesRes = await fetch(`${ui.url}/api/places`, { headers });
    assert.equal(placesRes.status, 200);
    const placesJson = await placesRes.json();
    assert.equal(placesJson.places.length, 2);

    const allPlacesRes = await fetch(`${ui.url}/api/places?all=1`, { headers });
    assert.equal((await allPlacesRes.json()).places.length, 3);

    const beforeSnippetCalls = cli.readCalls().length;
    const curRes = await fetch(`${ui.url}/api/snippets?scope=current&window=all`, { headers });
    assert.equal(curRes.status, 200);
    const curJson = await curRes.json();
    assert.deepEqual(cli.readCalls().slice(beforeSnippetCalls).map(({ args }) => args), [
      ['list', '--window', 'all', '--conversation-id', 'conv-active', '--json'],
      ['list', '--window', 'all', '--json'],
    ]);
    assert.deepEqual(curJson.counts, { current: 1, all: 2 });
    assert.equal(curJson.snippets.length, 1);
    assert.equal(curJson.snippets[0].id, 'rw-1');
    assert.equal(curJson.readOnly, false);

    const unplacedRes = await fetch(`${ui.url}/api/snippets?unplaced=1&window=all`, { headers });
    const unplacedJson = await unplacedRes.json();
    assert.deepEqual(unplacedJson.snippets.map((s) => s.id), ['rw-2']);

    const queryAliasRes = await fetch(`${ui.url}/api/snippets?query=Unplaced&window=all`, { headers });
    const queryAliasJson = await queryAliasRes.json();
    assert.deepEqual(queryAliasJson.snippets.map((s) => s.id), ['rw-2']);

    const conflictFilter = await fetch(`${ui.url}/api/snippets?place=project/alpha&unplaced=1`, { headers });
    assert.equal(conflictFilter.status, 400);

    const patchRes = await fetch(`${ui.url}/api/snippets/rw-1`, {
      method: 'PATCH',
      headers,
      body: JSON.stringify({
        title: '-Renamed Alpha',
        contextSummary: 'Updated summary',
        addTags: ['topic/perf'],
      }),
    });
    assert.equal(patchRes.status, 200);
    const patchJson = await patchRes.json();
    assert.equal(patchJson.snippet.title, '-Renamed Alpha');
    assert.equal(patchJson.snippet.tags.includes('topic/perf'), true);

    assert.equal(
      (await fetch(`${ui.url}/api/snippets/rw-1`, { method: 'PATCH', headers, body: '{}' })).status,
      400
    );
    assert.equal(
      (await fetch(`${ui.url}/api/snippets/%E0%A4%A`, { method: 'PATCH', headers, body: '{"title":"x"}' })).status,
      400
    );
    assert.equal(
      (await fetch(`${ui.url}/api/snippets/missing-id`, { method: 'PATCH', headers, body: '{"title":"x"}' })).status,
      404
    );

    const noteRes = await fetch(`${ui.url}/api/snippets/rw-1/notes`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ text: 'Note line 1\nNote line 2', author: 'reviewer' }),
    });
    assert.equal(noteRes.status, 200);
    const noteJson = await noteRes.json();
    assert.equal(noteJson.snippet.notes.length, 1);
    assert.equal(noteJson.snippet.notes[0].content, 'Note line 1\nNote line 2');

    assert.equal(
      (await fetch(`${ui.url}/api/snippets/rw-1/notes`, { method: 'POST', headers, body: '{"text":"  "}' })).status,
      400
    );
    assert.equal(
      (await fetch(`${ui.url}/api/snippets/missing-id/notes`, { method: 'POST', headers, body: '{"text":"hi"}' })).status,
      404
    );

    const mdExportRes = await fetch(`${ui.url}/api/export?format=md&window=all&lang=zh-CN`, { headers });
    assert.equal(mdExportRes.status, 200);
    assert.match(mdExportRes.headers.get('content-type') || '', /text\/markdown/);
    assert.match(mdExportRes.headers.get('content-disposition') || '', /coding-rewind-export\.md/);
    const mdText = await mdExportRes.text();
    assert.match(mdText, /-Renamed Alpha/);
    assert.match(mdText, /Note line 1/);

    const jsonExportRes = await fetch(`${ui.url}/api/export?format=json&window=all`, { headers });
    assert.equal(jsonExportRes.status, 200);
    assert.match(jsonExportRes.headers.get('content-disposition') || '', /coding-rewind-export\.json/);
    const exportedObj = await jsonExportRes.json();
    assert.equal(exportedObj.schemaVersion, 1);
    assert.equal(exportedObj.snippets.length, 2);

    assert.equal((await fetch(`${ui.url}/api/export?format=xml`, { headers })).status, 400);

    const importRes = await fetch(`${ui.url}/api/import`, {
      method: 'POST',
      headers,
      body: JSON.stringify({
        snippets: [
          { id: 'rw-1', verbatimText: 'duplicate by id' },
          { sourceURL: 'https://example.com/page', verbatimText: 'Second card verbatim text' },
          { title: 'Imported New', text: 'Imported unique body', tags: ['topic/perf'] },
        ],
      }),
    });
    assert.equal(importRes.status, 200);
    const importJson = await importRes.json();
    assert.equal(importJson.imported, 1);
    assert.equal(importJson.skipped, 2);
    assert.equal(importJson.createdIds.length, 1);

    const badImport = await fetch(`${ui.url}/api/import`, {
      method: 'POST',
      headers,
      body: JSON.stringify({ bad: true }),
    });
    assert.equal(badImport.status, 400);

    const bigImport = await fetch(`${ui.url}/api/import`, {
      method: 'POST',
      headers,
      body: JSON.stringify([{ text: 'a'.repeat(2 * 1024 * 1024 + 100) }]),
    });
    assert.equal(bigImport.status, 413);

    const bigPatch = await fetch(`${ui.url}/api/snippets/rw-1`, {
      method: 'PATCH',
      headers,
      body: JSON.stringify({ contextSummary: 'x'.repeat(300 * 1024) }),
    });
    assert.equal(bigPatch.status, 413);

    const delRes = await fetch(`${ui.url}/api/snippets/${encodeURIComponent(importJson.createdIds[0])}`, {
      method: 'DELETE',
      headers,
    });
    assert.equal(delRes.status, 200);
    assert.equal((await delRes.json()).ok, true);

    assert.equal((await fetch(`${ui.url}/api/snippets/missing-id`, { method: 'DELETE', headers })).status, 404);

    assert.equal(
      (await fetch(`${ui.url}/api/snippets/rw-1`, { method: 'PATCH', body: '{"title":"x"}' })).status,
      401
    );
    assert.equal(
      (
        await fetch(`${ui.url}/api/snippets/rw-1`, {
          method: 'PATCH',
          headers: { ...headers, Origin: 'https://evil.example' },
          body: JSON.stringify({ title: 'x' }),
        })
      ).status,
      403
    );
    assert.equal(
      (
        await fetch(`${ui.url}/api/snippets/rw-1`, {
          method: 'DELETE',
          headers: { ...headers, 'Sec-Fetch-Site': 'cross-site' },
        })
      ).status,
      403
    );

    fs.writeFileSync(join(dataDir, 'config.json'), JSON.stringify({ ai_access_mode: 'read_only' }), 'utf8');
    const healthRo = await (await fetch(`${ui.url}/api/health`, { headers })).json();
    assert.equal(healthRo.readOnly, true);

    assert.equal(
      (await fetch(`${ui.url}/api/snippets/rw-1`, { method: 'PATCH', headers, body: '{"title":"blocked"}' })).status,
      403
    );
    assert.equal(
      (await fetch(`${ui.url}/api/snippets/rw-1/notes`, { method: 'POST', headers, body: '{"text":"blocked"}' })).status,
      403
    );
    assert.equal(
      (await fetch(`${ui.url}/api/snippets/rw-1`, { method: 'DELETE', headers })).status,
      403
    );
    assert.equal(
      (await fetch(`${ui.url}/api/import`, { method: 'POST', headers, body: JSON.stringify([{ text: 'blocked' }]) })).status,
      403
    );
  } finally {
    await ui.close();
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('startWebUi maps CLI-level aiWriteDisabled errors to 403 and CLI crashes to 502', async () => {
  let mode = 'ro';
  const cliBridge = {
    isAvailable: () => true,
    isReadOnly: () => false,
    async listPlaces() {
      throw new Error('place list crashed');
    },
    async listSnippets() {
      return { snippets: [], resolution: null, pendingOutboxCount: 0 };
    },
    async updateSnippet() {
      if (mode === 'ro') throw new Error('AI write access is disabled in read-only mode (read_only)');
      throw new Error('unexpected CLI error');
    },
    async appendNote() {
      if (mode === 'ro') throw new Error('RewindError.aiWriteDisabled');
      throw new Error('note CLI error');
    },
    async deleteSnippet() {
      if (mode === 'ro') throw new Error('只读模式写入已禁用');
      throw new Error('delete CLI error');
    },
    async createSnippet() {
      if (mode === 'ro') throw new Error('read_only');
      throw new Error('create CLI error');
    },
  };

  const token = 'err-ro-token';
  const ui = await startWebUi({ port: 0, token, cliBridge });
  const headers = { 'X-Sidecar-Token': token, 'Content-Type': 'application/json' };
  try {
    assert.equal((await fetch(`${ui.url}/api/places`, { headers })).status, 502);
    assert.equal(
      (await fetch(`${ui.url}/api/snippets/rw-1`, { method: 'PATCH', headers, body: '{"title":"a"}' })).status,
      403
    );
    assert.equal(
      (await fetch(`${ui.url}/api/snippets/rw-1/notes`, { method: 'POST', headers, body: '{"text":"a"}' })).status,
      403
    );
    assert.equal(
      (await fetch(`${ui.url}/api/snippets/rw-1`, { method: 'DELETE', headers })).status,
      403
    );
    assert.equal(
      (await fetch(`${ui.url}/api/import`, { method: 'POST', headers, body: '[{"text":"a"}]' })).status,
      403
    );

    mode = 'crash';
    assert.equal(
      (await fetch(`${ui.url}/api/snippets/rw-1`, { method: 'PATCH', headers, body: '{"title":"a"}' })).status,
      502
    );
    assert.equal(
      (await fetch(`${ui.url}/api/snippets/rw-1/notes`, { method: 'POST', headers, body: '{"text":"a"}' })).status,
      502
    );
    assert.equal(
      (await fetch(`${ui.url}/api/snippets/rw-1`, { method: 'DELETE', headers })).status,
      502
    );
  } finally {
    await ui.close();
  }
});

test('renderAuxPaneHtml UI wires live counts, filters, details/notes, place-safe edit, archive, inline delete, non-disruptive polling, read-only, and export/import', async () => {
  const html = renderAuxPaneHtml({ version: '0.11.1', language: 'zh-CN' });
  assert.equal(/\binnerHTML\b|\bouterHTML\b|\binsertAdjacentHTML\b|\bdocument\.write\b|\beval\s*\(/.test(html), false);
  assert.equal(/\bwindow\.(confirm|alert)\b|\bconfirm\s*\(|\balert\s*\(/.test(html), false);
  assert.equal(html.includes('9222'), false);
  assert.equal(html.includes('\0'), false);

  const scriptMatch = html.match(/<script>\s*([\s\S]*?)<\/script>/);
  assert.ok(scriptMatch);
  const inlineScript = scriptMatch[1];
  assert.doesNotThrow(() => new vm.Script(inlineScript, { filename: 'web-ui-p1-inline.js' }));

  function makeMiniEl(tag, id = '') {
    const classes = new Set();
    const attrs = new Map();
    const listeners = new Map();
    const children = [];
    const el = {
      tagName: tag.toUpperCase(),
      id,
      value: '',
      placeholder: '',
      disabled: false,
      selected: false,
      files: [],
      style: {},
      parentNode: null,
      children,
      _text: '',
      get textContent() {
        return children.length ? children.map((c) => c.textContent).join('') : this._text;
      },
      set textContent(v) {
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
      appendChild(child) {
        child.parentNode = el;
        children.push(child);
        return child;
      },
      remove() {},
      addEventListener(type, fn) {
        if (!listeners.has(type)) listeners.set(type, []);
        listeners.get(type).push(fn);
      },
      dispatch(type) {
        for (const fn of listeners.get(type) || []) fn();
      },
      click() {
        if (this.disabled) return;
        this.dispatch('click');
      },
    };
    return el;
  }

  function findAll(root, pred, out = []) {
    if (!root) return out;
    if (pred(root)) out.push(root);
    for (const c of root.children || []) findAll(c, pred, out);
    return out;
  }

  function createUiHarness({ readOnly = false } = {}) {
    const byId = new Map();
    const ids = [
      'readOnlyBadge',
      'statusBadge',
      'statusText',
      'langBtn',
      'setupCard',
      'setupToggle',
      'setupBody',
      'setupDesc',
      'manualCmd',
      'copyCmdBtn',
      'tabCurrent',
      'tabAll',
      'windowBtn',
      'searchInput',
      'refreshBtn',
      'placeFilter',
      'sourceFilter',
      'statusFilter',
      'snippetList',
      'exportMdBtn',
      'exportJsonBtn',
      'importJsonBtn',
      'importFileInput',
      'toast',
    ];
    for (const id of ids) {
      const tag = id.endsWith('Filter') ? 'select' : id.endsWith('Input') ? 'input' : 'div';
      byId.set(id, makeMiniEl(tag, id));
    }

    const fetchCalls = [];
    const downloadedLinks = [];
    let pollCallback = null;
    let health = {
      ok: true,
      readOnly,
      cdp: { connected: true },
      activeConversationId: 'conv-ui',
      activeConversationTitle: 'Workspace Chat',
    };
    const places = [
      { ref: { kind: 'project', slug: 'alpha' }, title: 'Alpha', aliases: [], archived: false },
      { ref: { kind: 'topic', slug: 'perf' }, title: 'Perf', aliases: [], archived: false },
    ];
    let snippets = [
      {
        id: 'card-1',
        status: 'ready',
        sourcePlatform: 'antigravity',
        title: 'Original Title',
        sessionTopic: 'Topic 1',
        contextSummary: 'Summary 1',
        keywords: ['k1'],
        tags: ['rewind/ready', 'source/antigravity', 'project/alpha', 'custom-a', '#RoLe/Claim', 'ROLE'],
        places: [{ kind: 'project', slug: 'alpha' }],
        sourceTitle: 'Workspace Chat',
        sourceURL: 'conversation://conv-ui',
        verbatimText: 'Card 1 body',
        createdAt: '2026-12-01T10:00:00Z',
        messageAnchor: { stepIndex: 2, turnIndex: 0, role: 'user' },
        notes: [],
      },
      {
        id: 'card-2',
        status: 'synthesized',
        sourcePlatform: 'web',
        title: 'Archived Card',
        tags: ['rewind/synthesized', 'source/web'],
        places: [],
        sourceTitle: 'Web',
        sourceURL: 'https://example.com',
        verbatimText: 'Card 2 body',
        createdAt: '2026-12-01T09:00:00Z',
        notes: [],
      },
    ];

    const bodyEl = makeMiniEl('body');
    const origAppend = bodyEl.appendChild.bind(bodyEl);
    bodyEl.appendChild = (child) => {
      if (child.tagName === 'A') {
        downloadedLinks.push({ href: child.href, download: child.download });
      }
      return origAppend(child);
    };

    const doc = {
      documentElement: { lang: 'zh-CN' },
      body: bodyEl,
      activeElement: null,
      getElementById: (id) => byId.get(id) || null,
      createElement: (tag) => makeMiniEl(tag),
      execCommand: () => true,
    };

    const sandbox = {
      document: doc,
      localStorage: { getItem: () => null, setItem: () => {} },
      location: { search: '?token=vm-token' },
      navigator: { clipboard: { writeText: async () => {} } },
      Blob,
      URL: {
        createObjectURL: () => 'blob:mock-export-url',
        revokeObjectURL: () => {},
      },
      URLSearchParams,
      Object,
      Array,
      Number,
      String,
      Boolean,
      Date,
      JSON,
      Promise,
      Error,
      isNaN,
      isFinite,
      encodeURIComponent,
      setTimeout: () => 1,
      clearTimeout: () => {},
      setInterval: (fn) => {
        pollCallback = fn;
        return 1;
      },
      fetch: async (url, opts) => {
        fetchCalls.push({ url, opts });
        if (url === '/api/health') {
          return { ok: true, status: 200, json: async () => health };
        }
        if (url === '/api/places') {
          return { ok: true, status: 200, json: async () => ({ ok: true, places }) };
        }
        if (url.startsWith('/api/snippets?')) {
          return {
            ok: true,
            status: 200,
            json: async () => ({
              ok: true,
              snippets,
              counts: { current: 1, all: 2 },
              readOnly: health.readOnly,
            }),
          };
        }
        if (url === '/api/snippets/card-1' && (!opts || !opts.method || opts.method === 'GET')) {
          return {
            ok: true,
            status: 200,
            json: async () => ({
              ok: true,
              snippet: {
                ...snippets[0],
                conversationContext: {
                  sessionOpening: 'Opening context line',
                  prompt: 'Trigger prompt line',
                  recentTurns: [{ role: 'assistant', text: 'Previous turn text' }],
                },
                notes: [{ id: 'n-0', author: 'alice', content: 'Existing note body', createdAt: '2026-12-01T10:02:00Z' }],
              },
            }),
          };
        }
        if (url === '/api/snippets/card-1/notes' && opts?.method === 'POST') {
          const reqBody = JSON.parse(opts.body);
          return {
            ok: true,
            status: 200,
            json: async () => ({
              ok: true,
              snippet: {
                ...snippets[0],
                notes: [
                  { id: 'n-0', author: 'alice', content: 'Existing note body', createdAt: '2026-12-01T10:02:00Z' },
                  { id: 'n-1', author: 'me', content: reqBody.text, createdAt: '2026-12-01T10:10:00Z' },
                ],
              },
            }),
          };
        }
        if (url.startsWith('/api/snippets/') && opts?.method === 'PATCH') {
          const reqBody = JSON.parse(opts.body);
          const id = decodeURIComponent(url.slice('/api/snippets/'.length));
          const target = snippets.find((s) => s.id === id) || snippets[0];
          const updated = { ...target };
          if (Object.hasOwn(reqBody, 'title')) updated.title = reqBody.title;
          if (Object.hasOwn(reqBody, 'archived')) {
            updated.status = reqBody.archived ? 'synthesized' : 'ready';
          }
          return { ok: true, status: 200, json: async () => ({ ok: true, snippet: updated }) };
        }
        if (url.startsWith('/api/snippets/') && opts?.method === 'DELETE') {
          return { ok: true, status: 200, json: async () => ({ ok: true, deleted: true }) };
        }
        if (url.startsWith('/api/export?')) {
          return { ok: true, status: 200, text: async () => '# Exported Content' };
        }
        if (url === '/api/import' && opts?.method === 'POST') {
          return { ok: true, status: 200, json: async () => ({ ok: true, imported: 2, skipped: 1, createdIds: ['c1', 'c2'], errors: [] }) };
        }
        return { ok: true, status: 200, json: async () => ({ ok: true }) };
      },
    };
    sandbox.window = sandbox;
    vm.runInNewContext(inlineScript, sandbox, { filename: 'web-ui-p1-inline.js' });
    return {
      byId,
      doc,
      fetchCalls,
      downloadedLinks,
      triggerPoll: () => pollCallback && pollCallback(),
    };
  }

  const flush = () => new Promise((r) => setTimeout(r, 25));

  const rw = createUiHarness({ readOnly: false });
  await flush();

  assert.equal(rw.byId.get('tabCurrent').textContent, '本会话 (1)');
  assert.equal(rw.byId.get('tabAll').textContent, '全部 (2)');
  assert.equal(rw.byId.get('readOnlyBadge').classList.contains('hidden'), true);

  rw.byId.get('placeFilter').value = 'project/alpha';
  rw.byId.get('placeFilter').dispatch('change');
  await flush();
  assert.equal(
    rw.fetchCalls.some((c) => c.url.includes('place=project%2Falpha')),
    true
  );

  rw.byId.get('placeFilter').value = '__unplaced__';
  rw.byId.get('placeFilter').dispatch('change');
  await flush();
  assert.equal(
    rw.fetchCalls.some((c) => c.url.includes('unplaced=1')),
    true
  );

  rw.byId.get('sourceFilter').value = 'web';
  rw.byId.get('sourceFilter').dispatch('change');
  await flush();
  assert.equal(
    rw.fetchCalls.some((c) => c.url.includes('source=web')),
    true
  );

  rw.byId.get('statusFilter').value = 'synthesized';
  rw.byId.get('statusFilter').dispatch('change');
  await flush();
  assert.equal(
    rw.fetchCalls.some((c) => c.url.includes('status=synthesized')),
    true
  );

  const list = rw.byId.get('snippetList');
  const firstCard = () => list.children.find((c) => c.getAttribute('data-snippet-id') === 'card-1');

  const detailsBtn = findAll(firstCard(), (e) => e.getAttribute('data-action') === 'details')[0];
  detailsBtn.click();
  await flush();
  assert.equal(
    rw.fetchCalls.some((c) => c.url === '/api/snippets/card-1' && (!c.opts || !c.opts.method)),
    true
  );
  const detailsPanel = findAll(firstCard(), (e) => e.getAttribute('data-details-panel') === 'card-1')[0];
  assert.ok(detailsPanel);
  assert.match(detailsPanel.textContent, /Opening context line/);
  assert.match(detailsPanel.textContent, /Trigger prompt line/);
  assert.match(detailsPanel.textContent, /Previous turn text/);
  assert.match(detailsPanel.textContent, /Existing note body/);

  const noteInput = findAll(firstCard(), (e) => e.getAttribute('data-note-input') === 'card-1')[0];
  noteInput.value = 'Fresh note from UI';
  noteInput.dispatch('input');
  rw.doc.activeElement = noteInput;
  rw.triggerPoll();
  await flush();
  assert.equal(
    findAll(firstCard(), (e) => e.getAttribute('data-note-input') === 'card-1')[0],
    noteInput
  );
  rw.doc.activeElement = null;

  const submitNoteBtn = findAll(firstCard(), (e) => e.getAttribute('data-action') === 'submit-note')[0];
  submitNoteBtn.click();
  await flush();
  const notePost = rw.fetchCalls.find((c) => c.url === '/api/snippets/card-1/notes');
  assert.ok(notePost);
  assert.deepEqual(JSON.parse(notePost.opts.body), { text: 'Fresh note from UI' });
  assert.match(firstCard().textContent, /Fresh note from UI/);

  const editBtn = findAll(firstCard(), (e) => e.getAttribute('data-action') === 'edit')[0];
  editBtn.click();
  const editPanel = findAll(firstCard(), (e) => e.getAttribute('data-edit-panel') === 'card-1')[0];
  assert.ok(editPanel);

  rw.triggerPoll();
  await flush();
  assert.equal(
    findAll(firstCard(), (e) => e.getAttribute('data-edit-panel') === 'card-1')[0],
    editPanel
  );

  const titleField = findAll(editPanel, (e) => e.getAttribute('data-edit-field') === 'title')[0];
  const tagsField = findAll(editPanel, (e) => e.getAttribute('data-edit-field') === 'customTagsText')[0];
  assert.equal(tagsField.value, 'custom-a');
  titleField.value = 'Edited Title';
  titleField.dispatch('input');
  tagsField.value = 'custom-b project/should-be-ignored #role/evidence';
  tagsField.dispatch('input');

  const saveBtn = findAll(editPanel, (e) => e.getAttribute('data-action') === 'save-edit')[0];
  saveBtn.click();
  await flush();
  const editPatch = rw.fetchCalls.find((c) => c.url === '/api/snippets/card-1' && c.opts?.method === 'PATCH');
  assert.ok(editPatch);
  const editPayload = JSON.parse(editPatch.opts.body);
  assert.equal(editPayload.title, 'Edited Title');
  assert.deepEqual(editPayload.addTags, ['custom-b']);
  assert.deepEqual(editPayload.removeTags, ['custom-a']);

  const placeAddSelect = findAll(firstCard(), (e) => e.getAttribute('data-place-add') === 'card-1')[0];
  assert.ok(placeAddSelect);
  placeAddSelect.value = 'topic/perf';
  placeAddSelect.dispatch('change');
  await flush();
  assert.equal(
    rw.fetchCalls.some(
      (c) =>
        c.url === '/api/snippets/card-1' &&
        c.opts?.method === 'PATCH' &&
        JSON.parse(c.opts.body).addTags?.[0] === 'topic/perf'
    ),
    true
  );

  const removePlaceBtn = findAll(firstCard(), (e) => e.getAttribute('data-remove-place') === 'project/alpha')[0];
  assert.ok(removePlaceBtn);
  removePlaceBtn.click();
  await flush();
  assert.equal(
    rw.fetchCalls.some(
      (c) =>
        c.url === '/api/snippets/card-1' &&
        c.opts?.method === 'PATCH' &&
        JSON.parse(c.opts.body).removeTags?.[0] === 'project/alpha'
    ),
    true
  );

  const archiveBtn = findAll(firstCard(), (e) => e.getAttribute('data-action') === 'toggle-archive')[0];
  archiveBtn.click();
  await flush();
  assert.equal(
    rw.fetchCalls.some(
      (c) =>
        c.url === '/api/snippets/card-1' &&
        c.opts?.method === 'PATCH' &&
        JSON.parse(c.opts.body).archived === true
    ),
    true
  );

  const secondCard = list.children.find((c) => c.getAttribute('data-snippet-id') === 'card-2');
  const unarchiveBtn = findAll(secondCard, (e) => e.getAttribute('data-action') === 'toggle-archive')[0];
  assert.equal(unarchiveBtn.textContent, '取消归档');
  unarchiveBtn.click();
  await flush();
  assert.equal(
    rw.fetchCalls.some(
      (c) =>
        c.url === '/api/snippets/card-2' &&
        c.opts?.method === 'PATCH' &&
        JSON.parse(c.opts.body).archived === false
    ),
    true
  );

  const deleteBtn = findAll(firstCard(), (e) => e.getAttribute('data-action') === 'delete')[0];
  deleteBtn.click();
  const confirmBar = findAll(firstCard(), (e) => e.getAttribute('data-delete-confirm') === 'card-1')[0];
  assert.ok(confirmBar);
  const cancelDeleteBtn = findAll(confirmBar, (e) => e.getAttribute('data-action') === 'cancel-delete')[0];
  cancelDeleteBtn.click();
  assert.equal(findAll(firstCard(), (e) => e.getAttribute('data-delete-confirm') === 'card-1').length, 0);
  assert.equal(rw.fetchCalls.some((c) => c.opts?.method === 'DELETE'), false);

  findAll(firstCard(), (e) => e.getAttribute('data-action') === 'delete')[0].click();
  const confirmBar2 = findAll(firstCard(), (e) => e.getAttribute('data-delete-confirm') === 'card-1')[0];
  assert.ok(confirmBar2);
  const confirmDeleteBtn = findAll(confirmBar2, (e) => e.getAttribute('data-action') === 'confirm-delete')[0];
  confirmDeleteBtn.click();
  await flush();
  assert.equal(
    rw.fetchCalls.some((c) => c.url === '/api/snippets/card-1' && c.opts?.method === 'DELETE'),
    true
  );

  rw.byId.get('exportMdBtn').click();
  await flush();
  const exportMdCall = rw.fetchCalls.find((c) => c.url.startsWith('/api/export?') && c.url.includes('format=md'));
  assert.ok(exportMdCall);
  assert.equal(exportMdCall.opts.headers['X-Sidecar-Token'], 'vm-token');
  assert.equal(rw.downloadedLinks.some((l) => l.download === 'coding-rewind-export.md'), true);

  rw.byId.get('exportJsonBtn').click();
  await flush();
  assert.equal(rw.downloadedLinks.some((l) => l.download === 'coding-rewind-export.json'), true);

  const fileInput = rw.byId.get('importFileInput');
  fileInput.files = [{ text: async () => JSON.stringify([{ text: 'Imported via UI' }]) }];
  fileInput.dispatch('change');
  await flush();
  const importCall = rw.fetchCalls.find((c) => c.url === '/api/import' && c.opts?.method === 'POST');
  assert.ok(importCall);
  assert.match(rw.byId.get('toast').textContent, /新增 2 条，跳过 1 条/);

  rw.byId.get('langBtn').click();
  assert.equal(rw.byId.get('tabCurrent').textContent, 'This Chat (1)');
  assert.equal(rw.byId.get('tabAll').textContent, 'All (2)');

  const ro = createUiHarness({ readOnly: true });
  await flush();
  assert.equal(ro.byId.get('readOnlyBadge').classList.contains('hidden'), false);
  assert.equal(ro.byId.get('readOnlyBadge').textContent, '只读');
  assert.equal(ro.byId.get('importJsonBtn').disabled, true);
  const roCard = ro.byId.get('snippetList').children.find((c) => c.getAttribute('data-snippet-id') === 'card-1');
  assert.equal(findAll(roCard, (e) => e.getAttribute('data-action') === 'edit')[0].disabled, true);
  assert.equal(findAll(roCard, (e) => e.getAttribute('data-action') === 'toggle-archive')[0].disabled, true);
  assert.equal(findAll(roCard, (e) => e.getAttribute('data-action') === 'delete')[0].disabled, true);
  assert.equal(findAll(roCard, (e) => e.getAttribute('data-remove-place')).length, 0);
  assert.equal(findAll(roCard, (e) => e.getAttribute('data-place-add')).length, 0);
  findAll(roCard, (e) => e.getAttribute('data-action') === 'details')[0].click();
  await flush();
  const roCardOpen = ro.byId.get('snippetList').children.find((c) => c.getAttribute('data-snippet-id') === 'card-1');
  assert.equal(findAll(roCardOpen, (e) => e.getAttribute('data-note-input') === 'card-1')[0].disabled, true);
  assert.equal(findAll(roCardOpen, (e) => e.getAttribute('data-action') === 'submit-note')[0].disabled, true);
});
