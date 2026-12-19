// End-to-end test for the pure-Zig `zpi-web` plugin binary against a real `zpi` CLI.
// Exercises HTTP auth, RPC streaming, approvals, cancellation, disconnect abort,
// session history, scoped file editing, Git diffs, and `--export-extension`.
import assert from 'node:assert/strict';
import { execFileSync, spawn } from 'node:child_process';
import { once } from 'node:events';
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync, symlinkSync, existsSync } from 'node:fs';
import { createServer } from 'node:http';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { setTimeout as pause } from 'node:timers/promises';

const webBin = resolve(process.argv[2] || 'zig-out/bin/zpi-web');
const zpiBin = resolve(process.argv[3] || '../zpi/zig-out/bin/zpi');

const home = mkdtempSync(join(tmpdir(), 'zpi-web-zig-test-'));
const workspace = join(home, 'project');
mkdirSync(workspace);

const model = createServer(async (req, res) => {
  let body = '';
  for await (const chunk of req) body += chunk;
  const { messages } = JSON.parse(body);
  const last = messages.at(-1);
  const write = last.role === 'user' && last.content.startsWith('write-');
  const delta = write ? {
    tool_calls: [{
      index: 0, id: 'call_write', type: 'function',
      function: { name: 'write', arguments: JSON.stringify({ path: last.content + '.txt', content: 'approved' }) },
    }],
  } : { content: '**你好**<b>!' };
  res.writeHead(200, { 'Content-Type': 'text/event-stream' });
  res.write('data: ' + JSON.stringify({ choices: [{ index: 0, delta, finish_reason: write ? 'tool_calls' : 'stop' }] }) + '\n\n');
  res.end('data: [DONE]\n\n');
});
model.listen(0, '127.0.0.1');
await once(model, 'listening');

const baseEnv = {
  HOME: home,
  PATH: process.env.PATH,
  PI_CODING_AGENT_DIR: join(home, '.zpi/agent'),
  OPENAI_API_KEY: 'offline',
};

async function startZigBridge({ edit = false, mcp = false, allowPlayground = false } = {}) {
  const args = [
    '--workspace', workspace,
    '--binary', zpiBin,
    '--no-proxy',
    '--provider', 'openai',
    '--model', 'fixture',
    '--endpoint', `http://127.0.0.1:${model.address().port}/v1`,
    '--tools', 'write',
  ];
  if (edit) args.push('--edit');
  if (mcp) args.push('--mcp');
  if (allowPlayground) args.push('--allow-playground');

  const child = spawn(webBin, args, { env: baseEnv, stdio: ['ignore', 'pipe', 'pipe'] });
  let out = '';
  let errOut = '';
  child.stderr.on('data', c => { errOut += c.toString(); });

  const info = await new Promise((resolveReady, rejectReady) => {
    const timer = setTimeout(() => rejectReady(new Error(`zpi-web startup timed out. stdout=${out} stderr=${errOut}`)), 10000);
    child.stdout.on('data', chunk => {
      out += chunk.toString();
      const originMatch = /^Zpi Web\s+(http:\/\/127\.0\.0\.1:\d+)$/m.exec(out);
      const tokenMatch = /^Pairing code\s+(\S+)$/m.exec(out);
      if (originMatch && tokenMatch) {
        clearTimeout(timer);
        resolveReady({ origin: originMatch[1], token: tokenMatch[1] });
      }
    });
    child.once('exit', (code, sig) => {
      clearTimeout(timer);
      rejectReady(new Error(`zpi-web exited early (code=${code}, sig=${sig}): ${errOut}`));
    });
  });

  return {
    ...info,
    async close() {
      if (child.exitCode === null) {
        child.kill('SIGTERM');
        await Promise.race([once(child, 'exit'), pause(3000)]);
        if (child.exitCode === null) child.kill('SIGKILL');
      }
    },
  };
}

let bridge;
function post(name, body = {}, headers = {}, signal = AbortSignal.timeout(10000)) {
  return fetch(bridge.origin + '/api/' + name, {
    method: 'POST',
    headers: {
      'Content-Type': 'application/json',
      Origin: bridge.origin,
      Authorization: 'Bearer ' + bridge.token,
      ...headers,
    },
    body: JSON.stringify(body),
    signal,
  });
}
async function api(name, body, status = 200) {
  const response = await post(name, body);
  const data = await response.json();
  assert.equal(response.status, status, `${name} expected ${status} got ${response.status}: ${JSON.stringify(data)}`);
  return data;
}
async function turn(text, decision) {
  const controller = new AbortController();
  const response = await post('turn', { text }, {}, AbortSignal.any([controller.signal, AbortSignal.timeout(10000)]));
  assert.equal(response.status, 200);
  const events = [];
  let buffer = '';
  for await (const chunk of response.body.pipeThrough(new TextDecoderStream())) {
    buffer += chunk;
    const lines = buffer.split('\n');
    buffer = lines.pop();
    for (const line of lines) {
      if (!line.trim()) continue;
      const event = JSON.parse(line);
      events.push(event);
      if (event.type !== 'approval_request') continue;
      assert.equal(event.capability, 'filesystem.write');
      await api('turn', { text: 'busy' }, 409);
      if (decision === 'disconnect') { controller.abort(); return events; }
      if (decision === 'stop') await api('stop');
      else await api('approval', { decision, requestId: event.requestId });
    }
  }
  return events;
}

try {
  // 1. Verify --export-extension produces complete extension assets.
  const extDir = join(home, 'ext-out');
  execFileSync(webBin, ['--export-extension', extDir], { env: baseEnv });
  const manifest = JSON.parse(readFileSync(join(extDir, 'manifest.json'), 'utf8'));
  assert.equal(manifest.manifest_version, 3);
  assert.equal(manifest.host_permissions, undefined);
  assert.ok(readFileSync(join(extDir, 'index.html'), 'utf8').includes('zpi web --workspace'));
  assert.ok(existsSync(join(extDir, 'core.mjs')));

  // 1b. Fuzz-test markdown.mjs across every streaming prefix (e.g. "- ", "### ", "1. ", "> ", "```").
  {
    const mkNode = (tag) => ({ tag, children: [], textContent: '', className: '', append(...a) { this.children.push(...a); } });
    globalThis.document = {
      createDocumentFragment: () => mkNode('#frag'),
      createElement: (tag) => mkNode(tag),
      createTextNode: (t) => ({ text: t }),
    };
    const { renderMarkdown } = await import('../plugins/web/src/assets/markdown.mjs');
    const sample = '# H1\n## H2\n###### H6\n- item 1\n- \n1. num\n1. \n> quote\n> \n| A | B |\n| --- | --- |\n| 1 | `x` |\n```zig\nconst a = 1;\n```\n**bold** [ok](https://example.com) [bad](javascript:alert(1))';
    for (let len = 1; len <= sample.length; len++) {
      renderMarkdown(sample.slice(0, len));
    }
    delete globalThis.document;
  }

  // 2. Setup temporary Git workspace with symlinks and Unicode path.
  const git = (...args) => execFileSync('git', args, { cwd: workspace, env: baseEnv });
  git('init', '-q');
  mkdirSync(join(workspace, 'src'));
  const path = 'src/a file 中文.txt';
  writeFileSync(join(workspace, path), 'first\nsecond\n');
  git('add', '.');
  git('-c', 'user.name=Test', '-c', 'user.email=test@example.invalid', 'commit', '-qm', 'initial');
  symlinkSync(home, join(workspace, 'link'));
  symlinkSync(join(workspace, path), join(workspace, 'shortcut'));

  // 3. Exercise read-only bridge.
  bridge = await startZigBridge({ edit: false });
  const html = await (await fetch(bridge.origin)).text();
  assert.ok(html.includes('workspace.mjs') && !html.includes(bridge.token));
  assert.equal((await fetch(bridge.origin + '/markdown.mjs')).status, 200);
  assert.equal((await fetch(bridge.origin + '/bridge.mjs')).status, 403);
  assert.equal((await post('state', {}, { Origin: 'https://example.invalid' })).status, 403);
  assert.equal((await post('state', {}, { Authorization: 'Bearer wrong' })).status, 403);

  const state = await api('state');
  assert.equal(state.security, 'secure');
  assert.equal(state.edit, false);
  assert.equal(state.planMode, false);
  assert.ok(state.stats && typeof state.stats.contextWindow === 'number');
  const stats = await api('stats');
  assert.equal(typeof stats.totalMessages, 'number');
  assert.equal((await api('plan', { enabled: true })).planMode, true);
  assert.equal((await api('plan', { enabled: false })).planMode, false);
  await api('plan', { enabled: 'bad' }, 400);
  const comp = await api('compact', {});
  assert.equal(typeof comp.compacted, 'boolean');
  assert.ok(comp.snapshot && comp.snapshot.root);
  assert.ok(Array.isArray(await api('models')));
  assert.equal((await api('thinking', { level: 'low' })).thinking, 'low');
  await api('thinking', { level: 'unknown' }, 400);
  await api('model', { provider: 'not-a-provider', id: 'no-model' }, 400);
  await api('unknown', {}, 404);
  await api('turn', { text: 'x'.repeat(262145) }, 400);
  await api('read', { path: 'x'.repeat(1024 * 1024) }, 413);
  assert.equal((await api('read', { path })).text, 'first\nsecond\n');
  await api('save', { path: 'file', version: null, text: 'test' }, 403);
  for (const name of ['../file', '/etc/passwd', '.git/config', 'link/file', 'shortcut', '.env']) {
    await api('read', { path: name }, 400);
  }
  await api('resume', { session: '../file' }, 400);
  await api('approval', { requestId: 'expired', decision: 'allow_once' }, 400);

  const allowed = await turn('write-allowed', 'allow_once');
  assert.deepEqual(allowed.map(e => e.type), ['tool', 'approval_request', 'result', 'delta', 'done']);
  assert.equal(allowed[3].text, '**你好**<b>!');
  assert.equal(readFileSync(join(workspace, 'write-allowed.txt'), 'utf8'), 'approved');

  const recent = await api('sessions');
  assert.equal(recent[0].basename, state.session);
  assert.equal((await api('new')).total, 0);
  assert.equal((await api('resume', { session: state.session })).messages.at(-1).text, allowed[3].text);

  for (const decision of ['deny', 'stop', 'disconnect']) {
    const events = await turn('write-' + decision, decision);
    assert.ok(events.some(e => e.type === 'approval_request'));
    if (decision === 'stop') assert.equal(events.at(-1).type, 'error');
    if (decision === 'disconnect') {
      for (let i = 0; i < 100; i++) {
        if ((await post('state')).ok) break;
        await pause(20);
      }
      await api('state');
    }
    assert.equal(existsSync(join(workspace, 'write-' + decision + '.txt')), false);
  }

  // 4. Exercise editable bridge (--edit), optimistic concurrency, and Git diffs.
  await bridge.close();
  bridge = await startZigBridge({ edit: true, mcp: true, allowPlayground: true });
  const file = await api('read', { path });
  const updated = { path, version: file.version, text: 'first\nthird\n' };
  await api('save', updated);
  await api('save', updated, 409);
  await api('save', { path: 'link/oops', version: null, text: 'test' }, 400);
  const create = { path: 'src/new.txt', version: null, text: 'created\n' };
  await api('save', create);
  await api('save', create, 400);
  assert.ok((await api('list', { path: 'src' })).entries.some(item => item.name === 'new.txt'));
  assert.ok((await api('changes')).entries.some(item => item.path === path));
  assert.match((await api('diff', { path })).patch, /-second\n\+third/);
  assert.match((await api('diff', create)).patch, /\+created/);

  // 5. Exercise Streamable HTTP MCP endpoint (`/mcp`) with Playground CORS + PNA + Bearer token.
  const preflight = await fetch(bridge.origin + '/mcp', {
    method: 'OPTIONS',
    headers: { Origin: 'https://zpi.yuchu.me', 'Access-Control-Request-Method': 'POST' },
  });
  assert.equal(preflight.status, 204);
  assert.equal(preflight.headers.get('access-control-allow-origin'), 'https://zpi.yuchu.me');
  assert.equal(preflight.headers.get('access-control-allow-private-network'), 'true');

  const blockedOrigin = await fetch(bridge.origin + '/mcp', {
    method: 'OPTIONS',
    headers: { Origin: 'https://evil.example' },
  });
  assert.equal(blockedOrigin.status, 403);

  const unauthMcp = await fetch(bridge.origin + '/mcp', {
    method: 'POST',
    headers: { Origin: 'https://zpi.yuchu.me', 'Content-Type': 'application/json' },
    body: JSON.stringify({ jsonrpc: '2.0', id: 1, method: 'ping' }),
  });
  assert.equal(unauthMcp.status, 401);

  const mcpPost = async (payload, sid = '') => {
    const r = await fetch(bridge.origin + '/mcp', {
      method: 'POST',
      headers: {
        Origin: 'https://zpi.yuchu.me',
        Authorization: 'Bearer ' + bridge.token,
        'Content-Type': 'application/json',
        ...(sid ? { 'Mcp-Session-Id': sid } : {}),
      },
      body: JSON.stringify(payload),
    });
    return { status: r.status, sid: r.headers.get('mcp-session-id'), body: r.status === 202 ? null : await r.json() };
  };

  const initRes = await mcpPost({ jsonrpc: '2.0', id: 1, method: 'initialize', params: { protocolVersion: '2025-11-25', capabilities: {}, clientInfo: { name: 'test', version: '1' } } });
  assert.equal(initRes.status, 200);
  assert.equal(initRes.body.result.serverInfo.name, 'zpi-web');
  assert.ok(initRes.sid && initRes.sid.length > 0);

  const notifRes = await mcpPost({ jsonrpc: '2.0', method: 'notifications/initialized' }, initRes.sid);
  assert.equal(notifRes.status, 202);

  const listRes = await mcpPost({ jsonrpc: '2.0', id: 2, method: 'tools/list' }, initRes.sid);
  assert.ok(listRes.body.result.tools.some(t => t.name === 'workspace_read'));
  assert.ok(listRes.body.result.tools.some(t => t.name === 'workspace_write'));
  assert.ok(listRes.body.result.tools.some(t => t.name === 'zpi_status'));

  const readRes = await mcpPost({ jsonrpc: '2.0', id: 3, method: 'tools/call', params: { name: 'workspace_read', arguments: { path: 'src/new.txt' } } }, initRes.sid);
  assert.equal(readRes.body.result.isError, false);
  assert.match(readRes.body.result.content[0].text, /created/);

  const statusRes = await mcpPost({ jsonrpc: '2.0', id: 4, method: 'tools/call', params: { name: 'zpi_status', arguments: {} } }, initRes.sid);
  assert.equal(statusRes.body.result.isError, false);
  assert.match(statusRes.body.result.content[0].text, /fixture/);

  console.log('Pure-Zig zpi-web passed real RPC, approvals, cancellation, disconnect, sessions, scoped files, Git diffs, MCP /mcp endpoint, and extension export.');
} finally {
  await bridge?.close();
  model.close();
  model.closeAllConnections();
  rmSync(home, { recursive: true, force: true });
}
