#!/usr/bin/env python3
"""End-to-end verification of pure-Zig `lsp` and `memory` plugins with Zpi >= 0.3.4 (ZERO Node.js on PATH)."""

from __future__ import annotations

import hashlib
import http.server
import json
import os
import platform
import pty
import re
import select
import shutil
import socketserver
import subprocess
import sys
import tempfile
import termios
import threading
import time
import fcntl
import struct
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


class FastServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


def host_platform_key() -> str:
    os_key = "darwin" if platform.system().lower() == "darwin" else "linux"
    arch_key = "arm64" if platform.machine().lower() in ("arm64", "aarch64") else "x64"
    return f"{os_key}-{arch_key}"


def main() -> int:
    zpi_bin = Path(sys.argv[1] if len(sys.argv) > 1 else "/Users/yuchu/workspace/zpi/zig-out/bin/zpi").resolve()
    assert zpi_bin.exists(), f"zpi binary not found: {zpi_bin}"

    lsp_bin = ROOT / "zig-out" / "bin" / "zpi-lsp"
    mem_bin = ROOT / "zig-out" / "bin" / "zpi-memory"
    ren_bin = ROOT / "zig-out" / "bin" / "zpi-render"
    assert lsp_bin.exists() and mem_bin.exists() and ren_bin.exists(), "Run `zig build` first"

    plat = host_platform_key()
    node_bin = shutil.which("node")
    assert node_bin, "node is only needed to execute test/fake-lsp-server.mjs"
    fake_lsp = str(ROOT / "test" / "fake-lsp-server.mjs")

    requests_log: list[dict] = []
    steps: list[dict] = []

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            body = json.loads(self.rfile.read(int(self.headers["Content-Length"])).decode())
            requests_log.append(body)
            act = steps.pop(0)
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            if act["kind"] == "tool":
                ev = {
                    "id": "c1",
                    "choices": [{
                        "index": 0,
                        "delta": {
                            "role": "assistant",
                            "tool_calls": [{
                                "index": 0,
                                "id": "call_1",
                                "type": "function",
                                "function": {"name": act["name"], "arguments": json.dumps(act["args"])},
                            }],
                        },
                        "finish_reason": "tool_calls",
                    }],
                }
                self.wfile.write(f"data: {json.dumps(ev)}\n\n".encode())
            else:
                ev = {
                    "id": "c2",
                    "choices": [{"index": 0, "delta": {"role": "assistant", "content": act["text"]}, "finish_reason": "stop"}],
                }
                self.wfile.write(f"data: {json.dumps(ev)}\n\n".encode())
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()

    srv = FastServer(("127.0.0.1", 0), Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()

    try:
        with tempfile.TemporaryDirectory(prefix="zpi-zig-plugins-e2e-") as td:
            tmp = Path(td)
            home = tmp / "home"
            ws = tmp / "ws"
            src_lsp = tmp / "src_lsp"
            src_mem = tmp / "src_mem"
            src_ren = tmp / "src_ren"
            for d in (home / ".zpi" / "agent", ws / ".zpi", src_lsp, src_mem, src_ren):
                d.mkdir(parents=True, exist_ok=True)

            # Stage manifests using `downloads` + SHA-256 (matching production GitHub Release install flow)
            lsp_sha = hashlib.sha256(lsp_bin.read_bytes()).hexdigest()
            mem_sha = hashlib.sha256(mem_bin.read_bytes()).hexdigest()
            ren_sha = hashlib.sha256(ren_bin.read_bytes()).hexdigest()
            (src_lsp / "zpi-plugin.json").write_text(
                json.dumps({
                    "manifestVersion": 1,
                    "apiMajor": 1,
                    "id": "lsp",
                    "version": "0.1.0",
                    "runtime": "executable",
                    "entries": {plat: f"./bin/zpi-lsp-{plat}"},
                    "downloads": {plat: {"url": f"file://{lsp_bin}", "sha256": lsp_sha}},
                }) + "\n",
                encoding="utf-8",
            )
            (src_mem / "zpi-plugin.json").write_text(
                json.dumps({
                    "manifestVersion": 1,
                    "apiMajor": 1,
                    "id": "memory",
                    "version": "0.1.0",
                    "runtime": "executable",
                    "entries": {plat: f"./bin/zpi-memory-{plat}"},
                    "downloads": {plat: {"url": f"file://{mem_bin}", "sha256": mem_sha}},
                }) + "\n",
                encoding="utf-8",
            )
            (src_ren / "zpi-plugin.json").write_text(
                json.dumps({
                    "manifestVersion": 1,
                    "apiMajor": 1,
                    "id": "render",
                    "version": "0.1.0",
                    "runtime": "executable",
                    "entries": {plat: f"./bin/zpi-render-{plat}"},
                    "downloads": {plat: {"url": f"file://{ren_bin}", "sha256": ren_sha}},
                }) + "\n",
                encoding="utf-8",
            )

            # Configure mock LSP server for .zig files
            (ws / ".zpi" / "lsp.json").write_text(
                json.dumps({
                    "autoDiagnostics": True,
                    "diagnosticsWaitMs": 1500,
                    "servers": {
                        "zig": {"command": node_bin, "args": [fake_lsp], "extensions": [".zig"]},
                    },
                }),
                encoding="utf-8",
            )
            (home / ".zpi" / "agent" / "models.json").write_text(
                json.dumps({
                    "providers": {
                        "mock": {
                            "baseUrl": f"http://127.0.0.1:{srv.server_port}/v1",
                            "api": "openai-completions",
                            "apiKey": "sk-test",
                            "models": [{"id": "mock-model"}],
                        }
                    }
                }),
                encoding="utf-8",
            )

            env = os.environ.copy()
            env["HOME"] = str(home)
            env.pop("ZPI_AGENT_DIR", None)
            env.pop("PI_CODING_AGENT_DIR", None)

            # 1. Install all three pure-Zig plugins with SHA-256 download verification
            for name, src in (("lsp", src_lsp), ("memory", src_mem), ("render", src_ren)):
                r = subprocess.run([str(zpi_bin), "plugin", "install", str(src)], cwd=ws, env=env, capture_output=True, text=True)
                assert r.returncode == 0, (name, r.stdout, r.stderr)
                print(f"[PASS] installed native Zig {name}: {r.stdout.strip()}")

            # 2. Run Zpi with EMPTY PATH (ZERO Node.js on PATH!)
            no_node_env = dict(env)
            no_node_env["PATH"] = ""

            # 2a. LSP write -> appendNote + explicit hover & definition tools
            steps[:] = [
                {"kind": "tool", "name": "write", "args": {"path": "broken.zig", "content": "pub fn add(a: u32, b: u32) u32 {\n  const x: BROKEN_TYPE = a + b;\n  return x;\n}\n"}},
                {"kind": "tool", "name": "zpi_lsp__hover", "args": {"path": "broken.zig", "line": 1, "character": 8}},
                {"kind": "tool", "name": "zpi_lsp__definition", "args": {"path": "broken.zig", "line": 3, "character": 10}},
                {"kind": "text", "text": "lsp-all-ok"},
            ]
            r1 = subprocess.run([str(zpi_bin), "--provider", "mock", "--model", "mock-model", "--no-session", "-p", "test zig lsp"], cwd=ws, env=no_node_env, capture_output=True, text=True, timeout=30)
            assert r1.returncode == 0 and "lsp-all-ok" in r1.stdout, (r1.returncode, r1.stdout, r1.stderr)
            tool_msgs_1 = [str(m.get("content", "")) for m in requests_log[-1]["messages"] if m.get("role") == "tool"]
            assert any("LSP diagnostics for broken.zig" in t and "BROKEN_TYPE" in t for t in tool_msgs_1), tool_msgs_1
            assert any("pub fn add" in t for t in tool_msgs_1), tool_msgs_1
            assert any("broken.zig:1:5" in t for t in tool_msgs_1), tool_msgs_1
            print("[PASS] pure-Zig lsp plugin: appendNote + hover + definition worked with PATH='' (zero Node.js)!")

            # 2b. Memory remember + Chinese BM25 recall + next-session passive context_snippet
            requests_log.clear()
            steps[:] = [
                {"kind": "tool", "name": "zpi_memory__remember", "args": {"key": "release-rule", "value": "发布前必须验证全平台 CI 并遵守语义化版本", "tags": ["ci", "规范"], "pinned": True}},
                {"kind": "tool", "name": "zpi_memory__recall", "args": {"query": "语义化版本"}},
                {"kind": "text", "text": "mem-saved"},
            ]
            r2 = subprocess.run([str(zpi_bin), "--provider", "mock", "--model", "mock-model", "--no-session", "-p", "test zig memory"], cwd=ws, env=no_node_env, capture_output=True, text=True, timeout=20)
            assert r2.returncode == 0 and "mem-saved" in r2.stdout, (r2.returncode, r2.stdout, r2.stderr)
            tool_msgs_2 = [str(m.get("content", "")) for m in requests_log[-1]["messages"] if m.get("role") == "tool"]
            assert any("release-rule" in t for t in tool_msgs_2), tool_msgs_2

            requests_log.clear()
            steps[:] = [{"kind": "text", "text": "context-ok"}]
            r3 = subprocess.run([str(zpi_bin), "--provider", "mock", "--model", "mock-model", "--no-session", "-p", "new session"], cwd=ws, env=no_node_env, capture_output=True, text=True, timeout=20)
            assert r3.returncode == 0 and "context-ok" in r3.stdout, (r3.returncode, r3.stdout, r3.stderr)
            sys_text = "\n".join(str(m.get("content", "")) for m in requests_log[0]["messages"] if m.get("role") == "system")
            assert '<plugin-context id="memory">' in sys_text and "语义化版本" in sys_text, sys_text
            print("[PASS] pure-Zig memory plugin: remember + CJK BM25 recall + passive context_snippet worked with PATH='' (zero Node.js)!")

            # 2c. Render plugin: interactive TUI PTY renders LaTeX, Mermaid flowchart, and Rust code card via render_block
            requests_log.clear()
            rich_reply = (
                "Math:\n"
                "$$x = \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}$$\n\n"
                "Diagram:\n"
                "```mermaid\n"
                "flowchart TD\n"
                "  A[Client] -->|req| B[Server]\n"
                "```\n\n"
                "Code:\n"
                "```rust\n"
                "pub fn hi() -> u32 {\n"
                "    42\n"
                "}\n"
                "```\n"
                "render-done\n"
            )
            steps[:] = [{"kind": "text", "text": rich_reply}]
            master, slave = pty.openpty()
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, 100, 0, 0))
            pty_env = dict(no_node_env)
            pty_env["TERM"] = "xterm-256color"
            pty_env["COLORTERM"] = "truecolor"
            proc = subprocess.Popen(
                [str(zpi_bin), "--provider", "mock", "--model", "mock-model", "--no-session"],
                cwd=ws,
                env=pty_env,
                stdin=slave,
                stdout=slave,
                stderr=slave,
                close_fds=True,
            )
            os.close(slave)
            buf = bytearray()
            try:
                def read_until(needle: bytes, timeout: float = 10.0) -> bytes:
                    end = time.monotonic() + timeout
                    while time.monotonic() < end:
                        if needle in buf:
                            return bytes(buf)
                        r, _, _ = select.select([master], [], [], 0.05)
                        if r:
                            try:
                                chunk = os.read(master, 8192)
                                if not chunk:
                                    break
                                buf.extend(chunk)
                            except OSError:
                                break
                    raise AssertionError(f"timed out waiting for {needle!r}; tail={bytes(buf[-1200:])!r}")

                read_until(b"> ")
                os.write(master, b"show rich blocks\r")
                screen = read_until(b"render-done")
                plain = re.sub(rb"\x1b\[[0-9;?]*[a-zA-Z]", b"", screen)
                assert "√(b² - 4ac)".encode() in plain, plain[-2000:]
                assert "mermaid · flowchart".encode() in plain and b"Client" in plain and b"Server" in plain, plain[-2000:]
                assert "╭─ rust".encode() in plain and "│ 1 │ pub fn hi() -> u32 {".encode() in plain, plain[-2000:]
                os.write(master, b"/quit\r")
                proc.wait(timeout=5)
            finally:
                os.close(master)
                if proc.poll() is None:
                    proc.kill()
            print("[PASS] pure-Zig render plugin: live TUI rendered 2D LaTeX, Mermaid flowchart, and Rust code card with PATH='' (zero Node.js)!")
    finally:
        srv.shutdown()

    print("All pure-Zig zpi-plugins E2E checks passed!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
