//! Pure-Zig HTTP/1.1 loopback bridge server for `zpi-web`.
//! Serves embedded workspace UI assets and authenticated `/api/*` endpoints
//! over `127.0.0.1:<ephemeral-port>` with strict Origin/Host/Bearer checks.
const std = @import("std");
const files_mod = @import("files.zig");
const rpc_mod = @import("rpc.zig");

const max_header_bytes: usize = 32 * 1024;
const max_body_bytes: usize = 1024 * 1024;
const max_turn_body_bytes: usize = 8 * 1024 * 1024;
const max_prompt_json_bytes: usize = 256 * 1024;
const max_message_chars: usize = 65536;
const turn_timeout_ms: u64 = 15 * 60 * 1000;

const workspace_html = @embedFile("assets/workspace.html");
const workspace_mjs = @embedFile("assets/workspace.mjs");
const markdown_mjs = @embedFile("assets/markdown.mjs");
const panel_mjs = @embedFile("assets/panel.mjs");
const workspace_css = @embedFile("assets/workspace.css");
const style_css = @embedFile("assets/style.css");

// Standalone browser chat / Chromium MV3 extension assets.
pub const extension_files = [_]struct { name: []const u8, body: []const u8 }{
    .{ .name = "index.html", .body = @embedFile("assets/index.html") },
    .{ .name = "style.css", .body = style_css },
    .{ .name = "app.mjs", .body = @embedFile("assets/app.mjs") },
    .{ .name = "chat.mjs", .body = @embedFile("assets/chat.mjs") },
    .{ .name = "worker.mjs", .body = @embedFile("assets/worker.mjs") },
    .{ .name = "core.mjs", .body = @embedFile("assets/core.mjs") },
    .{ .name = "manifest.json", .body = @embedFile("assets/manifest.json") },
    .{ .name = "background.js", .body = @embedFile("assets/background.js") },
};

const Asset = struct {
    url: []const u8,
    content_type: []const u8,
    body: []const u8,
};

const workspace_assets = [_]Asset{
    .{ .url = "/", .content_type = "text/html; charset=utf-8", .body = workspace_html },
    .{ .url = "/workspace.mjs", .content_type = "text/javascript; charset=utf-8", .body = workspace_mjs },
    .{ .url = "/markdown.mjs", .content_type = "text/javascript; charset=utf-8", .body = markdown_mjs },
    .{ .url = "/panel.mjs", .content_type = "text/javascript; charset=utf-8", .body = panel_mjs },
    .{ .url = "/workspace.css", .content_type = "text/css; charset=utf-8", .body = workspace_css },
    .{ .url = "/style.css", .content_type = "text/css; charset=utf-8", .body = style_css },
};

const security_headers =
    "Cache-Control: no-store\r\n" ++
    "X-Content-Type-Options: nosniff\r\n" ++
    "Content-Security-Policy: default-src 'self'; img-src 'self' blob: data:; frame-ancestors 'none'; base-uri 'none'; form-action 'none'\r\n" ++
    "Cross-Origin-Resource-Policy: same-origin\r\n" ++
    "Referrer-Policy: no-referrer\r\n" ++
    "Connection: close\r\n";

pub const BridgeServer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    rpc: *rpc_mod.RpcClient,
    files: files_mod.FileStore,
    init_info: rpc_mod.InitInfo,
    root_name: []const u8,
    edit: bool,
    port: u16,
    host_header: []u8,
    origin: []u8,
    token: [32]u8,
    bearer_expected: []u8,
    tcp_server: std.Io.net.Server,
    stop_flag: std.atomic.Value(bool) = .init(false),
    active_conns: std.atomic.Value(usize) = .init(0),

    pub fn init(
        gpa: std.mem.Allocator,
        io: std.Io,
        rpc: *rpc_mod.RpcClient,
        files: files_mod.FileStore,
        init_info: rpc_mod.InitInfo,
        root_name: []const u8,
        edit: bool,
    ) !*BridgeServer {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .{ .bytes = .{ 127, 0, 0, 1 }, .port = 0 } };
        var tcp_server = try addr.listen(io, .{ .reuse_address = true });
        errdefer tcp_server.deinit(io);
        const port = tcp_server.socket.address.getPort();

        var raw_token: [24]u8 = undefined;
        io.random(&raw_token);
        var token: [32]u8 = undefined;
        _ = std.base64.url_safe_no_pad.Encoder.encode(&token, &raw_token);

        const host_header = try gpa.print("127.0.0.1:{d}", .{port});
        errdefer gpa.free(host_header);
        const origin = try gpa.print("http://127.0.0.1:{d}", .{port});
        errdefer gpa.free(origin);
        const bearer = try gpa.print("Bearer {s}", .{token});
        errdefer gpa.free(bearer);

        const self = try gpa.create(BridgeServer);
        self.* = .{
            .gpa = gpa,
            .io = io,
            .rpc = rpc,
            .files = files,
            .init_info = init_info,
            .root_name = root_name,
            .edit = edit,
            .port = port,
            .host_header = host_header,
            .origin = origin,
            .token = token,
            .bearer_expected = bearer,
            .tcp_server = tcp_server,
        };
        return self;
    }

    pub fn deinit(self: *BridgeServer) void {
        self.stop_flag.store(true, .release);
        self.tcp_server.deinit(self.io);
        // Wait briefly for in-flight handlers to finish.
        var tries: usize = 0;
        while (self.active_conns.load(.acquire) > 0 and tries < 200) : (tries += 1) {
            self.io.sleep(.fromMilliseconds(10), .awake) catch {};
        }
        self.init_info.deinit(self.gpa);
        self.gpa.free(self.host_header);
        self.gpa.free(self.origin);
        self.gpa.free(self.bearer_expected);
        self.gpa.destroy(self);
    }

    pub fn requestStop(self: *BridgeServer) void {
        self.stop_flag.store(true, .release);
        self.rpc.abortActiveTurn();
        _ = std.posix.system.shutdown(self.tcp_server.socket.handle, std.posix.SHUT.RDWR);
    }

    pub fn serve(self: *BridgeServer) void {
        while (!self.stop_flag.load(.acquire)) {
            const stream = self.tcp_server.accept(self.io) catch {
                if (self.stop_flag.load(.acquire)) break;
                self.io.sleep(.fromMilliseconds(10), .awake) catch {};
                continue;
            };
            if (self.stop_flag.load(.acquire)) {
                stream.close(self.io);
                break;
            }
            const ctx = self.gpa.create(ConnCtx) catch {
                stream.close(self.io);
                continue;
            };
            ctx.* = .{ .server = self, .stream = stream };
            _ = self.active_conns.fetchAdd(1, .acq_rel);
            const thread = std.Thread.spawn(.{}, handleConnThread, .{ctx}) catch {
                _ = self.active_conns.fetchSub(1, .acq_rel);
                stream.close(self.io);
                self.gpa.destroy(ctx);
                continue;
            };
            thread.detach();
        }
    }

    const ConnCtx = struct {
        server: *BridgeServer,
        stream: std.Io.net.Stream,
    };

    fn handleConnThread(ctx: *ConnCtx) void {
        const self = ctx.server;
        const stream = ctx.stream;
        self.gpa.destroy(ctx);
        defer {
            gracefulClose(stream.socket.handle);
            stream.close(self.io);
            _ = self.active_conns.fetchSub(1, .acq_rel);
        }
        self.handleConnection(stream);
    }

    fn handleConnection(self: *BridgeServer, stream: std.Io.net.Stream) void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();

        const req = readHttpRequest(a, stream) catch |err| {
            switch (err) {
                error.RequestTooLarge => sendJsonError(a, self.io, stream, 413, "Request too large."),
                error.BadRequest => sendJsonError(a, self.io, stream, 400, "Invalid request."),
                else => {},
            }
            return;
        };

        // Host header validation.
        if (req.host == null or !std.mem.eql(u8, req.host.?, self.host_header)) {
            sendJsonError(a, self.io, stream, 403, "Invalid host.");
            return;
        }

        // Static bundled assets (GET only).
        if (std.mem.eql(u8, req.method, "GET")) {
            for (workspace_assets) |asset| {
                if (std.mem.eql(u8, req.path, asset.url)) {
                    sendResponse(a, self.io, stream, 200, asset.content_type, asset.body);
                    return;
                }
            }
            sendJsonError(a, self.io, stream, 403, "Check the terminal pairing code.");
            return;
        }

        // Strict API gate: POST + exact Origin + exact Content-Type + constant-time Bearer token.
        if (!std.mem.eql(u8, req.method, "POST") or
            req.origin == null or !std.mem.eql(u8, req.origin.?, self.origin) or
            req.content_type == null or !std.mem.eql(u8, req.content_type.?, "application/json") or
            req.authorization == null or !constantTimeEql(req.authorization.?, self.bearer_expected))
        {
            sendJsonError(a, self.io, stream, 403, "Check the terminal pairing code.");
            return;
        }

        const body_val = std.json.parseFromSliceLeaky(std.json.Value, a, req.body, .{}) catch {
            sendJsonError(a, self.io, stream, 400, "Invalid request.");
            return;
        };
        if (body_val != .object) {
            sendJsonError(a, self.io, stream, 400, "Invalid request.");
            return;
        }
        const body = body_val.object;

        self.dispatchApi(a, stream, req.path, body);
    }

    fn dispatchApi(self: *BridgeServer, a: std.mem.Allocator, stream: std.Io.net.Stream, path: []const u8, body: std.json.ObjectMap) void {
        // Concurrent operations allowed while a turn is running.
        if (std.mem.eql(u8, path, "/api/stop")) {
            self.rpc.abortActiveTurn();
            sendResponse(a, self.io, stream, 200, "application/json", "{}");
            return;
        }
        if (std.mem.eql(u8, path, "/api/approval")) {
            const req_id = getString(body, "requestId") orelse {
                sendJsonError(a, self.io, stream, 400, "Invalid or expired approval.");
                return;
            };
            const decision = getString(body, "decision") orelse {
                sendJsonError(a, self.io, stream, 400, "Invalid or expired approval.");
                return;
            };
            const ok = self.rpc.approve(req_id, decision) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            if (!ok) {
                sendJsonError(a, self.io, stream, 400, "Invalid or expired approval.");
                return;
            }
            sendResponse(a, self.io, stream, 200, "application/json", "{}");
            return;
        }
        if (std.mem.eql(u8, path, "/api/list")) {
            const rel = getString(body, "path") orelse "";
            var web_err: ?files_mod.WebError = null;
            const res = self.files.list(a, rel, &web_err) catch {
                sendWebError(a, self.io, stream, web_err);
                return;
            };
            const json = std.json.Stringify.valueAlloc(a, res, .{}) catch {
                sendJsonError(a, self.io, stream, 500, "Workspace operation failed.");
                return;
            };
            sendResponse(a, self.io, stream, 200, "application/json", json);
            return;
        }
        if (std.mem.eql(u8, path, "/api/read")) {
            const rel = getString(body, "path") orelse {
                sendJsonError(a, self.io, stream, 400, "Choose a visible path inside this workspace.");
                return;
            };
            var web_err: ?files_mod.WebError = null;
            const res = self.files.read(a, rel, &web_err) catch {
                sendWebError(a, self.io, stream, web_err);
                return;
            };
            const out_struct = struct { text: []const u8, version: []const u8, mode: u32 }{
                .text = res.text,
                .version = &res.version,
                .mode = res.mode,
            };
            const json = std.json.Stringify.valueAlloc(a, out_struct, .{}) catch {
                sendJsonError(a, self.io, stream, 500, "Workspace operation failed.");
                return;
            };
            sendResponse(a, self.io, stream, 200, "application/json", json);
            return;
        }
        if (std.mem.eql(u8, path, "/api/changes")) {
            var web_err: ?files_mod.WebError = null;
            const res = self.files.changes(a, &web_err) catch {
                sendWebError(a, self.io, stream, web_err);
                return;
            };
            const json = std.json.Stringify.valueAlloc(a, res, .{}) catch {
                sendJsonError(a, self.io, stream, 500, "Workspace operation failed.");
                return;
            };
            sendResponse(a, self.io, stream, 200, "application/json", json);
            return;
        }
        if (std.mem.eql(u8, path, "/api/diff")) {
            const rel = getString(body, "path") orelse {
                sendJsonError(a, self.io, stream, 400, "Choose a visible path inside this workspace.");
                return;
            };
            var web_err: ?files_mod.WebError = null;
            const p = self.files.patch(a, rel, &web_err) catch {
                sendWebError(a, self.io, stream, web_err);
                return;
            };
            const out_struct = struct { patch: []const u8 }{ .patch = p };
            const json = std.json.Stringify.valueAlloc(a, out_struct, .{}) catch {
                sendJsonError(a, self.io, stream, 500, "Workspace operation failed.");
                return;
            };
            sendResponse(a, self.io, stream, 200, "application/json", json);
            return;
        }

        // Streaming turn endpoint.
        if (std.mem.eql(u8, path, "/api/turn")) {
            self.handleTurn(a, stream, body);
            return;
        }

        // Exclusive operations.
        if (!self.rpc.tryBeginExclusive()) {
            sendJsonError(a, self.io, stream, 409, "Workspace busy. Wait for the active operation.");
            return;
        }
        defer self.rpc.endExclusive();

        if (std.mem.eql(u8, path, "/api/save")) {
            const rel = getString(body, "path") orelse {
                sendJsonError(a, self.io, stream, 400, "Choose a visible path inside this workspace.");
                return;
            };
            const text = getString(body, "text") orelse {
                sendJsonError(a, self.io, stream, 400, "Expected UTF-8 text up to 256 KiB.");
                return;
            };
            const version_val = body.get("version") orelse std.json.Value.null;
            const expected_version: ?[]const u8 = switch (version_val) {
                .null => null,
                .string => |s| s,
                else => {
                    sendJsonError(a, self.io, stream, 400, "Invalid request.");
                    return;
                },
            };
            var web_err: ?files_mod.WebError = null;
            const new_ver = self.files.save(a, rel, text, expected_version, &web_err) catch {
                sendWebError(a, self.io, stream, web_err);
                return;
            };
            const out_struct = struct { version: []const u8 }{ .version = &new_ver };
            const json = std.json.Stringify.valueAlloc(a, out_struct, .{}) catch {
                sendJsonError(a, self.io, stream, 500, "Workspace operation failed.");
                return;
            };
            sendResponse(a, self.io, stream, 200, "application/json", json);
            return;
        }
        if (std.mem.eql(u8, path, "/api/state")) {
            self.sendSnapshot(a, stream);
            return;
        }
        if (std.mem.eql(u8, path, "/api/new")) {
            const rep = self.rpc.request("new_session", null) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            defer rep.deinit(self.gpa);
            if (rep == .err) {
                sendRpcError(a, self.io, stream, rep.err);
                return;
            }
            self.sendSnapshot(a, stream);
            return;
        }
        if (std.mem.eql(u8, path, "/api/sessions")) {
            const rep = self.rpc.request("list_sessions", null) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            defer rep.deinit(self.gpa);
            switch (rep) {
                .err => |e| sendRpcError(a, self.io, stream, e),
                .ok => |data_json| {
                    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, data_json, .{}) catch {
                        sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                        return;
                    };
                    const sessions_val = if (parsed == .object) parsed.object.get("sessions") else null;
                    if (sessions_val == null or sessions_val.? != .array) {
                        sendResponse(a, self.io, stream, 200, "application/json", "[]");
                        return;
                    }
                    var out_arr = std.json.Array.init(a);
                    for (sessions_val.?.array.items) |item| {
                        if (item != .object) continue;
                        var entry = std.json.ObjectMap.empty;
                        if (item.object.get("basename")) |v| try_put(&entry, a, "basename", v);
                        if (item.object.get("preview")) |v| try_put(&entry, a, "preview", v);
                        if (item.object.get("messageCount")) |v| try_put(&entry, a, "messageCount", v);
                        out_arr.append(.{ .object = entry }) catch {};
                    }
                    const json = std.json.Stringify.valueAlloc(a, std.json.Value{ .array = out_arr }, .{}) catch {
                        sendJsonError(a, self.io, stream, 500, "Workspace operation failed.");
                        return;
                    };
                    sendResponse(a, self.io, stream, 200, "application/json", json);
                },
            }
            return;
        }
        if (std.mem.eql(u8, path, "/api/resume")) {
            const want = getString(body, "session") orelse {
                sendJsonError(a, self.io, stream, 400, "Unknown workspace session.");
                return;
            };
            const list_rep = self.rpc.request("list_sessions", null) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            defer list_rep.deinit(self.gpa);
            if (list_rep == .err) {
                sendRpcError(a, self.io, stream, list_rep.err);
                return;
            }
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, list_rep.ok, .{}) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            var matched_path: ?[]const u8 = null;
            if (parsed == .object) {
                if (parsed.object.get("sessions")) |sv| {
                    if (sv == .array) {
                        for (sv.array.items) |item| {
                            if (item != .object) continue;
                            const bn = getString(item.object, "basename") orelse continue;
                            if (std.mem.eql(u8, bn, want)) {
                                matched_path = getString(item.object, "path");
                                break;
                            }
                        }
                    }
                }
            }
            const target_path = matched_path orelse {
                sendJsonError(a, self.io, stream, 400, "Unknown workspace session.");
                return;
            };
            const path_j = std.json.Stringify.valueAlloc(a, target_path, .{}) catch {
                sendJsonError(a, self.io, stream, 500, "Workspace operation failed.");
                return;
            };
            const params = a.print("\"path\":{s}", .{path_j}) catch {
                sendJsonError(a, self.io, stream, 500, "Workspace operation failed.");
                return;
            };
            const res_rep = self.rpc.request("resume_session", params) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            defer res_rep.deinit(self.gpa);
            if (res_rep == .err) {
                sendRpcError(a, self.io, stream, res_rep.err);
                return;
            }
            self.sendSnapshot(a, stream);
            return;
        }
        if (std.mem.eql(u8, path, "/api/models")) {
            const rep = self.rpc.request("get_models", null) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            defer rep.deinit(self.gpa);
            switch (rep) {
                .err => |e| sendRpcError(a, self.io, stream, e),
                .ok => |data_json| {
                    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, data_json, .{}) catch {
                        sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                        return;
                    };
                    const models_val = if (parsed == .object) (parsed.object.get("models") orelse std.json.Value{ .array = .init(a) }) else std.json.Value{ .array = .init(a) };
                    const json = std.json.Stringify.valueAlloc(a, models_val, .{}) catch {
                        sendJsonError(a, self.io, stream, 500, "Workspace operation failed.");
                        return;
                    };
                    sendResponse(a, self.io, stream, 200, "application/json", json);
                },
            }
            return;
        }
        if (std.mem.eql(u8, path, "/api/model")) {
            const want_id = getString(body, "id") orelse {
                sendJsonError(a, self.io, stream, 400, "Unknown model.");
                return;
            };
            const want_prov = getString(body, "provider") orelse {
                sendJsonError(a, self.io, stream, 400, "Unknown model.");
                return;
            };
            const mrep = self.rpc.request("get_models", null) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            defer mrep.deinit(self.gpa);
            if (mrep == .err) {
                sendRpcError(a, self.io, stream, mrep.err);
                return;
            }
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, mrep.ok, .{}) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            var valid = false;
            if (parsed == .object) {
                if (parsed.object.get("models")) |mv| {
                    if (mv == .array) {
                        for (mv.array.items) |item| {
                            if (item != .object) continue;
                            const id = getString(item.object, "id") orelse continue;
                            const prov = getString(item.object, "provider") orelse continue;
                            if (std.mem.eql(u8, id, want_id) and std.mem.eql(u8, prov, want_prov)) {
                                valid = true;
                                break;
                            }
                        }
                    }
                }
            }
            if (!valid) {
                sendJsonError(a, self.io, stream, 400, "Unknown model.");
                return;
            }
            const id_j = std.json.Stringify.valueAlloc(a, want_id, .{}) catch return;
            const prov_j = std.json.Stringify.valueAlloc(a, want_prov, .{}) catch return;
            const params = a.print("\"model\":{s},\"provider\":{s}", .{ id_j, prov_j }) catch return;
            const srep = self.rpc.request("set_model", params) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            defer srep.deinit(self.gpa);
            if (srep == .err) {
                sendRpcError(a, self.io, stream, srep.err);
                return;
            }
            self.sendSnapshot(a, stream);
            return;
        }
        if (std.mem.eql(u8, path, "/api/thinking")) {
            const level = getString(body, "level") orelse {
                sendJsonError(a, self.io, stream, 400, "Invalid level.");
                return;
            };
            if (!isValidThinkingLevel(level)) {
                sendJsonError(a, self.io, stream, 400, "Invalid level.");
                return;
            }
            const lvl_j = std.json.Stringify.valueAlloc(a, level, .{}) catch return;
            const params = a.print("\"level\":{s}", .{lvl_j}) catch return;
            const trep = self.rpc.request("set_thinking_level", params) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            defer trep.deinit(self.gpa);
            if (trep == .err) {
                sendRpcError(a, self.io, stream, trep.err);
                return;
            }
            self.sendSnapshot(a, stream);
            return;
        }
        if (std.mem.eql(u8, path, "/api/plan")) {
            const enabled_val = body.get("enabled") orelse {
                sendJsonError(a, self.io, stream, 400, "Invalid request.");
                return;
            };
            if (enabled_val != .bool) {
                sendJsonError(a, self.io, stream, 400, "Invalid request.");
                return;
            }
            const params = if (enabled_val.bool) "\"enabled\":true" else "\"enabled\":false";
            const prep = self.rpc.request("set_plan_mode", params) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            defer prep.deinit(self.gpa);
            if (prep == .err) {
                sendRpcError(a, self.io, stream, prep.err);
                return;
            }
            self.sendSnapshot(a, stream);
            return;
        }
        if (std.mem.eql(u8, path, "/api/compact")) {
            const focus = getString(body, "focus");
            const params: ?[]const u8 = if (focus) |f| blk: {
                const fj = std.json.Stringify.valueAlloc(a, f, .{}) catch return;
                break :blk a.print("\"focus\":{s}", .{fj}) catch return;
            } else null;
            const crep = self.rpc.request("compact", params) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            defer crep.deinit(self.gpa);
            if (crep == .err) {
                sendRpcError(a, self.io, stream, crep.err);
                return;
            }
            const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, crep.ok, .{}) catch null;
            const compacted = if (parsed != null and parsed.? == .object) blk: {
                const cv = parsed.?.object.get("compacted") orelse break :blk false;
                break :blk cv == .bool and cv.bool;
            } else false;
            const snap_val = self.buildSnapshotValue(a, stream) orelse return;
            var out_obj = std.json.ObjectMap.empty;
            try_put(&out_obj, a, "compacted", .{ .bool = compacted });
            try_put(&out_obj, a, "snapshot", snap_val);
            const json = std.json.Stringify.valueAlloc(a, std.json.Value{ .object = out_obj }, .{}) catch {
                sendJsonError(a, self.io, stream, 500, "Workspace operation failed.");
                return;
            };
            sendResponse(a, self.io, stream, 200, "application/json", json);
            return;
        }
        if (std.mem.eql(u8, path, "/api/stats")) {
            const srep = self.rpc.request("get_stats", null) catch {
                sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
                return;
            };
            defer srep.deinit(self.gpa);
            switch (srep) {
                .err => |e| sendRpcError(a, self.io, stream, e),
                .ok => |data_json| sendResponse(a, self.io, stream, 200, "application/json", data_json),
            }
            return;
        }

        sendJsonError(a, self.io, stream, 404, "Unknown operation.");
    }

    fn handleTurn(self: *BridgeServer, a: std.mem.Allocator, stream: std.Io.net.Stream, body: std.json.ObjectMap) void {
        const text = getString(body, "text") orelse "";
        const trimmed = std.mem.trim(u8, text, " \t\r\n");

        // Optional base64 image attachments: [{ mimeType, data }], max 4.
        var images_json: ?[]const u8 = null;
        if (body.get("images")) |imgs_val| {
            if (imgs_val != .array or imgs_val.array.items.len > 4) {
                sendJsonError(a, self.io, stream, 400, "Attach up to 4 valid images.");
                return;
            }
            if (imgs_val.array.items.len > 0) {
                var clean_imgs = std.json.Array.init(a);
                for (imgs_val.array.items) |entry| {
                    if (entry != .object) {
                        sendJsonError(a, self.io, stream, 400, "Invalid image attachment.");
                        return;
                    }
                    const mime = getString(entry.object, "mimeType") orelse {
                        sendJsonError(a, self.io, stream, 400, "Invalid image attachment.");
                        return;
                    };
                    const data = getString(entry.object, "data") orelse {
                        sendJsonError(a, self.io, stream, 400, "Invalid image attachment.");
                        return;
                    };
                    if (!std.mem.startsWith(u8, mime, "image/") or data.len == 0) {
                        sendJsonError(a, self.io, stream, 400, "Invalid image attachment.");
                        return;
                    }
                    var item_obj = std.json.ObjectMap.empty;
                    try_put(&item_obj, a, "mimeType", .{ .string = mime });
                    try_put(&item_obj, a, "data", .{ .string = data });
                    clean_imgs.append(.{ .object = item_obj }) catch return;
                }
                images_json = std.json.Stringify.valueAlloc(a, std.json.Value{ .array = clean_imgs }, .{}) catch return;
            }
        }

        if (trimmed.len == 0 and images_json == null) {
            sendJsonError(a, self.io, stream, 400, "Enter a message up to 256 KiB.");
            return;
        }
        const effective_text = if (trimmed.len > 0) text else "Describe the attached image(s).";
        const text_json = std.json.Stringify.valueAlloc(a, effective_text, .{}) catch {
            sendJsonError(a, self.io, stream, 500, "Workspace operation failed.");
            return;
        };
        if (text_json.len > max_prompt_json_bytes) {
            sendJsonError(a, self.io, stream, 400, "Enter a message up to 256 KiB.");
            return;
        }

        var turn: rpc_mod.TurnChannel = .{};
        defer turn.deinit(self.gpa);

        if (!self.rpc.tryBeginTurn(&turn)) {
            sendJsonError(a, self.io, stream, 409, "Workspace busy. Wait for the active operation.");
            return;
        }
        defer self.rpc.endTurn(&turn);

        // Send streaming HTTP/1.1 chunked response headers immediately.
        const head =
            "HTTP/1.1 200 OK\r\n" ++
            security_headers ++
            "Content-Type: application/x-ndjson\r\n" ++
            "Transfer-Encoding: chunked\r\n\r\n";
        if (!writeAllStream(self.io, stream, head)) {
            return;
        }

        // Start RPC prompt.
        const params = if (images_json) |ij|
            a.print("\"message\":{s},\"images\":{s}", .{ text_json, ij }) catch return
        else
            a.print("\"message\":{s}", .{text_json}) catch return;
        const prompt_reply = self.rpc.request("prompt", params) catch {
            _ = writeChunk(a, self.io, stream, "{\"type\":\"error\",\"text\":\"Prompt failed.\"}\n");
            _ = writeAllStream(self.io, stream, "0\r\n\r\n");
            return;
        };
        defer prompt_reply.deinit(self.gpa);

        switch (prompt_reply) {
            .err => |e| {
                const code_j = std.json.Stringify.valueAlloc(a, e.code, .{}) catch "\"Prompt failed.\"";
                const ev = a.print("{{\"type\":\"error\",\"text\":{s}}}", .{code_j}) catch "{\"type\":\"error\",\"text\":\"Prompt failed.\"}";
                self.rpc.finishTurnImmediately(&turn, ev);
            },
            .ok => |data_json| {
                const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, data_json, .{}) catch null;
                const disp = if (parsed != null and parsed.? == .object) getString(parsed.?.object, "disposition") else null;
                if (disp == null or !std.mem.eql(u8, disp.?, "started")) {
                    self.rpc.finishTurnImmediately(&turn, "{\"type\":\"done\"}");
                }
            },
        }

        var client_gone = false;
        var elapsed_ms: u64 = 0;

        while (true) {
            if (self.rpc.popNextTurnEvent(&turn, 25)) |ev_line| {
                if (!client_gone) {
                    const line_nl = a.print("{s}\n", .{ev_line}) catch {
                        client_gone = true;
                        self.rpc.abortActiveTurn();
                        continue;
                    };
                    if (!writeChunk(a, self.io, stream, line_nl)) {
                        client_gone = true;
                        self.rpc.abortActiveTurn();
                    }
                }
                continue;
            }
            if (self.rpc.isTurnFinished(&turn)) break;

            elapsed_ms += 25;
            if (elapsed_ms >= turn_timeout_ms) {
                self.rpc.abortActiveTurn();
            }
            if (!client_gone and isClientDisconnected(stream.socket.handle)) {
                client_gone = true;
                self.rpc.abortActiveTurn();
            }
        }

        if (!client_gone) {
            _ = writeAllStream(self.io, stream, "0\r\n\r\n");
        }
    }

    fn buildSnapshotValue(self: *BridgeServer, a: std.mem.Allocator, stream: std.Io.net.Stream) ?std.json.Value {
        const state_rep = self.rpc.request("get_state", null) catch {
            sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
            return null;
        };
        defer state_rep.deinit(self.gpa);
        if (state_rep == .err) {
            sendRpcError(a, self.io, stream, state_rep.err);
            return null;
        }

        const msg_rep = self.rpc.request("get_messages", "\"limit\":60") catch {
            sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
            return null;
        };
        defer msg_rep.deinit(self.gpa);
        if (msg_rep == .err) {
            sendRpcError(a, self.io, stream, msg_rep.err);
            return null;
        }

        const state_val = std.json.parseFromSliceLeaky(std.json.Value, a, state_rep.ok, .{}) catch {
            sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
            return null;
        };
        const msgs_val = std.json.parseFromSliceLeaky(std.json.Value, a, msg_rep.ok, .{}) catch {
            sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
            return null;
        };
        if (state_val != .object or msgs_val != .object) {
            sendJsonError(a, self.io, stream, 400, "Workspace operation failed.");
            return null;
        }

        var stats_val: ?std.json.Value = null;
        if (self.rpc.request("get_stats", null)) |stats_rep| {
            defer stats_rep.deinit(self.gpa);
            if (stats_rep == .ok) {
                stats_val = std.json.parseFromSliceLeaky(std.json.Value, a, stats_rep.ok, .{}) catch null;
            }
        } else |_| {}

        const cmds_val = std.json.parseFromSliceLeaky(std.json.Value, a, self.init_info.commands_json, .{}) catch std.json.Value{ .array = .init(a) };

        var out_msgs = std.json.Array.init(a);
        if (msgs_val.object.get("messages")) |arr| {
            if (arr == .array) {
                for (arr.array.items) |m| {
                    if (m != .object) continue;
                    var text_buf: std.ArrayList(u8) = .empty;
                    var think_buf: std.ArrayList(u8) = .empty;
                    if (m.object.get("content")) |content| {
                        if (content == .array) {
                            for (content.array.items) |part| {
                                if (part != .object) continue;
                                if (getString(part.object, "text")) |t| {
                                    text_buf.appendSlice(a, t) catch {};
                                } else if (getString(part.object, "thinking")) |th| {
                                    think_buf.appendSlice(a, th) catch {};
                                } else if (part.object.get("image") != null) {
                                    text_buf.appendSlice(a, "[Image]") catch {};
                                }
                            }
                        }
                    }
                    const truncated = rpc_mod.truncateUtf8(text_buf.items, max_message_chars);
                    var m_obj = std.json.ObjectMap.empty;
                    if (m.object.get("role")) |r| try_put(&m_obj, a, "role", r);
                    if (m.object.get("tool_name")) |tn| try_put(&m_obj, a, "name", tn);
                    try_put(&m_obj, a, "text", .{ .string = truncated });
                    if (think_buf.items.len > 0) {
                        try_put(&m_obj, a, "thinking", .{ .string = rpc_mod.truncateUtf8(think_buf.items, max_message_chars) });
                    }
                    out_msgs.append(.{ .object = m_obj }) catch {};
                }
            }
        }

        const session_base: std.json.Value = blk: {
            const sf = getString(state_val.object, "sessionFile") orelse break :blk .null;
            if (sf.len == 0) break :blk .null;
            break :blk .{ .string = std.fs.path.basename(sf) };
        };

        var snap = std.json.ObjectMap.empty;
        try_put(&snap, a, "root", .{ .string = self.root_name });
        try_put(&snap, a, "edit", .{ .bool = self.edit });
        try_put(&snap, a, "version", .{ .string = self.init_info.zpi_version });
        if (state_val.object.get("securityMode")) |v| try_put(&snap, a, "security", v);
        if (state_val.object.get("sandboxMode")) |v| try_put(&snap, a, "sandbox", v);
        if (state_val.object.get("model")) |v| try_put(&snap, a, "model", v);
        if (state_val.object.get("thinkingLevel")) |v| try_put(&snap, a, "thinking", v);
        if (state_val.object.get("planMode")) |v| try_put(&snap, a, "planMode", v) else try_put(&snap, a, "planMode", .{ .bool = false });
        if (stats_val) |sv| try_put(&snap, a, "stats", sv);
        try_put(&snap, a, "session", session_base);
        try_put(&snap, a, "commands", cmds_val);
        if (msgs_val.object.get("total")) |v| try_put(&snap, a, "total", v) else try_put(&snap, a, "total", .{ .integer = 0 });
        try_put(&snap, a, "messages", .{ .array = out_msgs });
        return .{ .object = snap };
    }

    fn sendSnapshot(self: *BridgeServer, a: std.mem.Allocator, stream: std.Io.net.Stream) void {
        const snap = self.buildSnapshotValue(a, stream) orelse return;
        const json = std.json.Stringify.valueAlloc(a, snap, .{}) catch {
            sendJsonError(a, self.io, stream, 500, "Workspace operation failed.");
            return;
        };
        sendResponse(a, self.io, stream, 200, "application/json", json);
    }
};

const HttpRequest = struct {
    method: []const u8,
    path: []const u8,
    host: ?[]const u8 = null,
    origin: ?[]const u8 = null,
    content_type: ?[]const u8 = null,
    authorization: ?[]const u8 = null,
    body: []const u8 = "",
};

fn readHttpRequest(a: std.mem.Allocator, stream: std.Io.net.Stream) !HttpRequest {
    var raw: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    var header_end: ?usize = null;

    while (header_end == null) {
        if (raw.items.len > max_header_bytes) return error.BadRequest;
        const n = std.posix.read(stream.socket.handle, &buf) catch return error.ConnectionClosed;
        if (n == 0) return error.ConnectionClosed;
        try raw.appendSlice(a, buf[0..n]);
        if (std.mem.indexOf(u8, raw.items, "\r\n\r\n")) |idx| {
            header_end = idx;
        }
    }

    const head_bytes = raw.items[0..header_end.?];
    const body_start = header_end.? + 4;

    var lines = std.mem.splitSequence(u8, head_bytes, "\r\n");
    const req_line = lines.next() orelse return error.BadRequest;
    var parts = std.mem.splitScalar(u8, req_line, ' ');
    const method = parts.next() orelse return error.BadRequest;
    const raw_path = parts.next() orelse return error.BadRequest;
    _ = parts.next() orelse return error.BadRequest;

    var req: HttpRequest = .{
        .method = method,
        .path = raw_path,
    };

    var content_length: ?usize = null;
    var is_chunked = false;

    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " \t");
        const val = std.mem.trim(u8, line[colon + 1 ..], " \t");
        if (std.ascii.eqlIgnoreCase(name, "host")) {
            req.host = val;
        } else if (std.ascii.eqlIgnoreCase(name, "origin")) {
            req.origin = val;
        } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
            req.content_type = val;
        } else if (std.ascii.eqlIgnoreCase(name, "authorization")) {
            req.authorization = val;
        } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
            content_length = std.fmt.parseInt(usize, val, 10) catch return error.BadRequest;
        } else if (std.ascii.eqlIgnoreCase(name, "transfer-encoding")) {
            if (std.ascii.findIgnoreCase(val, "chunked") != null) is_chunked = true;
        }
    }

    if (std.mem.eql(u8, method, "GET")) {
        return req;
    }

    const body_limit = if (std.mem.eql(u8, raw_path, "/api/turn")) max_turn_body_bytes else max_body_bytes;
    if (is_chunked) {
        req.body = try readChunkedBody(a, stream, raw.items[body_start..], body_limit);
        return req;
    }

    const cl = content_length orelse 0;
    if (cl > body_limit) return error.RequestTooLarge;

    var body_buf: std.ArrayList(u8) = .empty;
    const already = raw.items[body_start..];
    if (already.len > cl) {
        try body_buf.appendSlice(a, already[0..cl]);
    } else {
        try body_buf.appendSlice(a, already);
    }
    while (body_buf.items.len < cl) {
        const want = @min(buf.len, cl - body_buf.items.len);
        const n = std.posix.read(stream.socket.handle, buf[0..want]) catch return error.ConnectionClosed;
        if (n == 0) return error.BadRequest;
        try body_buf.appendSlice(a, buf[0..n]);
    }
    req.body = body_buf.items;
    return req;
}

fn readChunkedBody(a: std.mem.Allocator, stream: std.Io.net.Stream, initial: []const u8, body_limit: usize) ![]const u8 {
    var pending: std.ArrayList(u8) = .empty;
    try pending.appendSlice(a, initial);
    var out: std.ArrayList(u8) = .empty;
    var cursor: usize = 0;
    var tmp: [4096]u8 = undefined;

    while (true) {
        // Ensure chunk size line is present.
        var line_end: ?usize = null;
        while (line_end == null) {
            if (std.mem.indexOfPos(u8, pending.items, cursor, "\r\n")) |pos| {
                line_end = pos;
                break;
            }
            if (pending.items.len - cursor > 1024) return error.BadRequest;
            const n = std.posix.read(stream.socket.handle, &tmp) catch return error.ConnectionClosed;
            if (n == 0) return error.BadRequest;
            try pending.appendSlice(a, tmp[0..n]);
        }
        const size_line = pending.items[cursor..line_end.?];
        const semi = std.mem.indexOfScalar(u8, size_line, ';') orelse size_line.len;
        const chunk_len = std.fmt.parseInt(usize, std.mem.trim(u8, size_line[0..semi], " \t"), 16) catch return error.BadRequest;
        cursor = line_end.? + 2;
        if (chunk_len == 0) break;
        if (out.items.len + chunk_len > body_limit) return error.RequestTooLarge;

        while (pending.items.len < cursor + chunk_len + 2) {
            const n = std.posix.read(stream.socket.handle, &tmp) catch return error.ConnectionClosed;
            if (n == 0) return error.BadRequest;
            try pending.appendSlice(a, tmp[0..n]);
        }
        try out.appendSlice(a, pending.items[cursor .. cursor + chunk_len]);
        cursor += chunk_len + 2;
    }
    return out.items;
}

fn sendResponse(a: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream, status: u16, content_type: []const u8, body: []const u8) void {
    const header = a.print(
        "HTTP/1.1 {d} {s}\r\n{s}Content-Type: {s}\r\nContent-Length: {d}\r\n\r\n",
        .{ status, statusText(status), security_headers, content_type, body.len },
    ) catch return;
    if (!writeAllStream(io, stream, header)) return;
    if (body.len > 0) _ = writeAllStream(io, stream, body);
}

fn sendJsonError(a: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream, status: u16, message: []const u8) void {
    const msg_j = std.json.Stringify.valueAlloc(a, message, .{}) catch return;
    const body = a.print("{{\"error\":{s}}}", .{msg_j}) catch return;
    sendResponse(a, io, stream, status, "application/json", body);
}

fn sendWebError(a: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream, web_err: ?files_mod.WebError) void {
    const e = web_err orelse files_mod.WebError{ .status = 400, .message = "Workspace operation failed." };
    sendJsonError(a, io, stream, e.status, e.message);
}

fn sendRpcError(a: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream, err: rpc_mod.RpcError) void {
    if (std.mem.eql(u8, err.code, "ProcessExited")) {
        sendJsonError(a, io, stream, 400, "Zpi exited. Restart the bridge.");
    } else if (std.mem.eql(u8, err.code, "NotRunning")) {
        sendJsonError(a, io, stream, 400, "Zpi offline. Restart the bridge.");
    } else {
        sendJsonError(a, io, stream, 400, err.code);
    }
}

fn writeChunk(a: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream, data: []const u8) bool {
    const prefix = a.print("{x}\r\n", .{data.len}) catch return false;
    if (!writeAllStream(io, stream, prefix)) return false;
    if (!writeAllStream(io, stream, data)) return false;
    return writeAllStream(io, stream, "\r\n");
}

fn writeAllStream(io: std.Io, stream: std.Io.net.Stream, data: []const u8) bool {
    var buf: [4096]u8 = undefined;
    var w = stream.writer(io, &buf);
    w.interface.writeAll(data) catch return false;
    w.interface.flush() catch return false;
    return true;
}

fn gracefulClose(fd: std.posix.fd_t) void {
    // Half-close write side so HTTP clients finish reading early 4xx responses (e.g. 413)
    // before the kernel resets the socket due to unread request body bytes.
    _ = std.posix.system.shutdown(fd, std.posix.SHUT.WR);
    var drain: [4096]u8 = undefined;
    var drained: usize = 0;
    while (drained < 2 * 1024 * 1024) {
        var fds = [_]std.posix.pollfd{.{
            .fd = fd,
            .events = std.posix.POLL.IN,
            .revents = 0,
        }};
        const ready = std.posix.poll(&fds, 50) catch break;
        if (ready == 0) break;
        const n = std.posix.read(fd, &drain) catch break;
        if (n == 0) break;
        drained += n;
    }
}

fn isClientDisconnected(fd: std.posix.fd_t) bool {
    var fds = [_]std.posix.pollfd{.{
        .fd = fd,
        .events = std.posix.POLL.IN | std.posix.POLL.HUP | std.posix.POLL.ERR,
        .revents = 0,
    }};
    const ready = std.posix.poll(&fds, 0) catch return true;
    if (ready == 0) return false;
    if ((fds[0].revents & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL)) != 0) return true;
    if ((fds[0].revents & std.posix.POLL.IN) != 0) {
        var peek: [1]u8 = undefined;
        const rc = std.posix.system.recvfrom(fd, &peek, 1, std.posix.MSG.PEEK | std.posix.MSG.DONTWAIT, null, null);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return rc == 0,
            .AGAIN => return false,
            else => return true,
        }
    }
    return false;
}

fn constantTimeEql(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    var diff: u8 = 0;
    for (a, b) |x, y| diff |= x ^ y;
    return diff == 0;
}

fn getString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const val = obj.get(key) orelse return null;
    if (val != .string) return null;
    return val.string;
}

fn try_put(map: *std.json.ObjectMap, a: std.mem.Allocator, key: []const u8, val: std.json.Value) void {
    map.put(a, key, val) catch {};
}

fn isValidThinkingLevel(s: []const u8) bool {
    const levels = [_][]const u8{ "off", "minimal", "low", "medium", "high", "xhigh", "max" };
    for (levels) |lvl| {
        if (std.mem.eql(u8, s, lvl)) return true;
    }
    return false;
}

fn statusText(status: u16) []const u8 {
    return switch (status) {
        200 => "OK",
        400 => "Bad Request",
        403 => "Forbidden",
        404 => "Not Found",
        409 => "Conflict",
        413 => "Payload Too Large",
        else => "Internal Server Error",
    };
}

test "constantTimeEql and thinking level validation" {
    try std.testing.expect(constantTimeEql("Bearer abc123", "Bearer abc123"));
    try std.testing.expect(!constantTimeEql("Bearer abc123", "Bearer abc124"));
    try std.testing.expect(!constantTimeEql("Bearer abc", "Bearer abcd"));
    try std.testing.expect(isValidThinkingLevel("low"));
    try std.testing.expect(isValidThinkingLevel("xhigh"));
    try std.testing.expect(!isValidThinkingLevel("unknown"));
}
