//! Built-in LSP server registry, .zpi/lsp.json override loader, and PATH discovery.
const std = @import("std");

pub const CommandSpec = struct {
    command: []const u8,
    args: []const []const u8 = &.{},
};

pub const ServerSpec = struct {
    id: []const u8,
    commands: []const CommandSpec,
    extensions: []const []const u8,
    language_id: ?[]const u8 = null,
};

pub const ResolvedServer = struct {
    id: []const u8,
    command: []const u8,
    resolved_command: ?[]const u8,
    args: []const []const u8,
    extensions: []const []const u8,
    language_id: ?[]const u8 = null,
};

pub const Config = struct {
    auto_diagnostics: bool = true,
    diagnostics_wait_ms: i64 = 1200,
    request_timeout_ms: i64 = 10000,
    servers: []const ServerSpec = &.{},
};

const builtin_servers = [_]ServerSpec{
    .{
        .id = "zig",
        .commands = &.{.{ .command = "zls" }},
        .extensions = &.{ ".zig", ".zon" },
    },
    .{
        .id = "typescript",
        .commands = &.{.{ .command = "typescript-language-server", .args = &.{"--stdio"} }},
        .extensions = &.{ ".ts", ".tsx", ".mts", ".cts", ".js", ".jsx", ".mjs", ".cjs" },
    },
    .{
        .id = "python",
        .commands = &.{
            .{ .command = "basedpyright-langserver", .args = &.{"--stdio"} },
            .{ .command = "pyright-langserver", .args = &.{"--stdio"} },
            .{ .command = "ruff", .args = &.{"server"} },
        },
        .extensions = &.{ ".py", ".pyi" },
    },
    .{
        .id = "go",
        .commands = &.{.{ .command = "gopls" }},
        .extensions = &.{".go"},
    },
    .{
        .id = "rust",
        .commands = &.{.{ .command = "rust-analyzer" }},
        .extensions = &.{".rs"},
    },
    .{
        .id = "clangd",
        .commands = &.{.{ .command = "clangd" }},
        .extensions = &.{ ".c", ".h", ".cc", ".cpp", ".cxx", ".hpp", ".hh" },
    },
};

pub fn languageIdForPath(path: []const u8, fallback: []const u8) []const u8 {
    const ext = std.fs.path.extension(path);
    const map = [_]struct { ext: []const u8, id: []const u8 }{
        .{ .ext = ".zig", .id = "zig" },
        .{ .ext = ".zon", .id = "zig" },
        .{ .ext = ".ts", .id = "typescript" },
        .{ .ext = ".mts", .id = "typescript" },
        .{ .ext = ".cts", .id = "typescript" },
        .{ .ext = ".tsx", .id = "typescriptreact" },
        .{ .ext = ".js", .id = "javascript" },
        .{ .ext = ".mjs", .id = "javascript" },
        .{ .ext = ".cjs", .id = "javascript" },
        .{ .ext = ".jsx", .id = "javascriptreact" },
        .{ .ext = ".py", .id = "python" },
        .{ .ext = ".pyi", .id = "python" },
        .{ .ext = ".go", .id = "go" },
        .{ .ext = ".rs", .id = "rust" },
        .{ .ext = ".c", .id = "c" },
        .{ .ext = ".h", .id = "c" },
        .{ .ext = ".cc", .id = "cpp" },
        .{ .ext = ".cpp", .id = "cpp" },
        .{ .ext = ".cxx", .id = "cpp" },
        .{ .ext = ".hpp", .id = "cpp" },
        .{ .ext = ".hh", .id = "cpp" },
    };
    for (map) |item| {
        if (std.ascii.eqlIgnoreCase(ext, item.ext)) return item.id;
    }
    return fallback;
}

fn isExecutableFile(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file and (st.permissions.toMode() & 0o111) != 0;
}

pub fn findExecutable(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, command: []const u8) !?[]const u8 {
    if (command.len == 0) return null;
    if (std.fs.path.isAbsolute(command) or std.mem.indexOfScalar(u8, command, '/') != null) {
        return if (isExecutableFile(io, command)) try a.dupe(u8, command) else null;
    }
    const path_env = env.get("PATH") orelse return null;
    var parts = std.mem.splitScalar(u8, path_env, ':');
    while (parts.next()) |dir_entry| {
        if (dir_entry.len == 0) continue;
        const candidate = try std.fs.path.join(a, &.{ dir_entry, command });
        if (isExecutableFile(io, candidate)) return candidate;
    }
    return null;
}

fn resolveAgentDir(a: std.mem.Allocator, env: *const std.process.Environ.Map) ?[]const u8 {
    if (env.get("ZPI_AGENT_DIR")) |d| if (d.len > 0) return d;
    if (env.get("PI_CODING_AGENT_DIR")) |d| if (d.len > 0) return d;
    const home = env.get("HOME") orelse return null;
    return std.fs.path.join(a, &.{ home, ".zpi", "agent" }) catch null;
}

pub fn loadConfig(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, cwd: []const u8) !Config {
    var map: std.StringArrayHashMapUnmanaged(ServerSpec) = .empty;
    for (builtin_servers) |s| try map.put(a, s.id, s);

    var cfg: Config = .{};
    var sources: std.ArrayList([]const u8) = .empty;
    if (resolveAgentDir(a, env)) |ad| {
        try sources.append(a, try std.fs.path.join(a, &.{ ad, "lsp.json" }));
    }
    if (cwd.len > 0) {
        try sources.append(a, try std.fs.path.join(a, &.{ cwd, ".zpi", "lsp.json" }));
    }
    if (env.get("ZPI_LSP_CONFIG")) |p| {
        if (p.len > 0) try sources.append(a, p);
    }

    for (sources.items) |src| {
        const bytes = std.Io.Dir.cwd().readFileAlloc(io, src, a, .limited(256 * 1024)) catch continue;
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch continue;
        if (parsed != .object) continue;
        const root = parsed.object;
        if (root.get("autoDiagnostics")) |v| if (v == .bool) {
            cfg.auto_diagnostics = v.bool;
        };
        if (root.get("diagnosticsWaitMs")) |v| if (v == .integer and v.integer >= 50 and v.integer <= 10000) {
            cfg.diagnostics_wait_ms = v.integer;
        };
        if (root.get("requestTimeoutMs")) |v| if (v == .integer and v.integer >= 500 and v.integer <= 60000) {
            cfg.request_timeout_ms = v.integer;
        };
        if (root.get("servers")) |sv| {
            if (sv != .object) continue;
            var it = sv.object.iterator();
            while (it.next()) |kv| {
                const id = kv.key_ptr.*;
                if (kv.value_ptr.* != .object) continue;
                const obj = kv.value_ptr.object;
                if (obj.get("disabled")) |dv| if (dv == .bool and dv.bool) {
                    _ = map.orderedRemove(id);
                    continue;
                };
                const cmd_v = obj.get("command") orelse continue;
                if (cmd_v != .string or cmd_v.string.len == 0) continue;
                var args_list: std.ArrayList([]const u8) = .empty;
                if (obj.get("args")) |av| if (av == .array) {
                    for (av.array.items) |item| {
                        if (item == .string) try args_list.append(a, item.string);
                    }
                };
                var exts_list: std.ArrayList([]const u8) = .empty;
                if (obj.get("extensions")) |ev| if (ev == .array) {
                    for (ev.array.items) |item| {
                        if (item == .string and item.string.len > 0) {
                            const lower = try std.ascii.allocLowerString(a, item.string);
                            const norm = if (lower[0] == '.') lower else try std.fmt.allocPrint(a, ".{s}", .{lower});
                            try exts_list.append(a, norm);
                        }
                    }
                };
                const prev = map.get(id);
                const cmds = try a.alloc(CommandSpec, 1);
                cmds[0] = .{ .command = cmd_v.string, .args = args_list.items };
                const lang_override = if (obj.get("languageId")) |lv| (if (lv == .string and lv.string.len > 0) lv.string else null) else null;
                try map.put(a, id, .{
                    .id = id,
                    .commands = cmds,
                    .extensions = if (exts_list.items.len > 0) exts_list.items else (if (prev) |p| p.extensions else &.{}),
                    .language_id = lang_override orelse (if (prev) |p| p.language_id else null),
                });
            }
        }
    }

    var servers_out: std.ArrayList(ServerSpec) = .empty;
    var it = map.iterator();
    while (it.next()) |kv| try servers_out.append(a, kv.value_ptr.*);
    cfg.servers = servers_out.items;
    return cfg;
}

pub fn resolveForPath(
    a: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cfg: Config,
    file_path: []const u8,
) !?ResolvedServer {
    const ext = std.fs.path.extension(file_path);
    if (ext.len == 0) return null;
    for (cfg.servers) |server| {
        var matches = false;
        for (server.extensions) |e| {
            if (std.ascii.eqlIgnoreCase(e, ext)) {
                matches = true;
                break;
            }
        }
        if (!matches) continue;
        for (server.commands) |cand| {
            if (try findExecutable(a, io, env, cand.command)) |bin| {
                return .{
                    .id = server.id,
                    .command = cand.command,
                    .resolved_command = bin,
                    .args = cand.args,
                    .extensions = server.extensions,
                    .language_id = server.language_id,
                };
            }
        }
        const first = if (server.commands.len > 0) server.commands[0] else CommandSpec{ .command = server.id };
        return .{
            .id = server.id,
            .command = first.command,
            .resolved_command = null,
            .args = first.args,
            .extensions = server.extensions,
            .language_id = server.language_id,
        };
    }
    return null;
}
