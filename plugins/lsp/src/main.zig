//! Native Zig executable worker for the official `lsp` Zpi plugin.
const std = @import("std");
const protocol = @import("protocol");
const servers = @import("servers.zig");
const client_mod = @import("client.zig");

const hooks = [_][]const u8{ "tool_result", "session_close" };
const max_note_bytes: usize = 1900;

fn severityLabel(sev: u8) []const u8 {
    return switch (sev) {
        1 => "error",
        2 => "warning",
        3 => "info",
        4 => "hint",
        else => "diag",
    };
}

fn symbolKindName(kind: i64) []const u8 {
    return switch (kind) {
        1 => "File",
        2 => "Module",
        3 => "Namespace",
        4 => "Package",
        5 => "Class",
        6 => "Method",
        7 => "Property",
        8 => "Field",
        9 => "Constructor",
        10 => "Enum",
        11 => "Interface",
        12 => "Function",
        13 => "Variable",
        14 => "Constant",
        23 => "Struct",
        else => "Symbol",
    };
}

fn resolvePath(a: std.mem.Allocator, io: std.Io, cwd: []const u8, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return error.InvalidPath;
    const joined = if (std.fs.path.isAbsolute(trimmed)) trimmed else try std.fs.path.join(a, &.{ cwd, trimmed });
    const abs = try std.Io.Dir.cwd().realPathFileAlloc(io, joined, a);
    return abs;
}

fn displayPath(cwd: []const u8, abs_path: []const u8) []const u8 {
    if (cwd.len > 0 and std.mem.startsWith(u8, abs_path, cwd) and abs_path.len > cwd.len and abs_path[cwd.len] == '/') {
        return abs_path[cwd.len + 1 ..];
    }
    return abs_path;
}

fn readLinePreview(a: std.mem.Allocator, io: std.Io, abs_path: []const u8, zero_line: usize) []const u8 {
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, abs_path, a, .limited(2 * 1024 * 1024)) catch return "";
    var it = std.mem.splitScalar(u8, bytes, '\n');
    var idx: usize = 0;
    while (it.next()) |line| : (idx += 1) {
        if (idx == zero_line) {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            return trimmed[0..@min(trimmed.len, 140)];
        }
    }
    return "";
}

fn formatDiagnostics(
    a: std.mem.Allocator,
    cwd: []const u8,
    abs_path: []const u8,
    items: []const client_mod.Diagnostic,
    errors_warnings_only: bool,
    max_bytes: usize,
) !struct { text: []const u8, errors: usize, warnings: usize, count: usize } {
    var filtered: std.ArrayList(client_mod.Diagnostic) = .empty;
    var errors: usize = 0;
    var warnings: usize = 0;
    for (items) |d| {
        if (errors_warnings_only and d.severity > 2) continue;
        try filtered.append(a, d);
        if (d.severity == 1) errors += 1 else if (d.severity == 2) warnings += 1;
    }
    if (filtered.items.len == 0) return .{ .text = "", .errors = 0, .warnings = 0, .count = 0 };

    const rel = displayPath(cwd, abs_path);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, try std.fmt.allocPrint(a, "LSP diagnostics for {s} ({d} errors, {d} warnings, {d} total):", .{
        rel,
        errors,
        warnings,
        filtered.items.len,
    }));

    var omitted: usize = 0;
    for (filtered.items) |d| {
        const src_tag = if (d.source.len > 0) try std.fmt.allocPrint(a, " [{s}]", .{d.source}) else "";
        var clean_msg: std.ArrayList(u8) = .empty;
        var prev_sp = false;
        for (std.mem.trim(u8, d.message, " \t\r\n")) |ch| {
            if (ch == '\r' or ch == '\n' or ch == '\t' or ch == ' ') {
                if (!prev_sp) {
                    try clean_msg.append(a, ' ');
                    prev_sp = true;
                }
            } else {
                try clean_msg.append(a, ch);
                prev_sp = false;
            }
        }
        const row = try std.fmt.allocPrint(a, "\n- {s}:{d}:{d} [{s}]{s} {s}", .{
            rel,
            d.line + 1,
            d.character + 1,
            severityLabel(d.severity),
            src_tag,
            clean_msg.items,
        });
        if (out.items.len + row.len + 48 > max_bytes) {
            omitted += 1;
            continue;
        }
        try out.appendSlice(a, row);
    }
    if (omitted > 0) {
        try out.appendSlice(a, try std.fmt.allocPrint(a, "\n- ... ({d} more diagnostics omitted)", .{omitted}));
    }
    return .{ .text = out.items, .errors = errors, .warnings = warnings, .count = filtered.items.len };
}

fn formatLocations(a: std.mem.Allocator, io: std.Io, cwd: []const u8, raw: std.json.Value, empty_msg: []const u8) ![]const u8 {
    var lines: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    const items: []const std.json.Value = switch (raw) {
        .array => |arr| arr.items,
        .object => &.{raw},
        else => return empty_msg,
    };
    for (items) |item| {
        if (item != .object) continue;
        const o = item.object;
        const uri_val = o.get("targetUri") orelse o.get("uri") orelse continue;
        const range_val = o.get("targetSelectionRange") orelse o.get("range") orelse continue;
        if (uri_val != .string or range_val != .object) continue;
        const start = range_val.object.get("start") orelse continue;
        if (start != .object) continue;
        const line: usize = if (start.object.get("line")) |v| (if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0) else 0;
        const col: usize = if (start.object.get("character")) |v| (if (v == .integer and v.integer >= 0) @intCast(v.integer) else 0) else 0;

        const file_path = try client_mod.uriToFilePath(a, uri_val.string);
        const dedup = try std.fmt.allocPrint(a, "{s}:{d}:{d}", .{ file_path, line, col });
        if (seen.contains(dedup)) continue;
        try seen.put(a, dedup, {});

        const rel = displayPath(cwd, file_path);
        const preview = readLinePreview(a, io, file_path, line);
        const row = if (preview.len > 0)
            try std.fmt.allocPrint(a, "- {s}:{d}:{d}  {s}", .{ rel, line + 1, col + 1, preview })
        else
            try std.fmt.allocPrint(a, "- {s}:{d}:{d}", .{ rel, line + 1, col + 1 });
        try lines.append(a, row);
        if (lines.items.len >= 50) break;
    }
    if (lines.items.len == 0) return empty_msg;
    return std.mem.join(a, "\n", lines.items);
}

fn formatHover(a: std.mem.Allocator, raw: std.json.Value) ![]const u8 {
    if (raw != .object) return "No hover information available.";
    const contents = raw.object.get("contents") orelse return "No hover information available.";
    const text = try extractHoverText(a, contents);
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    return if (trimmed.len > 0) trimmed else "No hover information available.";
}

fn extractHoverText(a: std.mem.Allocator, v: std.json.Value) ![]const u8 {
    return switch (v) {
        .string => |s| s,
        .object => |o| blk: {
            const val = o.get("value") orelse break :blk "";
            if (val != .string) break :blk "";
            if (o.get("language")) |lang| {
                if (lang == .string and lang.string.len > 0) {
                    break :blk try std.fmt.allocPrint(a, "```{s}\n{s}\n```", .{ lang.string, val.string });
                }
            }
            break :blk val.string;
        },
        .array => |arr| blk: {
            var parts: std.ArrayList([]const u8) = .empty;
            for (arr.items) |item| {
                const sub = try extractHoverText(a, item);
                if (sub.len > 0) try parts.append(a, sub);
            }
            break :blk try std.mem.join(a, "\n\n", parts.items);
        },
        else => "",
    };
}

fn flattenDocSymbols(a: std.mem.Allocator, list: []const std.json.Value, depth: usize, out: *std.ArrayList([]const u8)) !void {
    for (list) |item| {
        if (out.items.len >= 200) return;
        if (item != .object) continue;
        const o = item.object;
        const name = protocol.getString(o, "name") orelse continue;
        const kind = protocol.getInt(o, "kind") orelse 0;
        var line: i64 = 0;
        const r = o.get("selectionRange") orelse o.get("range") orelse blk: {
            if (o.get("location")) |loc| if (loc == .object) break :blk loc.object.get("range");
            break :blk null;
        };
        if (r) |rv| if (rv == .object) if (rv.object.get("start")) |sv| if (sv == .object) {
            line = protocol.getInt(sv.object, "line") orelse 0;
        };
        const indent = try a.alloc(u8, depth * 2);
        @memset(indent, ' ');
        try out.append(a, try std.fmt.allocPrint(a, "{s}- {s} {s} (line {d})", .{ indent, symbolKindName(kind), name, line + 1 }));
        if (o.get("children")) |cv| if (cv == .array) {
            try flattenDocSymbols(a, cv.array.items, depth + 1, out);
        };
    }
}

const Manager = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    clients: std.StringHashMapUnmanaged(*client_mod.LspClient) = .empty,

    fn deinit(self: *Manager) void {
        _ = self.shutdownMatching("");
        self.clients.deinit(self.gpa);
    }

    fn shutdownMatching(self: *Manager, filter: []const u8) usize {
        var keys_to_remove: std.ArrayList([]const u8) = .empty;
        defer keys_to_remove.deinit(self.gpa);

        var it = self.clients.iterator();
        while (it.next()) |kv| {
            if (filter.len > 0 and !std.ascii.eqlIgnoreCase(kv.value_ptr.*.server_id, filter)) continue;
            keys_to_remove.append(self.gpa, kv.key_ptr.*) catch continue;
        }
        for (keys_to_remove.items) |k| {
            if (self.clients.fetchRemove(k)) |removed| {
                self.gpa.free(removed.key);
                removed.value.deinit();
                self.gpa.destroy(removed.value);
            }
        }
        return keys_to_remove.items.len;
    }

    fn getClientForPath(
        self: *Manager,
        aa: std.mem.Allocator,
        cwd: []const u8,
        abs_path: []const u8,
    ) !struct { client: *client_mod.LspClient, cfg: servers.Config, spec: servers.ResolvedServer } {
        const cfg = try servers.loadConfig(aa, self.io, self.env, cwd);
        const spec = (try servers.resolveForPath(aa, self.io, self.env, cfg, abs_path)) orelse return error.NoServerForExtension;
        if (spec.resolved_command == null) return error.ServerNotInstalled;

        const key = try std.fmt.allocPrint(aa, "{s}\x00{s}", .{ cwd, spec.id });
        if (self.clients.get(key)) |existing| {
            if (!existing.closed) return .{ .client = existing, .cfg = cfg, .spec = spec };
            if (self.clients.fetchRemove(key)) |dead| {
                self.gpa.free(dead.key);
                dead.value.deinit();
                self.gpa.destroy(dead.value);
            }
        }

        const c = try client_mod.LspClient.start(self.gpa, self.io, self.env, spec, cwd, cfg.request_timeout_ms);
        errdefer {
            c.deinit();
            self.gpa.destroy(c);
        }
        try self.clients.put(self.gpa, try self.gpa.dupe(u8, key), c);
        return .{ .client = c, .cfg = cfg, .spec = spec };
    }
};

fn handleSetup(io: std.Io, a: std.mem.Allocator, id: i64) !void {
    const req_path = [_][]const u8{"path"};
    const req_pos = [_][]const u8{ "path", "line", "character" };
    try protocol.sendOk(io, a, id, .{
        .tools = .{
            .{
                .name = "diagnostics",
                .description = "Fetch live LSP compiler/type diagnostics (errors and warnings) for a file.",
                .parameters = .{
                    .type = "object",
                    .properties = .{
                        .path = .{ .type = "string", .description = "Workspace-relative or absolute path to the file" },
                        .waitMs = .{ .type = "integer", .description = "Optional max wait in ms for fresh diagnostics (default 1200)" },
                    },
                    .required = req_path,
                    .additionalProperties = false,
                },
            },
            .{
                .name = "definition",
                .description = "Jump to symbol definition using LSP (1-based line and character).",
                .parameters = .{
                    .type = "object",
                    .properties = .{
                        .path = .{ .type = "string", .description = "Path to the file containing the symbol" },
                        .line = .{ .type = "integer", .description = "1-based line number" },
                        .character = .{ .type = "integer", .description = "1-based column number" },
                    },
                    .required = req_pos,
                    .additionalProperties = false,
                },
            },
            .{
                .name = "references",
                .description = "Find all LSP references to a symbol at a 1-based line and character.",
                .parameters = .{
                    .type = "object",
                    .properties = .{
                        .path = .{ .type = "string", .description = "Path to the file containing the symbol" },
                        .line = .{ .type = "integer", .description = "1-based line number" },
                        .character = .{ .type = "integer", .description = "1-based column number" },
                        .includeDeclaration = .{ .type = "boolean", .description = "Include the symbol declaration (default true)" },
                    },
                    .required = req_pos,
                    .additionalProperties = false,
                },
            },
            .{
                .name = "hover",
                .description = "Inspect LSP hover type signature and documentation at a 1-based line and character.",
                .parameters = .{
                    .type = "object",
                    .properties = .{
                        .path = .{ .type = "string", .description = "Path to the file" },
                        .line = .{ .type = "integer", .description = "1-based line number" },
                        .character = .{ .type = "integer", .description = "1-based column number" },
                    },
                    .required = req_pos,
                    .additionalProperties = false,
                },
            },
            .{
                .name = "symbols",
                .description = "List document symbols for a file (path) or search workspace symbols (query) across active LSP servers.",
                .parameters = .{
                    .type = "object",
                    .properties = .{
                        .path = .{ .type = "string", .description = "File path for document symbols" },
                        .query = .{ .type = "string", .description = "Search query for workspace symbols" },
                    },
                    .additionalProperties = false,
                },
            },
        },
        .commands = .{
            .{ .name = "status", .description = "Show configured, installed, and running LSP servers for this workspace" },
            .{ .name = "restart", .description = "Restart running LSP server(s) in this workspace" },
        },
        .hooks = hooks,
    });
}

fn handleTool(mgr: *Manager, aa: std.mem.Allocator, id: i64, payload: std.json.ObjectMap) !void {
    const name = protocol.getString(payload, "name") orelse return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", "missing tool name");
    const args = protocol.getObject(payload, "arguments") orelse std.json.ObjectMap.empty;
    const sess = protocol.extractSession(payload);

    if (std.mem.eql(u8, name, "diagnostics")) {
        const raw_path = protocol.getString(args, "path") orelse return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", "path is required");
        const abs = resolvePath(aa, mgr.io, sess.cwd, raw_path) catch return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", "file not found");
        const got = mgr.getClientForPath(aa, sess.cwd, abs) catch |err| {
            return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", @errorName(err));
        };
        const lang = got.spec.language_id orelse servers.languageIdForPath(abs, "plaintext");
        const wait_ms = if (protocol.getInt(args, "waitMs")) |w| @max(@as(i64, 0), @min(w, 10000)) else got.cfg.diagnostics_wait_ms;
        const items = try got.client.getDiagnostics(aa, abs, lang, wait_ms);
        const formatted = try formatDiagnostics(aa, sess.cwd, abs, items, false, 16 * 1024);
        if (formatted.count == 0) {
            const msg = try std.fmt.allocPrint(aa, "No LSP diagnostics for {s} ({s}).", .{ displayPath(sess.cwd, abs), got.spec.id });
            return protocol.sendOk(mgr.io, aa, id, .{ .text = msg });
        }
        return protocol.sendOk(mgr.io, aa, id, .{ .text = formatted.text });
    }

    if (std.mem.eql(u8, name, "definition") or std.mem.eql(u8, name, "references") or std.mem.eql(u8, name, "hover")) {
        const raw_path = protocol.getString(args, "path") orelse return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", "path is required");
        const line = protocol.getInt(args, "line") orelse return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", "line is required");
        const character = protocol.getInt(args, "character") orelse return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", "character is required");
        if (line < 1 or character < 1) return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", "line and character must be >= 1");

        const abs = resolvePath(aa, mgr.io, sess.cwd, raw_path) catch return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", "file not found");
        const got = mgr.getClientForPath(aa, sess.cwd, abs) catch |err| {
            return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", @errorName(err));
        };
        const lang = got.spec.language_id orelse servers.languageIdForPath(abs, "plaintext");
        const synced = try got.client.syncDocument(aa, abs, lang);
        const pos = .{ .line = line - 1, .character = character - 1 };

        if (std.mem.eql(u8, name, "definition")) {
            const res = try got.client.requestLeaky(aa, "textDocument/definition", .{ .textDocument = .{ .uri = synced.uri }, .position = pos }, got.cfg.request_timeout_ms);
            return protocol.sendOk(mgr.io, aa, id, .{ .text = try formatLocations(aa, mgr.io, sess.cwd, res, "No definition found.") });
        }
        if (std.mem.eql(u8, name, "references")) {
            const inc = protocol.getBool(args, "includeDeclaration") orelse true;
            const res = try got.client.requestLeaky(aa, "textDocument/references", .{
                .textDocument = .{ .uri = synced.uri },
                .position = pos,
                .context = .{ .includeDeclaration = inc },
            }, got.cfg.request_timeout_ms);
            return protocol.sendOk(mgr.io, aa, id, .{ .text = try formatLocations(aa, mgr.io, sess.cwd, res, "No references found.") });
        }
        const res = try got.client.requestLeaky(aa, "textDocument/hover", .{ .textDocument = .{ .uri = synced.uri }, .position = pos }, got.cfg.request_timeout_ms);
        return protocol.sendOk(mgr.io, aa, id, .{ .text = try formatHover(aa, res) });
    }

    if (std.mem.eql(u8, name, "symbols")) {
        if (protocol.getString(args, "path")) |raw_path| {
            const abs = resolvePath(aa, mgr.io, sess.cwd, raw_path) catch return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", "file not found");
            const got = mgr.getClientForPath(aa, sess.cwd, abs) catch |err| {
                return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", @errorName(err));
            };
            const lang = got.spec.language_id orelse servers.languageIdForPath(abs, "plaintext");
            const synced = try got.client.syncDocument(aa, abs, lang);
            const res = try got.client.requestLeaky(aa, "textDocument/documentSymbol", .{ .textDocument = .{ .uri = synced.uri } }, got.cfg.request_timeout_ms);
            var lines: std.ArrayList([]const u8) = .empty;
            if (res == .array) try flattenDocSymbols(aa, res.array.items, 0, &lines);
            if (lines.items.len == 0) {
                return protocol.sendOk(mgr.io, aa, id, .{ .text = try std.fmt.allocPrint(aa, "No document symbols reported for {s}.", .{displayPath(sess.cwd, abs)}) });
            }
            const header = try std.fmt.allocPrint(aa, "Document symbols in {s} ({d}):\n", .{ displayPath(sess.cwd, abs), lines.items.len });
            return protocol.sendOk(mgr.io, aa, id, .{ .text = try std.fmt.allocPrint(aa, "{s}{s}", .{ header, try std.mem.join(aa, "\n", lines.items) }) });
        }

        const q = protocol.getString(args, "query") orelse "";
        var lines: std.ArrayList([]const u8) = .empty;
        var it = mgr.clients.iterator();
        while (it.next()) |kv| {
            const c = kv.value_ptr.*;
            if (c.closed or !std.mem.eql(u8, c.root_dir, sess.cwd)) continue;
            const res = c.requestLeaky(aa, "workspace/symbol", .{ .query = q }, c.request_timeout_ms) catch continue;
            if (res != .array) continue;
            for (res.array.items) |sym| {
                if (sym != .object) continue;
                const sname = protocol.getString(sym.object, "name") orelse continue;
                const skind = protocol.getInt(sym.object, "kind") orelse 0;
                var file_disp: []const u8 = "?";
                var sline: i64 = 0;
                if (sym.object.get("location")) |loc| if (loc == .object) {
                    if (protocol.getString(loc.object, "uri")) |u| {
                        file_disp = displayPath(sess.cwd, try client_mod.uriToFilePath(aa, u));
                    }
                    if (loc.object.get("range")) |rv| if (rv == .object) if (rv.object.get("start")) |sv| if (sv == .object) {
                        sline = protocol.getInt(sv.object, "line") orelse 0;
                    };
                };
                try lines.append(aa, try std.fmt.allocPrint(aa, "- {s} {s} ({s}:{d})", .{ symbolKindName(skind), sname, file_disp, sline + 1 }));
                if (lines.items.len >= 50) break;
            }
        }
        if (lines.items.len == 0) {
            return protocol.sendOk(mgr.io, aa, id, .{ .text = try std.fmt.allocPrint(aa, "No workspace symbols matched \"{s}\".", .{q}) });
        }
        return protocol.sendOk(mgr.io, aa, id, .{ .text = try std.fmt.allocPrint(aa, "Workspace symbols ({d}):\n{s}", .{ lines.items.len, try std.mem.join(aa, "\n", lines.items) }) });
    }

    return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", "unknown tool");
}

fn handleCommand(mgr: *Manager, aa: std.mem.Allocator, id: i64, payload: std.json.ObjectMap) !void {
    const name = protocol.getString(payload, "name") orelse return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", "missing command");
    const arg_text = std.mem.trim(u8, protocol.getString(payload, "arguments") orelse "", " \t\r\n");
    const sess = protocol.extractSession(payload);

    if (std.mem.eql(u8, name, "status")) {
        const cfg = try servers.loadConfig(aa, mgr.io, mgr.env, sess.cwd);
        var lines: std.ArrayList([]const u8) = .empty;
        try lines.append(aa, try std.fmt.allocPrint(aa, "LSP auto-diagnostics: {s}", .{
            if (cfg.auto_diagnostics) try std.fmt.allocPrint(aa, "on ({d}ms)", .{cfg.diagnostics_wait_ms}) else "off",
        }));
        for (cfg.servers) |s| {
            const key = try std.fmt.allocPrint(aa, "{s}\x00{s}", .{ sess.cwd, s.id });
            const exts = try std.mem.join(aa, ", ", s.extensions);
            if (mgr.clients.get(key)) |c| {
                if (!c.closed) {
                    const cnt = c.cachedCounts();
                    try lines.append(aa, try std.fmt.allocPrint(aa, "  - {s} [{s}]: running ({d} errors, {d} warnings across {d} files)", .{ s.id, exts, cnt.errors, cnt.warnings, cnt.files }));
                    continue;
                }
            }
            var found_cmd: ?[]const u8 = null;
            for (s.commands) |cand| {
                if ((try servers.findExecutable(aa, mgr.io, mgr.env, cand.command)) != null) {
                    found_cmd = cand.command;
                    break;
                }
            }
            if (found_cmd) |fc| {
                try lines.append(aa, try std.fmt.allocPrint(aa, "  - {s} [{s}]: ready ({s})", .{ s.id, exts, fc }));
            } else {
                const first = if (s.commands.len > 0) s.commands[0].command else s.id;
                try lines.append(aa, try std.fmt.allocPrint(aa, "  - {s} [{s}]: not installed ({s})", .{ s.id, exts, first }));
            }
        }
        return protocol.sendOk(mgr.io, aa, id, .{ .text = try std.mem.join(aa, "\n", lines.items) });
    }

    if (std.mem.eql(u8, name, "restart")) {
        const n = mgr.shutdownMatching(arg_text);
        const msg = if (n > 0)
            try std.fmt.allocPrint(aa, "Stopped {d} LSP server(s); they will restart on next use.", .{n})
        else
            "No active LSP servers to restart.";
        return protocol.sendOk(mgr.io, aa, id, .{ .text = msg });
    }

    return protocol.sendError(mgr.io, aa, id, "HANDLER_FAILED", "unknown command");
}

fn handleToolResult(mgr: *Manager, aa: std.mem.Allocator, id: i64, payload: std.json.ObjectMap) !void {
    const is_err = protocol.getBool(payload, "isError") orelse false;
    const tool = protocol.getString(payload, "tool") orelse "";
    const raw_path = protocol.getString(payload, "path") orelse {
        return protocol.sendOk(mgr.io, aa, id, null);
    };
    if (is_err or (!std.mem.eql(u8, tool, "edit") and !std.mem.eql(u8, tool, "write"))) {
        return protocol.sendOk(mgr.io, aa, id, null);
    }

    const sess = protocol.extractSession(payload);
    const cfg = servers.loadConfig(aa, mgr.io, mgr.env, sess.cwd) catch return protocol.sendOk(mgr.io, aa, id, null);
    if (!cfg.auto_diagnostics) return protocol.sendOk(mgr.io, aa, id, null);

    const abs = resolvePath(aa, mgr.io, sess.cwd, raw_path) catch return protocol.sendOk(mgr.io, aa, id, null);
    const got = mgr.getClientForPath(aa, sess.cwd, abs) catch return protocol.sendOk(mgr.io, aa, id, null);
    const lang = got.spec.language_id orelse servers.languageIdForPath(abs, "plaintext");
    const items = got.client.getDiagnostics(aa, abs, lang, cfg.diagnostics_wait_ms) catch return protocol.sendOk(mgr.io, aa, id, null);
    const formatted = formatDiagnostics(aa, sess.cwd, abs, items, true, max_note_bytes) catch return protocol.sendOk(mgr.io, aa, id, null);
    if (formatted.count == 0) return protocol.sendOk(mgr.io, aa, id, null);
    return protocol.sendOk(mgr.io, aa, id, .{ .appendNote = formatted.text });
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or !std.mem.eql(u8, args[1], "--worker")) return error.InvalidArguments;
    const plugin_id = args[2];

    var mgr: Manager = .{ .gpa = a, .io = io, .env = init.environ_map };
    defer mgr.deinit();

    try protocol.sendHello(io, a, plugin_id);

    var in_buf: [32 * 1024]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &in_buf);

    const ack_line = (try protocol.readLineAlloc(&reader, a)) orelse return;
    defer a.free(ack_line);
    try protocol.parseHandshakeAck(a, ack_line);

    while (try protocol.readLineAlloc(&reader, a)) |line| {
        defer a.free(line);
        if (line.len == 0) continue;
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();

        const req = (try protocol.parseRequestLeaky(aa, line)) orelse continue;

        if (std.mem.eql(u8, req.op, "setup")) {
            try handleSetup(io, aa, req.id);
        } else if (std.mem.eql(u8, req.op, "tool_execute")) {
            handleTool(&mgr, aa, req.id, req.payload) catch {
                try protocol.sendError(io, aa, req.id, "HANDLER_FAILED", "lsp tool failed");
            };
        } else if (std.mem.eql(u8, req.op, "command_execute")) {
            handleCommand(&mgr, aa, req.id, req.payload) catch {
                try protocol.sendError(io, aa, req.id, "HANDLER_FAILED", "lsp command failed");
            };
        } else if (std.mem.eql(u8, req.op, "tool_result")) {
            try handleToolResult(&mgr, aa, req.id, req.payload);
        } else if (std.mem.eql(u8, req.op, "session_close")) {
            _ = mgr.shutdownMatching("");
            try protocol.sendOk(io, aa, req.id, null);
        } else if (std.mem.eql(u8, req.op, "dispose")) {
            _ = mgr.shutdownMatching("");
            try protocol.sendOk(io, aa, req.id, null);
            return;
        } else {
            try protocol.sendOk(io, aa, req.id, null);
        }
    }
}

test {
    _ = servers;
    _ = client_mod;
}
