//! Native Zig executable worker for the official `render` Zpi plugin.
//! Renders LaTeX math (2D Unicode typography), Mermaid diagrams (flowchart,
//! sequenceDiagram, stateDiagram, pie), and syntax-highlighted code cards.
const std = @import("std");
const protocol = @import("protocol");
const palette = @import("palette.zig");
const latex = @import("latex.zig");
const mermaid = @import("mermaid.zig");
const code = @import("code.zig");

const hooks = [_][]const u8{"render_block"};

fn handleSetup(io: std.Io, a: std.mem.Allocator, id: i64) !void {
    const no_tools: [0]struct { name: []const u8 } = .{};
    try protocol.sendOk(io, a, id, .{
        .tools = no_tools,
        .commands = .{
            .{ .name = "status", .description = "Show supported zpi-render block types, diagrams, and languages" },
            .{ .name = "demo", .description = "Preview LaTeX math, Mermaid flowchart, and syntax highlighting" },
        },
        .hooks = hooks,
    });
}

fn handleRenderBlock(io: std.Io, a: std.mem.Allocator, id: i64, payload: std.json.ObjectMap) !void {
    const kind = protocol.getString(payload, "kind") orelse return protocol.sendOk(io, a, id, null);
    const lang = protocol.getString(payload, "lang") orelse "";
    const content = protocol.getString(payload, "content") orelse return protocol.sendOk(io, a, id, null);
    const width_i = protocol.getInt(payload, "width") orelse 80;
    const width: usize = @intCast(@max(20, @min(width_i, 240)));
    const color_mode = palette.ColorMode.parse(protocol.getString(payload, "colorMode") orelse "none");
    const theme_preset = palette.ThemePreset.parse(protocol.getString(payload, "theme") orelse "amber");
    const pal = palette.Palette.init(color_mode, theme_preset);

    const rendered: ?[]u8 = if (std.mem.eql(u8, kind, "latex"))
        try latex.renderAlloc(a, pal, content, width)
    else if (std.mem.eql(u8, kind, "mermaid"))
        try mermaid.renderAlloc(a, pal, content, width)
    else if (std.mem.eql(u8, kind, "code"))
        try code.renderAlloc(a, pal, lang, content, width)
    else
        null;

    if (rendered) |text| {
        if (text.len > 0) {
            try protocol.sendOk(io, a, id, .{ .text = text });
            return;
        }
    }
    try protocol.sendOk(io, a, id, null);
}

fn handleCommand(io: std.Io, a: std.mem.Allocator, id: i64, payload: std.json.ObjectMap) !void {
    const name = protocol.getString(payload, "name") orelse return protocol.sendError(io, a, id, "HANDLER_FAILED", "missing command name");
    if (std.mem.eql(u8, name, "status")) {
        return protocol.sendOk(io, a, id, .{
            .text = "zpi-render active (hook: render_block)\n" ++
                "  • LaTeX math: $$...$$, ```latex / ```math / ```tex (2D fractions, roots, sums, integrals, Greek, matrices)\n" ++
                "  • Mermaid: flowchart/graph (TD/LR), sequenceDiagram, stateDiagram, pie\n" ++
                "  • Code cards: 30+ languages with line numbers & Zpi theme presets (amber/default/nord/catppuccin)",
        });
    }
    if (std.mem.eql(u8, name, "demo")) {
        const pal = palette.Palette.init(.none, .amber);
        const math_demo = try latex.renderAlloc(a, pal, "x = \\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}", 76);
        const flow_demo = (try mermaid.renderAlloc(a, pal, "flowchart TD\n  Prompt[User Prompt] -->|context| Agent{Zpi Agent}\n  Agent -->|edit| Repo[(Workspace)]", 76)) orelse "";
        const out = try std.fmt.allocPrint(a, "LaTeX Preview:\n{s}\n\nMermaid Preview:\n{s}", .{ math_demo, flow_demo });
        return protocol.sendOk(io, a, id, .{ .text = out });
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

    var in_buf: [128 * 1024]u8 = undefined;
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
        } else if (std.mem.eql(u8, req.op, "render_block")) {
            handleRenderBlock(io, aa, req.id, req.payload) catch {
                try protocol.sendOk(io, aa, req.id, null);
            };
        } else if (std.mem.eql(u8, req.op, "command_execute")) {
            handleCommand(io, aa, req.id, req.payload) catch {
                try protocol.sendError(io, aa, req.id, "HANDLER_FAILED", "command execution failed");
            };
        } else if (std.mem.eql(u8, req.op, "dispose")) {
            try protocol.sendOk(io, aa, req.id, null);
            return;
        } else {
            try protocol.sendOk(io, aa, req.id, null);
        }
    }
}

test {
    _ = palette;
    _ = latex;
    _ = mermaid;
    _ = code;
}
