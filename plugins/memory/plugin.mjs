import { existsSync } from 'node:fs';
import {
  MAX_ENTRIES,
  buildContextSnippet,
  collectRecords,
  loadStore,
  normalizeKey,
  normalizeScope,
  normalizeTags,
  normalizeValue,
  saveStore,
  searchRecords,
  storePathForScope,
} from './store.mjs';

function formatRecordLine(r) {
  const scopeLabel = r.scope === 'global' ? '[global] ' : '';
  const pinLabel = r.pinned ? '[pinned] ' : '';
  const tags = Array.isArray(r.tags) && r.tags.length > 0 ? ` [${r.tags.join(', ')}]` : '';
  return `- ${pinLabel}${scopeLabel}${r.key}${tags}: ${r.value}`;
}

export default function setup(api) {
  api.tool({
    name: 'remember',
    description: 'Save or update a persistent memory across Zpi sessions (project or global scope).',
    parameters: {
      type: 'object',
      properties: {
        key: { type: 'string', description: 'Short topic key (e.g. build-cmd, coding-style)' },
        value: { type: 'string', description: 'Concise fact, convention, or decision to remember' },
        tags: { type: 'array', items: { type: 'string' }, description: 'Optional searchable tags' },
        scope: { type: 'string', enum: ['project', 'global'], description: 'Storage scope (default: project)' },
        pinned: { type: 'boolean', description: 'Pin to prioritize passive context injection at session startup/compaction' },
      },
      required: ['key', 'value'],
      additionalProperties: false,
    },
    run: ({ key, value, tags, scope, pinned }, context) => {
      const cleanKey = normalizeKey(key);
      const cleanValue = normalizeValue(value);
      const cleanScope = normalizeScope(scope, false);
      const cleanTags = normalizeTags(tags);

      const store = loadStore(context.session.cwd, cleanScope);
      const existing = store.entries[cleanKey];
      if (!existing && Object.keys(store.entries).length >= MAX_ENTRIES) {
        throw new Error(`Memory store limit reached (${MAX_ENTRIES} entries in ${cleanScope} scope).`);
      }

      const now = new Date().toISOString();
      store.entries[cleanKey] = {
        value: cleanValue,
        tags: tags !== undefined ? cleanTags : (existing?.tags ?? []),
        pinned: typeof pinned === 'boolean' ? pinned : (existing?.pinned ?? false),
        createdAt: existing?.createdAt ?? now,
        updatedAt: now,
      };
      saveStore(context.session.cwd, cleanScope, store);
      const count = Object.keys(store.entries).length;
      return {
        text: `Remembered "${cleanKey}" in ${cleanScope} scope${store.entries[cleanKey].pinned ? ' (pinned)' : ''} (${count} total in ${cleanScope}).`,
        details: { key: cleanKey, scope: cleanScope, pinned: store.entries[cleanKey].pinned, count },
      };
    },
  });

  api.tool({
    name: 'recall',
    description: 'Search or list persistent project and global memories with BM25 relevance ranking.',
    parameters: {
      type: 'object',
      properties: {
        query: { type: 'string', description: 'Optional search query (supports English and CJK keywords)' },
        scope: { type: 'string', enum: ['all', 'project', 'global'], description: 'Scope to search (default: all)' },
        tag: { type: 'string', description: 'Optional exact tag filter' },
        limit: { type: 'integer', description: 'Maximum results to return (default: 20, max: 50)' },
      },
      additionalProperties: false,
    },
    run: ({ query, scope, tag, limit }, context) => {
      const cleanScope = normalizeScope(scope, true);
      const maxResults = Number.isInteger(limit) && limit >= 1 ? Math.min(limit, 50) : 20;
      const records = collectRecords(context.session.cwd, cleanScope);
      const matches = searchRecords(records, { query, tag, limit: maxResults });
      if (matches.length === 0) {
        return {
          text: query || tag
            ? `No memories matched${query ? ` "${query}"` : ''}${tag ? ` [tag:${tag}]` : ''} in ${cleanScope} scope.`
            : `No memories saved in ${cleanScope} scope yet.`,
          details: { count: 0, scope: cleanScope },
        };
      }
      return {
        text: `Memories (${matches.length} in ${cleanScope}):\n${matches.map(formatRecordLine).join('\n')}`,
        details: { count: matches.length, scope: cleanScope },
      };
    },
  });

  api.tool({
    name: 'forget',
    description: 'Delete a saved memory entry by exact key from project or global scope.',
    parameters: {
      type: 'object',
      properties: {
        key: { type: 'string', description: 'Exact memory key to delete' },
        scope: { type: 'string', enum: ['project', 'global'], description: 'Scope to delete from (default: project)' },
      },
      required: ['key'],
      additionalProperties: false,
    },
    run: ({ key, scope }, context) => {
      const cleanKey = normalizeKey(key);
      const cleanScope = normalizeScope(scope, false);
      const store = loadStore(context.session.cwd, cleanScope);
      if (!Object.hasOwn(store.entries, cleanKey)) {
        return {
          text: `Memory "${cleanKey}" not found in ${cleanScope} scope.`,
          details: { removed: false, scope: cleanScope },
        };
      }
      delete store.entries[cleanKey];
      saveStore(context.session.cwd, cleanScope, store);
      return {
        text: `Forgot "${cleanKey}" from ${cleanScope} scope.`,
        details: { removed: true, scope: cleanScope, remaining: Object.keys(store.entries).length },
      };
    },
  });

  api.command({
    name: 'list',
    description: 'List persistent memories (optional argument: project | global)',
    run: (argumentsText, context) => {
      const arg = argumentsText.trim().toLowerCase();
      const scope = arg === 'project' || arg === 'global' ? arg : 'all';
      const records = collectRecords(context.session.cwd, scope);
      const ordered = searchRecords(records, { limit: 50 });
      if (ordered.length === 0) return { text: `No memories saved (${scope}).` };
      return {
        text: `Memories (${ordered.length}, scope=${scope}):\n${ordered.map(formatRecordLine).join('\n')}`,
      };
    },
  });

  api.command({
    name: 'search',
    description: 'Search saved memories by keyword',
    run: (argumentsText, context) => {
      const q = argumentsText.trim();
      if (!q) return { text: 'Usage: /memory:search <query>' };
      const records = collectRecords(context.session.cwd, 'all');
      const matches = searchRecords(records, { query: q, limit: 20 });
      if (matches.length === 0) return { text: `No memories matched "${q}".` };
      return { text: `Matches for "${q}" (${matches.length}):\n${matches.map(formatRecordLine).join('\n')}` };
    },
  });

  api.command({
    name: 'remember',
    description: 'Save a project memory: /memory:remember <key> <value>',
    run: (argumentsText, context) => {
      const trimmed = argumentsText.trim();
      const sp = trimmed.search(/\s/);
      if (sp <= 0) return { text: 'Usage: /memory:remember <key> <value>' };
      const cleanKey = normalizeKey(trimmed.slice(0, sp));
      const cleanValue = normalizeValue(trimmed.slice(sp + 1));
      const store = loadStore(context.session.cwd, 'project');
      const now = new Date().toISOString();
      const prev = store.entries[cleanKey];
      store.entries[cleanKey] = {
        value: cleanValue,
        tags: prev?.tags ?? [],
        pinned: prev?.pinned ?? false,
        createdAt: prev?.createdAt ?? now,
        updatedAt: now,
      };
      saveStore(context.session.cwd, 'project', store);
      return { text: `Remembered "${cleanKey}" in project scope.` };
    },
  });

  api.command({
    name: 'forget',
    description: 'Delete a project memory: /memory:forget <key>',
    run: (argumentsText, context) => {
      const rawKey = argumentsText.trim();
      if (!rawKey) return { text: 'Usage: /memory:forget <key>' };
      const cleanKey = normalizeKey(rawKey);
      const store = loadStore(context.session.cwd, 'project');
      if (!Object.hasOwn(store.entries, cleanKey)) {
        return { text: `Memory "${cleanKey}" not found in project scope.` };
      }
      delete store.entries[cleanKey];
      saveStore(context.session.cwd, 'project', store);
      return { text: `Forgot "${cleanKey}" from project scope.` };
    },
  });

  api.command({
    name: 'clear',
    description: 'Clear memories in project (default) or global scope',
    run: (argumentsText, context) => {
      const arg = argumentsText.trim().toLowerCase();
      const scope = arg === 'global' ? 'global' : 'project';
      const store = loadStore(context.session.cwd, scope);
      const count = Object.keys(store.entries).length;
      store.entries = {};
      saveStore(context.session.cwd, scope, store);
      return { text: `Cleared ${count} memory entries in ${scope} scope.` };
    },
  });

  // Passive context injection at startup, compaction, new, and resume.
  api.on('context_snippet', (_event, context) => {
    const text = buildContextSnippet(context.session.cwd);
    return text ? { text } : null;
  });

  // Track turns only when a project store already exists so untouched repos stay clean.
  api.on('turn_end', (_event, context) => {
    const path = storePathForScope(context.session.cwd, 'project');
    if (!existsSync(path)) return;
    const store = loadStore(context.session.cwd, 'project');
    store.stats.turns = (store.stats.turns || 0) + 1;
    store.stats.lastTurnAt = new Date().toISOString();
    saveStore(context.session.cwd, 'project', store);
  });
}
