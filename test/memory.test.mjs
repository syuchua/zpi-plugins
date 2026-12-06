import test from 'node:test';
import assert from 'node:assert/strict';
import { existsSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import setupMemory from '../plugins/memory/plugin.mjs';

function createHarness(cwd) {
  const tools = new Map();
  const commands = new Map();
  const hooks = new Map();
  const api = {
    tool: (def) => tools.set(def.name, def),
    command: (def) => commands.set(def.name, def),
    on: (ev, fn) => hooks.set(ev, fn),
    onDispose: () => {},
  };
  setupMemory(api);
  const context = {
    session: { id: 'mem-session', cwd },
    signal: new AbortController().signal,
    progress: () => {},
  };
  return { tools, commands, hooks, context };
}

test('memory plugin: project/global scopes, bilingual BM25 search, and bounded context_snippet', () => {
  const ws = mkdtempSync(join(tmpdir(), 'zpi-mem-ws-'));
  const agentDir = mkdtempSync(join(tmpdir(), 'zpi-mem-agent-'));
  const prevAgent = process.env.ZPI_AGENT_DIR;
  process.env.ZPI_AGENT_DIR = agentDir;
  try {
    const h = createHarness(ws);

    // Empty store produces null context_snippet and does not create .zpi/memories.json on turn_end.
    assert.equal(h.hooks.get('context_snippet')({ reason: 'startup' }, h.context), null);
    h.hooks.get('turn_end')({ reason: 'stop', hasToolCalls: false }, h.context);
    assert.equal(existsSync(join(ws, '.zpi', 'memories.json')), false);

    // Save project + global memories (including Chinese + pinned)
    h.tools.get('remember').run(
      {
        key: 'build-cmd',
        value: 'Use zig build test -Ddebug for fast unit tests and zig build install native-fixtures for E2E.',
        tags: ['zig', 'ci'],
        pinned: true,
      },
      h.context,
    );
    h.tools.get('remember').run(
      {
        key: 'release-rule',
        value: '发布前必须通过全平台 CI，并且遵循语义化版本规范。',
        tags: ['release', '规范'],
      },
      h.context,
    );
    h.tools.get('remember').run(
      {
        key: 'reply-language',
        value: 'Prefer concise Chinese responses with file links.',
        scope: 'global',
        pinned: true,
      },
      h.context,
    );

    // English BM25 search
    const zigRes = h.tools.get('recall').run({ query: 'zig debug tests' }, h.context);
    assert.match(zigRes.text, /build-cmd/);
    assert.equal(zigRes.details.count, 1);

    // Chinese BM25 search
    const zhRes = h.tools.get('recall').run({ query: '语义化版本' }, h.context);
    assert.match(zhRes.text, /release-rule/);

    // Tag filter + scope filter
    const globalRes = h.tools.get('recall').run({ scope: 'global' }, h.context);
    assert.match(globalRes.text, /reply-language/);
    assert.doesNotMatch(globalRes.text, /build-cmd/);

    // Passive context_snippet prioritizes pinned project, then pinned global, then recent
    const snippet = h.hooks.get('context_snippet')({ reason: 'startup' }, h.context);
    assert.ok(snippet && typeof snippet.text === 'string');
    assert.ok(Buffer.byteLength(snippet.text, 'utf8') <= 4096);
    assert.ok(snippet.text.indexOf('build-cmd') < snippet.text.indexOf('reply-language'));
    assert.ok(snippet.text.indexOf('reply-language') < snippet.text.indexOf('release-rule'));

    // Slash commands
    const cmdRemember = h.commands.get('remember').run('style-tip Keep modules focused and under 800 lines.', h.context);
    assert.match(cmdRemember.text, /Remembered "style-tip"/);
    const cmdSearch = h.commands.get('search').run('modules', h.context);
    assert.match(cmdSearch.text, /style-tip/);
    const cmdForget = h.commands.get('forget').run('style-tip', h.context);
    assert.match(cmdForget.text, /Forgot "style-tip"/);

    // Stress-test context_snippet 4 KiB budget with many entries
    for (let i = 0; i < 40; i++) {
      h.tools.get('remember').run(
        { key: `note-${i}`, value: `Entry ${i}: ` + 'x'.repeat(220) },
        h.context,
      );
    }
    const bounded = h.hooks.get('context_snippet')({ reason: 'compaction' }, h.context);
    assert.ok(bounded && Buffer.byteLength(bounded.text, 'utf8') <= 3600);
    assert.match(bounded.text, /more memories available/);
  } finally {
    if (prevAgent === undefined) delete process.env.ZPI_AGENT_DIR;
    else process.env.ZPI_AGENT_DIR = prevAgent;
    rmSync(ws, { recursive: true, force: true });
    rmSync(agentDir, { recursive: true, force: true });
  }
});
