# zpi-browser

Official **pure-Zig Chrome DevTools Protocol (CDP)** browser automation plugin for [Zpi](https://github.com/syuchua/zpi). Zero Node.js, zero Playwright downloads, ~500 KB stripped binary.

## Install

```sh
zpi plugin install syuchua/zpi-plugins/plugins/browser
```

Requires Chrome, Chromium, Brave, or Edge installed locally (auto-discovered, or override via `ZPI_BROWSER_PATH=/path/to/chrome` or attach to an existing debugger via `ZPI_BROWSER_CDP_PORT=9222` / `cdpPort`).

## Tools

| Tool | Description |
| --- | --- |
| `zpi_browser__open` | Navigate to an `http(s)` URL (localhost & public URLs allowed; `file://` and cloud metadata hosts blocked), configure viewport, wait for load, and report title/errors. |
| `zpi_browser__snapshot` | Extract a token-efficient interactive DOM outline with short refs (`[e1]`, `[e2]`, …), headings, and visible text. |
| `zpi_browser__act` | Perform `click`, `fill`, `type`, `press`, `select`, `scroll`, `wait`, `back`, or `reload` targeting snapshot refs (`e1`) or CSS selectors. |
| `zpi_browser__screenshot` | Capture viewport or full-page screenshot, save to disk, and return inline as a multimodal image (`zpi >= v0.5.1`) with automatic PNG → JPEG fallback above 1.8 MiB. |
| `zpi_browser__logs` | Inspect buffered `console` messages, uncaught JS exceptions, and HTTP 4xx/5xx / network load failures. |
| `zpi_browser__eval` | Evaluate a JavaScript expression (including Promises) in the active page context. |

## Slash Commands

- `/plugin:browser:status` — Show detected browser binary, active CDP port/URL, and buffered error count.
- `/plugin:browser:close` — Close the managed headless Chrome process and clean up its temporary profile directory.
