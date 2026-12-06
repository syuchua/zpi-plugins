import test from 'node:test';
import assert from 'node:assert/strict';
import { mkdtempSync, mkdirSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import setupLsp from '../plugins/lsp/plugin.mjs';

function createHarness(cwd) {
  const tools = new Map();
  const commands = new Map();
  const hooks = new Map();
  let disposeFn = null;
  const api = {
    tool: (def) => tools.set(def.name, def),
    command: (def) => commands.set(def.name, def),
    on: (ev, fn) => hooks.set(ev, fn),
    onDispose: (fn) => { disposeFn = fn; },
  };
  setupLsp(api);
  const context = {
    session: { id: 'test-session', cwd },
    signal: new AbortController().signal,
    progress: () => {},
  };
  return { tools, commands, hooks, dispose: () => disposeFn?.(), context };
}

test('lsp plugin: diagnostics, definition, references, hover, symbols, and tool_result appendNote', async () => {
  const ws = mkdtempSync(join(tmpdir(), 'zpi-lsp-test-'));
  const fakeServer = resolve('test/fake-lsp-server.mjs');
  const prevEnv = process.env.ZPI_LSP_CONFIG;
  try {
    mkdirSync(join(ws, '.zpi'), { recursive: true });
    writeFileSync(
      join(ws, '.zpi', 'lsp.json'),
      JSON.stringify({
        autoDiagnostics: true,
        diagnosticsWaitMs: 1000,
        servers: {
          zig: {
            command: process.execPath,
            args: [fakeServer],
            extensions: ['.zig'],
          },
        },
      }),
    );
    delete process.env.ZPI_LSP_CONFIG;

    const samplePath = join(ws, 'main.zig');
    writeFileSync(
      samplePath,
      'pub fn add(a: u32, b: u32) u32 {\n  const x: BROKEN_TYPE = a + b;\n  return x;\n}\n',
    );

    const h = createHarness(ws);
    try {
      // 1. Live diagnostics tool
      const diag = await h.tools.get('diagnostics').run({ path: 'main.zig' }, h.context);
      assert.match(diag.text, /1 errors, 0 warnings/);
      assert.match(diag.text, /BROKEN_TYPE/);
      assert.equal(diag.details.errors, 1);

      // 2. Definition / references / hover / symbols
      const def = await h.tools.get('definition').run({ path: 'main.zig', line: 3, character: 10 }, h.context);
      assert.match(def.text, /main\.zig:1:5/);

      const refs = await h.tools.get('references').run({ path: 'main.zig', line: 1, character: 8 }, h.context);
      assert.equal(refs.details.count, 2);

      const hover = await h.tools.get('hover').run({ path: 'main.zig', line: 1, character: 8 }, h.context);
      assert.match(hover.text, /pub fn add/);

      const docSyms = await h.tools.get('symbols').run({ path: 'main.zig' }, h.context);
      assert.match(docSyms.text, /Function add \(line 1\)/);

      const wsSyms = await h.tools.get('symbols').run({ query: 'add' }, h.context);
      assert.match(wsSyms.text, /Function add \(main\.zig:1\)/);

      // 3. Post-edit tool_result hook returns appendNote when errors exist
      writeFileSync(
        samplePath,
        'pub fn add(a: u32, b: u32) u32 {\n  const UNUSED_VAR = 1;\n  const y: BROKEN_TYPE = a;\n  return y;\n}\n',
      );
      const hookNote = await h.hooks.get('tool_result')(
        { tool: 'edit', isError: false, summary: 'Edited main.zig', path: 'main.zig' },
        h.context,
      );
      assert.ok(hookNote && typeof hookNote.appendNote === 'string');
      assert.match(hookNote.appendNote, /1 errors, 1 warnings/);
      assert.ok(Buffer.byteLength(hookNote.appendNote, 'utf8') <= 2048);

      // 4. Clean edit returns null (silent when 0 diagnostics)
      writeFileSync(samplePath, 'pub fn add(a: u32, b: u32) u32 {\n  return a + b;\n}\n');
      const cleanNote = await h.hooks.get('tool_result')(
        { tool: 'edit', isError: false, summary: 'Edited main.zig', path: 'main.zig' },
        h.context,
      );
      assert.equal(cleanNote, null);

      // 5. Status & restart commands
      const st = await h.commands.get('status').run('', h.context);
      assert.match(st.text, /zig \[\.zig\]: running/);

      const restart = await h.commands.get('restart').run('zig', h.context);
      assert.match(restart.text, /Stopped 1/);
    } finally {
      await h.dispose();
    }
  } finally {
    if (prevEnv === undefined) delete process.env.ZPI_LSP_CONFIG;
    else process.env.ZPI_LSP_CONFIG = prevEnv;
    rmSync(ws, { recursive: true, force: true });
  }
});
