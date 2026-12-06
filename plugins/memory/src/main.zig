//! Native Zig executable worker for the official `memory` Zpi plugin.
const std = @import("std");
const protocol = @import("protocol");
const store = @import("store.zig");

const hooks = [_][]const u8{ "context_snippet", "turn_end" };

fn formatEntryLine(a: std.mem.Allocator, e: store.Entry) ![]u8 {
    const pin = if (e.pinned) "[pinned] " else "";
    const scope = if (e.scope == .global) "[global] " else "";
    const tags = if (e.tags.len > 0) try std.fmt.allocPrint(a, " [{s}]", .{try std.mem.join(a, ", ", e.tags)}) else "";
    return std.fmt.allocPrint(a, "- {s}{s}{s}{s}: {s}", .{ pin, scope, e.key, tags, e.value });
}

fn parseScope(raw: ?[]const u8) !store.Scope {
    const s = raw orelse return .project;
    if (std.ascii.eqlIgnoreCase(s, "project")) return .project;
    if (std.ascii.eqlIgnoreCase(s, "global")) return .global;
    return error.InvalidScope;
}

fn parseSearchScope(raw: ?[]const u8) !store.SearchScope {
    const s = raw orelse return .all;
    if (std.ascii.eqlIgnoreCase(s, "all")) return .all;
    if (std.ascii.eqlIgnoreCase(s, "project")) return .project;
    if (std.ascii.eqlIgnoreCase(s, "global")) return .global;
    return error.InvalidScope;
}

fn handleSetup(io: std.Io, a: std.mem.Allocator, id: i64) !void {
    const scope_enum = [_][]const u8{ "project", "global" };
    const search_scope_enum = [_][]const u8{ "all", "project", "global" };
    const req_remember = [_][]const u8{ "key", "value" };
    const req_forget = [_][]const u8{"key"};
    try protocol.sendOk(io, a, id, .{
        .tools = .{
            .{
                .name = "remember",
                .description = "Save or update a persistent memory across Zpi sessions (project or global scope).",
                .parameters = .{
                    .type = "object",
                    .properties = .{
                        .key = .{ .type = "string", .description = "Short topic key (e.g. build-cmd, coding-style)" },
                        .value = .{ .type = "string", .description = "Concise fact, convention, or decision to remember" },
                        .tags = .{ .type = "array", .items = .{ .type = "string" }, .description = "Optional searchable tags" },
                        .scope = .{ .type = "string", .@"enum" = scope_enum, .description = "Storage scope (default: project)" },
                        .pinned = .{ .type = "boolean", .description = "Pin to prioritize passive context injection at startup/compaction" },
                    },
                    .required = req_remember,
                    .additionalProperties = false,
                },
            },
            .{
                .name = "recall",
                .description = "Search or list persistent project and global memories with bilingual BM25 relevance ranking.",
                .parameters = .{
                    .type = "object",
                    .properties = .{
                        .query = .{ .type = "string", .description = "Optional search query (supports English and CJK keywords)" },
                        .scope = .{ .type = "string", .@"enum" = search_scope_enum, .description = "Scope to search (default: all)" },
                        .tag = .{ .type = "string", .description = "Optional exact tag filter" },
                        .limit = .{ .type = "integer", .description = "Maximum results to return (default: 20, max: 50)" },
                    },
                    .additionalProperties = false,
                },
            },
            .{
                .name = "forget",
                .description = "Delete a saved memory entry by exact key from project or global scope.",
                .parameters = .{
                    .type = "object",
                    .properties = .{
                        .key = .{ .type = "string", .description = "Exact memory key to delete" },
                        .scope = .{ .type = "string", .@"enum" = scope_enum, .description = "Scope to delete from (default: project)" },
                    },
                    .required = req_forget,
                    .additionalProperties = false,
                },
            },
        },
        .commands = .{
            .{ .name = "list", .description = "List persistent memories (optional: project | global)" },
            .{ .name = "search", .description = "Search saved memories by keyword" },
            .{ .name = "remember", .description = "Save a project memory: /plugin:memory:remember <key> <value>" },
            .{ .name = "forget", .description = "Delete a project memory: /plugin:memory:forget <key>" },
            .{ .name = "clear", .description = "Clear memories in project (default) or global scope" },
        },
        .hooks = hooks,
    });
}

fn handleTool(
    io: std.Io,
    a: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    id: i64,
    payload: std.json.ObjectMap,
) !void {
    const name = protocol.getString(payload, "name") orelse return protocol.sendError(io, a, id, "HANDLER_FAILED", "missing tool name");
    const args = protocol.getObject(payload, "arguments") orelse std.json.ObjectMap.empty;
    const sess = protocol.extractSession(payload);

    if (std.mem.eql(u8, name, "remember")) {
        const key = std.mem.trim(u8, protocol.getString(args, "key") orelse "", " \t\r\n");
        const val = std.mem.trim(u8, protocol.getString(args, "value") orelse "", " \t\r\n");
        if (key.len == 0 or key.len > store.max_key_bytes) return protocol.sendError(io, a, id, "HANDLER_FAILED", "key must be 1..128 bytes");
        if (val.len == 0 or val.len > store.max_value_bytes) return protocol.sendError(io, a, id, "HANDLER_FAILED", "value must be 1..8192 bytes");
        const scope = parseScope(protocol.getString(args, "scope")) catch return protocol.sendError(io, a, id, "HANDLER_FAILED", "invalid scope");

        var st = store.loadStore(a, io, env, sess.cwd, scope);
        const existing = st.entries.get(key);
        if (existing == null and st.entries.count() >= store.max_entries) {
            return protocol.sendError(io, a, id, "HANDLER_FAILED", "memory store limit reached");
        }
        var tags_list: std.ArrayList([]const u8) = .empty;
        const has_tags = args.get("tags") != null;
        if (args.get("tags")) |tv| {
            if (tv == .array) {
                for (tv.array.items) |item| {
                    if (item == .string) {
                        const clean = std.mem.trim(u8, item.string, " \t\r\n");
                        if (clean.len > 0 and tags_list.items.len < 16) {
                            try tags_list.append(a, try std.ascii.allocLowerString(a, clean));
                        }
                    }
                }
            }
        }
        const pinned = protocol.getBool(args, "pinned") orelse (if (existing) |e| e.pinned else false);
        const final_tags = if (has_tags) tags_list.items else (if (existing) |e| e.tags else &.{});
        try st.entries.put(a, key, .{
            .key = key,
            .value = val,
            .tags = final_tags,
            .pinned = pinned,
            .updated_at = store.nowSeconds(io),
            .scope = scope,
        });
        try store.saveStore(a, io, env, sess.cwd, scope, st);
        const msg = try std.fmt.allocPrint(a, "Remembered \"{s}\" in {s} scope{s} ({d} total in {s}).", .{
            key,
            scope.label(),
            if (pinned) " (pinned)" else "",
            st.entries.count(),
            scope.label(),
        });
        return protocol.sendOk(io, a, id, .{ .text = msg });
    }

    if (std.mem.eql(u8, name, "recall")) {
        const query = protocol.getString(args, "query") orelse "";
        const tag = protocol.getString(args, "tag") orelse "";
        const scope = parseSearchScope(protocol.getString(args, "scope")) catch return protocol.sendError(io, a, id, "HANDLER_FAILED", "invalid scope");
        const raw_limit = protocol.getInt(args, "limit") orelse 20;
        const limit: usize = @intCast(@max(@as(i64, 1), @min(raw_limit, 50)));

        const records = try store.collectRecords(a, io, env, sess.cwd, scope);
        const hits = try store.searchRecords(a, records, query, tag, limit);
        if (hits.len == 0) {
            const msg = if (query.len > 0)
                try std.fmt.allocPrint(a, "No memories matched \"{s}\" in {s} scope.", .{ query, scope.label() })
            else
                try std.fmt.allocPrint(a, "No memories saved in {s} scope yet.", .{scope.label()});
            return protocol.sendOk(io, a, id, .{ .text = msg });
        }
        var lines: std.ArrayList([]const u8) = .empty;
        try lines.append(a, try std.fmt.allocPrint(a, "Memories ({d} in {s}):", .{ hits.len, scope.label() }));
        for (hits) |h| try lines.append(a, try formatEntryLine(a, h.entry));
        return protocol.sendOk(io, a, id, .{ .text = try std.mem.join(a, "\n", lines.items) });
    }

    if (std.mem.eql(u8, name, "forget")) {
        const key = std.mem.trim(u8, protocol.getString(args, "key") orelse "", " \t\r\n");
        if (key.len == 0) return protocol.sendError(io, a, id, "HANDLER_FAILED", "key is required");
        const scope = parseScope(protocol.getString(args, "scope")) catch return protocol.sendError(io, a, id, "HANDLER_FAILED", "invalid scope");
        var st = store.loadStore(a, io, env, sess.cwd, scope);
        if (!st.entries.orderedRemove(key)) {
            const msg = try std.fmt.allocPrint(a, "Memory \"{s}\" not found in {s} scope.", .{ key, scope.label() });
            return protocol.sendOk(io, a, id, .{ .text = msg });
        }
        try store.saveStore(a, io, env, sess.cwd, scope, st);
        const msg = try std.fmt.allocPrint(a, "Forgot \"{s}\" from {s} scope.", .{ key, scope.label() });
        return protocol.sendOk(io, a, id, .{ .text = msg });
    }

    return protocol.sendError(io, a, id, "HANDLER_FAILED", "unknown tool");
}

fn handleCommand(
    io: std.Io,
    a: std.mem.Allocator,
    env: *const std.process.Environ.Map,
    id: i64,
    payload: std.json.ObjectMap,
) !void {
    const name = protocol.getString(payload, "name") orelse return protocol.sendError(io, a, id, "HANDLER_FAILED", "missing command name");
    const arg_text = std.mem.trim(u8, protocol.getString(payload, "arguments") orelse "", " \t\r\n");
    const sess = protocol.extractSession(payload);

    if (std.mem.eql(u8, name, "list")) {
        const scope: store.SearchScope = if (std.ascii.eqlIgnoreCase(arg_text, "project")) .project else if (std.ascii.eqlIgnoreCase(arg_text, "global")) .global else .all;
        const records = try store.collectRecords(a, io, env, sess.cwd, scope);
        const ordered = try store.searchRecords(a, records, "", "", 50);
        if (ordered.len == 0) {
            return protocol.sendOk(io, a, id, .{ .text = try std.fmt.allocPrint(a, "No memories saved ({s}).", .{scope.label()}) });
        }
        var lines: std.ArrayList([]const u8) = .empty;
        try lines.append(a, try std.fmt.allocPrint(a, "Memories ({d}, scope={s}):", .{ ordered.len, scope.label() }));
        for (ordered) |h| try lines.append(a, try formatEntryLine(a, h.entry));
        return protocol.sendOk(io, a, id, .{ .text = try std.mem.join(a, "\n", lines.items) });
    }

    if (std.mem.eql(u8, name, "search")) {
        if (arg_text.len == 0) return protocol.sendOk(io, a, id, .{ .text = "Usage: /plugin:memory:search <query>" });
        const records = try store.collectRecords(a, io, env, sess.cwd, .all);
        const hits = try store.searchRecords(a, records, arg_text, "", 20);
        if (hits.len == 0) {
            return protocol.sendOk(io, a, id, .{ .text = try std.fmt.allocPrint(a, "No memories matched \"{s}\".", .{arg_text}) });
        }
        var lines: std.ArrayList([]const u8) = .empty;
        try lines.append(a, try std.fmt.allocPrint(a, "Matches for \"{s}\" ({d}):", .{ arg_text, hits.len }));
        for (hits) |h| try lines.append(a, try formatEntryLine(a, h.entry));
        return protocol.sendOk(io, a, id, .{ .text = try std.mem.join(a, "\n", lines.items) });
    }

    if (std.mem.eql(u8, name, "remember")) {
        const sp = std.mem.indexOfAny(u8, arg_text, " \t") orelse {
            return protocol.sendOk(io, a, id, .{ .text = "Usage: /plugin:memory:remember <key> <value>" });
        };
        const key = std.mem.trim(u8, arg_text[0..sp], " \t");
        const val = std.mem.trim(u8, arg_text[sp + 1 ..], " \t");
        if (key.len == 0 or val.len == 0) return protocol.sendOk(io, a, id, .{ .text = "Usage: /plugin:memory:remember <key> <value>" });
        var st = store.loadStore(a, io, env, sess.cwd, .project);
        const prev = st.entries.get(key);
        try st.entries.put(a, key, .{
            .key = key,
            .value = val,
            .tags = if (prev) |p| p.tags else &.{},
            .pinned = if (prev) |p| p.pinned else false,
            .updated_at = store.nowSeconds(io),
            .scope = .project,
        });
        try store.saveStore(a, io, env, sess.cwd, .project, st);
        return protocol.sendOk(io, a, id, .{ .text = try std.fmt.allocPrint(a, "Remembered \"{s}\" in project scope.", .{key}) });
    }

    if (std.mem.eql(u8, name, "forget")) {
        if (arg_text.len == 0) return protocol.sendOk(io, a, id, .{ .text = "Usage: /plugin:memory:forget <key>" });
        var st = store.loadStore(a, io, env, sess.cwd, .project);
        if (!st.entries.orderedRemove(arg_text)) {
            return protocol.sendOk(io, a, id, .{ .text = try std.fmt.allocPrint(a, "Memory \"{s}\" not found in project scope.", .{arg_text}) });
        }
        try store.saveStore(a, io, env, sess.cwd, .project, st);
        return protocol.sendOk(io, a, id, .{ .text = try std.fmt.allocPrint(a, "Forgot \"{s}\" from project scope.", .{arg_text}) });
    }

    if (std.mem.eql(u8, name, "clear")) {
        const scope: store.Scope = if (std.ascii.eqlIgnoreCase(arg_text, "global")) .global else .project;
        var st = store.loadStore(a, io, env, sess.cwd, scope);
        const count = st.entries.count();
        st.entries.clearRetainingCapacity();
        try store.saveStore(a, io, env, sess.cwd, scope, st);
        return protocol.sendOk(io, a, id, .{ .text = try std.fmt.allocPrint(a, "Cleared {d} memory entries in {s} scope.", .{ count, scope.label() }) });
    }

    return protocol.sendError(io, a, id, "HANDLER_FAILED", "unknown command");
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or !std.mem.eql(u8, args[1], "--worker")) return error.InvalidArguments;
    const plugin_id = args[2];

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
            handleTool(io, aa, init.environ_map, req.id, req.payload) catch {
                try protocol.sendError(io, aa, req.id, "HANDLER_FAILED", "tool execution failed");
            };
        } else if (std.mem.eql(u8, req.op, "command_execute")) {
            handleCommand(io, aa, init.environ_map, req.id, req.payload) catch {
                try protocol.sendError(io, aa, req.id, "HANDLER_FAILED", "command execution failed");
            };
        } else if (std.mem.eql(u8, req.op, "context_snippet")) {
            const sess = protocol.extractSession(req.payload);
            const snippet = store.buildContextSnippet(aa, io, init.environ_map, sess.cwd, store.max_snippet_bytes) catch null;
            if (snippet) |text| {
                try protocol.sendOk(io, aa, req.id, .{ .text = text });
            } else {
                try protocol.sendOk(io, aa, req.id, null);
            }
        } else if (std.mem.eql(u8, req.op, "turn_end")) {
            const sess = protocol.extractSession(req.payload);
            if (store.storePath(aa, init.environ_map, sess.cwd, .project)) |p| {
                if (std.Io.Dir.cwd().statFile(io, p, .{})) |_| {
                    var st = store.loadStore(aa, io, init.environ_map, sess.cwd, .project);
                    st.turns += 1;
                    st.last_turn_at = store.nowSeconds(io);
                    store.saveStore(aa, io, init.environ_map, sess.cwd, .project, st) catch {};
                } else |_| {}
            } else |_| {}
            try protocol.sendOk(io, aa, req.id, null);
        } else if (std.mem.eql(u8, req.op, "dispose")) {
            try protocol.sendOk(io, aa, req.id, null);
            return;
        } else {
            try protocol.sendOk(io, aa, req.id, null);
        }
    }
}

test {
    _ = store;
}
