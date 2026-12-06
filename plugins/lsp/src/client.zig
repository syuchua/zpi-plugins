//! Single-threaded poll-driven JSON-RPC 2.0 Content-Length LSP client in Zig 0.17.0.
const std = @import("std");
const servers = @import("servers.zig");

pub const Diagnostic = struct {
    line: u32,
    character: u32,
    severity: u8,
    source: []const u8,
    message: []const u8,
};

pub const DiagBucket = struct {
    seq: u64 = 0,
    items: std.ArrayList(Diagnostic) = .empty,

    fn deinit(self: *DiagBucket, a: std.mem.Allocator) void {
        for (self.items.items) |d| {
            a.free(d.source);
            a.free(d.message);
        }
        self.items.deinit(a);
    }
};

const DocState = struct {
    version: i64,
    text: []u8,
};

pub fn filePathToUri(a: std.mem.Allocator, abs_path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "file://");
    for (abs_path) |ch| {
        if (std.ascii.isAlphanumeric(ch) or ch == '/' or ch == '-' or ch == '_' or ch == '.' or ch == '~') {
            try out.append(a, ch);
        } else {
            var buf: [3]u8 = undefined;
            _ = std.fmt.bufPrint(&buf, "%{X:0>2}", .{ch}) catch unreachable;
            try out.appendSlice(a, &buf);
        }
    }
    return out.toOwnedSlice(a);
}

pub fn uriToFilePath(a: std.mem.Allocator, uri: []const u8) ![]u8 {
    if (!std.mem.startsWith(u8, uri, "file://")) return a.dupe(u8, uri);
    const encoded = uri["file://".len..];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < encoded.len) {
        if (encoded[i] == '%' and i + 2 < encoded.len) {
            if (std.fmt.parseInt(u8, encoded[i + 1 .. i + 3], 16)) |byte| {
                try out.append(a, byte);
                i += 3;
                continue;
            } else |_| {}
        }
        try out.append(a, encoded[i]);
        i += 1;
    }
    return out.toOwnedSlice(a);
}

pub const LspClient = struct {
    a: std.mem.Allocator,
    io: std.Io,
    server_id: []u8,
    root_dir: []u8,
    request_timeout_ms: i64,
    child: ?std.process.Child = null,
    next_id: i64 = 1,
    recv_buf: std.ArrayList(u8) = .empty,
    docs: std.StringHashMapUnmanaged(DocState) = .empty,
    diagnostics: std.StringHashMapUnmanaged(DiagBucket) = .empty,
    diag_seq: u64 = 0,
    has_pull_diagnostics: bool = false,
    closed: bool = false,

    pub fn start(
        a: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        spec: servers.ResolvedServer,
        root_dir: []const u8,
        request_timeout_ms: i64,
    ) !*LspClient {
        const bin = spec.resolved_command orelse return error.ServerNotInstalled;
        const self = try a.create(LspClient);
        errdefer a.destroy(self);

        self.* = .{
            .a = a,
            .io = io,
            .server_id = try a.dupe(u8, spec.id),
            .root_dir = try a.dupe(u8, root_dir),
            .request_timeout_ms = request_timeout_ms,
        };
        errdefer self.deinit();

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(a);
        try argv.append(a, bin);
        try argv.appendSlice(a, spec.args);

        const child = try std.process.spawn(io, .{
            .argv = argv.items,
            .cwd = .{ .path = root_dir },
            .environ_map = env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        self.child = child;
        if (child.stdout) |out_file| {
            const flags: u32 = @bitCast(std.posix.O{ .NONBLOCK = true });
            if (comptime @import("builtin").os.tag == .linux) {
                _ = std.os.linux.fcntl(out_file.handle, std.posix.F.SETFL, flags);
            } else {
                _ = std.c.fcntl(out_file.handle, std.posix.F.SETFL, flags);
            }
        }

        // Send LSP initialize handshake
        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const aa = arena.allocator();
        const root_uri = try filePathToUri(aa, root_dir);
        const content_formats = [_][]const u8{ "markdown", "plaintext" };
        const pid: i32 = if (comptime @import("builtin").os.tag == .linux) @intCast(std.os.linux.getpid()) else std.c.getpid();
        const init_params = .{
            .processId = pid,
            .clientInfo = .{ .name = "zpi-lsp", .version = "0.1.0" },
            .rootPath = root_dir,
            .rootUri = root_uri,
            .workspaceFolders = .{.{ .uri = root_uri, .name = "workspace" }},
            .capabilities = .{
                .textDocument = .{
                    .synchronization = .{ .dynamicRegistration = false, .didSave = true },
                    .publishDiagnostics = .{ .relatedInformation = true },
                    .hover = .{ .contentFormat = content_formats },
                    .definition = .{ .linkSupport = true },
                    .references = .{},
                    .documentSymbol = .{ .hierarchicalDocumentSymbolSupport = true },
                    .diagnostic = .{ .dynamicRegistration = false },
                },
                .workspace = .{
                    .workspaceFolders = true,
                    .symbol = .{},
                    .configuration = true,
                },
            },
        };

        const init_res = try self.requestLeaky(aa, "initialize", init_params, request_timeout_ms);
        if (init_res == .object) {
            if (init_res.object.get("capabilities")) |caps| {
                if (caps == .object) {
                    if (caps.object.get("diagnosticProvider")) |dp| {
                        self.has_pull_diagnostics = (dp != .null and (dp != .bool or dp.bool));
                    }
                }
            }
        }
        try self.notify("initialized", .{});
        return self;
    }

    pub fn deinit(self: *LspClient) void {
        self.shutdown();
        self.recv_buf.deinit(self.a);
        var dit = self.docs.iterator();
        while (dit.next()) |kv| {
            self.a.free(kv.key_ptr.*);
            self.a.free(kv.value_ptr.text);
        }
        self.docs.deinit(self.a);
        var bit = self.diagnostics.iterator();
        while (bit.next()) |kv| {
            self.a.free(kv.key_ptr.*);
            kv.value_ptr.deinit(self.a);
        }
        self.diagnostics.deinit(self.a);
        self.a.free(self.server_id);
        self.a.free(self.root_dir);
    }

    pub fn shutdown(self: *LspClient) void {
        if (self.closed) return;
        self.closed = true;
        if (self.child != null) {
            var arena = std.heap.ArenaAllocator.init(self.a);
            defer arena.deinit();
            _ = self.requestLeaky(arena.allocator(), "shutdown", null, 800) catch {};
            self.notify("exit", null) catch {};
            self.child.?.kill(self.io);
            self.child = null;
        }
    }

    fn nowMs(self: *LspClient) i64 {
        return @intCast(@divTrunc(std.Io.Clock.awake.now(self.io).nanoseconds, std.time.ns_per_ms));
    }

    fn writePayload(self: *LspClient, value: anytype) !void {
        if (self.closed) return error.LspClosed;
        const child = self.child orelse return error.LspClosed;
        const stdin = child.stdin orelse return error.LspClosed;
        const body = try std.json.Stringify.valueAlloc(self.a, value, .{});
        defer self.a.free(body);
        const header = try std.fmt.allocPrint(self.a, "Content-Length: {d}\r\n\r\n", .{body.len});
        defer self.a.free(header);
        stdin.writeStreamingAll(self.io, header) catch {
            self.closed = true;
            return error.LspWriteFailed;
        };
        stdin.writeStreamingAll(self.io, body) catch {
            self.closed = true;
            return error.LspWriteFailed;
        };
    }

    pub fn notify(self: *LspClient, method: []const u8, params: anytype) !void {
        try self.writePayload(.{ .jsonrpc = "2.0", .method = method, .params = params });
    }

    pub fn requestLeaky(
        self: *LspClient,
        aa: std.mem.Allocator,
        method: []const u8,
        params: anytype,
        timeout_ms: i64,
    ) !std.json.Value {
        const id = self.next_id;
        self.next_id += 1;
        try self.writePayload(.{ .jsonrpc = "2.0", .id = id, .method = method, .params = params });
        const deadline = self.nowMs() + timeout_ms;

        while (true) {
            if (try self.popMessageLeaky(aa)) |msg| {
                if (try self.handleIncoming(msg, id)) |matched| {
                    return matched;
                }
                continue;
            }
            const remaining = deadline - self.nowMs();
            if (remaining <= 0) return error.LspTimeout;
            if (!try self.readMore(remaining)) return error.LspClosed;
        }
    }

    fn handleIncoming(self: *LspClient, msg: std.json.Value, wanted_id: ?i64) !?std.json.Value {
        if (msg != .object) return null;
        const obj = msg.object;
        const has_id = obj.get("id") != null;
        const has_method = obj.get("method") != null;

        // Response to client request
        if (has_id and !has_method) {
            const id_val = obj.get("id").?;
            const resp_id: ?i64 = if (id_val == .integer) id_val.integer else null;
            if (wanted_id != null and resp_id == wanted_id) {
                if (obj.get("error")) |err_val| {
                    if (err_val != .null) return error.LspRpcError;
                }
                return obj.get("result") orelse .null;
            }
            return null;
        }

        // Server -> client request: reply immediately so server never blocks
        if (has_id and has_method) {
            const method = if (obj.get("method").? == .string) obj.get("method").?.string else "";
            const req_id = obj.get("id").?;
            if (std.mem.eql(u8, method, "workspace/configuration")) {
                var count: usize = 1;
                if (obj.get("params")) |p| if (p == .object) if (p.object.get("items")) |it| if (it == .array) {
                    count = it.array.items.len;
                };
                const empty_arr = try self.a.alloc(struct {}, count);
                defer self.a.free(empty_arr);
                for (empty_arr) |*item| item.* = .{};
                self.writePayload(.{ .jsonrpc = "2.0", .id = req_id, .result = empty_arr }) catch {};
            } else {
                self.writePayload(.{ .jsonrpc = "2.0", .id = req_id, .result = null }) catch {};
            }
            return null;
        }

        // Server -> client notification
        if (has_method) {
            const method = if (obj.get("method").? == .string) obj.get("method").?.string else "";
            if (std.mem.eql(u8, method, "textDocument/publishDiagnostics")) {
                if (obj.get("params")) |p| if (p == .object) {
                    const uri_v = p.object.get("uri") orelse return null;
                    if (uri_v != .string) return null;
                    const diags_v = p.object.get("diagnostics") orelse return null;
                    if (diags_v != .array) return null;
                    try self.storeDiagnostics(uri_v.string, diags_v.array.items);
                };
            }
        }
        return null;
    }

    fn storeDiagnostics(self: *LspClient, uri: []const u8, raw_items: []const std.json.Value) !void {
        self.diag_seq += 1;
        const gop = try self.diagnostics.getOrPut(self.a, uri);
        if (!gop.found_existing) {
            gop.key_ptr.* = try self.a.dupe(u8, uri);
            gop.value_ptr.* = .{};
        } else {
            gop.value_ptr.deinit(self.a);
            gop.value_ptr.* = .{};
        }
        gop.value_ptr.seq = self.diag_seq;
        for (raw_items) |item| {
            if (item != .object) continue;
            const o = item.object;
            var line: u32 = 0;
            var character: u32 = 0;
            if (o.get("range")) |rv| if (rv == .object) if (rv.object.get("start")) |sv| if (sv == .object) {
                if (sv.object.get("line")) |lv| if (lv == .integer and lv.integer >= 0) {
                    line = @intCast(lv.integer);
                };
                if (sv.object.get("character")) |cv| if (cv == .integer and cv.integer >= 0) {
                    character = @intCast(cv.integer);
                };
            };
            const sev: u8 = if (o.get("severity")) |sv| (if (sv == .integer and sv.integer >= 1 and sv.integer <= 4) @intCast(sv.integer) else 1) else 1;
            const src = if (o.get("source")) |sv| (if (sv == .string) sv.string else "") else "";
            const msg = if (o.get("message")) |mv| (if (mv == .string) mv.string else "") else "";
            try gop.value_ptr.items.append(self.a, .{
                .line = line,
                .character = character,
                .severity = sev,
                .source = try self.a.dupe(u8, src),
                .message = try self.a.dupe(u8, msg),
            });
        }
    }

    fn readMore(self: *LspClient, timeout_ms: i64) !bool {
        if (self.closed) return false;
        const child = self.child orelse return false;
        const out_file = child.stdout orelse return false;
        var fds = [_]std.posix.pollfd{.{ .fd = out_file.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const wait_ms: i32 = @intCast(@max(@as(i64, 0), @min(timeout_ms, 500)));
        const ready = std.posix.poll(&fds, wait_ms) catch return false;
        if (ready == 0) return true;
        var tmp: [8192]u8 = undefined;
        const n = std.posix.read(out_file.handle, &tmp) catch |err| switch (err) {
            error.WouldBlock => return true,
            else => {
                self.closed = true;
                return false;
            },
        };
        if (n == 0) {
            self.closed = true;
            return false;
        }
        try self.recv_buf.appendSlice(self.a, tmp[0..n]);
        return true;
    }

    fn popMessageLeaky(self: *LspClient, aa: std.mem.Allocator) !?std.json.Value {
        while (true) {
            const sep = std.mem.indexOf(u8, self.recv_buf.items, "\r\n\r\n") orelse return null;
            const headers = self.recv_buf.items[0..sep];
            var content_len: ?usize = null;
            var lines = std.mem.splitSequence(u8, headers, "\r\n");
            while (lines.next()) |line| {
                const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
                const key = std.mem.trim(u8, line[0..colon], " \t");
                if (std.ascii.eqlIgnoreCase(key, "content-length")) {
                    const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
                    content_len = std.fmt.parseInt(usize, val, 10) catch null;
                }
            }
            const len = content_len orelse {
                self.consumePrefix(sep + 4);
                continue;
            };
            const frame_end = sep + 4 + len;
            if (self.recv_buf.items.len < frame_end) return null;
            const body = try aa.dupe(u8, self.recv_buf.items[sep + 4 .. frame_end]);
            self.consumePrefix(frame_end);
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, aa, body, .{}) catch continue;
            return parsed;
        }
    }

    fn consumePrefix(self: *LspClient, n: usize) void {
        const rem = self.recv_buf.items.len - n;
        if (rem > 0) std.mem.copyForwards(u8, self.recv_buf.items[0..rem], self.recv_buf.items[n..]);
        self.recv_buf.items.len = rem;
    }

    pub fn syncDocument(self: *LspClient, aa: std.mem.Allocator, abs_path: []const u8, language_id: []const u8) !struct { uri: []const u8, before_seq: u64 } {
        const uri = try filePathToUri(aa, abs_path);
        const text = try std.Io.Dir.cwd().readFileAlloc(self.io, abs_path, aa, .limited(4 * 1024 * 1024));
        const before_seq: u64 = if (self.diagnostics.get(uri)) |b| b.seq else 0;

        if (self.docs.getPtr(uri)) |existing| {
            if (!std.mem.eql(u8, existing.text, text)) {
                existing.version += 1;
                self.a.free(existing.text);
                existing.text = try self.a.dupe(u8, text);
                try self.notify("textDocument/didChange", .{
                    .textDocument = .{ .uri = uri, .version = existing.version },
                    .contentChanges = .{.{ .text = text }},
                });
                try self.notify("textDocument/didSave", .{
                    .textDocument = .{ .uri = uri },
                    .text = text,
                });
            } else {
                try self.notify("textDocument/didSave", .{
                    .textDocument = .{ .uri = uri },
                    .text = text,
                });
            }
        } else {
            try self.docs.put(self.a, try self.a.dupe(u8, uri), .{
                .version = 1,
                .text = try self.a.dupe(u8, text),
            });
            try self.notify("textDocument/didOpen", .{
                .textDocument = .{
                    .uri = uri,
                    .languageId = language_id,
                    .version = 1,
                    .text = text,
                },
            });
        }
        return .{ .uri = uri, .before_seq = before_seq };
    }

    pub fn getDiagnostics(
        self: *LspClient,
        aa: std.mem.Allocator,
        abs_path: []const u8,
        language_id: []const u8,
        wait_ms: i64,
    ) ![]const Diagnostic {
        const synced = try self.syncDocument(aa, abs_path, language_id);

        if (self.has_pull_diagnostics) {
            if (self.requestLeaky(aa, "textDocument/diagnostic", .{
                .textDocument = .{ .uri = synced.uri },
            }, @max(wait_ms, 2500))) |res| {
                if (res == .object) if (res.object.get("items")) |iv| if (iv == .array) {
                    try self.storeDiagnostics(synced.uri, iv.array.items);
                    return if (self.diagnostics.get(synced.uri)) |b| b.items.items else &.{};
                };
            } else |_| {}
        }

        const deadline = self.nowMs() + wait_ms;
        while (true) {
            while (try self.popMessageLeaky(aa)) |msg| {
                _ = try self.handleIncoming(msg, null);
            }
            if (self.diagnostics.get(synced.uri)) |bucket| {
                if (bucket.seq > synced.before_seq) return bucket.items.items;
            }
            const remaining = deadline - self.nowMs();
            if (remaining <= 0) break;
            if (!try self.readMore(remaining)) break;
        }
        return if (self.diagnostics.get(synced.uri)) |b| b.items.items else &.{};
    }

    pub fn cachedCounts(self: *const LspClient) struct { files: usize, errors: usize, warnings: usize } {
        var errors: usize = 0;
        var warnings: usize = 0;
        var it = self.diagnostics.iterator();
        while (it.next()) |kv| {
            for (kv.value_ptr.items.items) |d| {
                if (d.severity == 1) errors += 1 else if (d.severity == 2) warnings += 1;
            }
        }
        return .{ .files = self.diagnostics.count(), .errors = errors, .warnings = warnings };
    }
};

test "filePathToUri and uriToFilePath roundtrip paths with spaces" {
    const a = std.testing.allocator;
    const uri = try filePathToUri(a, "/tmp/my workspace/main.zig");
    defer a.free(uri);
    try std.testing.expectEqualStrings("file:///tmp/my%20workspace/main.zig", uri);
    const back = try uriToFilePath(a, uri);
    defer a.free(back);
    try std.testing.expectEqualStrings("/tmp/my workspace/main.zig", back);
}
