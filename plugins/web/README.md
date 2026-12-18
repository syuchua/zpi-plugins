# zpi-web

Official **pure-Zig** browser workspace & extension plugin for [Zpi](https://github.com/syuchua/zpi) (`>= v0.5.7`).

- **Zero Node.js / zero npm dependencies**: single ~520 KB stripped static executable with all workspace & extension assets embedded.
- **Local Workspace (`zpi web`)**: loopback-only (`127.0.0.1`) HTTP server with random pairing code, strict Host/Origin/Bearer checks, live NDJSON turn streaming, native secure-mode tool approvals, session history/resume, model & thinking pickers, read-only (or `--edit`) scoped file editor with optimistic SHA-256 concurrency, and Git diff review against `HEAD`.
- **Standalone Browser Chat Extension (`zpi web --export-extension`)**: exports the unpacked Chromium MV3 extension (`index.html`, `app.mjs`, `worker.mjs`, `core.mjs`, `manifest.json`) powered by `zpi-core.wasm`.

## Install

```sh
zpi plugin install syuchua/zpi-plugins/plugins/web
```

## Usage

```sh
# Start local workspace UI (read-only file panel; agent tools use native secure approvals)
zpi web --workspace /path/to/project

# Enable manual file creation & saves in a trusted local repository
zpi web --workspace /path/to/project --edit

# Override provider/model/endpoint
zpi web --workspace /path/to/project --provider anthropic --model claude-sonnet-4-5

# Export standalone WASM browser chat / Chromium MV3 extension
zpi web --export-extension ./zpi-web-ext --wasm /path/to/zpi-core.wasm
```

Open the printed `http://127.0.0.1:<port>` URL and paste the pairing code from the terminal. Press `Ctrl+C` to stop the bridge.
