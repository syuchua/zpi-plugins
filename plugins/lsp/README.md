# `lsp` — Language Server Protocol Plugin for Zpi

Zero-dependency **native Zig** LSP bridge for [Zpi](https://github.com/syuchua/zpi) (`>= v0.3.4`, no Node.js required).

## Features

- **Automatic post-edit diagnostics (`tool_result` → `appendNote`)**: Whenever the model edits or writes a file, `lsp` syncs it to the matching language server and attaches compiler/type errors and warnings directly to the tool result on the next turn.
- **On-demand LSP tools**:
  - `zpi_lsp__diagnostics` — fetch live diagnostics for a file
  - `zpi_lsp__definition` — jump to definition (1-based `line`, `character`)
  - `zpi_lsp__references` — find symbol references across the project
  - `zpi_lsp__hover` — inspect type signatures and docs
  - `zpi_lsp__symbols` — list document symbols (`path`) or search workspace symbols (`query`)
- **Slash commands**:
  - `/lsp:status` — view configured, installed, and running language servers
  - `/lsp:restart [server]` — restart active language server(s)
- **Built-in server auto-detection** (lazy-started only when a matching file is used):
  - Zig (`zls`), TypeScript/JavaScript (`typescript-language-server`), Python (`basedpyright-langserver` / `pyright-langserver` / `ruff server`), Go (`gopls`), Rust (`rust-analyzer`), C/C++ (`clangd`).

## Install

```sh
zpi plugin install syuchua/zpi-plugins/plugins/lsp
```

## Configuration (Optional)

Create `.zpi/lsp.json` in your project (or `~/.zpi/agent/lsp.json` globally) to customize or add servers:

```json
{
  "autoDiagnostics": true,
  "diagnosticsWaitMs": 1200,
  "servers": {
    "zig": {
      "command": "zls",
      "args": [],
      "extensions": [".zig", ".zon"]
    },
    "lua": {
      "command": "lua-language-server",
      "args": [],
      "extensions": [".lua"]
    }
  }
}
```

Set `"disabled": true` under a server entry to disable a built-in server.
