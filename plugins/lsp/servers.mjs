import { accessSync, constants, existsSync, readFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { delimiter, extname, isAbsolute, join } from 'node:path';

export const DEFAULT_CONFIG = Object.freeze({
  autoDiagnostics: true,
  diagnosticsWaitMs: 1200,
  requestTimeoutMs: 10000,
});

export const BUILTIN_SERVERS = [
  {
    id: 'zig',
    commands: [{ command: 'zls', args: [] }],
    extensions: ['.zig', '.zon'],
    rootMarkers: ['build.zig', 'build.zig.zon'],
  },
  {
    id: 'typescript',
    commands: [{ command: 'typescript-language-server', args: ['--stdio'] }],
    extensions: ['.ts', '.tsx', '.mts', '.cts', '.js', '.jsx', '.mjs', '.cjs'],
    rootMarkers: ['tsconfig.json', 'jsconfig.json', 'package.json'],
  },
  {
    id: 'python',
    commands: [
      { command: 'basedpyright-langserver', args: ['--stdio'] },
      { command: 'pyright-langserver', args: ['--stdio'] },
      { command: 'ruff', args: ['server'] },
    ],
    extensions: ['.py', '.pyi'],
    rootMarkers: ['pyproject.toml', 'pyrightconfig.json', 'setup.py', 'requirements.txt'],
  },
  {
    id: 'go',
    commands: [{ command: 'gopls', args: [] }],
    extensions: ['.go'],
    rootMarkers: ['go.mod', 'go.work'],
  },
  {
    id: 'rust',
    commands: [{ command: 'rust-analyzer', args: [] }],
    extensions: ['.rs'],
    rootMarkers: ['Cargo.toml'],
  },
  {
    id: 'clangd',
    commands: [{ command: 'clangd', args: [] }],
    extensions: ['.c', '.h', '.cc', '.cpp', '.cxx', '.hpp', '.hh'],
    rootMarkers: ['compile_commands.json', 'CMakeLists.txt', 'Makefile'],
  },
];

const LANGUAGE_IDS = {
  '.zig': 'zig',
  '.zon': 'zig',
  '.ts': 'typescript',
  '.mts': 'typescript',
  '.cts': 'typescript',
  '.tsx': 'typescriptreact',
  '.js': 'javascript',
  '.mjs': 'javascript',
  '.cjs': 'javascript',
  '.jsx': 'javascriptreact',
  '.py': 'python',
  '.pyi': 'python',
  '.go': 'go',
  '.rs': 'rust',
  '.c': 'c',
  '.h': 'c',
  '.cc': 'cpp',
  '.cpp': 'cpp',
  '.cxx': 'cpp',
  '.hpp': 'cpp',
  '.hh': 'cpp',
};

export function languageIdForPath(filePath, fallback = 'plaintext') {
  const ext = extname(filePath).toLowerCase();
  return LANGUAGE_IDS[ext] ?? fallback;
}

export function isExecutable(filePath) {
  try {
    accessSync(filePath, constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

export function findExecutable(command, envPath = process.env.PATH ?? '') {
  if (!command || typeof command !== 'string') return null;
  if (isAbsolute(command) || command.includes('/')) {
    return isExecutable(command) ? command : null;
  }
  for (const dir of envPath.split(delimiter)) {
    if (!dir) continue;
    const candidate = join(dir, command);
    if (isExecutable(candidate)) return candidate;
  }
  return null;
}

function readJsonObject(filePath) {
  if (!filePath || !existsSync(filePath)) return null;
  try {
    const parsed = JSON.parse(readFileSync(filePath, 'utf8'));
    if (parsed && typeof parsed === 'object' && !Array.isArray(parsed)) return parsed;
  } catch {
    // Ignore malformed optional config files so the plugin never crashes startup.
  }
  return null;
}

function agentDir() {
  const override = process.env.ZPI_AGENT_DIR || process.env.PI_CODING_AGENT_DIR;
  if (override && override.trim()) return override.trim();
  return join(homedir(), '.zpi', 'agent');
}

function normalizeServerOverride(id, spec) {
  if (!spec || typeof spec !== 'object' || Array.isArray(spec)) return null;
  if (spec.disabled === true) return { id, disabled: true };
  if (typeof spec.command !== 'string' || !spec.command.trim()) return null;
  const args = Array.isArray(spec.args) ? spec.args.map((a) => String(a)) : [];
  const extensions = Array.isArray(spec.extensions)
    ? spec.extensions
        .map((e) => String(e).trim().toLowerCase())
        .filter(Boolean)
        .map((e) => (e.startsWith('.') ? e : `.${e}`))
    : [];
  const rootMarkers = Array.isArray(spec.rootMarkers)
    ? spec.rootMarkers.map((m) => String(m).trim()).filter(Boolean)
    : [];
  const initializationOptions =
    spec.initializationOptions && typeof spec.initializationOptions === 'object'
      ? spec.initializationOptions
      : undefined;
  return {
    id,
    disabled: false,
    commands: [{ command: spec.command.trim(), args }],
    extensions,
    rootMarkers,
    languageId: typeof spec.languageId === 'string' && spec.languageId.trim() ? spec.languageId.trim() : undefined,
    initializationOptions,
  };
}

export function loadLspConfig(cwd) {
  const sources = [
    join(agentDir(), 'lsp.json'),
    join(cwd, '.zpi', 'lsp.json'),
  ];
  if (process.env.ZPI_LSP_CONFIG && process.env.ZPI_LSP_CONFIG.trim()) {
    sources.push(process.env.ZPI_LSP_CONFIG.trim());
  }

  const serversById = new Map();
  for (const s of BUILTIN_SERVERS) {
    serversById.set(s.id, { ...s, disabled: false });
  }

  const config = { ...DEFAULT_CONFIG };
  for (const src of sources) {
    const raw = readJsonObject(src);
    if (!raw) continue;
    if (typeof raw.autoDiagnostics === 'boolean') config.autoDiagnostics = raw.autoDiagnostics;
    if (Number.isFinite(raw.diagnosticsWaitMs) && raw.diagnosticsWaitMs >= 50 && raw.diagnosticsWaitMs <= 10000) {
      config.diagnosticsWaitMs = Math.floor(raw.diagnosticsWaitMs);
    }
    if (Number.isFinite(raw.requestTimeoutMs) && raw.requestTimeoutMs >= 500 && raw.requestTimeoutMs <= 60000) {
      config.requestTimeoutMs = Math.floor(raw.requestTimeoutMs);
    }
    if (raw.servers && typeof raw.servers === 'object' && !Array.isArray(raw.servers)) {
      for (const [id, spec] of Object.entries(raw.servers)) {
        const normalized = normalizeServerOverride(id, spec);
        if (!normalized) continue;
        if (normalized.disabled) {
          serversById.delete(id);
          continue;
        }
        const prev = serversById.get(id);
        serversById.set(id, {
          id,
          disabled: false,
          commands: normalized.commands,
          extensions: normalized.extensions.length > 0 ? normalized.extensions : (prev?.extensions ?? []),
          rootMarkers: normalized.rootMarkers.length > 0 ? normalized.rootMarkers : (prev?.rootMarkers ?? []),
          languageId: normalized.languageId ?? prev?.languageId,
          initializationOptions: normalized.initializationOptions ?? prev?.initializationOptions,
        });
      }
    }
  }

  return {
    ...config,
    servers: [...serversById.values()],
  };
}

export function resolveServerForPath(config, filePath) {
  const ext = extname(filePath).toLowerCase();
  if (!ext) return null;
  for (const server of config.servers) {
    if (!server.extensions.includes(ext)) continue;
    for (const candidate of server.commands) {
      const bin = findExecutable(candidate.command);
      if (bin) {
        return {
          ...server,
          resolvedCommand: bin,
          command: candidate.command,
          args: candidate.args,
        };
      }
    }
    return {
      ...server,
      resolvedCommand: null,
      command: server.commands[0]?.command ?? server.id,
      args: server.commands[0]?.args ?? [],
    };
  }
  return null;
}

export function listServerStatuses(config) {
  return config.servers.map((server) => {
    let resolved = null;
    for (const candidate of server.commands) {
      const bin = findExecutable(candidate.command);
      if (bin) {
        resolved = { command: candidate.command, bin, args: candidate.args };
        break;
      }
    }
    return {
      id: server.id,
      extensions: server.extensions,
      installed: Boolean(resolved),
      command: resolved?.command ?? server.commands[0]?.command ?? server.id,
      bin: resolved?.bin ?? null,
    };
  });
}
