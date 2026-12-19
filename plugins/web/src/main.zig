//! Pure-Zig executable app plugin for Zpi Web (`kind: "app"`).
//! Serves a local loopback workspace UI (chat, approvals, sessions, scoped file editor,
//! Git diffs) driving `zpi --mode rpc`, and can export the standalone WASM browser chat
//! extension without requiring Node.js or a Zpi source checkout.
const std = @import("std");
const files_mod = @import("files.zig");
const rpc_mod = @import("rpc.zig");
const server_mod = @import("server.zig");

const help_text =
    \\zpi-web - Pure-Zig browser workspace bridge for Zpi
    \\
    \\Usage:
    \\  zpi web [--workspace DIR] [--edit] [--open] [--mcp] [--allow-playground] [--cors-origin ORIGIN] [--port PORT] [--binary PATH] [--provider ID] [--model ID] [--endpoint URL]
    \\  zpi web --export-extension DIR [--wasm PATH]
    \\
    \\Options:
    \\  --workspace DIR          Trusted local workspace directory (default: .)
    \\  --edit                   Enable manual file creation and saves in the browser panel (and MCP workspace_write)
    \\  --open                   Open the workspace URL in your default browser (auto-pairs via fragment)
    \\  --port PORT              Bind loopback HTTP port (default: 0 for ephemeral)
    \\  --mcp                    Expose Streamable HTTP MCP endpoint at /mcp using the same pairing token
    \\  --allow-playground       Enable /mcp CORS for https://zpi.yuchu.me and localhost dev origins (implies --mcp)
    \\  --cors-origin ORIGIN     Allow an explicit browser Origin on /mcp (repeatable; implies --mcp)
    \\  --trust-proxy            Accept reverse-proxy / tunnel Host headers on /mcp (still requires Bearer token)
    \\  --binary PATH            Path to zpi binary (auto-filled when launched via `zpi web`)
    \\  --provider ID            Override native provider ID
    \\  --model ID               Override native model ID
    \\  --endpoint URL           Override native provider endpoint
    \\  --tools LIST             Comma-separated built-in tool filter passed to zpi
    \\  --no-proxy               Pass --no-proxy to zpi
    \\  --export-extension DIR   Export standalone browser chat / Chromium MV3 extension assets
    \\  --wasm PATH              Copy zpi-core.wasm into DIR when using --export-extension
    \\  -h, --help               Show this help message
    \\
;

var global_server: std.atomic.Value(?*server_mod.BridgeServer) = .init(null);

fn handleSignal(_: std.posix.SIG) callconv(.c) void {
    if (global_server.load(.acquire)) |srv| {
        srv.stop_flag.store(true, .release);
        _ = std.posix.system.shutdown(srv.tcp_server.socket.handle, std.posix.SHUT.RDWR);
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var workspace_raw: []const u8 = ".";
    var binary: []const u8 = "zpi";
    var edit = false;
    var auto_open = false;
    var mcp_enabled = false;
    var allow_playground = false;
    var trust_proxy = false;
    var listen_port: u16 = 0;
    var cors_origins: std.ArrayList([]const u8) = .empty;
    var export_ext_dir: ?[]const u8 = null;
    var wasm_src: ?[]const u8 = null;
    var extra_args: std.ArrayList([]const u8) = .empty;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            try std.Io.File.stdout().writeStreamingAll(io, help_text);
            return;
        } else if (std.mem.eql(u8, arg, "--edit")) {
            edit = true;
        } else if (std.mem.eql(u8, arg, "--open")) {
            auto_open = true;
        } else if (std.mem.eql(u8, arg, "--mcp")) {
            mcp_enabled = true;
        } else if (std.mem.eql(u8, arg, "--allow-playground")) {
            mcp_enabled = true;
            allow_playground = true;
        } else if (std.mem.eql(u8, arg, "--trust-proxy")) {
            mcp_enabled = true;
            trust_proxy = true;
        } else if (std.mem.eql(u8, arg, "--no-proxy")) {
            try extra_args.append(arena, "--no-proxy");
        } else if (try takeOption(args, &i, "--port")) |v| {
            listen_port = std.fmt.parseInt(u16, v, 10) catch {
                try std.Io.File.stderr().writeStreamingAll(io, "Invalid --port value.\n");
                std.process.exit(2);
            };
        } else if (try takeOption(args, &i, "--cors-origin")) |v| {
            if (!server_mod.isValidOrigin(v)) {
                try std.Io.File.stderr().writeStreamingAll(io, "Invalid --cors-origin value.\n");
                std.process.exit(2);
            }
            mcp_enabled = true;
            try cors_origins.append(arena, v);
        } else if (try takeOption(args, &i, "--workspace")) |v| {
            workspace_raw = v;
        } else if (try takeOption(args, &i, "--binary")) |v| {
            binary = v;
        } else if (try takeOption(args, &i, "--provider")) |v| {
            try extra_args.appendSlice(arena, &.{ "--provider", v });
        } else if (try takeOption(args, &i, "--model")) |v| {
            try extra_args.appendSlice(arena, &.{ "--model", v });
        } else if (try takeOption(args, &i, "--endpoint")) |v| {
            try extra_args.appendSlice(arena, &.{ "--endpoint", v });
        } else if (try takeOption(args, &i, "--tools")) |v| {
            try extra_args.appendSlice(arena, &.{ "--tools", v });
        } else if (try takeOption(args, &i, "--export-extension")) |v| {
            export_ext_dir = v;
        } else if (try takeOption(args, &i, "--wasm")) |v| {
            wasm_src = v;
        } else {
            const msg = try arena.print("Unknown option: {s}\nRun `zpi web --help` for usage.\n", .{arg});
            try std.Io.File.stderr().writeStreamingAll(io, msg);
            std.process.exit(2);
        }
    }

    if (export_ext_dir) |dest_dir| {
        try exportExtension(io, arena, dest_dir, wasm_src);
        return;
    }

    // Resolve canonical workspace root.
    const root = std.Io.Dir.cwd().realPathFileAlloc(io, workspace_raw, arena) catch |err| {
        const msg = try arena.print("Cannot open workspace '{s}': {s}\n", .{ workspace_raw, @errorName(err) });
        try std.Io.File.stderr().writeStreamingAll(io, msg);
        std.process.exit(1);
    };

    // Prepare ~/.zpi/web/audit.jsonl with mode 0700 directory.
    const home = init.environ_map.get("HOME") orelse {
        try std.Io.File.stderr().writeStreamingAll(io, "Cannot start Zpi Web: HOME is not set.\n");
        std.process.exit(1);
    };
    const audit_dir = try std.fs.path.join(arena, &.{ home, ".zpi", "web" });
    try std.Io.Dir.cwd().createDirPath(io, audit_dir);
    if (std.Io.Dir.cwd().openDir(io, audit_dir, .{})) |d| {
        defer d.close(io);
        d.setPermissions(io, .fromMode(0o700)) catch {};
    } else |_| {}
    const audit_log = try std.fs.path.join(arena, &.{ audit_dir, "audit.jsonl" });

    // Start zpi --mode rpc and negotiate capabilities.
    const rpc = rpc_mod.RpcClient.start(gpa, io, binary, root, audit_log, extra_args.items, init.environ_map) catch |err| {
        const msg = try arena.print("Cannot start Zpi Web. Check zpi, model configuration and secure sandbox support. ({s})\n", .{@errorName(err)});
        try std.Io.File.stderr().writeStreamingAll(io, msg);
        std.process.exit(1);
    };
    defer rpc.destroy();

    const init_info = rpc.initialize() catch |err| {
        const msg = try arena.print("Cannot start Zpi Web. Check zpi, model configuration and secure sandbox support. ({s})\n", .{@errorName(err)});
        try std.Io.File.stderr().writeStreamingAll(io, msg);
        std.process.exit(1);
    };

    const file_store = files_mod.FileStore.init(io, root, edit, init.environ_map.get("PATH"));
    const root_name = std.fs.path.basename(root);

    const srv = try server_mod.BridgeServer.initWithOptions(gpa, io, rpc, file_store, init_info, root_name, .{
        .edit = edit,
        .port = listen_port,
        .mcp_enabled = mcp_enabled,
        .allow_playground = allow_playground,
        .trust_proxy = trust_proxy,
        .cors_origins = cors_origins.items,
    });
    defer {
        global_server.store(null, .release);
        srv.deinit();
    }

    global_server.store(srv, .release);
    installSignalHandlers();

    const banner = if (mcp_enabled)
        try arena.print(
            "Zpi Web  {s}\nWorkspace  {s}\nFile panel  {s}\nPairing code  {s}\nMCP endpoint  {s}/mcp\nMCP CORS  {s}\n",
            .{
                srv.origin,
                root,
                if (edit) "editable" else "read-only",
                srv.token,
                srv.origin,
                if (allow_playground) "https://zpi.yuchu.me + localhost (Playground ready)" else if (cors_origins.items.len > 0) "custom allowlist" else "same-origin only (add --allow-playground for browser Playground)",
            },
        )
    else
        try arena.print(
            "Zpi Web  {s}\nWorkspace  {s}\nFile panel  {s}\nPairing code  {s}\n",
            .{
                srv.origin,
                root,
                if (edit) "editable" else "read-only",
                srv.token,
            },
        );
    try std.Io.File.stdout().writeStreamingAll(io, banner);

    if (auto_open) {
        const open_url = try arena.print("{s}/#pair={s}", .{ srv.origin, srv.token });
        openBrowser(io, open_url, init.environ_map);
    }

    srv.serve();
}

fn openBrowser(io: std.Io, url: []const u8, env: *const std.process.Environ.Map) void {
    const cmd: []const u8 = if (@import("builtin").target.os.tag == .macos) "open" else "xdg-open";
    var child = std.process.spawn(io, .{
        .argv = &.{ cmd, url },
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch return;
    _ = child.wait(io) catch {};
}

fn exportExtension(io: std.Io, a: std.mem.Allocator, dest_dir: []const u8, wasm_src: ?[]const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, dest_dir);
    for (server_mod.extension_files) |f| {
        const out_path = try std.fs.path.join(a, &.{ dest_dir, f.name });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = f.body });
    }
    var copied_wasm = false;
    if (wasm_src) |src| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(io, src, a, .limited(16 * 1024 * 1024));
        const out_path = try std.fs.path.join(a, &.{ dest_dir, "zpi-core.wasm" });
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out_path, .data = bytes });
        copied_wasm = true;
    }
    const msg = if (copied_wasm)
        try a.print("Exported Zpi Web browser extension (with zpi-core.wasm) to {s}\n", .{dest_dir})
    else
        try a.print("Exported Zpi Web browser extension assets to {s}\nPlace zpi-core.wasm in that directory (from `zig build wasm` or GitHub Releases) before loading.\n", .{dest_dir});
    try std.Io.File.stdout().writeStreamingAll(io, msg);
}

fn takeOption(args: []const [:0]const u8, i: *usize, name: []const u8) !?[]const u8 {
    const arg = args[i.*];
    if (std.mem.eql(u8, arg, name)) {
        i.* += 1;
        if (i.* >= args.len) return error.MissingOptionValue;
        return args[i.*];
    }
    if (arg.len > name.len and std.mem.startsWith(u8, arg, name) and arg[name.len] == '=') {
        return arg[name.len + 1 ..];
    }
    return null;
}

fn installSignalHandlers() void {
    const act = std.posix.Sigaction{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.INT, &act, null);
    std.posix.sigaction(std.posix.SIG.TERM, &act, null);
    const ign = std.posix.Sigaction{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(std.posix.SIG.PIPE, &ign, null);
}

test {
    _ = files_mod;
    _ = rpc_mod;
    _ = server_mod;
}
