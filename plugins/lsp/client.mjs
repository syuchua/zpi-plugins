import { spawn } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

export function filePathToUri(filePath) {
  return pathToFileURL(filePath).href;
}

export class LspClient {
  constructor(serverSpec, rootDir, options = {}) {
    this.serverSpec = serverSpec;
    this.rootDir = rootDir;
    this.requestTimeoutMs = options.requestTimeoutMs ?? 10000;
    this.onExit = options.onExit ?? (() => {});

    this.proc = null;
    this.nextId = 1;
    this.pending = new Map();
    this.buffer = Buffer.alloc(0);
    this.docs = new Map(); // uri -> { version, text, languageId }
    this.diagnostics = new Map(); // uri -> { seq, updatedAt, items }
    this.diagSeq = 0;
    this.diagWaiters = new Set();
    this.capabilities = {};
    this.stderrTail = [];
    this.closed = false;
    this.startPromise = null;
  }

  async start(signal) {
    if (this.startPromise) return this.startPromise;
    this.startPromise = this._doStart(signal).catch((err) => {
      this.startPromise = null;
      throw err;
    });
    return this.startPromise;
  }

  async _doStart(signal) {
    if (this.closed) throw new Error(`LSP client ${this.serverSpec.id} is already closed`);
    const child = spawn(this.serverSpec.resolvedCommand, this.serverSpec.args, {
      cwd: this.rootDir,
      stdio: ['pipe', 'pipe', 'pipe'],
      env: process.env,
    });
    this.proc = child;

    child.stdout.on('data', (chunk) => this._onStdout(chunk));
    child.stderr.on('data', (chunk) => {
      const text = chunk.toString('utf8').trim();
      if (!text) return;
      this.stderrTail.push(text);
      if (this.stderrTail.length > 20) this.stderrTail.shift();
    });
    child.on('error', (err) => this._handleClose(err));
    child.on('exit', (code, sig) => {
      this._handleClose(new Error(`LSP server ${this.serverSpec.id} exited (code=${code}, signal=${sig})`));
    });

    const rootUri = filePathToUri(this.rootDir);
    const initParams = {
      processId: process.pid,
      clientInfo: { name: 'zpi-lsp-plugin', version: '0.1.0' },
      rootPath: this.rootDir,
      rootUri,
      workspaceFolders: [{ uri: rootUri, name: 'workspace' }],
      capabilities: {
        textDocument: {
          synchronization: { dynamicRegistration: false, didSave: true },
          publishDiagnostics: { relatedInformation: true },
          hover: { contentFormat: ['markdown', 'plaintext'] },
          definition: { linkSupport: true },
          references: {},
          documentSymbol: { hierarchicalDocumentSymbolSupport: true },
          diagnostic: { dynamicRegistration: false },
        },
        workspace: {
          workspaceFolders: true,
          symbol: {},
          configuration: true,
        },
      },
      ...(this.serverSpec.initializationOptions !== undefined
        ? { initializationOptions: this.serverSpec.initializationOptions }
        : {}),
    };

    const result = await this.request('initialize', initParams, { timeoutMs: this.requestTimeoutMs, signal });
    this.capabilities = result?.capabilities ?? {};
    this.notify('initialized', {});
  }

  _handleClose(err) {
    if (this.closed) return;
    this.closed = true;
    for (const { reject, timer } of this.pending.values()) {
      clearTimeout(timer);
      reject(err);
    }
    this.pending.clear();
    for (const waiter of this.diagWaiters) {
      waiter.done();
    }
    this.diagWaiters.clear();
    this.onExit(this);
  }

  _writeMessage(payload) {
    if (this.closed || !this.proc || !this.proc.stdin || this.proc.stdin.destroyed) {
      throw new Error(`LSP server ${this.serverSpec.id} stdin unavailable`);
    }
    const body = Buffer.from(JSON.stringify(payload), 'utf8');
    const header = Buffer.from(`Content-Length: ${body.length}\r\n\r\n`, 'ascii');
    this.proc.stdin.write(Buffer.concat([header, body]));
  }

  notify(method, params) {
    this._writeMessage({ jsonrpc: '2.0', method, params });
  }

  request(method, params, options = {}) {
    const timeoutMs = options.timeoutMs ?? this.requestTimeoutMs;
    const signal = options.signal;
    if (signal?.aborted) return Promise.reject(new Error('Aborted'));
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const cleanup = () => {
        clearTimeout(timer);
        if (signal) signal.removeEventListener('abort', onAbort);
      };
      const onAbort = () => {
        this.pending.delete(id);
        cleanup();
        try {
          this.notify('$/cancelRequest', { id });
        } catch {
          // Ignore best-effort cancel errors.
        }
        reject(new Error(`LSP request ${method} aborted`));
      };
      const timer = setTimeout(() => {
        this.pending.delete(id);
        cleanup();
        try {
          this.notify('$/cancelRequest', { id });
        } catch {
          // Ignore best-effort cancel errors.
        }
        reject(new Error(`LSP request ${method} timed out after ${timeoutMs}ms`));
      }, timeoutMs);
      if (signal) signal.addEventListener('abort', onAbort, { once: true });
      this.pending.set(id, {
        timer,
        resolve: (val) => {
          cleanup();
          resolve(val);
        },
        reject: (err) => {
          cleanup();
          reject(err);
        },
      });
      try {
        this._writeMessage({ jsonrpc: '2.0', id, method, params });
      } catch (err) {
        this.pending.delete(id);
        cleanup();
        reject(err);
      }
    });
  }

  _onStdout(chunk) {
    this.buffer = Buffer.concat([this.buffer, chunk]);
    while (true) {
      const sep = this.buffer.indexOf('\r\n\r\n');
      if (sep === -1) return;
      const headerText = this.buffer.subarray(0, sep).toString('ascii');
      const match = /content-length:\s*(\d+)/i.exec(headerText);
      if (!match) {
        this.buffer = this.buffer.subarray(sep + 4);
        continue;
      }
      const contentLength = Number(match[1]);
      const frameEnd = sep + 4 + contentLength;
      if (this.buffer.length < frameEnd) return;
      const bodyText = this.buffer.subarray(sep + 4, frameEnd).toString('utf8');
      this.buffer = this.buffer.subarray(frameEnd);
      let msg;
      try {
        msg = JSON.parse(bodyText);
      } catch {
        continue;
      }
      this._dispatch(msg);
    }
  }

  _dispatch(msg) {
    if (!msg || typeof msg !== 'object') return;
    // Response to a client request
    if (Object.hasOwn(msg, 'id') && !Object.hasOwn(msg, 'method')) {
      const entry = this.pending.get(msg.id);
      if (!entry) return;
      this.pending.delete(msg.id);
      if (msg.error) {
        entry.reject(new Error(msg.error.message || `LSP error ${msg.error.code ?? ''}`));
      } else {
        entry.resolve(msg.result);
      }
      return;
    }
    // Server -> client request (must reply so server doesn't stall)
    if (Object.hasOwn(msg, 'id') && Object.hasOwn(msg, 'method')) {
      let result = null;
      if (msg.method === 'workspace/configuration') {
        const count = Array.isArray(msg.params?.items) ? msg.params.items.length : 1;
        result = Array.from({ length: count }, () => ({}));
      } else if (msg.method === 'workspace/workspaceFolders') {
        result = [{ uri: filePathToUri(this.rootDir), name: 'workspace' }];
      }
      try {
        this._writeMessage({ jsonrpc: '2.0', id: msg.id, result });
      } catch {
        // Ignore if shutting down.
      }
      return;
    }
    // Server -> client notification
    if (msg.method === 'textDocument/publishDiagnostics' && msg.params?.uri) {
      const uri = String(msg.params.uri);
      const items = Array.isArray(msg.params.diagnostics) ? msg.params.diagnostics : [];
      this.diagSeq += 1;
      this.diagnostics.set(uri, { seq: this.diagSeq, updatedAt: Date.now(), items });
      for (const waiter of [...this.diagWaiters]) {
        if (waiter.uri === uri && this.diagSeq > waiter.afterSeq) {
          waiter.done();
        }
      }
    }
  }

  syncDocument(filePath, languageId) {
    const uri = filePathToUri(filePath);
    const text = readFileSync(filePath, 'utf8');
    const existing = this.docs.get(uri);
    const beforeSeq = this.diagnostics.get(uri)?.seq ?? 0;

    if (!existing) {
      this.docs.set(uri, { version: 1, text, languageId });
      this.notify('textDocument/didOpen', {
        textDocument: { uri, languageId, version: 1, text },
      });
    } else if (existing.text !== text) {
      const version = existing.version + 1;
      this.docs.set(uri, { version, text, languageId });
      this.notify('textDocument/didChange', {
        textDocument: { uri, version },
        contentChanges: [{ text }],
      });
      this.notify('textDocument/didSave', {
        textDocument: { uri },
        text,
      });
    } else {
      this.notify('textDocument/didSave', {
        textDocument: { uri },
        text,
      });
    }
    return { uri, beforeSeq };
  }

  async getDiagnostics(filePath, languageId, waitMs = 1200, signal) {
    const { uri, beforeSeq } = this.syncDocument(filePath, languageId);

    // If server supports LSP 3.17 pull diagnostics, request them directly.
    if (this.capabilities?.diagnosticProvider) {
      try {
        const res = await this.request(
          'textDocument/diagnostic',
          { textDocument: { uri } },
          { timeoutMs: Math.max(waitMs, 3000), signal },
        );
        if (Array.isArray(res?.items)) {
          this.diagSeq += 1;
          this.diagnostics.set(uri, { seq: this.diagSeq, updatedAt: Date.now(), items: res.items });
          return res.items;
        }
      } catch {
        // Fall through to push diagnostics cache.
      }
    }

    await this._waitForPush(uri, beforeSeq, waitMs, signal);
    return this.diagnostics.get(uri)?.items ?? [];
  }

  _waitForPush(uri, afterSeq, waitMs, signal) {
    const current = this.diagnostics.get(uri);
    if (current && current.seq > afterSeq) return Promise.resolve();
    if (waitMs <= 0 || signal?.aborted) return Promise.resolve();
    return new Promise((resolve) => {
      const waiter = {
        uri,
        afterSeq,
        done: () => {
          clearTimeout(timer);
          if (signal) signal.removeEventListener('abort', onAbort);
          this.diagWaiters.delete(waiter);
          resolve();
        },
      };
      const onAbort = () => waiter.done();
      const timer = setTimeout(() => waiter.done(), waitMs);
      if (signal) signal.addEventListener('abort', onAbort, { once: true });
      this.diagWaiters.add(waiter);
    });
  }

  cachedDiagnosticCount() {
    let errors = 0;
    let warnings = 0;
    for (const entry of this.diagnostics.values()) {
      for (const item of entry.items) {
        if (item.severity === 1) errors += 1;
        else if (item.severity === 2) warnings += 1;
      }
    }
    return { files: this.diagnostics.size, errors, warnings };
  }

  async shutdown() {
    if (this.closed) return;
    try {
      await this.request('shutdown', null, { timeoutMs: 1500 });
      this.notify('exit', null);
    } catch {
      // Force kill below.
    }
    const child = this.proc;
    this.closed = true;
    if (child && child.exitCode === null && !child.killed) {
      try {
        child.kill('SIGTERM');
      } catch {
        // Ignore.
      }
      setTimeout(() => {
        if (child.exitCode === null && !child.killed) {
          try {
            child.kill('SIGKILL');
          } catch {
            // Ignore.
          }
        }
      }, 400).unref();
    }
  }
}
