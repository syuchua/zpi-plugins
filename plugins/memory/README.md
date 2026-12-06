# `memory` — Cross-Session Memory Plugin for Zpi

Zero-dependency **native Zig** persistent memory plugin for [Zpi](https://github.com/syuchua/zpi) (`>= v0.3.4`, no Node.js required).

## Features

- **Passive context injection (`context_snippet`)**: Automatically injects pinned and recent memories into the active system prompt on session `startup`, `compaction`, `new`, and `resume` (strictly bounded within Zpi's 4 KiB plugin snippet budget; completely silent when empty).
- **Dual-scope storage**:
  - `project`: `<workspace>/.zpi/memories.json`
  - `global`: `~/.zpi/agent/memories.json` (or `$ZPI_AGENT_DIR/memories.json`)
- **Bilingual BM25 search**: Ranked retrieval across keys, tags, and values for both English and CJK queries.
- **Tools**:
  - `zpi_memory__remember` — save/update a memory (`key`, `value`, `tags?`, `scope?`, `pinned?`)
  - `zpi_memory__recall` — search or list memories (`query?`, `scope?`, `tag?`, `limit?`)
  - `zpi_memory__forget` — delete a memory by exact key (`key`, `scope?`)
- **Slash commands**:
  - `/memory:list [project|global]`
  - `/memory:search <query>`
  - `/memory:remember <key> <value>`
  - `/memory:forget <key>`
  - `/memory:clear [project|global]`

## Install

```sh
zpi plugin install syuchua/zpi-plugins/plugins/memory
```
