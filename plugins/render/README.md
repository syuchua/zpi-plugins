# `zpi-render` — Rich Terminal Block Renderer Plugin

Official native Zig plugin for [Zpi](https://github.com/syuchua/zpi) that subscribes to the `render_block` hook to render rich terminal blocks with zero startup overhead (lazy-loaded on first use):

- **LaTeX Math** (`$$...$$`, ```` ```latex ````, ```` ```math ````, ```` ```tex ````): 2D Unicode layout for fractions (`\frac`), roots (`\sqrt`), stacked limits (`\sum`, `\prod`, `\int`, `\lim`), Greek letters & math operators, superscripts/subscripts, and matrices (`bmatrix`, `pmatrix`, `vmatrix`, `cases`).
- **Mermaid Diagrams** (```` ```mermaid ````): Unicode box-drawing renderer for `flowchart`/`graph` (`TD`/`TB`/`LR`), `sequenceDiagram`, `stateDiagram`/`stateDiagram-v2`, and `pie` charts.
- **Extended Syntax Highlighting**: 30+ programming & config languages rendered in rounded line-numbered cards matching Zpi's active theme (`amber`, `default`, `nord`, `catppuccin`).

## Commands

- `/plugin:render:status` — List supported renderers and languages.
- `/plugin:render:demo` — Preview LaTeX math and Mermaid rendering.
