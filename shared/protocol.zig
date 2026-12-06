//! Shared Zpi Plugin Protocol v1 NDJSON worker transport for native Zig plugins.
const std = @import("std");

pub const capabilities = [_][]const u8{ "tools", "commands", "session_hooks", "cancel", "progress" };

pub const Session = struct {
    id: []const u8 = "",
    cwd: []const u8 = "",
};

pub const Request = struct {
    id: i64,
    op: []const u8,
    payload: std.json.ObjectMap,
};

pub fn writeJsonLine(io: std.Io, a: std.mem.Allocator, value: anytype) !void {
    const encoded = try std.json.Stringify.valueAlloc(a, value, .{});
    defer a.free(encoded);
    const line = try std.fmt.allocPrint(a, "{s}\n", .{encoded});
    defer a.free(line);
    try std.Io.File.stdout().writeStreamingAll(io, line);
}

pub fn sendHello(io: std.Io, a: std.mem.Allocator, plugin_id: []const u8) !void {
    try writeJsonLine(io, a, .{
        .type = "hello",
        .protocolMajor = 1,
        .protocolMinor = 0,
        .pluginId = plugin_id,
        .pluginApiMajor = 1,
        .capabilities = capabilities,
        .requires = capabilities,
    });
}

pub fn sendOk(io: std.Io, a: std.mem.Allocator, id: i64, result: anytype) !void {
    try writeJsonLine(io, a, .{
        .type = "response",
        .id = id,
        .ok = true,
        .result = result,
    });
}

pub fn sendError(io: std.Io, a: std.mem.Allocator, id: i64, code: []const u8, message: ?[]const u8) !void {
    if (message) |msg| {
        try writeJsonLine(io, a, .{
            .type = "response",
            .id = id,
            .ok = false,
            .@"error" = .{ .code = code, .message = msg },
        });
    } else {
        try writeJsonLine(io, a, .{
            .type = "response",
            .id = id,
            .ok = false,
            .@"error" = .{ .code = code },
        });
    }
}

pub fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

pub fn getBool(obj: std.json.ObjectMap, key: []const u8) ?bool {
    const v = obj.get(key) orelse return null;
    return if (v == .bool) v.bool else null;
}

pub fn getInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return if (v == .integer) v.integer else null;
}

pub fn getObject(obj: std.json.ObjectMap, key: []const u8) ?std.json.ObjectMap {
    const v = obj.get(key) orelse return null;
    return if (v == .object) v.object else null;
}

pub fn extractSession(payload: std.json.ObjectMap) Session {
    const sess = getObject(payload, "session") orelse return .{};
    return .{
        .id = getString(sess, "id") orelse "",
        .cwd = getString(sess, "cwd") orelse "",
    };
}

/// Read next JSON line from stdin, stripping trailing `\r`. Returns null on EOF.
pub fn readLineAlloc(reader: anytype, a: std.mem.Allocator) !?[]u8 {
    const raw = (try reader.interface.takeDelimiter('\n')) orelse return null;
    const trimmed = std.mem.trimEnd(u8, raw, "\r");
    return try a.dupe(u8, trimmed);
}

pub fn parseHandshakeAck(a: std.mem.Allocator, line: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, a, line, .{});
    defer parsed.deinit();
    if (parsed.value != .object) return error.InvalidHandshake;
    const msg_type = getString(parsed.value.object, "type") orelse return error.InvalidHandshake;
    if (!std.mem.eql(u8, msg_type, "hello_ok")) return error.InvalidHandshake;
}

pub fn parseRequestLeaky(a: std.mem.Allocator, line: []const u8) !?Request {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch return null;
    if (parsed != .object) return null;
    const msg_type = getString(parsed.object, "type") orelse return null;
    if (!std.mem.eql(u8, msg_type, "request")) return null;
    const id = getInt(parsed.object, "id") orelse return null;
    const op = getString(parsed.object, "op") orelse return null;
    const payload = getObject(parsed.object, "payload") orelse std.json.ObjectMap.empty;
    return .{ .id = id, .op = op, .payload = payload };
}

test "parseRequestLeaky extracts op, id, and payload" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = (try parseRequestLeaky(a, "{\"type\":\"request\",\"id\":7,\"op\":\"tool_execute\",\"payload\":{\"name\":\"ping\"}}")).?;
    try std.testing.expectEqual(@as(i64, 7), req.id);
    try std.testing.expectEqualStrings("tool_execute", req.op);
    try std.testing.expectEqualStrings("ping", getString(req.payload, "name").?);
}
