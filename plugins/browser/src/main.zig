//! Native Zig executable worker for the official `browser` Zpi plugin.
//! Pure-Zig Chrome DevTools Protocol (CDP) automation with zero Node.js or
//! Playwright dependencies. Supports interactive DOM snapshots (with compact
//! `eN` element refs), page interaction, multimodal screenshots, JS eval, and
//! console/network error telemetry.
const std = @import("std");
const protocol = @import("protocol");
const url_guard = @import("url_guard.zig");
const ws_mod = @import("ws.zig");
const cdp = @import("cdp.zig");

const hooks = [_][]const u8{"session_close"};

const snapshot_js =
    \\(function(rootSel, maxEls, maxChars) {
    \\  const root = rootSel ? document.querySelector(rootSel) : document.body;
    \\  if (!root) return JSON.stringify({ error: "Selector not found: " + rootSel });
    \\  document.querySelectorAll("[data-zpi-ref]").forEach(el => el.removeAttribute("data-zpi-ref"));
    \\  const sel = "a[href],button,input,textarea,select,[role=button],[role=link],[role=tab],[role=menuitem],[role=checkbox],[role=switch],[contenteditable=true]";
    \\  const nodes = Array.from(root.querySelectorAll(sel));
    \\  const items = [];
    \\  let idx = 1;
    \\  for (const el of nodes) {
    \\    if (items.length >= maxEls) break;
    \\    const style = window.getComputedStyle(el);
    \\    if (style.display === "none" || style.visibility === "hidden" || style.opacity === "0") continue;
    \\    const rect = el.getBoundingClientRect();
    \\    if (rect.width <= 0 && rect.height <= 0) continue;
    \\    const ref = "e" + (idx++);
    \\    el.setAttribute("data-zpi-ref", ref);
    \\    const tag = el.tagName.toLowerCase();
    \\    const role = el.getAttribute("role") || (tag === "a" ? "link" : tag === "input" ? ("input[" + (el.type || "text") + "]") : tag);
    \\    const label = (el.getAttribute("aria-label") || el.innerText || el.getAttribute("placeholder") || el.getAttribute("title") || el.value || "").replace(/\s+/g, " ").trim().slice(0, 80);
    \\    let line = "[" + ref + "] " + role;
    \\    if (label) line += " \"" + label + "\"";
    \\    if (tag === "a" && el.getAttribute("href")) line += " -> " + el.getAttribute("href").slice(0, 80);
    \\    if (tag === "input" && el.value && el.type !== "password") line += " val=\"" + String(el.value).slice(0, 40) + "\"";
    \\    if (el.disabled) line += " (disabled)";
    \\    items.push(line);
    \\  }
    \\  const headings = Array.from(root.querySelectorAll("h1,h2,h3")).map(h => h.tagName.toLowerCase() + ": " + (h.innerText || "").replace(/\s+/g, " ").trim().slice(0, 100)).filter(Boolean).slice(0, 16);
    \\  const text = (root.innerText || "").replace(/[ \t]+/g, " ").replace(/\n{3,}/g, "\n\n").trim().slice(0, maxChars);
    \\  return JSON.stringify({
    \\    url: location.href,
    \\    title: document.title || "",
    \\    interactive: items,
    \\    headings: headings,
    \\    text: text
    \\  });
    \\})
;

fn handleSetup(io: std.Io, a: std.mem.Allocator, id: i64) !void {
    const open_schema = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"type":"object","properties":{"url":{"type":"string","description":"http(s) URL to open (localhost/127.0.0.1 and public URLs allowed)"},"width":{"type":"integer","minimum":320,"maximum":3840,"description":"Viewport width in CSS pixels (default 1280)"},"height":{"type":"integer","minimum":240,"maximum":2160,"description":"Viewport height in CSS pixels (default 800)"},"waitMs":{"type":"integer","minimum":0,"maximum":10000,"description":"Extra settle wait after load in ms (default 400)"},"cdpPort":{"type":"integer","minimum":1,"maximum":65535,"description":"Optional loopback CDP port to attach to an existing Chrome instance instead of launching headless Chrome"}},"required":["url"],"additionalProperties":false}
    , .{});
    const snap_schema = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"type":"object","properties":{"selector":{"type":"string","description":"Optional CSS selector to scope snapshot"},"maxElements":{"type":"integer","minimum":1,"maximum":200,"description":"Maximum interactive elements to list (default 80)"},"maxTextChars":{"type":"integer","minimum":200,"maximum":20000,"description":"Maximum visible text characters (default 6000)"}},"additionalProperties":false}
    , .{});
    const act_schema = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"type":"object","properties":{"action":{"type":"string","enum":["click","fill","type","press","select","scroll","wait","back","reload"],"description":"Browser action to perform"},"target":{"type":"string","description":"Snapshot ref (e.g. e3) or CSS selector for click/fill/type/select/press"},"value":{"type":"string","description":"Text value for fill/type/select, key name for press (e.g. Enter), or pixel delta for scroll (default 500)"},"waitMs":{"type":"integer","minimum":0,"maximum":10000,"description":"Post-action settle wait in ms (default 300)"}},"required":["action"],"additionalProperties":false}
    , .{});
    const shot_schema = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"type":"object","properties":{"fullPage":{"type":"boolean","description":"Capture full scrollable page instead of viewport (default false)"},"format":{"type":"string","enum":["png","jpeg"],"description":"Image format (default png; auto-falls back to jpeg if >1.8 MiB)"},"quality":{"type":"integer","minimum":10,"maximum":100,"description":"JPEG quality (default 80)"},"path":{"type":"string","description":"Optional destination path for saving the screenshot file"}},"additionalProperties":false}
    , .{});
    const logs_schema = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"type":"object","properties":{"kind":{"type":"string","enum":["all","errors","console","network"],"description":"Filter log entries (default all)"},"clear":{"type":"boolean","description":"Clear buffered logs after reading (default false)"}},"additionalProperties":false}
    , .{});
    const eval_schema = try std.json.parseFromSliceLeaky(std.json.Value, a,
        \\{"type":"object","properties":{"expression":{"type":"string","description":"JavaScript expression or async IIFE to evaluate in the active page"}},"required":["expression"],"additionalProperties":false}
    , .{});

    try protocol.sendOk(io, a, id, .{
        .tools = .{
            .{
                .name = "open",
                .description = "Open an http(s) URL in headless Chrome (or an attached CDP session), wait for load, and report title, URL, and console/network errors.",
                .parameters = open_schema,
            },
            .{
                .name = "snapshot",
                .description = "Capture a compact DOM interactive outline with short refs ([e1], [e2], ...) and visible page text for low-token browser inspection.",
                .parameters = snap_schema,
            },
            .{
                .name = "act",
                .description = "Interact with the active page (click, fill, type, press, select, scroll, wait, back, reload) using snapshot refs (e1) or CSS selectors.",
                .parameters = act_schema,
            },
            .{
                .name = "screenshot",
                .description = "Take a viewport or full-page screenshot, save it to disk, and return it inline as a multimodal image for visual UI inspection.",
                .parameters = shot_schema,
            },
            .{
                .name = "logs",
                .description = "Inspect buffered browser console logs, uncaught JS exceptions, and failed network requests (HTTP 4xx/5xx or load failures).",
                .parameters = logs_schema,
            },
            .{
                .name = "eval",
                .description = "Evaluate a JavaScript expression in the active page context (supports Promises) and return the serialized result.",
                .parameters = eval_schema,
            },
        },
        .commands = .{
            .{ .name = "status", .description = "Show zpi-browser status, detected Chrome executable, active page, and error count" },
            .{ .name = "close", .description = "Close the active headless browser instance and clean up its temp profile" },
        },
        .hooks = hooks,
    });
}

fn evalStringAlloc(session: *cdp.Session, a: std.mem.Allocator, expr: []const u8, timeout_ms: i64) ![]u8 {
    const parsed = try session.callAlloc(a, "Runtime.evaluate", .{
        .expression = expr,
        .returnByValue = true,
        .awaitPromise = true,
    }, timeout_ms);
    defer parsed.deinit();

    const res_v = parsed.value.object.get("result") orelse return error.CdpBadResponse;
    if (res_v != .object) return error.CdpBadResponse;
    if (res_v.object.get("exceptionDetails")) |ex| {
        if (ex == .object) {
            if (ex.object.get("exception")) |inner| {
                if (inner == .object) {
                    if (inner.object.get("description")) |d| if (d == .string) return try std.fmt.allocPrint(a, "JS Error: {s}", .{d.string});
                }
            }
            if (ex.object.get("text")) |t| if (t == .string) return try std.fmt.allocPrint(a, "JS Error: {s}", .{t.string});
        }
        return try a.dupe(u8, "JS Error: evaluation threw an exception");
    }
    const obj_v = res_v.object.get("result") orelse return try a.dupe(u8, "undefined");
    if (obj_v != .object) return try a.dupe(u8, "undefined");
    if (obj_v.object.get("value")) |val| {
        return switch (val) {
            .string => |s| try a.dupe(u8, s),
            .null => try a.dupe(u8, "null"),
            .bool => |b| try a.dupe(u8, if (b) "true" else "false"),
            .integer => |n| try std.fmt.allocPrint(a, "{d}", .{n}),
            .float => |f| try std.fmt.allocPrint(a, "{d}", .{f}),
            else => try std.json.Stringify.valueAlloc(a, val, .{}),
        };
    }
    if (obj_v.object.get("description")) |d| if (d == .string) return try a.dupe(u8, d.string);
    if (obj_v.object.get("type")) |t| if (t == .string) return try a.dupe(u8, t.string);
    return try a.dupe(u8, "undefined");
}

fn fetchPageMeta(session: *cdp.Session, a: std.mem.Allocator) !struct { url: []u8, title: []u8 } {
    const raw = try evalStringAlloc(session, a, "JSON.stringify({url: location.href, title: document.title || ''})", 4000);
    defer a.free(raw);
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch {
        return .{ .url = try a.dupe(u8, ""), .title = try a.dupe(u8, "") };
    };
    defer parsed.deinit();
    const url = if (parsed.value == .object) (protocol.getString(parsed.value.object, "url") orelse "") else "";
    const title = if (parsed.value == .object) (protocol.getString(parsed.value.object, "title") orelse "") else "";
    session.updateMetadata(url, title);
    return .{ .url = try a.dupe(u8, url), .title = try a.dupe(u8, title) };
}

fn waitForDocumentReady(session: *cdp.Session, a: std.mem.Allocator, timeout_ms: i64) void {
    const deadline = ws_mod.nowMs(session.io) + timeout_ms;
    while (ws_mod.nowMs(session.io) < deadline) {
        const state = evalStringAlloc(session, a, "document.readyState", 2000) catch {
            session.io.sleep(.fromMilliseconds(100), .awake) catch break;
            continue;
        };
        defer a.free(state);
        if (std.mem.eql(u8, state, "complete") or std.mem.eql(u8, state, "interactive")) break;
        session.io.sleep(.fromMilliseconds(80), .awake) catch break;
    }
}

fn isSnapshotRef(target: []const u8) bool {
    if (target.len < 2 or target[0] != 'e') return false;
    for (target[1..]) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn handleOpen(session: *cdp.Session, io: std.Io, a: std.mem.Allocator, id: i64, args: std.json.ObjectMap, env_chrome: ?[]const u8, env_port: ?u16) !void {
    const raw_url = protocol.getString(args, "url") orelse return protocol.sendError(io, a, id, "HANDLER_FAILED", "missing url");
    const url = url_guard.validateNavigationUrl(raw_url) catch |err| {
        const msg = try std.fmt.allocPrint(a, "Navigation blocked ({s}): {s}", .{ @errorName(err), raw_url });
        return protocol.sendOk(io, a, id, .{ .text = msg });
    };

    const width: i64 = @max(320, @min(protocol.getInt(args, "width") orelse 1280, 3840));
    const height: i64 = @max(240, @min(protocol.getInt(args, "height") orelse 800, 2160));
    const wait_ms: i64 = @max(0, @min(protocol.getInt(args, "waitMs") orelse 400, 10000));
    const explicit_port: ?u16 = if (protocol.getInt(args, "cdpPort")) |p|
        if (p >= 1 and p <= 65535) @intCast(p) else null
    else
        env_port;

    session.ensureConnected(explicit_port, env_chrome) catch |err| {
        const msg = switch (err) {
            error.ChromeNotFound => "No Chrome/Chromium executable found. Install Chrome/Chromium or set ZPI_BROWSER_PATH=/path/to/chrome (or pass cdpPort).",
            error.ChromeStartupTimeout => "Headless Chrome timed out starting DevToolsActivePort. Ensure sandbox allows launching Chrome or pass cdpPort for an existing browser.",
            else => try std.fmt.allocPrint(a, "Failed to connect to browser: {s}", .{@errorName(err)}),
        };
        return protocol.sendError(io, a, id, "HANDLER_FAILED", msg);
    };

    try session.callDiscard("Emulation.setDeviceMetricsOverride", .{
        .width = width,
        .height = height,
        .deviceScaleFactor = 1,
        .mobile = false,
    }, 5000);

    session.clearLogs();
    const nav_res = try session.callAlloc(a, "Page.navigate", .{ .url = url }, 15000);
    defer nav_res.deinit();
    if (nav_res.value.object.get("result")) |r| {
        if (r == .object) {
            if (protocol.getString(r.object, "errorText")) |err_text| {
                if (err_text.len > 0) {
                    const msg = try std.fmt.allocPrint(a, "Navigation failed for {s}: {s}", .{ url, err_text });
                    return protocol.sendOk(io, a, id, .{ .text = msg });
                }
            }
        }
    }

    waitForDocumentReady(session, a, 10000);
    if (wait_ms > 0) session.pumpEvents(wait_ms);

    const meta = try fetchPageMeta(session, a);
    const errs = session.errorCount();
    const out = try std.fmt.allocPrint(
        a,
        "Opened {s}\nTitle: {s}\nViewport: {d}x{d} · CDP port: {d} · Errors/Warnings: {d} ({d} buffered logs)\nNext: call zpi_browser__snapshot to inspect elements or zpi_browser__screenshot to view the page.",
        .{ if (meta.url.len > 0) meta.url else url, if (meta.title.len > 0) meta.title else "(untitled)", width, height, session.port, errs, session.logs.items.len },
    );
    try protocol.sendOk(io, a, id, .{ .text = out });
}

fn handleSnapshot(session: *cdp.Session, io: std.Io, a: std.mem.Allocator, id: i64, args: std.json.ObjectMap) !void {
    if (!session.isConnected()) {
        return protocol.sendError(io, a, id, "HANDLER_FAILED", "No active browser page. Call zpi_browser__open first.");
    }
    const sel_opt = protocol.getString(args, "selector");
    const max_els = @max(1, @min(protocol.getInt(args, "maxElements") orelse 80, 200));
    const max_chars = @max(200, @min(protocol.getInt(args, "maxTextChars") orelse 6000, 20000));

    const sel_json = if (sel_opt) |s| try std.json.Stringify.valueAlloc(a, s, .{}) else try a.dupe(u8, "null");
    const expr = try std.fmt.allocPrint(a, "{s}({s}, {d}, {d})", .{ snapshot_js, sel_json, max_els, max_chars });

    session.pumpEvents(100);
    const raw = try evalStringAlloc(session, a, expr, 10000);
    const parsed = std.json.parseFromSlice(std.json.Value, a, raw, .{}) catch {
        return protocol.sendOk(io, a, id, .{ .text = raw });
    };
    defer parsed.deinit();
    if (parsed.value != .object) return protocol.sendOk(io, a, id, .{ .text = raw });
    const obj = parsed.value.object;
    if (protocol.getString(obj, "error")) |e| {
        return protocol.sendOk(io, a, id, .{ .text = e });
    }

    const url = protocol.getString(obj, "url") orelse "";
    const title = protocol.getString(obj, "title") orelse "";
    session.updateMetadata(url, title);

    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Page: {s}\nURL: {s}\n", .{ if (title.len > 0) title else "(untitled)", url });

    if (obj.get("headings")) |hv| {
        if (hv == .array and hv.array.items.len > 0) {
            try out.appendSlice(a, "\nHeadings:\n");
            for (hv.array.items) |h| {
                if (h == .string) try out.print(a, "  {s}\n", .{h.string});
            }
        }
    }
    if (obj.get("interactive")) |iv| {
        if (iv == .array) {
            try out.print(a, "\nInteractive elements ({d}):\n", .{iv.array.items.len});
            for (iv.array.items) |item| {
                if (item == .string) try out.print(a, "  {s}\n", .{item.string});
            }
        }
    }
    if (protocol.getString(obj, "text")) |txt| {
        if (txt.len > 0) {
            try out.appendSlice(a, "\nVisible text:\n");
            try out.appendSlice(a, txt);
            try out.append(a, '\n');
        }
    }
    const capped = out.items[0..@min(out.items.len, 48 * 1024)];
    try protocol.sendOk(io, a, id, .{ .text = capped });
}

fn handleAct(session: *cdp.Session, io: std.Io, a: std.mem.Allocator, id: i64, args: std.json.ObjectMap) !void {
    if (!session.isConnected()) {
        return protocol.sendError(io, a, id, "HANDLER_FAILED", "No active browser page. Call zpi_browser__open first.");
    }
    const action = protocol.getString(args, "action") orelse return protocol.sendError(io, a, id, "HANDLER_FAILED", "missing action");
    const target_opt = protocol.getString(args, "target");
    const value_opt = protocol.getString(args, "value");
    const wait_ms = @max(0, @min(protocol.getInt(args, "waitMs") orelse 300, 10000));

    var status_msg: []u8 = undefined;
    if (std.mem.eql(u8, action, "wait")) {
        const delay = if (value_opt) |v| (std.fmt.parseInt(i64, v, 10) catch wait_ms) else wait_ms;
        const clamped = @max(50, @min(delay, 10000));
        session.pumpEvents(clamped);
        status_msg = try std.fmt.allocPrint(a, "Waited {d}ms.", .{clamped});
    } else if (std.mem.eql(u8, action, "reload")) {
        try session.callDiscard("Page.reload", cdp.EmptyParams{}, 10000);
        waitForDocumentReady(session, a, 8000);
        if (wait_ms > 0) session.pumpEvents(wait_ms);
        status_msg = try a.dupe(u8, "Reloaded page.");
    } else if (std.mem.eql(u8, action, "back")) {
        _ = try evalStringAlloc(session, a, "history.back(); 'ok'", 4000);
        if (wait_ms > 0) session.pumpEvents(wait_ms);
        status_msg = try a.dupe(u8, "Navigated back.");
    } else if (std.mem.eql(u8, action, "scroll")) {
        const delta = if (value_opt) |v| (std.fmt.parseInt(i64, v, 10) catch 500) else 500;
        const expr = try std.fmt.allocPrint(a, "window.scrollBy(0, {d}); JSON.stringify({{y: Math.round(window.scrollY), max: document.documentElement.scrollHeight}})", .{delta});
        const pos = try evalStringAlloc(session, a, expr, 4000);
        if (wait_ms > 0) session.pumpEvents(wait_ms);
        status_msg = try std.fmt.allocPrint(a, "Scrolled by {d}px ({s}).", .{ delta, pos });
    } else {
        const raw_target = target_opt orelse return protocol.sendError(io, a, id, "HANDLER_FAILED", "action requires target (e.g. e1 or CSS selector)");
        const selector = if (isSnapshotRef(raw_target))
            try std.fmt.allocPrint(a, "[data-zpi-ref=\"{s}\"]", .{raw_target})
        else
            try a.dupe(u8, raw_target);
        const sel_json = try std.json.Stringify.valueAlloc(a, selector, .{});
        const val_json = try std.json.Stringify.valueAlloc(a, value_opt orelse "", .{});
        const act_json = try std.json.Stringify.valueAlloc(a, action, .{});

        const expr = try std.fmt.allocPrint(a,
            \\(function(sel, act, val) {{
            \\  const el = document.querySelector(sel);
            \\  if (!el) return "Element not found: " + sel;
            \\  el.scrollIntoView({{ block: "center", inline: "center" }});
            \\  el.focus();
            \\  if (act === "click") {{
            \\    el.click();
            \\    return "Clicked " + sel;
            \\  }} else if (act === "fill" || act === "type") {{
            \\    const proto = Object.getPrototypeOf(el);
            \\    const desc = proto && Object.getOwnPropertyDescriptor(proto, "value");
            \\    const next = act === "type" ? ((el.value || "") + val) : val;
            \\    if (desc && desc.set) desc.set.call(el, next);
            \\    else if (el.isContentEditable) el.textContent = next;
            \\    else el.value = next;
            \\    el.dispatchEvent(new Event("input", {{ bubbles: true }}));
            \\    el.dispatchEvent(new Event("change", {{ bubbles: true }}));
            \\    return (act === "fill" ? "Filled " : "Typed into ") + sel;
            \\  }} else if (act === "select") {{
            \\    el.value = val;
            \\    el.dispatchEvent(new Event("input", {{ bubbles: true }}));
            \\    el.dispatchEvent(new Event("change", {{ bubbles: true }}));
            \\    return "Selected \"" + val + "\" on " + sel;
            \\  }} else if (act === "press") {{
            \\    const key = val || "Enter";
            \\    el.dispatchEvent(new KeyboardEvent("keydown", {{ key, bubbles: true, cancelable: true }}));
            \\    el.dispatchEvent(new KeyboardEvent("keypress", {{ key, bubbles: true, cancelable: true }}));
            \\    el.dispatchEvent(new KeyboardEvent("keyup", {{ key, bubbles: true, cancelable: true }}));
            \\    if (key === "Enter" && el.form) el.form.requestSubmit ? el.form.requestSubmit() : el.form.submit();
            \\    return "Pressed " + key + " on " + sel;
            \\  }}
            \\  return "Unsupported action: " + act;
            \\}})({s}, {s}, {s})
        , .{ sel_json, act_json, val_json });

        status_msg = try evalStringAlloc(session, a, expr, 8000);
        if (wait_ms > 0) session.pumpEvents(wait_ms);
    }

    const meta = try fetchPageMeta(session, a);
    const out = try std.fmt.allocPrint(
        a,
        "{s}\nURL: {s}\nTitle: {s}\nErrors: {d}",
        .{ status_msg, meta.url, if (meta.title.len > 0) meta.title else "(untitled)", session.errorCount() },
    );
    try protocol.sendOk(io, a, id, .{ .text = out });
}

fn handleScreenshot(session: *cdp.Session, io: std.Io, a: std.mem.Allocator, id: i64, args: std.json.ObjectMap, cwd: []const u8) !void {
    if (!session.isConnected()) {
        return protocol.sendError(io, a, id, "HANDLER_FAILED", "No active browser page. Call zpi_browser__open first.");
    }
    const full_page = protocol.getBool(args, "fullPage") orelse false;
    var fmt: []const u8 = protocol.getString(args, "format") orelse "png";
    const quality: i64 = @max(10, @min(protocol.getInt(args, "quality") orelse 80, 100));

    var b64_data: []u8 = try captureShotB64(session, a, fmt, quality, full_page);
    var dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64_data) catch return error.InvalidScreenshot;

    // Auto-fallback from PNG to JPEG if screenshot exceeds 1.8 MiB (Zpi multimodal cap is 2 MiB).
    if (dec_len > 1800 * 1024 and std.mem.eql(u8, fmt, "png")) {
        fmt = "jpeg";
        b64_data = try captureShotB64(session, a, fmt, quality, full_page);
        dec_len = std.base64.standard.Decoder.calcSizeForSlice(b64_data) catch return error.InvalidScreenshot;
    }

    const mime = if (std.mem.eql(u8, fmt, "jpeg")) "image/jpeg" else "image/png";
    const ext = if (std.mem.eql(u8, fmt, "jpeg")) "jpg" else "png";

    const raw_bytes = try a.alloc(u8, dec_len);
    std.base64.standard.Decoder.decode(raw_bytes, b64_data) catch return error.InvalidScreenshot;

    const save_path: []u8 = if (protocol.getString(args, "path")) |custom| blk: {
        if (std.fs.path.isAbsolute(custom)) break :blk try a.dupe(u8, custom);
        break :blk try std.fs.path.join(a, &.{ if (cwd.len > 0) cwd else ".", custom });
    } else blk: {
        var r: [6]u8 = undefined;
        io.random(&r);
        break :blk try std.fmt.allocPrint(a, "/tmp/zpi-browser-{x}.{s}", .{ r, ext });
    };

    if (std.fs.path.dirname(save_path)) |parent| {
        std.Io.Dir.cwd().createDirPath(io, parent) catch {};
    }
    std.Io.Dir.cwd().writeFile(io, .{ .sub_path = save_path, .data = raw_bytes }) catch {};

    const meta = try fetchPageMeta(session, a);
    const summary = try std.fmt.allocPrint(
        a,
        "Captured {s} screenshot ({s}, {d} bytes) saved to {s}\nURL: {s}\nTitle: {s}",
        .{ if (full_page) "full-page" else "viewport", mime, raw_bytes.len, save_path, meta.url, if (meta.title.len > 0) meta.title else "(untitled)" },
    );

    if (raw_bytes.len <= 2 * 1024 * 1024) {
        try protocol.sendOk(io, a, id, .{
            .text = summary,
            .images = .{.{
                .mimeType = mime,
                .data = b64_data,
            }},
        });
    } else {
        try protocol.sendOk(io, a, id, .{ .text = summary });
    }
}

fn captureShotB64(session: *cdp.Session, a: std.mem.Allocator, fmt: []const u8, quality: i64, full_page: bool) ![]u8 {
    const parsed = if (full_page) blk: {
        if (std.mem.eql(u8, fmt, "jpeg")) {
            break :blk try session.callAlloc(a, "Page.captureScreenshot", .{
                .format = "jpeg",
                .quality = quality,
                .captureBeyondViewport = true,
            }, 15000);
        }
        break :blk try session.callAlloc(a, "Page.captureScreenshot", .{
            .format = "png",
            .captureBeyondViewport = true,
        }, 15000);
    } else blk: {
        if (std.mem.eql(u8, fmt, "jpeg")) {
            break :blk try session.callAlloc(a, "Page.captureScreenshot", .{
                .format = "jpeg",
                .quality = quality,
            }, 15000);
        }
        break :blk try session.callAlloc(a, "Page.captureScreenshot", .{
            .format = "png",
        }, 15000);
    };
    defer parsed.deinit();
    const res = parsed.value.object.get("result") orelse return error.CdpBadResponse;
    if (res != .object) return error.CdpBadResponse;
    const data = protocol.getString(res.object, "data") orelse return error.CdpBadResponse;
    return try a.dupe(u8, data);
}

fn handleLogs(session: *cdp.Session, io: std.Io, a: std.mem.Allocator, id: i64, args: std.json.ObjectMap) !void {
    const kind = protocol.getString(args, "kind") orelse "all";
    const clear = protocol.getBool(args, "clear") orelse false;
    if (session.isConnected()) session.pumpEvents(120);

    var out: std.ArrayList(u8) = .empty;
    var matched: usize = 0;
    for (session.logs.items) |entry| {
        const include = if (std.mem.eql(u8, kind, "all"))
            true
        else if (std.mem.eql(u8, kind, "console"))
            entry.kind == .console or entry.kind == .exception
        else if (std.mem.eql(u8, kind, "network"))
            entry.kind == .network
        else if (std.mem.eql(u8, kind, "errors"))
            entry.kind == .exception or entry.kind == .network or std.mem.eql(u8, entry.level, "error")
        else
            true;
        if (!include) continue;
        try out.print(a, "[{s}:{s}] {s}\n", .{ @tagName(entry.kind), entry.level, entry.text });
        matched += 1;
    }
    if (clear) session.clearLogs();
    if (matched == 0) {
        try protocol.sendOk(io, a, id, .{ .text = "No matching browser logs buffered." });
    } else {
        try protocol.sendOk(io, a, id, .{ .text = out.items[0..@min(out.items.len, 48 * 1024)] });
    }
}

fn handleEval(session: *cdp.Session, io: std.Io, a: std.mem.Allocator, id: i64, args: std.json.ObjectMap) !void {
    if (!session.isConnected()) {
        return protocol.sendError(io, a, id, "HANDLER_FAILED", "No active browser page. Call zpi_browser__open first.");
    }
    const expr = protocol.getString(args, "expression") orelse return protocol.sendError(io, a, id, "HANDLER_FAILED", "missing expression");
    const result = try evalStringAlloc(session, a, expr, 10000);
    session.pumpEvents(80);
    const capped = result[0..@min(result.len, 48 * 1024)];
    try protocol.sendOk(io, a, id, .{ .text = capped });
}

fn handleCommand(session: *cdp.Session, io: std.Io, a: std.mem.Allocator, id: i64, payload: std.json.ObjectMap, env_chrome: ?[]const u8) !void {
    const name = protocol.getString(payload, "name") orelse return protocol.sendError(io, a, id, "HANDLER_FAILED", "missing command name");
    if (std.mem.eql(u8, name, "status")) {
        const detected = if (session.chrome_path) |p|
            try a.dupe(u8, p)
        else
            (cdp.findChromeExecutable(a, io, env_chrome) catch null) orelse try a.dupe(u8, "(not found — set ZPI_BROWSER_PATH or pass cdpPort)");
        const out = try std.fmt.allocPrint(
            a,
            "zpi-browser (Pure-Zig CDP worker)\n  Chrome: {s}\n  State: {s} (port {d})\n  URL: {s}\n  Buffered logs: {d} ({d} errors/failures)\n  Tools: zpi_browser__open, snapshot, act, screenshot, logs, eval",
            .{
                detected,
                if (session.isConnected()) "connected" else "idle",
                session.port,
                if (session.current_url.len > 0) session.current_url else "(none)",
                session.logs.items.len,
                session.errorCount(),
            },
        );
        return protocol.sendOk(io, a, id, .{ .text = out });
    }
    if (std.mem.eql(u8, name, "close")) {
        session.close();
        session.clearLogs();
        return protocol.sendOk(io, a, id, .{ .text = "Closed zpi-browser session and cleaned up temporary profile." });
    }
    return protocol.sendError(io, a, id, "HANDLER_FAILED", "unknown command");
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or !std.mem.eql(u8, args[1], "--worker")) return error.InvalidArguments;
    const plugin_id = args[2];

    const env_chrome: ?[]const u8 = init.environ_map.get("ZPI_BROWSER_PATH");
    const env_port: ?u16 = if (init.environ_map.get("ZPI_BROWSER_CDP_PORT")) |ps|
        std.fmt.parseInt(u16, ps, 10) catch null
    else
        null;

    var browser = cdp.Session.init(a, io);
    defer browser.deinit();

    try protocol.sendHello(io, a, plugin_id);

    var in_buf: [256 * 1024]u8 = undefined;
    var reader = std.Io.File.stdin().readerStreaming(io, &in_buf);

    const ack_line = (try protocol.readLineAlloc(&reader, a)) orelse return;
    defer a.free(ack_line);
    try protocol.parseHandshakeAck(a, ack_line);

    while (try protocol.readLineAlloc(&reader, a)) |line| {
        defer a.free(line);
        if (line.len == 0) continue;

        var arena = std.heap.ArenaAllocator.init(a);
        defer arena.deinit();
        const req_a = arena.allocator();

        const req = (try protocol.parseRequestLeaky(req_a, line)) orelse continue;

        if (std.mem.eql(u8, req.op, "setup")) {
            try handleSetup(io, req_a, req.id);
        } else if (std.mem.eql(u8, req.op, "session_open")) {
            try protocol.sendOk(io, req_a, req.id, null);
        } else if (std.mem.eql(u8, req.op, "session_close")) {
            browser.close();
            browser.clearLogs();
            try protocol.sendOk(io, req_a, req.id, null);
        } else if (std.mem.eql(u8, req.op, "tool_execute")) {
            const tool_name = protocol.getString(req.payload, "name") orelse {
                try protocol.sendError(io, req_a, req.id, "HANDLER_FAILED", "missing tool name");
                continue;
            };
            const tool_args = protocol.getObject(req.payload, "arguments") orelse std.json.ObjectMap.empty;
            const sess = protocol.extractSession(req.payload);
            const outcome = blk: {
                if (std.mem.eql(u8, tool_name, "open")) {
                    break :blk handleOpen(&browser, io, req_a, req.id, tool_args, env_chrome, env_port);
                } else if (std.mem.eql(u8, tool_name, "snapshot")) {
                    break :blk handleSnapshot(&browser, io, req_a, req.id, tool_args);
                } else if (std.mem.eql(u8, tool_name, "act")) {
                    break :blk handleAct(&browser, io, req_a, req.id, tool_args);
                } else if (std.mem.eql(u8, tool_name, "screenshot")) {
                    break :blk handleScreenshot(&browser, io, req_a, req.id, tool_args, sess.cwd);
                } else if (std.mem.eql(u8, tool_name, "logs")) {
                    break :blk handleLogs(&browser, io, req_a, req.id, tool_args);
                } else if (std.mem.eql(u8, tool_name, "eval")) {
                    break :blk handleEval(&browser, io, req_a, req.id, tool_args);
                } else {
                    try protocol.sendError(io, req_a, req.id, "HANDLER_FAILED", "unknown tool");
                    break :blk {};
                }
            };
            outcome catch |err| {
                const emsg = try std.fmt.allocPrint(req_a, "browser tool failed: {s}", .{@errorName(err)});
                try protocol.sendError(io, req_a, req.id, "HANDLER_FAILED", emsg);
            };
        } else if (std.mem.eql(u8, req.op, "command_execute")) {
            try handleCommand(&browser, io, req_a, req.id, req.payload, env_chrome);
        } else if (std.mem.eql(u8, req.op, "dispose")) {
            browser.close();
            try protocol.sendOk(io, req_a, req.id, null);
            return;
        } else {
            try protocol.sendOk(io, req_a, req.id, null);
        }
    }
}

test {
    _ = url_guard;
    _ = ws_mod;
    _ = cdp;
}

test "isSnapshotRef distinguishes compact eN refs from CSS selectors" {
    try std.testing.expect(isSnapshotRef("e1"));
    try std.testing.expect(isSnapshotRef("e42"));
    try std.testing.expect(!isSnapshotRef("e"));
    try std.testing.expect(!isSnapshotRef("em"));
    try std.testing.expect(!isSnapshotRef("#submit"));
    try std.testing.expect(!isSnapshotRef("button.primary"));
}
