# zpi-plugins

Official **native Zig** plugin catalog for [Zpi](https://github.com/syuchua/zpi) (`>= v0.3.4`).

All plugins in this repository are **pure Zig 0.17.0 executable workers** (~460–600 KB stripped static binaries) running on Zpi's `runtime: "executable"` NDJSON v1 protocol — **zero Node.js and zero Zig compiler required** for end users.

## Available Plugins

| Plugin | Install | What it does |
|---|---|---|
| [`lsp`](plugins/lsp/README.md) | `zpi plugin install syuchua/zpi-plugins/plugins/lsp` | Native Zig Language Server Protocol bridge (`zls`, `typescript-language-server`, `pyright`/`basedpyright`/`ruff`, `gopls`, `rust-analyzer`, `clangd`): `zpi_lsp__diagnostics`, `definition`, `references`, `hover`, `symbols` + automatic post-`edit`/`write` diagnostics via `tool_result` → `appendNote`. |
| [`memory`](plugins/memory/README.md) | `zpi plugin install syuchua/zpi-plugins/plugins/memory` | Native Zig persistent cross-session memory (`project` + `global` scopes) with bilingual English/CJK BM25 search (`zpi_memory__remember`, `recall`, `forget`, `/plugin:memory:*` commands) + automatic passive injection at startup/compaction via `context_snippet`. |

## Quick Start

```sh
# Install both official native Zig plugins (downloads & SHA-256 verifies your platform binary automatically)
zpi plugin install syuchua/zpi-plugins/plugins/lsp
zpi plugin install syuchua/zpi-plugins/plugins/memory

# Verify installed plugins
zpi plugin list

# Update all managed plugins (or `zpi update --plugins` to update Zpi + plugins together)
zpi plugin update

# Remove a plugin and its managed copy
zpi plugin remove lsp --purge
```

## Building from Source (Zig 0.17.0)

```sh
zig build test
zig build -Doptimize=ReleaseSafe -Dstrip=true
```

## License

MIT
