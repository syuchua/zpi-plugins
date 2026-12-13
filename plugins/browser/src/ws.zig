//! Minimal pure-Zig RFC 6455 WebSocket + loopback HTTP helper for CDP.
//! Connects strictly to `127.0.0.1:<port>` (zero libc, zero external deps).
const std = @import("std");

pub const max_message_bytes: usize = 12 * 1024 * 1024;
const ws_magic_guid = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

pub const WsClient = struct {
    io: std.Io,
    stream: std.Io.net.Stream,
    /// Leftover bytes read beyond HTTP upgrade headers.
    pending: std.ArrayList(u8) = .empty,
    pending_off: usize = 0,
    closed: bool = false,

    pub fn connect(io: std.Io, a: std.mem.Allocator, port: u16, path: []const u8) !WsClient {
        const addr = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return error.InvalidAddress;
        var stream = try addr.connect(io, .{ .mode = .stream });
        errdefer stream.close(io);

        var key_raw: [16]u8 = undefined;
        io.random(&key_raw);
        var key_b64: [std.base64.standard.Encoder.calcSize(16)]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&key_b64, &key_raw);

        const req = try std.fmt.allocPrint(
            a,
            "GET {s} HTTP/1.1\r\n" ++
                "Host: 127.0.0.1:{d}\r\n" ++
                "Upgrade: websocket\r\n" ++
                "Connection: Upgrade\r\n" ++
                "Sec-WebSocket-Key: {s}\r\n" ++
                "Sec-WebSocket-Version: 13\r\n\r\n",
            .{ path, port, key_b64 },
        );
        defer a.free(req);
        try writeAllSocket(io, stream, req);

        var head_buf: std.ArrayList(u8) = .empty;
        defer head_buf.deinit(a);
        const header_end: usize = blk: {
            var tmp: [4096]u8 = undefined;
            const deadline = nowMs(io) + 5000;
            while (head_buf.items.len < 16384) {
                try waitReadable(io, stream.socket.handle, deadline);
                const n = readOnceSocket(stream.socket.handle, &tmp) catch return error.HandshakeFailed;
                if (n == 0) return error.HandshakeFailed;
                try head_buf.appendSlice(a, tmp[0..n]);
                if (std.mem.indexOf(u8, head_buf.items, "\r\n\r\n")) |idx| {
                    break :blk idx + 4;
                }
            }
            return error.HandshakeFailed;
        };

        const headers = head_buf.items[0..header_end];
        if (!std.mem.startsWith(u8, headers, "HTTP/1.1 101")) return error.HandshakeRejected;

        // Verify RFC 6455 Sec-WebSocket-Accept
        var sha = std.crypto.hash.Sha1.init(.{});
        sha.update(&key_b64);
        sha.update(ws_magic_guid);
        var digest: [20]u8 = undefined;
        sha.final(&digest);
        var expected_accept: [std.base64.standard.Encoder.calcSize(20)]u8 = undefined;
        _ = std.base64.standard.Encoder.encode(&expected_accept, &digest);
        if (std.mem.indexOf(u8, headers, &expected_accept) == null) return error.HandshakeAcceptMismatch;

        var client = WsClient{
            .io = io,
            .stream = stream,
        };
        if (header_end < head_buf.items.len) {
            try client.pending.appendSlice(a, head_buf.items[header_end..]);
        }
        return client;
    }

    pub fn deinit(self: *WsClient, a: std.mem.Allocator) void {
        self.pending.deinit(a);
        if (!self.closed) {
            self.stream.close(self.io);
            self.closed = true;
        }
    }

    pub fn sendText(self: *WsClient, a: std.mem.Allocator, payload: []const u8) !void {
        try self.sendFrame(a, 0x81, payload);
    }

    fn sendFrame(self: *WsClient, a: std.mem.Allocator, first_byte: u8, payload: []const u8) !void {
        var mask: [4]u8 = undefined;
        self.io.random(&mask);

        const header_len: usize = 2 + (if (payload.len < 126) @as(usize, 0) else if (payload.len <= 0xffff) @as(usize, 2) else @as(usize, 8)) + 4;
        const frame = try a.alloc(u8, header_len + payload.len);
        defer a.free(frame);

        frame[0] = first_byte;
        var pos: usize = 2;
        if (payload.len < 126) {
            frame[1] = 0x80 | @as(u8, @intCast(payload.len));
        } else if (payload.len <= 0xffff) {
            frame[1] = 0x80 | 126;
            std.mem.writeInt(u16, frame[2..4], @intCast(payload.len), .big);
            pos = 4;
        } else {
            frame[1] = 0x80 | 127;
            std.mem.writeInt(u64, frame[2..10], @intCast(payload.len), .big);
            pos = 10;
        }
        @memcpy(frame[pos .. pos + 4], &mask);
        pos += 4;
        for (payload, 0..) |b, i| {
            frame[pos + i] = b ^ mask[i & 3];
        }
        try writeAllSocket(self.io, self.stream, frame);
    }

    /// Reads the next complete text message before `deadline_ms`.
    /// Responds automatically to WebSocket ping frames.
    pub fn recvTextAlloc(self: *WsClient, a: std.mem.Allocator, deadline_ms: i64) ![]u8 {
        var msg: std.ArrayList(u8) = .empty;
        errdefer msg.deinit(a);

        while (true) {
            var hdr: [2]u8 = undefined;
            try self.readExact(&hdr, deadline_ms);
            const fin = (hdr[0] & 0x80) != 0;
            const opcode = hdr[0] & 0x0f;
            const masked = (hdr[1] & 0x80) != 0;
            var payload_len: u64 = hdr[1] & 0x7f;

            if (payload_len == 126) {
                var ext: [2]u8 = undefined;
                try self.readExact(&ext, deadline_ms);
                payload_len = std.mem.readInt(u16, &ext, .big);
            } else if (payload_len == 127) {
                var ext: [8]u8 = undefined;
                try self.readExact(&ext, deadline_ms);
                payload_len = std.mem.readInt(u64, &ext, .big);
            }

            if (payload_len > max_message_bytes or msg.items.len + payload_len > max_message_bytes) {
                return error.MessageTooLarge;
            }

            var mask_key: [4]u8 = .{ 0, 0, 0, 0 };
            if (masked) try self.readExact(&mask_key, deadline_ms);

            const frame_len: usize = @intCast(payload_len);
            const start_len = msg.items.len;
            if (opcode == 0x8) {
                // Close frame
                if (frame_len > 0) {
                    const discard = try a.alloc(u8, frame_len);
                    defer a.free(discard);
                    try self.readExact(discard, deadline_ms);
                }
                return error.WebSocketClosed;
            } else if (opcode == 0x9) {
                // Ping -> reply Pong
                const ping_body = try a.alloc(u8, frame_len);
                defer a.free(ping_body);
                if (frame_len > 0) {
                    try self.readExact(ping_body, deadline_ms);
                    if (masked) for (ping_body, 0..) |*b, i| {
                        b.* ^= mask_key[i & 3];
                    };
                }
                try self.sendFrame(a, 0x8A, ping_body);
                continue;
            } else if (opcode == 0xA) {
                // Pong -> ignore
                if (frame_len > 0) {
                    const discard = try a.alloc(u8, frame_len);
                    defer a.free(discard);
                    try self.readExact(discard, deadline_ms);
                }
                continue;
            }

            if (frame_len > 0) {
                try msg.resize(a, start_len + frame_len);
                try self.readExact(msg.items[start_len..], deadline_ms);
                if (masked) {
                    for (msg.items[start_len..], 0..) |*b, i| b.* ^= mask_key[i & 3];
                }
            }
            if (fin) return try msg.toOwnedSlice(a);
        }
    }

    pub fn hasBufferedOrReadable(self: *const WsClient) bool {
        if (self.pending_off < self.pending.items.len) return true;
        var fds = [_]std.posix.pollfd{.{ .fd = self.stream.socket.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        const rc = std.posix.poll(&fds, 0) catch return false;
        return rc > 0;
    }

    fn readExact(self: *WsClient, dst: []u8, deadline_ms: i64) !void {
        var filled: usize = 0;
        if (self.pending_off < self.pending.items.len) {
            const avail = self.pending.items.len - self.pending_off;
            const take = @min(avail, dst.len);
            @memcpy(dst[0..take], self.pending.items[self.pending_off .. self.pending_off + take]);
            self.pending_off += take;
            if (self.pending_off == self.pending.items.len) {
                self.pending.clearRetainingCapacity();
                self.pending_off = 0;
            }
            filled += take;
        }
        while (filled < dst.len) {
            try waitReadable(self.io, self.stream.socket.handle, deadline_ms);
            const n = try readOnceSocket(self.stream.socket.handle, dst[filled..]);
            if (n == 0) return error.WebSocketClosed;
            filled += n;
        }
    }
};

/// Minimal HTTP/1.1 GET/PUT against `127.0.0.1:<port>` for CDP `/json/*` discovery.
pub fn httpLoopbackRequestAlloc(io: std.Io, a: std.mem.Allocator, method: []const u8, port: u16, path: []const u8, timeout_ms: i64) ![]u8 {
    const addr = std.Io.net.IpAddress.parse("127.0.0.1", port) catch return error.InvalidAddress;
    var stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);

    const req = try std.fmt.allocPrint(
        a,
        "{s} {s} HTTP/1.1\r\nHost: 127.0.0.1:{d}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n",
        .{ method, path, port },
    );
    defer a.free(req);
    try writeAllSocket(io, stream, req);

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(a);
    const deadline = nowMs(io) + timeout_ms;
    var buf: [4096]u8 = undefined;
    while (raw.items.len < 2 * 1024 * 1024) {
        waitReadable(io, stream.socket.handle, deadline) catch |err| {
            if (err == error.Timeout and raw.items.len > 0) break;
            return err;
        };
        const n = readOnceSocket(stream.socket.handle, &buf) catch break;
        if (n == 0) break;
        try raw.appendSlice(a, buf[0..n]);
    }
    const split = std.mem.indexOf(u8, raw.items, "\r\n\r\n") orelse return error.InvalidHttpResponse;
    const status_line_end = std.mem.indexOf(u8, raw.items[0..split], "\r\n") orelse split;
    if (std.mem.indexOf(u8, raw.items[0..status_line_end], " 200 ") == null) {
        return error.HttpNon200;
    }
    return try a.dupe(u8, raw.items[split + 4 ..]);
}

pub fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

fn waitReadable(io: std.Io, fd: std.posix.socket_t, deadline_ms: i64) !void {
    while (true) {
        const left = deadline_ms - nowMs(io);
        if (left <= 0) return error.Timeout;
        var fds = [_]std.posix.pollfd{.{ .fd = fd, .events = std.posix.POLL.IN, .revents = 0 }};
        const rc = try std.posix.poll(&fds, @intCast(@min(left, 200)));
        if (rc > 0) return;
    }
}

fn readOnceSocket(fd: std.posix.socket_t, buf: []u8) !usize {
    return std.posix.read(fd, buf);
}

fn writeAllSocket(io: std.Io, stream: std.Io.net.Stream, data: []const u8) !void {
    var write_buf: [4096]u8 = undefined;
    var w = stream.writer(io, &write_buf);
    try w.interface.writeAll(data);
    try w.interface.flush();
}

test "WsClient performs RFC 6455 handshake, sends masked frame, handles ping, and receives text" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    const bind_addr = std.Io.net.IpAddress.parse("127.0.0.1", 0) catch unreachable;
    var server = try bind_addr.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const ServerCtx = struct {
        srv: *std.Io.net.Server,
        io: std.Io,
        fn run(ctx: @This()) void {
            var conn = ctx.srv.accept(ctx.io) catch return;
            defer conn.close(ctx.io);
            var req_buf: [4096]u8 = undefined;
            const n = std.posix.read(conn.socket.handle, &req_buf) catch return;
            const req = req_buf[0..n];
            const key_hdr = "Sec-WebSocket-Key: ";
            const key_pos = (std.mem.indexOf(u8, req, key_hdr) orelse return) + key_hdr.len;
            const key_end = std.mem.indexOfPos(u8, req, key_pos, "\r\n") orelse return;
            const key = req[key_pos..key_end];

            var sha = std.crypto.hash.Sha1.init(.{});
            sha.update(key);
            sha.update(ws_magic_guid);
            var digest: [20]u8 = undefined;
            sha.final(&digest);
            var accept: [std.base64.standard.Encoder.calcSize(20)]u8 = undefined;
            _ = std.base64.standard.Encoder.encode(&accept, &digest);

            var resp_buf: [512]u8 = undefined;
            const resp = std.fmt.bufPrint(
                &resp_buf,
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: {s}\r\n\r\n",
                .{accept},
            ) catch return;
            writeAllSocket(ctx.io, conn, resp) catch return;

            // Read 1 masked text frame from client ("hello")
            var fbuf: [64]u8 = undefined;
            const fn_n = std.posix.read(conn.socket.handle, &fbuf) catch return;
            if (fn_n < 11) return;
            const len: usize = fbuf[1] & 0x7f;
            const mask = fbuf[2..6];
            var decoded: [32]u8 = undefined;
            for (0..len) |i| decoded[i] = fbuf[6 + i] ^ mask[i & 3];

            // Send Ping first, then echo back decoded payload.
            const ping = [_]u8{ 0x89, 0x02, 'p', 'i' };
            writeAllSocket(ctx.io, conn, &ping) catch return;
            // Read client Pong
            var pong_buf: [32]u8 = undefined;
            _ = std.posix.read(conn.socket.handle, &pong_buf) catch return;

            var reply: [64]u8 = undefined;
            reply[0] = 0x81;
            reply[1] = @intCast(len);
            @memcpy(reply[2 .. 2 + len], decoded[0..len]);
            writeAllSocket(ctx.io, conn, reply[0 .. 2 + len]) catch return;
        }
    };

    var thread = try std.Thread.spawn(.{}, ServerCtx.run, .{ServerCtx{ .srv = &server, .io = io }});
    defer thread.join();

    var ws = try WsClient.connect(io, a, port, "/devtools/page/test");
    defer ws.deinit(a);

    try ws.sendText(a, "hello");
    const echo = try ws.recvTextAlloc(a, nowMs(io) + 3000);
    defer a.free(echo);
    try std.testing.expectEqualStrings("hello", echo);
}
