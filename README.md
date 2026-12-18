# zpi-plugins

Official **native Zig** plugin catalog for [Zpi](https://github.com/syuchua/zpi) (`>= v0.3.4`).

All plugins in this repository are **pure Zig 0.17.0 executable workers** (~460–600 KB stripped static binaries) running on Zpi's `runtime: "executable"` NDJSON v1 protocol — **zero Node.js and zero Zig compiler required** for end users.

## Available Plugins

| Plugin | Install | What it does |
|---|---|---|
| [`lsp`](plugins/lsp/README.md) | `zpi plugin install syuchua/zpi-plugins/plugins/lsp` | Native Zig Language Server Protocol bridge (`zls`, `typescript-language-server`, `pyright`/`basedpyright`/`ruff`, `gopls`, `rust-analyzer`, `clangd`): `zpi_lsp__diagnostics`, `definition`, `references`, `hover`, `symbols` + automatic post-`edit`/`write` diagnostics via `tool_result` → `appendNote`. |
| [`memory`](plugins/memory/README.md) | `zpi plugin install syuchua/zpi-plugins/plugins/memory` | Native Zig persistent cross-session memory (`project` + `global` scopes) with bilingual English/CJK BM25 search (`zpi_memory__remember`, `recall`, `forget`, `/plugin:memory:*` commands) + automatic passive injection at startup/compaction via `context_snippet`. |
| [`render`](plugins/render/README.md) | `zpi plugin install syuchua/zpi-plugins/plugins/render` | Native Zig rich terminal block renderer (`render_block` hook, lazy-loaded): 2D Unicode LaTeX math (`$$...$$`, ```` ```latex ````), Mermaid diagrams (`flowchart`/`graph`, `sequenceDiagram`, `stateDiagram`, `pie`), and 30+ language syntax-highlighted code cards. |
| [`browser`](plugins/browser/README.md) | `zpi plugin install syuchua/zpi-plugins/plugins/browser` | Native Zig Chrome DevTools Protocol (CDP) browser automation (`zpi_browser__open`, `snapshot`, `act`, `screenshot`, `logs`, `eval`): zero Node/Playwright, compact `eN` DOM snapshots, multimodal screenshot return (`zpi >= v0.5.1`), console/network error capture, and isolated headless Chrome lifecycle. |
| [`web`](plugins/web/README.md) | `zpi plugin install syuchua/zpi-plugins/plugins/web` | Native Zig browser workspace UI (`kind: "app"`, `zpi >= v0.5.7`): launch with `zpi web --workspace DIR` for loopback RPC chat, native approvals, session history, read-only / `--edit` file panel, Git diffs, and `--export-extension` for the standalone WASM browser chat extension. |

## Quick Start

```sh
# Install official native Zig plugins (downloads & SHA-256 verifies your platform binary automatically)
zpi plugin install syuchua/zpi-plugins/plugins/lsp
zpi plugin install syuchua/zpi-plugins/plugins/memory
zpi plugin install syuchua/zpi-plugins/plugins/render
zpi plugin install syuchua/zpi-plugins/plugins/browser
zpi plugin install syuchua/zpi-plugins/plugins/web

# Launch optional Zpi Web workspace UI (zero Node.js required)
zpi web --workspace .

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
