//! Pure-Zig JSONL stdio RPC client for `zpi --mode rpc` + turn event streamer.
//! Mirrors `@zpi/rpc-sdk` and `host/turns.mjs` with zero Node.js dependencies.
const std = @import("std");

pub const max_turn_bytes: usize = 8 * 1024 * 1024;
pub const max_tool_args_bytes: usize = 8192;
pub const max_tool_result_bytes: usize = 16384;
pub const max_line_bytes: usize = 4 * 1024 * 1024;

pub const RpcError = struct {
    code: []u8,
    message: []u8,

    pub fn deinit(self: RpcError, a: std.mem.Allocator) void {
        a.free(self.code);
        a.free(self.message);
    }
};

pub const RpcReply = union(enum) {
    ok: []u8, // Raw JSON of `data` (or `"null"`)
    err: RpcError,

    pub fn deinit(self: RpcReply, a: std.mem.Allocator) void {
        switch (self) {
            .ok => |s| a.free(s),
            .err => |e| e.deinit(a),
        }
    }
};

const PendingRequest = struct {
    done: bool = false,
    reply: ?RpcReply = null,
};

pub const TurnChannel = struct {
    events: std.ArrayList([]u8) = .empty,
    read_index: usize = 0,
    approvals: std.StringHashMapUnmanaged(void) = .empty,
    finished: bool = false,
    aborting: bool = false,
    bytes: usize = 0,
    failure: ?[]u8 = null,
    usage_json: ?[]u8 = null,
    elapsed_ms: ?u64 = null,

    pub fn deinit(self: *TurnChannel, a: std.mem.Allocator) void {
        for (self.events.items) |ev| a.free(ev);
        self.events.deinit(a);
        var it = self.approvals.keyIterator();
        while (it.next()) |k| a.free(k.*);
        self.approvals.deinit(a);
        if (self.failure) |f| a.free(f);
        if (self.usage_json) |u| a.free(u);
    }

    pub fn clearApprovals(self: *TurnChannel, a: std.mem.Allocator) void {
        var it = self.approvals.keyIterator();
        while (it.next()) |k| a.free(k.*);
        self.approvals.clearRetainingCapacity();
    }
};

pub const InitInfo = struct {
    zpi_version: []u8,
    commands_json: []u8,

    pub fn deinit(self: InitInfo, a: std.mem.Allocator) void {
        a.free(self.zpi_version);
        a.free(self.commands_json);
    }
};

pub const RpcClient = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    child: ?std.process.Child = null,
    reader_thread: ?std.Thread = null,

    write_mutex: std.Io.Mutex = .init,
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,

    next_id: u64 = 1,
    closed: bool = false,
    pending: std.StringHashMapUnmanaged(*PendingRequest) = .empty,
    active_turn: ?*TurnChannel = null,
    changing: bool = false,

    pub fn start(
        gpa: std.mem.Allocator,
        io: std.Io,
        binary: []const u8,
        workspace: []const u8,
        audit_log_path: []const u8,
        extra_args: []const []const u8,
        env: *const std.process.Environ.Map,
    ) !*RpcClient {
        const self = try gpa.create(RpcClient);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .io = io,
        };

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{
            binary,
            "--mode",
            "rpc",
            "--security=secure",
            "--audit-log",
            audit_log_path,
            "--allow-capability=rpc.control",
            "--sandbox=workspace-write",
            "--env-isolation=strict",
            "--sandbox-network=off",
            "--no-plugins",
            "--no-mcp-config",
        });
        try argv.appendSlice(gpa, extra_args);

        self.child = try std.process.spawn(io, .{
            .argv = argv.items,
            .cwd = .{ .path = workspace },
            .environ_map = env,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        errdefer self.close();

        self.reader_thread = try std.Thread.spawn(.{}, readerLoop, .{self});
        return self;
    }

    pub fn initialize(self: *RpcClient) !InitInfo {
        const params =
            \\"client":{"name":"zpi-web","version":"0.1.0"},"capabilities":{"approval":true,"turnEvents":true,"errorCodes":true}
        ;
        const reply = try self.request("initialize", params);
        defer reply.deinit(self.gpa);
        switch (reply) {
            .err => return error.RpcInitializeFailed,
            .ok => |data_json| {
                var parsed = std.json.parseFromSlice(std.json.Value, self.gpa, data_json, .{}) catch return error.RpcInitializeFailed;
                defer parsed.deinit();
                if (parsed.value != .object) return error.RpcInitializeFailed;
                const obj = parsed.value.object;
                const caps = obj.get("capabilities") orelse return error.RpcInitializeFailed;
                if (caps != .object) return error.RpcInitializeFailed;
                const approval_v = caps.object.get("approval") orelse return error.RpcInitializeFailed;
                const turn_v = caps.object.get("turnEvents") orelse return error.RpcInitializeFailed;
                const sec_v = caps.object.get("securityMode") orelse return error.RpcInitializeFailed;
                if (approval_v != .bool or !approval_v.bool or
                    turn_v != .bool or !turn_v.bool or
                    sec_v != .string or !std.mem.eql(u8, sec_v.string, "secure"))
                {
                    return error.UnsupportedZpiBinary;
                }
                const ver_str = if (obj.get("zpiVersion")) |v| (if (v == .string) v.string else "unknown") else "unknown";
                const cmds_val = obj.get("commands") orelse std.json.Value{ .array = .init(self.gpa) };
                const cmds_json = try std.json.Stringify.valueAlloc(self.gpa, cmds_val, .{});
                errdefer self.gpa.free(cmds_json);
                return .{
                    .zpi_version = try self.gpa.dupe(u8, ver_str),
                    .commands_json = cmds_json,
                };
            },
        }
    }

    pub fn close(self: *RpcClient) void {
        // Close stdin first to signal graceful shutdown.
        self.write_mutex.lockUncancelable(self.io);
        if (self.child) |*c| {
            if (c.stdin) |f| {
                f.close(self.io);
                c.stdin = null;
            }
        }
        self.write_mutex.unlock(self.io);

        if (self.child) |*c| {
            _ = c.wait(self.io) catch {
                c.kill(self.io);
            };
        }
        if (self.reader_thread) |t| {
            t.join();
            self.reader_thread = null;
        }
        if (self.child) |*c| {
            if (c.stdout) |f| {
                f.close(self.io);
                c.stdout = null;
            }
            self.child = null;
        }
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.pending.deinit(self.gpa);
        self.mutex.unlock(self.io);
    }

    pub fn destroy(self: *RpcClient) void {
        self.close();
        self.gpa.destroy(self);
    }

    pub fn request(self: *RpcClient, cmd_type: []const u8, extra_fields_json: ?[]const u8) !RpcReply {
        var req_state: PendingRequest = .{};

        self.mutex.lockUncancelable(self.io);
        if (self.closed) {
            self.mutex.unlock(self.io);
            return .{ .err = .{
                .code = try self.gpa.dupe(u8, "NotRunning"),
                .message = try self.gpa.dupe(u8, "Zpi offline. Restart the bridge."),
            } };
        }
        const id_num = self.next_id;
        self.next_id += 1;
        const id_str = try self.gpa.print("req_{d}", .{id_num});
        defer self.gpa.free(id_str);
        try self.pending.put(self.gpa, id_str, &req_state);
        self.mutex.unlock(self.io);

        // Ensure removal on write error.
        var removed = false;
        defer if (!removed) {
            self.mutex.lockUncancelable(self.io);
            _ = self.pending.remove(id_str);
            self.mutex.unlock(self.io);
        };

        const payload = if (extra_fields_json) |fields|
            try self.gpa.print("{{\"id\":\"{s}\",\"type\":\"{s}\",{s}}}\n", .{ id_str, cmd_type, fields })
        else
            try self.gpa.print("{{\"id\":\"{s}\",\"type\":\"{s}\"}}\n", .{ id_str, cmd_type });
        defer self.gpa.free(payload);

        self.write_mutex.lockUncancelable(self.io);
        const write_ok = blk: {
            if (self.child) |*c| {
                if (c.stdin) |stdin_file| {
                    stdin_file.writeStreamingAll(self.io, payload) catch break :blk false;
                    break :blk true;
                }
            }
            break :blk false;
        };
        self.write_mutex.unlock(self.io);

        if (!write_ok) {
            return .{ .err = .{
                .code = try self.gpa.dupe(u8, "NotRunning"),
                .message = try self.gpa.dupe(u8, "Zpi offline. Restart the bridge."),
            } };
        }

        self.mutex.lockUncancelable(self.io);
        while (!req_state.done) {
            self.cond.waitUncancelable(self.io, &self.mutex);
        }
        _ = self.pending.remove(id_str);
        removed = true;
        const reply = req_state.reply orelse {
            self.mutex.unlock(self.io);
            return error.OutOfMemory;
        };
        self.mutex.unlock(self.io);
        return reply;
    }

    pub fn tryBeginExclusive(self: *RpcClient) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.changing or self.active_turn != null) return false;
        self.changing = true;
        return true;
    }

    pub fn endExclusive(self: *RpcClient) void {
        self.mutex.lockUncancelable(self.io);
        self.changing = false;
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    pub fn tryBeginTurn(self: *RpcClient, turn: *TurnChannel) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.changing or self.active_turn != null) return false;
        self.active_turn = turn;
        return true;
    }

    pub fn endTurn(self: *RpcClient, turn: *TurnChannel) void {
        self.mutex.lockUncancelable(self.io);
        if (self.active_turn == turn) {
            self.active_turn = null;
        }
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    pub fn abortActiveTurn(self: *RpcClient) void {
        self.mutex.lockUncancelable(self.io);
        const should_send = if (self.active_turn) |turn| blk: {
            if (turn.aborting) break :blk false;
            turn.aborting = true;
            turn.clearApprovals(self.gpa);
            break :blk true;
        } else false;
        self.mutex.unlock(self.io);

        if (should_send) {
            if (self.request("abort", null)) |rep| {
                rep.deinit(self.gpa);
            } else |_| {}
        }
    }

    pub fn approve(self: *RpcClient, request_id: []const u8, decision: []const u8) !bool {
        if (!std.mem.eql(u8, decision, "deny") and
            !std.mem.eql(u8, decision, "allow_once") and
            !std.mem.eql(u8, decision, "allow_session"))
        {
            return false;
        }
        self.mutex.lockUncancelable(self.io);
        const found = if (self.active_turn) |turn| blk: {
            if (turn.approvals.fetchRemove(request_id)) |kv| {
                self.gpa.free(kv.key);
                break :blk true;
            }
            break :blk false;
        } else false;
        self.mutex.unlock(self.io);
        if (!found) return false;

        const req_id_json = try std.json.Stringify.valueAlloc(self.gpa, request_id, .{});
        defer self.gpa.free(req_id_json);
        const dec_json = try std.json.Stringify.valueAlloc(self.gpa, decision, .{});
        defer self.gpa.free(dec_json);
        const params = try self.gpa.print("\"requestId\":{s},\"decision\":{s}", .{ req_id_json, dec_json });
        defer self.gpa.free(params);

        const rep = try self.request("approval_response", params);
        defer rep.deinit(self.gpa);
        switch (rep) {
            .ok => return true,
            .err => {
                self.abortActiveTurn();
                return error.RpcCommandFailed;
            },
        }
    }

    pub fn popNextTurnEvent(self: *RpcClient, turn: *TurnChannel, wait_ms: u32) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (turn.read_index < turn.events.items.len) {
            const ev = turn.events.items[turn.read_index];
            turn.read_index += 1;
            return ev;
        }
        if (turn.finished) return null;
        self.cond.waitTimeout(self.io, &self.mutex, .{
            .duration = .{ .raw = .fromMilliseconds(wait_ms), .clock = .awake },
        }) catch {};
        if (turn.read_index < turn.events.items.len) {
            const ev = turn.events.items[turn.read_index];
            turn.read_index += 1;
            return ev;
        }
        return null;
    }

    pub fn isTurnFinished(self: *RpcClient, turn: *TurnChannel) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return turn.finished and turn.read_index >= turn.events.items.len;
    }

    pub fn finishTurnImmediately(self: *RpcClient, turn: *TurnChannel, event_json: []const u8) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!turn.finished) {
            turn.clearApprovals(self.gpa);
            if (self.gpa.dupe(u8, event_json)) |copy| {
                turn.events.append(self.gpa, copy) catch self.gpa.free(copy);
            } else |_| {}
            turn.finished = true;
            self.cond.broadcast(self.io);
        }
    }

    fn readerLoop(self: *RpcClient) void {
        const stdout_file = blk: {
            if (self.child) |c| {
                if (c.stdout) |f| break :blk f;
            }
            return;
        };

        var line_buf: std.ArrayList(u8) = .empty;
        defer line_buf.deinit(self.gpa);
        var chunk: [8192]u8 = undefined;

        while (true) {
            const n = stdout_file.readStreaming(self.io, &.{&chunk}) catch 0;
            if (n == 0) break;
            var seg_start: usize = 0;
            for (chunk[0..n], 0..) |b, idx| {
                if (b == '\n') {
                    line_buf.appendSlice(self.gpa, chunk[seg_start..idx]) catch {
                        line_buf.clearRetainingCapacity();
                        seg_start = idx + 1;
                        continue;
                    };
                    var line = line_buf.items;
                    if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
                    if (line.len > 0) self.handleFrame(line);
                    line_buf.clearRetainingCapacity();
                    seg_start = idx + 1;
                }
            }
            if (seg_start < n) {
                if (line_buf.items.len + (n - seg_start) <= max_line_bytes) {
                    line_buf.appendSlice(self.gpa, chunk[seg_start..n]) catch {
                        line_buf.clearRetainingCapacity();
                    };
                } else {
                    line_buf.clearRetainingCapacity();
                }
            }
        }

        // EOF: fail all pending requests and terminate active turn if any.
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        var pit = self.pending.valueIterator();
        while (pit.next()) |req_ptr| {
            const req = req_ptr.*;
            if (!req.done) {
                if (self.gpa.dupe(u8, "ProcessExited")) |code_dup| {
                    if (self.gpa.dupe(u8, "Zpi exited. Restart the bridge.")) |msg_dup| {
                        req.reply = .{ .err = .{ .code = code_dup, .message = msg_dup } };
                    } else |_| {
                        self.gpa.free(code_dup);
                    }
                } else |_| {}
                req.done = true;
            }
        }
        if (self.active_turn) |turn| {
            if (!turn.finished) {
                turn.clearApprovals(self.gpa);
                if (self.gpa.dupe(u8, "{\"type\":\"error\",\"text\":\"Zpi exited. Restart the bridge.\"}")) |ev| {
                    turn.events.append(self.gpa, ev) catch self.gpa.free(ev);
                } else |_| {}
                turn.finished = true;
            }
        }
        self.cond.broadcast(self.io);
        self.mutex.unlock(self.io);
    }

    fn handleFrame(self: *RpcClient, line: []const u8) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, line, .{}) catch {
            // Protocol error on stdout: abort active turn.
            self.abortActiveTurn();
            return;
        };
        if (parsed != .object) return;
        const obj = parsed.object;
        const type_val = obj.get("type") orelse return;
        if (type_val != .string) return;

        if (std.mem.eql(u8, type_val.string, "response")) {
            const id_val = obj.get("id") orelse return;
            if (id_val != .string) return;
            const success = if (obj.get("success")) |s| (s == .bool and s.bool) else false;

            const reply: RpcReply = if (success) blk: {
                const data_val = obj.get("data") orelse std.json.Value.null;
                const data_str = std.json.Stringify.valueAlloc(self.gpa, data_val, .{}) catch return;
                break :blk .{ .ok = data_str };
            } else blk: {
                const code_s = if (obj.get("error_code")) |c| (if (c == .string) c.string else "RpcError") else "RpcError";
                const msg_s = if (obj.get("error")) |e| (if (e == .string) e.string else "RPC command failed") else "RPC command failed";
                const code_dup = self.gpa.dupe(u8, code_s) catch return;
                const msg_dup = self.gpa.dupe(u8, msg_s) catch {
                    self.gpa.free(code_dup);
                    return;
                };
                break :blk .{ .err = .{ .code = code_dup, .message = msg_dup } };
            };

            self.mutex.lockUncancelable(self.io);
            if (self.pending.get(id_val.string)) |req| {
                if (!req.done) {
                    req.reply = reply;
                    req.done = true;
                    self.cond.broadcast(self.io);
                    self.mutex.unlock(self.io);
                    return;
                }
            }
            self.mutex.unlock(self.io);
            reply.deinit(self.gpa);
            return;
        }

        // Event frame for active turn.
        var need_abort = false;
        self.mutex.lockUncancelable(self.io);
        if (self.active_turn) |turn| {
            if (!turn.finished) {
                need_abort = self.processTurnEventLocked(a, turn, type_val.string, obj, line);
                self.cond.broadcast(self.io);
            }
        }
        self.mutex.unlock(self.io);

        if (need_abort) {
            self.abortActiveTurn();
        }
    }

    fn processTurnEventLocked(
        self: *RpcClient,
        a: std.mem.Allocator,
        turn: *TurnChannel,
        ev_type: []const u8,
        obj: std.json.ObjectMap,
        raw_line: []const u8,
    ) bool {
        if (std.mem.eql(u8, ev_type, "provider_event")) {
            const ev = obj.get("event") orelse return false;
            if (ev != .object) return false;
            if (ev.object.get("text_delta")) |td| {
                if (td == .string) {
                    const text_json = std.json.Stringify.valueAlloc(a, td.string, .{}) catch return false;
                    const out = std.fmt.allocPrint(a, "{{\"type\":\"delta\",\"text\":{s}}}", .{text_json}) catch return false;
                    return self.queueTurnEventLocked(turn, out);
                }
            }
            if (ev.object.get("thinking_delta")) |th| {
                if (th == .string) {
                    const text_json = std.json.Stringify.valueAlloc(a, th.string, .{}) catch return false;
                    const out = std.fmt.allocPrint(a, "{{\"type\":\"thinking\",\"text\":{s}}}", .{text_json}) catch return false;
                    return self.queueTurnEventLocked(turn, out);
                }
            }
            return false;
        }
        if (std.mem.eql(u8, ev_type, "tool_execution_start")) {
            const id_s = if (obj.get("id")) |v| (if (v == .string) v.string else "") else "";
            const name_s = if (obj.get("name")) |v| (if (v == .string) v.string else "") else "";
            const args_raw = if (obj.get("arguments")) |v|
                (std.json.Stringify.valueAlloc(a, v, .{}) catch "{}")
            else
                "{}";
            const args_trunc = truncateUtf8(args_raw, max_tool_args_bytes);
            const id_j = std.json.Stringify.valueAlloc(a, id_s, .{}) catch return false;
            const name_j = std.json.Stringify.valueAlloc(a, name_s, .{}) catch return false;
            const args_j = std.json.Stringify.valueAlloc(a, args_trunc, .{}) catch return false;
            const out = std.fmt.allocPrint(a, "{{\"type\":\"tool\",\"id\":{s},\"name\":{s},\"args\":{s}}}", .{ id_j, name_j, args_j }) catch return false;
            return self.queueTurnEventLocked(turn, out);
        }
        if (std.mem.eql(u8, ev_type, "tool_execution_end")) {
            const id_s = if (obj.get("id")) |v| (if (v == .string) v.string else "") else "";
            const res = obj.get("result") orelse return false;
            if (res != .object) return false;
            const failed = if (res.object.get("is_error")) |v| (v == .bool and v.bool) else false;
            const text_s = if (res.object.get("text")) |v| (if (v == .string) v.string else "") else "";
            const text_trunc = truncateUtf8(text_s, max_tool_result_bytes);
            const id_j = std.json.Stringify.valueAlloc(a, id_s, .{}) catch return false;
            const text_j = std.json.Stringify.valueAlloc(a, text_trunc, .{}) catch return false;
            const out = std.fmt.allocPrint(a, "{{\"type\":\"result\",\"id\":{s},\"failed\":{s},\"text\":{s}}}", .{
                id_j,
                if (failed) "true" else "false",
                text_j,
            }) catch return false;
            return self.queueTurnEventLocked(turn, out);
        }
        if (std.mem.eql(u8, ev_type, "approval_request")) {
            if (obj.get("requestId")) |rid| {
                if (rid == .string) {
                    if (!turn.approvals.contains(rid.string)) {
                        if (self.gpa.dupe(u8, rid.string)) |dup| {
                            turn.approvals.put(self.gpa, dup, {}) catch self.gpa.free(dup);
                        } else |_| {}
                    }
                }
            }
            return self.queueTurnEventLocked(turn, raw_line);
        }
        if (std.mem.eql(u8, ev_type, "error")) {
            if (turn.failure == null) {
                const code_s = if (obj.get("error_code")) |v| (if (v == .string) v.string else "Turn failed.") else "Turn failed.";
                turn.failure = self.gpa.dupe(u8, code_s) catch null;
            }
            return false;
        }
        if (std.mem.eql(u8, ev_type, "turn_end")) {
            if (obj.get("usage")) |u| {
                if (turn.usage_json) |old| self.gpa.free(old);
                turn.usage_json = std.json.Stringify.valueAlloc(self.gpa, u, .{}) catch null;
            }
            if (obj.get("elapsedMs")) |em| {
                if (em == .integer and em.integer >= 0) turn.elapsed_ms = @intCast(em.integer);
            }
            return false;
        }
        if (std.mem.eql(u8, ev_type, "agent_settled")) {
            const aborted = if (obj.get("aborted")) |v| (v == .bool and v.bool) else false;
            turn.clearApprovals(self.gpa);
            const final_line: ?[]u8 = if (turn.failure != null or aborted) blk: {
                const reason = turn.failure orelse "Stopped.";
                const reason_j = std.json.Stringify.valueAlloc(a, reason, .{}) catch break :blk null;
                break :blk std.fmt.allocPrint(self.gpa, "{{\"type\":\"error\",\"text\":{s}}}", .{reason_j}) catch null;
            } else if (turn.usage_json) |uj| blk: {
                if (turn.elapsed_ms) |ms| {
                    break :blk std.fmt.allocPrint(self.gpa, "{{\"type\":\"done\",\"usage\":{s},\"elapsedMs\":{d}}}", .{ uj, ms }) catch null;
                }
                break :blk std.fmt.allocPrint(self.gpa, "{{\"type\":\"done\",\"usage\":{s}}}", .{uj}) catch null;
            } else self.gpa.dupe(u8, "{\"type\":\"done\"}") catch null;

            if (final_line) |fl| {
                turn.events.append(self.gpa, fl) catch self.gpa.free(fl);
            }
            turn.finished = true;
            return false;
        }
        return false;
    }

    fn queueTurnEventLocked(self: *RpcClient, turn: *TurnChannel, line: []const u8) bool {
        if (turn.aborting) return false;
        turn.bytes += line.len + 1;
        if (turn.bytes > max_turn_bytes) {
            if (turn.failure == null) {
                turn.failure = self.gpa.dupe(u8, "Turn output limit exceeded.") catch null;
            }
            return true;
        }
        if (self.gpa.dupe(u8, line)) |copy| {
            turn.events.append(self.gpa, copy) catch self.gpa.free(copy);
        } else |_| {}
        return false;
    }
};

pub fn truncateUtf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) : (end -= 1) {}
    return s[0..end];
}

test "truncateUtf8 never splits multi-byte codepoints" {
    const s = "a你好b"; // 1 + 3 + 3 + 1 = 8 bytes
    try std.testing.expectEqualStrings("a", truncateUtf8(s, 2));
    try std.testing.expectEqualStrings("a", truncateUtf8(s, 3));
    try std.testing.expectEqualStrings("a你", truncateUtf8(s, 4));
    try std.testing.expectEqualStrings("a你好", truncateUtf8(s, 7));
    try std.testing.expectEqualStrings(s, truncateUtf8(s, 8));
}
