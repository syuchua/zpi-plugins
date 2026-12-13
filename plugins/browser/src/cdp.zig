//! Chrome DevTools Protocol (CDP) session and headless browser lifecycle manager.
const builtin = @import("builtin");
const std = @import("std");
const ws_mod = @import("ws.zig");

pub const max_log_entries: usize = 100;

pub const LogKind = enum { console, exception, network };

pub const LogEntry = struct {
    kind: LogKind,
    level: []u8,
    text: []u8,

    fn deinit(self: *LogEntry, a: std.mem.Allocator) void {
        a.free(self.level);
        a.free(self.text);
    }
};

pub const EmptyParams = struct {};

pub const Session = struct {
    a: std.mem.Allocator,
    io: std.Io,
    child: ?std.process.Child = null,
    profile_dir: ?[]u8 = null,
    chrome_path: ?[]u8 = null,
    port: u16 = 0,
    ws: ?ws_mod.WsClient = null,
    next_id: i64 = 1,
    logs: std.ArrayList(LogEntry) = .empty,
    current_url: []u8 = &.{},
    current_title: []u8 = &.{},

    pub fn init(a: std.mem.Allocator, io: std.Io) Session {
        return .{ .a = a, .io = io };
    }

    pub fn deinit(self: *Session) void {
        self.close();
        self.clearLogs();
        self.logs.deinit(self.a);
        if (self.chrome_path) |p| self.a.free(p);
        if (self.current_url.len > 0) self.a.free(self.current_url);
        if (self.current_title.len > 0) self.a.free(self.current_title);
    }

    pub fn close(self: *Session) void {
        if (self.ws) |*client| {
            client.deinit(self.a);
            self.ws = null;
        }
        if (self.child) |*child| {
            if (child.id) |pid| {
                std.posix.kill(-pid, .TERM) catch {};
                std.posix.kill(pid, .TERM) catch {};
            }
            child.kill(self.io);
            self.child = null;
        }
        if (self.profile_dir) |dir| {
            std.Io.Dir.cwd().deleteTree(self.io, dir) catch {};
            self.a.free(dir);
            self.profile_dir = null;
        }
        self.port = 0;
    }

    pub fn clearLogs(self: *Session) void {
        for (self.logs.items) |*entry| entry.deinit(self.a);
        self.logs.clearRetainingCapacity();
    }

    pub fn isConnected(self: *const Session) bool {
        return self.ws != null;
    }

    /// Ensures a live CDP page WebSocket connection exists.
    /// If `explicit_port` is provided (>0), attaches to that loopback CDP port;
    /// otherwise launches an isolated headless Chrome/Chromium instance.
    pub fn ensureConnected(self: *Session, explicit_port: ?u16, env_chrome: ?[]const u8) !void {
        if (self.ws != null and (explicit_port == null or explicit_port.? == self.port)) {
            return;
        }
        self.close();

        const port: u16 = if (explicit_port) |p| p else try self.launchHeadlessChrome(env_chrome);
        self.port = port;

        const ws_path = try self.discoverPageWsPath(port);
        defer self.a.free(ws_path);

        self.ws = try ws_mod.WsClient.connect(self.io, self.a, port, ws_path);
        errdefer self.close();

        // Enable core CDP domains for navigation, JS evaluation, console, and network monitoring.
        try self.callDiscard("Page.enable", EmptyParams{}, 5000);
        try self.callDiscard("Runtime.enable", EmptyParams{}, 5000);
        try self.callDiscard("Network.enable", EmptyParams{}, 5000);
    }

    fn launchHeadlessChrome(self: *Session, env_chrome: ?[]const u8) !u16 {
        const exe = try findChromeExecutable(self.a, self.io, env_chrome) orelse return error.ChromeNotFound;
        if (self.chrome_path) |old| self.a.free(old);
        self.chrome_path = exe;

        // Create private isolated profile directory in /tmp.
        var rand_bytes: [8]u8 = undefined;
        self.io.random(&rand_bytes);
        const profile = try std.fmt.allocPrint(self.a, "/tmp/zpi-browser-{x}", .{rand_bytes});
        errdefer self.a.free(profile);
        try std.Io.Dir.cwd().createDir(self.io, profile, .fromMode(0o700));
        errdefer std.Io.Dir.cwd().deleteTree(self.io, profile) catch {};

        const user_data_arg = try std.fmt.allocPrint(self.a, "--user-data-dir={s}", .{profile});
        defer self.a.free(user_data_arg);

        const argv = [_][]const u8{
            exe,
            "--headless=new",
            "--no-sandbox",
            "--disable-dev-shm-usage",
            "--disable-crash-reporter",
            "--remote-debugging-port=0",
            "--remote-debugging-address=127.0.0.1",
            user_data_arg,
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-gpu",
            "--disable-background-networking",
            "--disable-sync",
            "--metrics-recording-only",
            "--mute-audio",
            "--window-size=1280,800",
            "about:blank",
        };

        var child = try std.process.spawn(self.io, .{
            .argv = &argv,
            .pgid = 0,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer {
            if (child.id) |pid| std.posix.kill(-pid, .KILL) catch {};
            child.kill(self.io);
        }

        // Wait up to 8s for Chrome to write `<profile>/DevToolsActivePort`.
        const active_port_path = try std.fs.path.join(self.a, &.{ profile, "DevToolsActivePort" });
        defer self.a.free(active_port_path);

        const deadline = ws_mod.nowMs(self.io) + 8000;
        var port: u16 = 0;
        while (ws_mod.nowMs(self.io) < deadline) {
            if (std.Io.Dir.cwd().readFileAlloc(self.io, active_port_path, self.a, .limited(4096))) |bytes| {
                defer self.a.free(bytes);
                var lines = std.mem.splitScalar(u8, bytes, '\n');
                if (lines.next()) |first| {
                    const trimmed = std.mem.trim(u8, first, " \t\r");
                    if (std.fmt.parseInt(u16, trimmed, 10)) |p| {
                        if (p > 0) {
                            port = p;
                            break;
                        }
                    } else |_| {}
                }
            } else |_| {}
            self.io.sleep(.fromMilliseconds(50), .awake) catch {};
        }
        if (port == 0) return error.ChromeStartupTimeout;

        self.child = child;
        self.profile_dir = profile;
        return port;
    }

    fn discoverPageWsPath(self: *Session, port: u16) ![]u8 {
        const deadline = ws_mod.nowMs(self.io) + 5000;
        while (ws_mod.nowMs(self.io) < deadline) {
            if (ws_mod.httpLoopbackRequestAlloc(self.io, self.a, "GET", port, "/json/list", 1500)) |body| {
                defer self.a.free(body);
                if (try extractPageWsPath(self.a, body)) |path| return path;
                // No page target yet: try creating one via PUT /json/new?about:blank
                if (ws_mod.httpLoopbackRequestAlloc(self.io, self.a, "PUT", port, "/json/new?about:blank", 1500)) |created| {
                    defer self.a.free(created);
                    if (try extractSingleTargetWsPath(self.a, created)) |path| return path;
                } else |_| {}
            } else |_| {}
            self.io.sleep(.fromMilliseconds(100), .awake) catch {};
        }
        return error.NoDebuggablePage;
    }

    pub fn callAlloc(self: *Session, out_a: std.mem.Allocator, method: []const u8, params: anytype, timeout_ms: i64) !std.json.Parsed(std.json.Value) {
        const client = if (self.ws) |*c| c else return error.NotConnected;
        const id = self.next_id;
        self.next_id += 1;

        const frame = try std.json.Stringify.valueAlloc(self.a, .{
            .id = id,
            .method = method,
            .params = params,
        }, .{});
        defer self.a.free(frame);

        try client.sendText(self.a, frame);

        const deadline = ws_mod.nowMs(self.io) + timeout_ms;
        while (true) {
            const raw = try client.recvTextAlloc(self.a, deadline);
            defer self.a.free(raw);

            var parsed = std.json.parseFromSlice(std.json.Value, out_a, raw, .{}) catch continue;
            if (parsed.value != .object) {
                parsed.deinit();
                continue;
            }
            const obj = parsed.value.object;
            if (obj.get("id")) |id_v| {
                if (id_v == .integer and id_v.integer == id) {
                    if (obj.get("error")) |_| {
                        parsed.deinit();
                        return error.CdpMethodError;
                    }
                    return parsed;
                }
                parsed.deinit();
                continue;
            }
            // Asynchronous CDP event — buffer console/exception/network telemetry.
            self.handleEvent(obj);
            parsed.deinit();
        }
    }

    pub fn callDiscard(self: *Session, method: []const u8, params: anytype, timeout_ms: i64) !void {
        const res = try self.callAlloc(self.a, method, params, timeout_ms);
        res.deinit();
    }

    /// Drains any pending CDP events already queued on the WebSocket for up to `wait_ms`.
    pub fn pumpEvents(self: *Session, wait_ms: i64) void {
        const client = if (self.ws) |*c| c else return;
        const deadline = ws_mod.nowMs(self.io) + wait_ms;
        while (ws_mod.nowMs(self.io) < deadline) {
            if (!client.hasBufferedOrReadable()) {
                self.io.sleep(.fromMilliseconds(25), .awake) catch break;
                if (!client.hasBufferedOrReadable()) continue;
            }
            const raw = client.recvTextAlloc(self.a, ws_mod.nowMs(self.io) + 50) catch break;
            defer self.a.free(raw);
            var parsed = std.json.parseFromSlice(std.json.Value, self.a, raw, .{}) catch continue;
            defer parsed.deinit();
            if (parsed.value == .object) self.handleEvent(parsed.value.object);
        }
    }

    fn handleEvent(self: *Session, obj: std.json.ObjectMap) void {
        const method_v = obj.get("method") orelse return;
        if (method_v != .string) return;
        const method = method_v.string;
        const params_v = obj.get("params") orelse return;
        if (params_v != .object) return;
        const params = params_v.object;

        if (std.mem.eql(u8, method, "Runtime.consoleAPICalled")) {
            const level = if (params.get("type")) |t| (if (t == .string) t.string else "log") else "log";
            var msg: std.ArrayList(u8) = .empty;
            defer msg.deinit(self.a);
            if (params.get("args")) |args_v| {
                if (args_v == .array) {
                    for (args_v.array.items, 0..) |arg, idx| {
                        if (idx > 0) msg.append(self.a, ' ') catch {};
                        if (arg == .object) {
                            if (arg.object.get("value")) |val| {
                                switch (val) {
                                    .string => |s| msg.appendSlice(self.a, s) catch {},
                                    .integer => |n| msg.print(self.a, "{d}", .{n}) catch {},
                                    .float => |f| msg.print(self.a, "{d}", .{f}) catch {},
                                    .bool => |b| msg.appendSlice(self.a, if (b) "true" else "false") catch {},
                                    .null => msg.appendSlice(self.a, "null") catch {},
                                    else => {},
                                }
                            } else if (arg.object.get("description")) |desc| {
                                if (desc == .string) msg.appendSlice(self.a, desc.string) catch {};
                            }
                        }
                    }
                }
            }
            if (msg.items.len > 0) self.pushLog(.console, level, msg.items);
        } else if (std.mem.eql(u8, method, "Runtime.exceptionThrown")) {
            const details = if (params.get("exceptionDetails")) |d| (if (d == .object) d.object else return) else return;
            var text: []const u8 = "Uncaught exception";
            if (details.get("exception")) |ex| {
                if (ex == .object) {
                    if (ex.object.get("description")) |desc| {
                        if (desc == .string and desc.string.len > 0) text = desc.string;
                    }
                }
            }
            if (std.mem.eql(u8, text, "Uncaught exception")) {
                if (details.get("text")) |t| if (t == .string and t.string.len > 0) {
                    text = t.string;
                };
            }
            self.pushLog(.exception, "exception", text);
        } else if (std.mem.eql(u8, method, "Network.responseReceived")) {
            const resp = if (params.get("response")) |r| (if (r == .object) r.object else return) else return;
            const status_i: i64 = if (resp.get("status")) |sv| switch (sv) {
                .integer => sv.integer,
                .float => @intFromFloat(sv.float),
                else => 0,
            } else 0;
            if (status_i >= 400) {
                const url = if (resp.get("url")) |u| (if (u == .string) u.string else "") else "";
                const line = std.fmt.allocPrint(self.a, "HTTP {d} {s}", .{ status_i, url }) catch return;
                defer self.a.free(line);
                self.pushLog(.network, "http_error", line);
            }
        } else if (std.mem.eql(u8, method, "Network.loadingFailed")) {
            const err_text = if (params.get("errorText")) |e| (if (e == .string) e.string else "failed") else "failed";
            const req_type = if (params.get("type")) |t| (if (t == .string) t.string else "resource") else "resource";
            const line = std.fmt.allocPrint(self.a, "{s} load failed: {s}", .{ req_type, err_text }) catch return;
            defer self.a.free(line);
            self.pushLog(.network, "network_error", line);
        }
    }

    fn pushLog(self: *Session, kind: LogKind, level: []const u8, text: []const u8) void {
        if (self.logs.items.len >= max_log_entries) {
            var old = self.logs.orderedRemove(0);
            old.deinit(self.a);
        }
        const clipped = text[0..@min(text.len, 512)];
        const owned_level = self.a.dupe(u8, level) catch return;
        const owned_text = self.a.dupe(u8, clipped) catch {
            self.a.free(owned_level);
            return;
        };
        self.logs.append(self.a, .{
            .kind = kind,
            .level = owned_level,
            .text = owned_text,
        }) catch {
            self.a.free(owned_level);
            self.a.free(owned_text);
        };
    }

    pub fn updateMetadata(self: *Session, url: []const u8, title: []const u8) void {
        if (self.current_url.len > 0) self.a.free(self.current_url);
        if (self.current_title.len > 0) self.a.free(self.current_title);
        self.current_url = self.a.dupe(u8, url) catch &.{};
        self.current_title = self.a.dupe(u8, title) catch &.{};
    }

    pub fn errorCount(self: *const Session) usize {
        var n: usize = 0;
        for (self.logs.items) |entry| {
            if (entry.kind == .exception or entry.kind == .network or std.mem.eql(u8, entry.level, "error")) {
                n += 1;
            }
        }
        return n;
    }
};

fn extractPageWsPath(a: std.mem.Allocator, json_body: []const u8) !?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, a, json_body, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .array) return null;
    for (parsed.value.array.items) |item| {
        if (item != .object) continue;
        const kind = if (item.object.get("type")) |t| (if (t == .string) t.string else "") else "";
        if (!std.mem.eql(u8, kind, "page")) continue;
        if (item.object.get("webSocketDebuggerUrl")) |wsu| {
            if (wsu == .string) return try wsUrlToPathAlloc(a, wsu.string);
        }
    }
    return null;
}

fn extractSingleTargetWsPath(a: std.mem.Allocator, json_body: []const u8) !?[]u8 {
    const parsed = std.json.parseFromSlice(std.json.Value, a, json_body, .{}) catch return null;
    defer parsed.deinit();
    if (parsed.value != .object) return null;
    if (parsed.value.object.get("webSocketDebuggerUrl")) |wsu| {
        if (wsu == .string) return try wsUrlToPathAlloc(a, wsu.string);
    }
    return null;
}

fn wsUrlToPathAlloc(a: std.mem.Allocator, ws_url: []const u8) !?[]u8 {
    const scheme = "ws://";
    if (!std.mem.startsWith(u8, ws_url, scheme)) return null;
    const rest = ws_url[scheme.len..];
    const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
    return try a.dupe(u8, rest[slash..]);
}

pub fn findChromeExecutable(a: std.mem.Allocator, io: std.Io, env_override: ?[]const u8) !?[]u8 {
    if (env_override) |p| {
        if (p.len > 0 and isExecutableFile(io, p)) return try a.dupe(u8, p);
    }
    const candidates: []const []const u8 = switch (builtin.os.tag) {
        .macos => &.{
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
            "/Applications/Chromium.app/Contents/MacOS/Chromium",
            "/Applications/Brave Browser.app/Contents/MacOS/Brave Browser",
            "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
            "/Applications/Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
        },
        else => &.{
            "/usr/bin/google-chrome",
            "/usr/bin/google-chrome-stable",
            "/usr/bin/chromium",
            "/usr/bin/chromium-browser",
            "/usr/local/bin/chromium",
            "/snap/bin/chromium",
            "/usr/bin/brave-browser",
            "/usr/bin/microsoft-edge",
        },
    };
    for (candidates) |path| {
        if (isExecutableFile(io, path)) return try a.dupe(u8, path);
    }
    return null;
}

fn isExecutableFile(io: std.Io, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file and (st.permissions.toMode() & 0o111) != 0;
}

test "wsUrlToPathAlloc parses devtools page paths" {
    const a = std.testing.allocator;
    const p = (try wsUrlToPathAlloc(a, "ws://127.0.0.1:9222/devtools/page/ABC123")).?;
    defer a.free(p);
    try std.testing.expectEqualStrings("/devtools/page/ABC123", p);
}
