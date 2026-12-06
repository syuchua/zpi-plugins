import { existsSync, mkdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs';
import { homedir } from 'node:os';
import { dirname, join } from 'node:path';

export const MAX_ENTRIES = 500;
export const MAX_KEY_BYTES = 128;
export const MAX_VALUE_BYTES = 8 * 1024;
export const MAX_SNIPPET_BYTES = 3600;

export function resolveAgentDir() {
  const override = process.env.ZPI_AGENT_DIR || process.env.PI_CODING_AGENT_DIR;
  if (override && override.trim()) return override.trim();
  return join(homedir(), '.zpi', 'agent');
}

export function storePathForScope(cwd, scope) {
  if (scope === 'global') return join(resolveAgentDir(), 'memories.json');
  return join(cwd, '.zpi', 'memories.json');
}

function emptyStore() {
  return { version: 1, entries: {}, stats: { turns: 0, lastTurnAt: null } };
}

export function loadStore(cwd, scope = 'project') {
  const path = storePathForScope(cwd, scope);
  if (!existsSync(path)) return emptyStore();
  try {
    const parsed = JSON.parse(readFileSync(path, 'utf8'));
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) return emptyStore();
    const rawEntries = parsed.entries && typeof parsed.entries === 'object' && !Array.isArray(parsed.entries)
      ? parsed.entries
      : {};
    const entries = {};
    for (const [k, v] of Object.entries(rawEntries)) {
      if (!v || typeof v !== 'object' || typeof v.value !== 'string') continue;
      entries[k] = {
        value: v.value,
        tags: Array.isArray(v.tags) ? v.tags.map((t) => String(t).trim()).filter(Boolean) : [],
        pinned: Boolean(v.pinned),
        createdAt: typeof v.createdAt === 'string' ? v.createdAt : (typeof v.updatedAt === 'string' ? v.updatedAt : new Date(0).toISOString()),
        updatedAt: typeof v.updatedAt === 'string' ? v.updatedAt : new Date(0).toISOString(),
      };
    }
    const stats = parsed.stats && typeof parsed.stats === 'object' && !Array.isArray(parsed.stats)
      ? { turns: Number(parsed.stats.turns) || 0, lastTurnAt: parsed.stats.lastTurnAt ?? null }
      : { turns: 0, lastTurnAt: null };
    return { version: 1, entries, stats };
  } catch {
    return emptyStore();
  }
}

export function saveStore(cwd, scope, data) {
  const path = storePathForScope(cwd, scope);
  mkdirSync(dirname(path), { recursive: true, mode: 0o700 });
  const tmp = `${path}.${process.pid}.${Date.now()}.tmp`;
  writeFileSync(tmp, JSON.stringify(data, null, 2) + '\n', { mode: 0o600 });
  renameSync(tmp, path);
}

export function normalizeScope(raw, allowAll = false) {
  const val = String(raw ?? (allowAll ? 'all' : 'project')).trim().toLowerCase();
  if (val === 'project' || val === 'global') return val;
  if (allowAll && val === 'all') return 'all';
  throw new Error(allowAll ? 'scope must be "project", "global", or "all"' : 'scope must be "project" or "global"');
}

export function normalizeKey(raw) {
  const key = String(raw ?? '').trim();
  if (!key || Buffer.byteLength(key, 'utf8') > MAX_KEY_BYTES) {
    throw new Error(`Memory key must be 1..${MAX_KEY_BYTES} bytes.`);
  }
  return key;
}

export function normalizeValue(raw) {
  const value = String(raw ?? '').trim();
  if (!value || Buffer.byteLength(value, 'utf8') > MAX_VALUE_BYTES) {
    throw new Error(`Memory value must be 1..${MAX_VALUE_BYTES} bytes.`);
  }
  return value;
}

export function normalizeTags(raw) {
  if (!Array.isArray(raw)) return [];
  const seen = new Set();
  const out = [];
  for (const item of raw) {
    const tag = String(item ?? '').trim().toLowerCase();
    if (!tag || seen.has(tag)) continue;
    seen.add(tag);
    out.push(tag.slice(0, 48));
    if (out.length >= 16) break;
  }
  return out;
}

// Tokenize both Latin/digit words and CJK characters + bigrams for bilingual BM25 search.
export function tokenize(text) {
  const lower = String(text ?? '').toLowerCase();
  const tokens = [];
  const latin = lower.match(/[a-z0-9_.-]+/g);
  if (latin) {
    for (const w of latin) {
      tokens.push(w);
      if (w.includes('-') || w.includes('_') || w.includes('.')) {
        for (const part of w.split(/[-_.]+/)) {
          if (part.length >= 2) tokens.push(part);
        }
      }
    }
  }
  const cjkRuns = lower.match(/[\u3400-\u9fff\uf900-\ufaff]+/g);
  if (cjkRuns) {
    for (const run of cjkRuns) {
      for (let i = 0; i < run.length; i++) {
        tokens.push(run[i]);
        if (i + 1 < run.length) tokens.push(run.slice(i, i + 2));
      }
    }
  }
  return tokens;
}

function termFrequency(tokens) {
  const tf = new Map();
  for (const t of tokens) tf.set(t, (tf.get(t) ?? 0) + 1);
  return tf;
}

export function collectRecords(cwd, scope = 'all') {
  const scopes = scope === 'all' ? ['project', 'global'] : [scope];
  const records = [];
  for (const sc of scopes) {
    const store = loadStore(cwd, sc);
    for (const [key, item] of Object.entries(store.entries)) {
      records.push({ scope: sc, key, ...item });
    }
  }
  return records;
}

export function searchRecords(records, { query = '', tag = '', limit = 20 } = {}) {
  const cleanTag = String(tag ?? '').trim().toLowerCase();
  const filtered = cleanTag
    ? records.filter((r) => Array.isArray(r.tags) && r.tags.includes(cleanTag))
    : records;

  const cleanQuery = String(query ?? '').trim();
  if (!cleanQuery) {
    return [...filtered]
      .sort((a, b) => {
        if (a.pinned !== b.pinned) return a.pinned ? -1 : 1;
        if (a.scope !== b.scope) return a.scope === 'project' ? -1 : 1;
        return String(b.updatedAt).localeCompare(String(a.updatedAt));
      })
      .slice(0, limit)
      .map((r) => ({ ...r, score: 0 }));
  }

  const queryTokens = [...new Set(tokenize(cleanQuery))];
  if (queryTokens.length === 0) return [];

  const docs = filtered.map((rec) => {
    const keyTokens = tokenize(rec.key);
    const tagTokens = tokenize((rec.tags ?? []).join(' '));
    const valTokens = tokenize(rec.value);
    const allTokens = [...keyTokens, ...tagTokens, ...valTokens];
    return {
      rec,
      keyTf: termFrequency(keyTokens),
      tagTf: termFrequency(tagTokens),
      valTf: termFrequency(valTokens),
      docLen: Math.max(1, allTokens.length),
      tokenSet: new Set(allTokens),
    };
  });

  const N = docs.length;
  const avgLen = docs.reduce((acc, d) => acc + d.docLen, 0) / Math.max(1, N);
  const df = new Map();
  for (const qt of queryTokens) {
    let count = 0;
    for (const d of docs) if (d.tokenSet.has(qt)) count += 1;
    df.set(qt, count);
  }

  const k1 = 1.2;
  const b = 0.75;
  const lowerQuery = cleanQuery.toLowerCase();
  const scored = [];

  for (const d of docs) {
    let score = 0;
    for (const qt of queryTokens) {
      const n = df.get(qt) ?? 0;
      if (n === 0) continue;
      const idf = Math.log(1 + (N - n + 0.5) / (n + 0.5));
      const weightedTf = (d.keyTf.get(qt) ?? 0) * 3.0 + (d.tagTf.get(qt) ?? 0) * 2.5 + (d.valTf.get(qt) ?? 0) * 1.0;
      if (weightedTf > 0) {
        score += idf * ((weightedTf * (k1 + 1)) / (weightedTf + k1 * (1 - b + b * (d.docLen / avgLen))));
      }
    }
    // Exact substring boost for phrase or key matches.
    if (d.rec.key.toLowerCase().includes(lowerQuery)) score += 2.0;
    else if (d.rec.value.toLowerCase().includes(lowerQuery)) score += 0.8;

    if (score > 0) {
      if (d.rec.pinned) score += 0.35;
      if (d.rec.scope === 'project') score += 0.15;
      scored.push({ ...d.rec, score: Number(score.toFixed(3)) });
    }
  }

  scored.sort((a, b) => b.score - a.score || String(b.updatedAt).localeCompare(String(a.updatedAt)));
  return scored.slice(0, limit);
}

export function buildContextSnippet(cwd, maxBytes = MAX_SNIPPET_BYTES) {
  const records = collectRecords(cwd, 'all');
  if (records.length === 0) return null;

  // Priority: pinned project -> pinned global -> recent project -> recent global
  const ordered = [...records].sort((a, b) => {
    const rank = (r) => (r.pinned ? (r.scope === 'project' ? 0 : 1) : (r.scope === 'project' ? 2 : 3));
    const diff = rank(a) - rank(b);
    if (diff !== 0) return diff;
    return String(b.updatedAt).localeCompare(String(a.updatedAt));
  });

  const header = 'Persistent memories (use `zpi_memory__recall` to search all, `zpi_memory__remember` to update):';
  const lines = [header];
  let usedBytes = Buffer.byteLength(header, 'utf8');
  let included = 0;

  for (const r of ordered) {
    const scopeTag = r.scope === 'global' ? '[global] ' : '';
    const pinTag = r.pinned ? '[pinned] ' : '';
    const tags = r.tags.length > 0 ? ` (${r.tags.join(', ')})` : '';
    const compactVal = r.value.replace(/\s+/g, ' ').trim();
    const clippedVal = compactVal.length > 260 ? `${compactVal.slice(0, 257)}...` : compactVal;
    const row = `- ${pinTag}${scopeTag}${r.key}${tags}: ${clippedVal}`;
    const rowBytes = Buffer.byteLength(row, 'utf8') + 1;
    if (usedBytes + rowBytes + 48 > maxBytes) break;
    lines.push(row);
    usedBytes += rowBytes;
    included += 1;
  }

  if (included === 0) return null;
  const remaining = ordered.length - included;
  if (remaining > 0) lines.push(`- ... (${remaining} more memories available via zpi_memory__recall)`);
  return lines.join('\n');
}
