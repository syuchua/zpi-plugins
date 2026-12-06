#!/usr/bin/env node
// Minimal JSON-RPC 2.0 Content-Length LSP server used for deterministic plugin tests.

let buffer = Buffer.alloc(0);
const docs = new Map();

function send(msg) {
  const body = Buffer.from(JSON.stringify(msg), 'utf8');
  const header = Buffer.from(`Content-Length: ${body.length}\r\n\r\n`, 'ascii');
  process.stdout.write(Buffer.concat([header, body]));
}

function publishDiagnostics(uri, text) {
  const diagnostics = [];
  const lines = text.split(/\r?\n/);
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    const errCol = line.indexOf('BROKEN_TYPE');
    if (errCol !== -1) {
      diagnostics.push({
        range: { start: { line: i, character: errCol }, end: { line: i, character: errCol + 11 } },
        severity: 1,
        source: 'fake-lsp',
        message: "type mismatch: expected 'u32', found 'BROKEN_TYPE'",
      });
    }
    const warnCol = line.indexOf('UNUSED_VAR');
    if (warnCol !== -1) {
      diagnostics.push({
        range: { start: { line: i, character: warnCol }, end: { line: i, character: warnCol + 10 } },
        severity: 2,
        source: 'fake-lsp',
        message: "unused local variable 'UNUSED_VAR'",
      });
    }
  }
  send({
    jsonrpc: '2.0',
    method: 'textDocument/publishDiagnostics',
    params: { uri, diagnostics },
  });
}

function handleMessage(msg) {
  if (msg.method === 'initialize') {
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: {
        capabilities: {
          textDocumentSync: 1,
          hoverProvider: true,
          definitionProvider: true,
          referencesProvider: true,
          documentSymbolProvider: true,
          workspaceSymbolProvider: true,
        },
      },
    });
    return;
  }
  if (msg.method === 'initialized') return;
  if (msg.method === 'shutdown') {
    send({ jsonrpc: '2.0', id: msg.id, result: null });
    return;
  }
  if (msg.method === 'exit') {
    process.exit(0);
  }
  if (msg.method === 'textDocument/didOpen') {
    const td = msg.params.textDocument;
    docs.set(td.uri, td.text);
    publishDiagnostics(td.uri, td.text);
    return;
  }
  if (msg.method === 'textDocument/didChange') {
    const uri = msg.params.textDocument.uri;
    const text = msg.params.contentChanges?.[0]?.text ?? '';
    docs.set(uri, text);
    publishDiagnostics(uri, text);
    return;
  }
  if (msg.method === 'textDocument/didSave') {
    const uri = msg.params.textDocument.uri;
    const text = msg.params.text ?? docs.get(uri) ?? '';
    docs.set(uri, text);
    publishDiagnostics(uri, text);
    return;
  }
  if (msg.method === 'textDocument/definition') {
    const uri = msg.params.textDocument.uri;
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: {
        uri,
        range: { start: { line: 0, character: 4 }, end: { line: 0, character: 12 } },
      },
    });
    return;
  }
  if (msg.method === 'textDocument/references') {
    const uri = msg.params.textDocument.uri;
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: [
        { uri, range: { start: { line: 0, character: 4 }, end: { line: 0, character: 12 } } },
        { uri, range: { start: { line: 2, character: 2 }, end: { line: 2, character: 10 } } },
      ],
    });
    return;
  }
  if (msg.method === 'textDocument/hover') {
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: {
        contents: { kind: 'markdown', value: '```zig\npub fn add(a: u32, b: u32) u32\n```' },
      },
    });
    return;
  }
  if (msg.method === 'textDocument/documentSymbol') {
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: [
        {
          name: 'add',
          kind: 12,
          range: { start: { line: 0, character: 0 }, end: { line: 3, character: 1 } },
          selectionRange: { start: { line: 0, character: 7 }, end: { line: 0, character: 10 } },
        },
      ],
    });
    return;
  }
  if (msg.method === 'workspace/symbol') {
    const firstUri = [...docs.keys()][0];
    send({
      jsonrpc: '2.0',
      id: msg.id,
      result: firstUri
        ? [{ name: 'add', kind: 12, location: { uri: firstUri, range: { start: { line: 0, character: 7 }, end: { line: 0, character: 10 } } } }]
        : [],
    });
    return;
  }
  if (Object.hasOwn(msg, 'id')) {
    send({ jsonrpc: '2.0', id: msg.id, result: null });
  }
}

process.stdin.on('data', (chunk) => {
  buffer = Buffer.concat([buffer, chunk]);
  while (true) {
    const sep = buffer.indexOf('\r\n\r\n');
    if (sep === -1) return;
    const header = buffer.subarray(0, sep).toString('ascii');
    const match = /content-length:\s*(\d+)/i.exec(header);
    if (!match) {
      buffer = buffer.subarray(sep + 4);
      continue;
    }
    const len = Number(match[1]);
    const end = sep + 4 + len;
    if (buffer.length < end) return;
    const msg = JSON.parse(buffer.subarray(sep + 4, end).toString('utf8'));
    buffer = buffer.subarray(end);
    handleMessage(msg);
  }
});
