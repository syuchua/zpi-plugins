# zpi-plugins

Official plugin catalog for [Zpi](https://github.com/syuchua/zpi) (`>= v0.3.2`).

All plugins in this repository are **zero-dependency Node.js 20+ ESM modules** built against Zpi's Plugin Protocol v1, so they install cleanly with a single `zpi plugin install` command and no `npm install` step.

## Available Plugins

| Plugin | Install | What it does |
|---|---|---|
| [`lsp`](plugins/lsp/README.md) | `zpi plugin install syuchua/zpi-plugins/plugins/lsp` | Language Server Protocol bridge (`zls`, `typescript-language-server`, `pyright`/`basedpyright`, `gopls`, `rust-analyzer`, `clangd`): on-demand `diagnostics`, `definition`, `references`, `hover`, `symbols` tools + automatic post-`edit`/`write` diagnostics via `tool_result` → `appendNote`. |
| [`memory`](plugins/memory/README.md) | `zpi plugin install syuchua/zpi-plugins/plugins/memory` | Persistent cross-session memory (`project` + `global` scopes) with bilingual English/CJK BM25 retrieval (`remember`, `recall`, `forget`, `/memory:*` commands) + automatic passive injection at startup/compaction via `context_snippet`. |

## Quick Start

```sh
# Install both official plugins
zpi plugin install syuchua/zpi-plugins/plugins/lsp
zpi plugin install syuchua/zpi-plugins/plugins/memory

# Verify installed plugins
zpi plugin list

# Remove a plugin (use --purge to also delete the managed copy under ~/.zpi/agent/plugins/)
zpi plugin remove lsp --purge
```

## Development & Testing

```sh
node --test test/*.test.mjs
```

## License

MIT
