import { existsSync, readFileSync } from 'node:fs';
import { isAbsolute, relative, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import { LspClient } from './client.mjs';
import {
  languageIdForPath,
  listServerStatuses,
  loadLspConfig,
  resolveServerForPath,
} from './servers.mjs';

const SEVERITY_LABEL = { 1: 'error', 2: 'warning', 3: 'info', 4: 'hint' };
const SYMBOL_KIND = {
  1: 'File', 2: 'Module', 3: 'Namespace', 4: 'Package', 5: 'Class', 6: 'Method',
  7: 'Property', 8: 'Field', 9: 'Constructor', 10: 'Enum', 11: 'Interface',
  12: 'Function', 13: 'Variable', 14: 'Constant', 15: 'String', 16: 'Number',
  17: 'Boolean', 18: 'Array', 19: 'Object', 20: 'Key', 21: 'Null',
  22: 'EnumMember', 23: 'Struct', 24: 'Event', 25: 'Operator', 26: 'TypeParameter',
};
const MAX_NOTE_BYTES = 1900;

function resolveWorkspacePath(cwd, rawPath) {
  const trimmed = String(rawPath ?? '').trim();
  if (!trimmed) throw new Error('File path is required.');
  const abs = isAbsolute(trimmed) ? resolve(trimmed) : resolve(cwd, trimmed);
  if (!existsSync(abs)) throw new Error(`File not found: ${trimmed}`);
  return abs;
}

function displayPath(cwd, filePath) {
  const rel = relative(cwd, filePath);
  return rel && !rel.startsWith('..') && !isAbsolute(rel) ? rel : filePath;
}

function uriToPath(uri) {
  try {
    return fileURLToPath(uri);
  } catch {
    return uri;
  }
}

function readLinePreview(filePath, zeroBasedLine) {
  try {
    const lines = readFileSync(filePath, 'utf8').split(/\r?\n/);
    const line = lines[zeroBasedLine];
    return typeof line === 'string' ? line.trim().slice(0, 140) : '';
  } catch {
    return '';
  }
}

function toZeroBasedPosition(line, character) {
  const l = Number(line);
  const c = Number(character);
  if (!Number.isInteger(l) || l < 1 || !Number.isInteger(c) || c < 1) {
    throw new Error('line and character must be positive 1-based integers.');
  }
  return { line: l - 1, character: c - 1 };
}

function formatDiagnostics(cwd, filePath, items, { errorsAndWarningsOnly = false, maxBytes = 16000 } = {}) {
  const filtered = errorsAndWarningsOnly
    ? items.filter((d) => (d.severity ?? 1) <= 2)
    : items;
  if (filtered.length === 0) return { text: '', errors: 0, warnings: 0, count: 0 };

  const rel = displayPath(cwd, filePath);
  let errors = 0;
  let warnings = 0;
  for (const d of filtered) {
    if ((d.severity ?? 1) === 1) errors += 1;
    else if (d.severity === 2) warnings += 1;
  }

  const header = `LSP diagnostics for ${rel} (${errors} errors, ${warnings} warnings, ${filtered.length} total):`;
  const lines = [header];
  let usedBytes = Buffer.byteLength(header, 'utf8');
  let omitted = 0;

  for (const d of filtered) {
    const start = d.range?.start ?? { line: 0, character: 0 };
    const sev = SEVERITY_LABEL[d.severity] ?? 'diag';
    const src = d.source ? ` [${d.source}]` : '';
    const msg = String(d.message ?? '').replace(/\s+/g, ' ').trim();
    const row = `- ${rel}:${start.line + 1}:${start.character + 1} [${sev}]${src} ${msg}`;
    const rowBytes = Buffer.byteLength(row, 'utf8') + 1;
    if (usedBytes + rowBytes + 48 > maxBytes) {
      omitted += 1;
      continue;
    }
    lines.push(row);
    usedBytes += rowBytes;
  }
  if (omitted > 0) lines.push(`- ... (${omitted} more diagnostics omitted)`);
  return { text: lines.join('\n'), errors, warnings, count: filtered.length };
}

function normalizeLocations(raw) {
  if (!raw) return [];
  const arr = Array.isArray(raw) ? raw : [raw];
  const out = [];
  for (const item of arr) {
    if (!item || typeof item !== 'object') continue;
    if (item.targetUri && item.targetSelectionRange) {
      out.push({ uri: item.targetUri, range: item.targetSelectionRange });
    } else if (item.uri && item.range) {
      out.push({ uri: item.uri, range: item.range });
    }
  }
  return out;
}

function formatLocations(cwd, locations, emptyMessage, limit = 50) {
  if (locations.length === 0) return emptyMessage;
  const seen = new Set();
  const lines = [];
  for (const loc of locations) {
    const filePath = uriToPath(loc.uri);
    const line = loc.range?.start?.line ?? 0;
    const col = loc.range?.start?.character ?? 0;
    const key = `${filePath}:${line}:${col}`;
    if (seen.has(key)) continue;
    seen.add(key);
    if (lines.length >= limit) break;
    const rel = displayPath(cwd, filePath);
    const preview = readLinePreview(filePath, line);
    lines.push(preview ? `- ${rel}:${line + 1}:${col + 1}  ${preview}` : `- ${rel}:${line + 1}:${col + 1}`);
  }
  const extra = locations.length > limit ? `\n... (${locations.length - limit} more omitted)` : '';
  return `${lines.join('\n')}${extra}`;
}

function formatHoverContents(contents) {
  if (!contents) return '';
  if (typeof contents === 'string') return contents.trim();
  if (Array.isArray(contents)) {
    return contents.map((c) => formatHoverContents(c)).filter(Boolean).join('\n\n');
  }
  if (typeof contents === 'object') {
    if (typeof contents.value === 'string') {
      return contents.language ? `\`\`\`${contents.language}\n${contents.value}\n\`\`\`` : contents.value.trim();
    }
  }
  return '';
}

function flattenDocumentSymbols(symbols, depth = 0, out = []) {
  for (const sym of symbols) {
    if (!sym || typeof sym !== 'object') continue;
    const kind = SYMBOL_KIND[sym.kind] ?? 'Symbol';
    const line = (sym.selectionRange?.start?.line ?? sym.range?.start?.line ?? sym.location?.range?.start?.line ?? 0) + 1;
    const indent = '  '.repeat(depth);
    out.push(`${indent}- ${kind} ${sym.name} (line ${line})`);
    if (Array.isArray(sym.children) && sym.children.length > 0 && out.length < 200) {
      flattenDocumentSymbols(sym.children, depth + 1, out);
    }
    if (out.length >= 200) break;
  }
  return out;
}

export default function setup(api) {
  // Keyed by `${cwd}\0${serverId}` -> LspClient
  const clients = new Map();

  async function getClientForPath(cwd, filePath, signal, { silentMissing = false } = {}) {
    const config = loadLspConfig(cwd);
    const spec = resolveServerForPath(config, filePath);
    if (!spec) {
      if (silentMissing) return null;
      throw new Error(`No LSP server configured for file: ${displayPath(cwd, filePath)}`);
    }
    if (!spec.resolvedCommand) {
      if (silentMissing) return null;
      throw new Error(
        `LSP server "${spec.command}" for ${spec.id} was not found on PATH. Install "${spec.command}" or configure .zpi/lsp.json.`,
      );
    }
    const key = `${cwd}\0${spec.id}`;
    let client = clients.get(key);
    if (!client || client.closed) {
      client = new LspClient(spec, cwd, {
        requestTimeoutMs: config.requestTimeoutMs,
        onExit: (dead) => {
          if (clients.get(key) === dead) clients.delete(key);
        },
      });
      clients.set(key, client);
    }
    await client.start(signal);
    return { client, config, spec };
  }

  async function shutdownAll(serverFilter = '') {
    const filter = serverFilter.trim().toLowerCase();
    const targets = [];
    for (const [key, client] of [...clients.entries()]) {
      if (filter && client.serverSpec.id.toLowerCase() !== filter) continue;
      clients.delete(key);
      targets.push(client);
    }
    await Promise.all(targets.map((c) => c.shutdown()));
    return targets.length;
  }

  api.tool({
    name: 'diagnostics',
    description: 'Fetch live LSP compiler/type diagnostics (errors and warnings) for a file.',
    parameters: {
      type: 'object',
      properties: {
        path: { type: 'string', description: 'Workspace-relative or absolute path to the file' },
        waitMs: { type: 'integer', description: 'Optional max wait in milliseconds for fresh diagnostics (default 1200)' },
      },
      required: ['path'],
      additionalProperties: false,
    },
    run: async ({ path, waitMs }, context) => {
      const abs = resolveWorkspacePath(context.session.cwd, path);
      const { client, config, spec } = await getClientForPath(context.session.cwd, abs, context.signal);
      const lang = spec.languageId ?? languageIdForPath(abs);
      const wait = Number.isInteger(waitMs) && waitMs >= 0 && waitMs <= 10000 ? waitMs : config.diagnosticsWaitMs;
      const items = await client.getDiagnostics(abs, lang, wait, context.signal);
      const formatted = formatDiagnostics(context.session.cwd, abs, items);
      if (formatted.count === 0) {
        return {
          text: `No LSP diagnostics for ${displayPath(context.session.cwd, abs)} (${spec.id}).`,
          details: { server: spec.id, errors: 0, warnings: 0, count: 0 },
        };
      }
      return {
        text: formatted.text,
        details: { server: spec.id, errors: formatted.errors, warnings: formatted.warnings, count: formatted.count },
      };
    },
  });

  api.tool({
    name: 'definition',
    description: 'Jump to symbol definition using LSP (1-based line and character).',
    parameters: {
      type: 'object',
      properties: {
        path: { type: 'string', description: 'Path to the file containing the symbol' },
        line: { type: 'integer', description: '1-based line number' },
        character: { type: 'integer', description: '1-based column number' },
      },
      required: ['path', 'line', 'character'],
      additionalProperties: false,
    },
    run: async ({ path, line, character }, context) => {
      const abs = resolveWorkspacePath(context.session.cwd, path);
      const position = toZeroBasedPosition(line, character);
      const { client, spec } = await getClientForPath(context.session.cwd, abs, context.signal);
      const { uri } = client.syncDocument(abs, spec.languageId ?? languageIdForPath(abs));
      const raw = await client.request('textDocument/definition', { textDocument: { uri }, position }, { signal: context.signal });
      const locs = normalizeLocations(raw);
      return {
        text: formatLocations(context.session.cwd, locs, 'No definition found.'),
        details: { server: spec.id, count: locs.length },
      };
    },
  });

  api.tool({
    name: 'references',
    description: 'Find all LSP references to a symbol at a 1-based line and character.',
    parameters: {
      type: 'object',
      properties: {
        path: { type: 'string', description: 'Path to the file containing the symbol' },
        line: { type: 'integer', description: '1-based line number' },
        character: { type: 'integer', description: '1-based column number' },
        includeDeclaration: { type: 'boolean', description: 'Include the symbol declaration (default true)' },
      },
      required: ['path', 'line', 'character'],
      additionalProperties: false,
    },
    run: async ({ path, line, character, includeDeclaration }, context) => {
      const abs = resolveWorkspacePath(context.session.cwd, path);
      const position = toZeroBasedPosition(line, character);
      const { client, spec } = await getClientForPath(context.session.cwd, abs, context.signal);
      const { uri } = client.syncDocument(abs, spec.languageId ?? languageIdForPath(abs));
      const raw = await client.request(
        'textDocument/references',
        {
          textDocument: { uri },
          position,
          context: { includeDeclaration: includeDeclaration !== false },
        },
        { signal: context.signal },
      );
      const locs = normalizeLocations(raw);
      return {
        text: formatLocations(context.session.cwd, locs, 'No references found.'),
        details: { server: spec.id, count: locs.length },
      };
    },
  });

  api.tool({
    name: 'hover',
    description: 'Inspect LSP hover type signature and documentation at a 1-based line and character.',
    parameters: {
      type: 'object',
      properties: {
        path: { type: 'string', description: 'Path to the file' },
        line: { type: 'integer', description: '1-based line number' },
        character: { type: 'integer', description: '1-based column number' },
      },
      required: ['path', 'line', 'character'],
      additionalProperties: false,
    },
    run: async ({ path, line, character }, context) => {
      const abs = resolveWorkspacePath(context.session.cwd, path);
      const position = toZeroBasedPosition(line, character);
      const { client, spec } = await getClientForPath(context.session.cwd, abs, context.signal);
      const { uri } = client.syncDocument(abs, spec.languageId ?? languageIdForPath(abs));
      const raw = await client.request('textDocument/hover', { textDocument: { uri }, position }, { signal: context.signal });
      const text = formatHoverContents(raw?.contents);
      return {
        text: text || 'No hover information available.',
        details: { server: spec.id, hasHover: Boolean(text) },
      };
    },
  });

  api.tool({
    name: 'symbols',
    description: 'List document symbols for a file (path) or search workspace symbols (query) across active LSP servers.',
    parameters: {
      type: 'object',
      properties: {
        path: { type: 'string', description: 'File path for document symbols' },
        query: { type: 'string', description: 'Search query for workspace symbols' },
      },
      additionalProperties: false,
    },
    run: async ({ path, query }, context) => {
      if (path) {
        const abs = resolveWorkspacePath(context.session.cwd, path);
        const { client, spec } = await getClientForPath(context.session.cwd, abs, context.signal);
        const { uri } = client.syncDocument(abs, spec.languageId ?? languageIdForPath(abs));
        const raw = await client.request('textDocument/documentSymbol', { textDocument: { uri } }, { signal: context.signal });
        const list = Array.isArray(raw) ? flattenDocumentSymbols(raw) : [];
        return {
          text: list.length > 0
            ? `Document symbols in ${displayPath(context.session.cwd, abs)} (${list.length}):\n${list.join('\n')}`
            : `No document symbols reported for ${displayPath(context.session.cwd, abs)}.`,
          details: { server: spec.id, count: list.length },
        };
      }
      const q = String(query ?? '').trim();
      const active = [...clients.values()].filter((c) => !c.closed && c.rootDir === context.session.cwd);
      if (active.length === 0) {
        return {
          text: 'No active LSP server in this session yet. Pass "path" first to open a language server.',
          details: { count: 0 },
        };
      }
      const lines = [];
      for (const client of active) {
        try {
          const raw = await client.request('workspace/symbol', { query: q }, { signal: context.signal });
          if (!Array.isArray(raw)) continue;
          for (const sym of raw.slice(0, 50)) {
            const kind = SYMBOL_KIND[sym.kind] ?? 'Symbol';
            const file = sym.location?.uri ? displayPath(context.session.cwd, uriToPath(sym.location.uri)) : '?';
            const line = (sym.location?.range?.start?.line ?? 0) + 1;
            lines.push(`- ${kind} ${sym.name} (${file}:${line})`);
          }
        } catch {
          // Ignore servers without workspace/symbol support.
        }
      }
      return {
        text: lines.length > 0 ? `Workspace symbols (${lines.length}):\n${lines.join('\n')}` : `No workspace symbols matched "${q}".`,
        details: { count: lines.length },
      };
    },
  });

  api.command({
    name: 'status',
    description: 'Show configured, installed, and running LSP servers for this workspace',
    run: (_argumentsText, context) => {
      const config = loadLspConfig(context.session.cwd);
      const statuses = listServerStatuses(config);
      const lines = [
        `LSP auto-diagnostics: ${config.autoDiagnostics ? `on (${config.diagnosticsWaitMs}ms)` : 'off'}`,
      ];
      for (const st of statuses) {
        const key = `${context.session.cwd}\0${st.id}`;
        const client = clients.get(key);
        const state = client && !client.closed
          ? (() => {
              const c = client.cachedDiagnosticCount();
              return `running (${c.errors} errors, ${c.warnings} warnings across ${c.files} files)`;
            })()
          : st.installed
            ? `ready (${st.command})`
            : `not installed (${st.command})`;
        lines.push(`  - ${st.id} [${st.extensions.join(', ')}]: ${state}`);
      }
      return { text: lines.join('\n') };
    },
  });

  api.command({
    name: 'restart',
    description: 'Restart running LSP server(s) in this workspace',
    run: async (argumentsText) => {
      const count = await shutdownAll(argumentsText);
      const label = argumentsText.trim() ? `matching "${argumentsText.trim()}"` : 'active';
      return { text: count > 0 ? `Stopped ${count} ${label} LSP server(s); they will restart on next use.` : 'No active LSP servers to restart.' };
    },
  });

  // Post-tool feedback loop: after `edit` or `write`, automatically sync the file
  // and attach any LSP errors/warnings directly to the tool result via `appendNote`.
  api.on('tool_result', async (event, context) => {
    if (event.isError || !event.path) return null;
    if (event.tool !== 'edit' && event.tool !== 'write') return null;

    const config = loadLspConfig(context.session.cwd);
    if (!config.autoDiagnostics) return null;

    let abs;
    try {
      abs = resolveWorkspacePath(context.session.cwd, event.path);
    } catch {
      return null;
    }

    try {
      const resolved = await getClientForPath(context.session.cwd, abs, context.signal, { silentMissing: true });
      if (!resolved) return null;
      const { client, spec } = resolved;
      const lang = spec.languageId ?? languageIdForPath(abs);
      const items = await client.getDiagnostics(abs, lang, config.diagnosticsWaitMs, context.signal);
      const formatted = formatDiagnostics(context.session.cwd, abs, items, {
        errorsAndWarningsOnly: true,
        maxBytes: MAX_NOTE_BYTES,
      });
      if (formatted.count === 0) return null;
      return { appendNote: formatted.text };
    } catch {
      // Never break an edit/write turn if an LSP server fails or times out.
      return null;
    }
  });

  api.on('session_close', async () => {
    await shutdownAll();
  });

  api.onDispose(async () => {
    await shutdownAll();
  });
}
