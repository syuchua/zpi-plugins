//! Terminal Mermaid diagram renderer (`flowchart`/`graph`, `sequenceDiagram`,
//! `stateDiagram`, and `pie`) using Unicode box-drawing and themed ANSI colors.
const std = @import("std");
const palette = @import("palette.zig");

const Shape = enum { rect, rounded, diamond, database, circle };
const EdgeStyle = enum { solid, dashed, thick };

const Node = struct {
    id: []const u8,
    label: []const u8,
    shape: Shape = .rounded,
    layer: usize = 0,
};

const Edge = struct {
    from: usize,
    to: usize,
    label: []const u8 = "",
    style: EdgeStyle = .solid,
};

const Graph = struct {
    horizontal: bool = false,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    index: std.StringHashMapUnmanaged(usize) = .empty,

    fn ensureNode(self: *Graph, a: std.mem.Allocator, id: []const u8, label: ?[]const u8, shape: ?Shape) !usize {
        if (self.index.get(id)) |idx| {
            if (label) |lbl| {
                if (lbl.len > 0 and std.mem.eql(u8, self.nodes.items[idx].label, self.nodes.items[idx].id)) {
                    self.nodes.items[idx].label = try a.dupe(u8, lbl);
                }
            }
            if (shape) |sh| {
                if (sh != .rounded) self.nodes.items[idx].shape = sh;
            }
            return idx;
        }
        const idx = self.nodes.items.len;
        const owned_id = try a.dupe(u8, id);
        const owned_lbl = try a.dupe(u8, if (label) |l| (if (l.len > 0) l else id) else id);
        try self.nodes.append(a, .{
            .id = owned_id,
            .label = owned_lbl,
            .shape = shape orelse .rounded,
        });
        try self.index.put(a, owned_id, idx);
        return idx;
    }

    fn assignLayers(self: *Graph, a: std.mem.Allocator) !usize {
        const n = self.nodes.items.len;
        if (n == 0) return 0;
        const indeg = try a.alloc(usize, n);
        @memset(indeg, 0);
        for (self.edges.items) |e| {
            if (e.from != e.to) indeg[e.to] += 1;
        }
        // Iterative longest-path relaxation (capped at n passes so cycles terminate cleanly)
        var pass: usize = 0;
        while (pass < n) : (pass += 1) {
            var changed = false;
            for (self.edges.items) |e| {
                if (e.from == e.to) continue;
                const next_layer = self.nodes.items[e.from].layer + 1;
                if (next_layer > self.nodes.items[e.to].layer and next_layer < n) {
                    self.nodes.items[e.to].layer = next_layer;
                    changed = true;
                }
            }
            if (!changed) break;
        }
        var max_layer: usize = 0;
        for (self.nodes.items) |nd| max_layer = @max(max_layer, nd.layer);
        return max_layer + 1;
    }
};

pub fn renderAlloc(a: std.mem.Allocator, pal: palette.Palette, src: []const u8, width: usize) !?[]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    // Find first meaningful header line (ignoring %% comments & blank lines)
    var first_line: []const u8 = "";
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw| {
        const t = std.mem.trim(u8, raw, " \t\r");
        if (t.len == 0 or std.mem.startsWith(u8, t, "%%")) continue;
        first_line = t;
        break;
    }
    if (first_line.len == 0) return null;

    const rendered = if (std.mem.startsWith(u8, first_line, "flowchart") or std.mem.startsWith(u8, first_line, "graph"))
        try renderFlowchart(aa, pal, src, width)
    else if (std.mem.startsWith(u8, first_line, "sequenceDiagram"))
        try renderSequence(aa, pal, src, width)
    else if (std.mem.startsWith(u8, first_line, "stateDiagram"))
        try renderStateDiagram(aa, pal, src, width)
    else if (std.mem.startsWith(u8, first_line, "pie"))
        try renderPie(aa, pal, src, width)
    else
        null;

    if (rendered) |text| return try a.dupe(u8, text);
    return null;
}

// =============================================================================
// Flowchart / Graph Renderer
// =============================================================================

const ParsedNodeToken = struct {
    id: []const u8,
    label: ?[]const u8 = null,
    shape: Shape = .rounded,
};

fn parseNodeToken(raw: []const u8) ?ParsedNodeToken {
    const t = std.mem.trim(u8, raw, " \t\r;");
    if (t.len == 0) return null;
    // Look for shape delimiters: [(...)], ((...)), ([...]), [...], (...), {...}
    var i: usize = 0;
    while (i < t.len and (std.ascii.isAlphanumeric(t[i]) or t[i] == '_' or t[i] == '-' or t[i] == '.')) : (i += 1) {}
    if (i == 0) return null;
    const id = t[0..i];
    const rest = std.mem.trim(u8, t[i..], " \t");
    if (rest.len == 0) return .{ .id = id };

    if (rest.len >= 4 and std.mem.startsWith(u8, rest, "[(") and std.mem.endsWith(u8, rest, ")]")) {
        return .{ .id = id, .label = trimQuotes(rest[2 .. rest.len - 2]), .shape = .database };
    }
    if (rest.len >= 4 and std.mem.startsWith(u8, rest, "((") and std.mem.endsWith(u8, rest, "))")) {
        return .{ .id = id, .label = trimQuotes(rest[2 .. rest.len - 2]), .shape = .circle };
    }
    if (rest.len >= 4 and std.mem.startsWith(u8, rest, "([") and std.mem.endsWith(u8, rest, "])")) {
        return .{ .id = id, .label = trimQuotes(rest[2 .. rest.len - 2]), .shape = .rounded };
    }
    if (rest.len >= 4 and std.mem.startsWith(u8, rest, "[[") and std.mem.endsWith(u8, rest, "]]")) {
        return .{ .id = id, .label = trimQuotes(rest[2 .. rest.len - 2]), .shape = .rect };
    }
    if (rest.len >= 2 and rest[0] == '[' and rest[rest.len - 1] == ']') {
        return .{ .id = id, .label = trimQuotes(rest[1 .. rest.len - 1]), .shape = .rect };
    }
    if (rest.len >= 2 and rest[0] == '(' and rest[rest.len - 1] == ')') {
        return .{ .id = id, .label = trimQuotes(rest[1 .. rest.len - 1]), .shape = .rounded };
    }
    if (rest.len >= 2 and rest[0] == '{' and rest[rest.len - 1] == '}') {
        const inner = if (rest.len >= 4 and rest[1] == '{' and rest[rest.len - 2] == '}') rest[2 .. rest.len - 2] else rest[1 .. rest.len - 1];
        return .{ .id = id, .label = trimQuotes(inner), .shape = .diamond };
    }
    return .{ .id = id };
}

fn trimQuotes(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t");
    if (t.len >= 2 and ((t[0] == '"' and t[t.len - 1] == '"') or (t[0] == '\'' and t[t.len - 1] == '\''))) {
        return t[1 .. t.len - 1];
    }
    return t;
}

const ArrowMatch = struct {
    start: usize,
    end: usize,
    style: EdgeStyle,
    label: []const u8,
};

fn findArrow(line: []const u8) ?ArrowMatch {
    const patterns = [_]struct { tok: []const u8, style: EdgeStyle }{
        .{ .tok = "-.->", .style = .dashed },
        .{ .tok = "==>", .style = .thick },
        .{ .tok = "-->", .style = .solid },
        .{ .tok = "---", .style = .solid },
        .{ .tok = "-.-", .style = .dashed },
    };

    // First handle inline label forms: `-- text -->`, `-. text .->`, `== text ==>`
    if (std.mem.indexOf(u8, line, "-->")) |end_arrow| {
        if (std.mem.lastIndexOf(u8, line[0..end_arrow], " -- ")) |start_dash| {
            return .{
                .start = start_dash,
                .end = end_arrow + 3,
                .style = .solid,
                .label = std.mem.trim(u8, line[start_dash + 4 .. end_arrow], " \t"),
            };
        }
    }
    if (std.mem.indexOf(u8, line, ".->")) |end_arrow| {
        if (std.mem.lastIndexOf(u8, line[0..end_arrow], " -. ")) |start_dash| {
            return .{
                .start = start_dash,
                .end = end_arrow + 3,
                .style = .dashed,
                .label = std.mem.trim(u8, line[start_dash + 4 .. end_arrow], " \t"),
            };
        }
    }
    if (std.mem.indexOf(u8, line, "==>")) |end_arrow| {
        if (std.mem.lastIndexOf(u8, line[0..end_arrow], " == ")) |start_dash| {
            return .{
                .start = start_dash,
                .end = end_arrow + 3,
                .style = .thick,
                .label = std.mem.trim(u8, line[start_dash + 4 .. end_arrow], " \t"),
            };
        }
    }

    for (patterns) |pat| {
        if (std.mem.indexOf(u8, line, pat.tok)) |idx| {
            var end = idx + pat.tok.len;
            var label: []const u8 = "";
            // Check optional `|label|` immediately after arrow
            const after = std.mem.trimStart(u8, line[end..], " \t");
            if (after.len >= 2 and after[0] == '|') {
                if (std.mem.indexOfScalarPos(u8, after, 1, '|')) |close_pipe| {
                    label = std.mem.trim(u8, after[1..close_pipe], " \t");
                    const consumed = (line.len - end) - after.len + close_pipe + 1;
                    end += consumed;
                }
            }
            return .{ .start = idx, .end = end, .style = pat.style, .label = label };
        }
    }
    return null;
}

fn renderFlowchart(a: std.mem.Allocator, pal: palette.Palette, src: []const u8, max_width: usize) !?[]u8 {
    var g: Graph = .{};
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "%%")) continue;
        if (std.mem.startsWith(u8, line, "flowchart") or std.mem.startsWith(u8, line, "graph")) {
            if (std.mem.indexOf(u8, line, "LR") != null or std.mem.indexOf(u8, line, "RL") != null) {
                g.horizontal = true;
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "subgraph ") or std.mem.eql(u8, line, "end") or
            std.mem.startsWith(u8, line, "classDef ") or std.mem.startsWith(u8, line, "class ") or
            std.mem.startsWith(u8, line, "style ") or std.mem.startsWith(u8, line, "direction ")) continue;

        // Support chained edges: A --> B --> C
        var rest = line;
        var prev_node: ?usize = null;
        while (findArrow(rest)) |m| {
            const left_part = std.mem.trim(u8, rest[0..m.start], " \t");
            const from_idx = if (left_part.len > 0) blk: {
                const tok = parseNodeToken(left_part) orelse break;
                break :blk try g.ensureNode(a, tok.id, tok.label, tok.shape);
            } else (prev_node orelse break);

            rest = std.mem.trimStart(u8, rest[m.end..], " \t");
            const next_arrow = findArrow(rest);
            const right_slice = if (next_arrow) |na| std.mem.trim(u8, rest[0..na.start], " \t") else rest;
            const right_tok = parseNodeToken(right_slice) orelse break;
            const to_idx = try g.ensureNode(a, right_tok.id, right_tok.label, right_tok.shape);
            try g.edges.append(a, .{
                .from = from_idx,
                .to = to_idx,
                .label = try a.dupe(u8, m.label),
                .style = m.style,
            });
            prev_node = to_idx;
            if (next_arrow) |na| {
                rest = rest[na.start..];
            } else break;
        }
        if (prev_node == null) {
            if (parseNodeToken(line)) |tok| {
                _ = try g.ensureNode(a, tok.id, tok.label, tok.shape);
            }
        }
    }

    if (g.nodes.items.len == 0) return null;
    const num_layers = try g.assignLayers(a);

    // Choose horizontal layout only when requested AND it comfortably fits terminal width
    if (g.horizontal and num_layers <= 5 and max_width >= 60) {
        if (try renderFlowchartHorizontal(a, pal, &g, num_layers, max_width)) |h_out| return h_out;
    }
    return try renderFlowchartVertical(a, pal, &g, num_layers, max_width);
}

fn nodeBoxWidth(nd: Node) usize {
    const inner = @max(palette.visibleWidth(nd.label), 2);
    return inner + 4;
}

fn drawNodeRow(out: *std.ArrayList(u8), a: std.mem.Allocator, pal: palette.Palette, nd: Node, box_w: usize, row: usize) !void {
    const inner_w = box_w - 2;
    const is_diamond = nd.shape == .diamond;
    const is_db = nd.shape == .database;
    const tl = if (is_diamond) "◇" else if (is_db) "╭" else "╭";
    const tr = if (is_diamond) "◇" else if (is_db) "╮" else "╮";
    const bl = if (is_diamond) "◇" else if (is_db) "╰" else "╰";
    const br = if (is_diamond) "◇" else if (is_db) "╯" else "╯";
    const hbar = if (is_db) "═" else "─";
    const border_style = if (is_diamond) pal.warn else pal.secondary;

    if (row == 0) {
        try pal.open(out, a, border_style);
        try out.appendSlice(a, tl);
        try palette.repeatStr(out, a, hbar, inner_w);
        try out.appendSlice(a, tr);
        try pal.close(out, a);
    } else if (row == 1) {
        const lw = palette.visibleWidth(nd.label);
        const pad = inner_w -| lw;
        const lp = pad / 2;
        const rp = pad - lp;
        try pal.paint(out, a, border_style, if (is_diamond) "⟨" else "│");
        try out.appendNTimes(a, ' ', lp);
        try pal.paint(out, a, if (is_diamond) pal.warn else pal.accent, nd.label);
        try out.appendNTimes(a, ' ', rp);
        try pal.paint(out, a, border_style, if (is_diamond) "⟩" else "│");
    } else {
        try pal.open(out, a, border_style);
        try out.appendSlice(a, bl);
        try palette.repeatStr(out, a, hbar, inner_w);
        try out.appendSlice(a, br);
        try pal.close(out, a);
    }
}

fn renderFlowchartHorizontal(a: std.mem.Allocator, pal: palette.Palette, g: *const Graph, num_layers: usize, max_width: usize) !?[]u8 {
    // Only use horizontal layout when each layer has 1–2 nodes and total width fits.
    const layers = try a.alloc(std.ArrayList(usize), num_layers);
    for (layers) |*l| l.* = .empty;
    for (g.nodes.items, 0..) |nd, idx| try layers[nd.layer].append(a, idx);

    const col_w = try a.alloc(usize, num_layers);
    var max_per_layer: usize = 0;
    var total_w: usize = 0;
    for (layers, 0..) |l, li| {
        max_per_layer = @max(max_per_layer, l.items.len);
        var w: usize = 6;
        for (l.items) |ni| w = @max(w, nodeBoxWidth(g.nodes.items[ni]));
        col_w[li] = w;
        total_w += w;
        if (li + 1 < num_layers) total_w += 7;
    }
    if (total_w > max_width or max_per_layer > 3) return null;

    // Collect edge labels between adjacent layers
    const arrow_w: usize = 7;
    var out: std.ArrayList(u8) = .empty;
    try pal.paint(&out, a, pal.muted, "╭─ mermaid · flowchart (LR)");
    try out.append(a, '\n');

    for (0..max_per_layer) |slot| {
        if (slot > 0) try out.append(a, '\n');
        for (0..3) |r| {
            try pal.paint(&out, a, pal.border, "│ ");
            for (0..num_layers) |li| {
                if (slot < layers[li].items.len) {
                    const ni = layers[li].items[slot];
                    try drawNodeRow(&out, a, pal, g.nodes.items[ni], col_w[li], r);
                } else {
                    try out.appendNTimes(a, ' ', col_w[li]);
                }
                if (li + 1 < num_layers) {
                    // Check if any edge links this layer slot to next layer
                    var edge_found: ?Edge = null;
                    if (slot < layers[li].items.len) {
                        const from_ni = layers[li].items[slot];
                        for (g.edges.items) |e| {
                            if (e.from == from_ni and g.nodes.items[e.to].layer == li + 1) {
                                edge_found = e;
                                break;
                            }
                        }
                    }
                    if (r == 1 and edge_found != null) {
                        const e = edge_found.?;
                        const arrow_txt = switch (e.style) {
                            .solid => " ────▶ ",
                            .dashed => " ╌╌╌╌▶ ",
                            .thick => " ════▶ ",
                        };
                        try pal.paint(&out, a, pal.border, arrow_txt);
                    } else if (r == 0 and edge_found != null and edge_found.?.label.len > 0 and palette.visibleWidth(edge_found.?.label) <= arrow_w) {
                        const lbl = edge_found.?.label;
                        const pad = arrow_w - palette.visibleWidth(lbl);
                        try out.appendNTimes(a, ' ', pad / 2);
                        try pal.paint(&out, a, pal.muted, lbl);
                        try out.appendNTimes(a, ' ', pad - pad / 2);
                    } else {
                        try out.appendNTimes(a, ' ', arrow_w);
                    }
                }
            }
            try out.append(a, '\n');
        }
    }
    try pal.paint(&out, a, pal.border, "╰");
    try palette.repeatStr(&out, a, "─", @min(total_w + 1, max_width -| 1));
    return try out.toOwnedSlice(a);
}

fn renderFlowchartVertical(a: std.mem.Allocator, pal: palette.Palette, g: *const Graph, num_layers: usize, max_width: usize) ![]u8 {
    const layers = try a.alloc(std.ArrayList(usize), num_layers);
    for (layers) |*l| l.* = .empty;
    for (g.nodes.items, 0..) |nd, idx| try layers[nd.layer].append(a, idx);

    var out: std.ArrayList(u8) = .empty;
    try pal.paint(&out, a, pal.muted, if (g.horizontal) "╭─ mermaid · flowchart (LR)" else "╭─ mermaid · flowchart");
    try out.append(a, '\n');

    var max_row_w: usize = 24;
    for (layers, 0..) |layer, li| {
        if (layer.items.len == 0) continue;
        // Compute box widths for nodes on this layer
        const widths = try a.alloc(usize, layer.items.len);
        var row_total: usize = 0;
        for (layer.items, 0..) |ni, k| {
            widths[k] = nodeBoxWidth(g.nodes.items[ni]);
            row_total += widths[k];
            if (k > 0) row_total += 3;
        }
        max_row_w = @max(max_row_w, row_total + 2);

        // Draw the 3 box rows for this layer
        for (0..3) |r| {
            try pal.paint(&out, a, pal.border, "│ ");
            for (layer.items, 0..) |ni, k| {
                if (k > 0) try out.appendSlice(a, "   ");
                try drawNodeRow(&out, a, pal, g.nodes.items[ni], widths[k], r);
            }
            try out.append(a, '\n');
        }

        // Draw outgoing edges from this layer
        var layer_edges: std.ArrayList(Edge) = .empty;
        for (g.edges.items) |e| {
            if (g.nodes.items[e.from].layer == li) try layer_edges.append(a, e);
        }
        if (layer_edges.items.len > 0) {
            // Simple centered single downward connector when 1->1 adjacent layer
            if (layer.items.len == 1 and layer_edges.items.len == 1 and g.nodes.items[layer_edges.items[0].to].layer == li + 1) {
                const e = layer_edges.items[0];
                const center = widths[0] / 2;
                try pal.paint(&out, a, pal.border, "│ ");
                try out.appendNTimes(a, ' ', center);
                try pal.paint(&out, a, pal.border, switch (e.style) {
                    .solid => "│",
                    .dashed => "┆",
                    .thick => "┃",
                });
                if (e.label.len > 0) {
                    try out.append(a, ' ');
                    try pal.paint(&out, a, pal.muted, e.label);
                }
                try out.append(a, '\n');

                try pal.paint(&out, a, pal.border, "│ ");
                try out.appendNTimes(a, ' ', center);
                try pal.paint(&out, a, pal.accent, "▼");
                try out.append(a, '\n');
            } else {
                // Multi-branch / cross-layer connectors rendered clearly below layer
                for (layer_edges.items) |e| {
                    try pal.paint(&out, a, pal.border, "│   ╰");
                    const arrow = switch (e.style) {
                        .solid => "──▶ ",
                        .dashed => "╌╌▶ ",
                        .thick => "══▶ ",
                    };
                    if (e.label.len > 0) {
                        try pal.paint(&out, a, pal.border, "─[");
                        try pal.paint(&out, a, pal.muted, e.label);
                        try pal.paint(&out, a, pal.border, "]");
                    }
                    try pal.paint(&out, a, pal.border, arrow);
                    try pal.paint(&out, a, pal.secondary, g.nodes.items[e.from].label);
                    try pal.paint(&out, a, pal.muted, " → ");
                    try pal.paint(&out, a, pal.accent, g.nodes.items[e.to].label);
                    try out.append(a, '\n');
                }
            }
        } else if (li + 1 < num_layers) {
            try pal.paint(&out, a, pal.border, "│");
            try out.append(a, '\n');
        }
    }

    try pal.paint(&out, a, pal.border, "╰");
    try palette.repeatStr(&out, a, "─", @min(max_row_w, max_width -| 1));
    return try out.toOwnedSlice(a);
}

// =============================================================================
// Sequence Diagram Renderer
// =============================================================================

const SeqEvent = union(enum) {
    msg: struct { from: usize, to: usize, text: []const u8, dashed: bool },
    note: struct { text: []const u8 },
    divider: struct { label: []const u8 },
};

fn renderSequence(a: std.mem.Allocator, pal: palette.Palette, src: []const u8, max_width: usize) !?[]u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var labels: std.ArrayList([]const u8) = .empty;
    var idx_map: std.StringHashMapUnmanaged(usize) = .empty;
    var events: std.ArrayList(SeqEvent) = .empty;

    const Helper = struct {
        fn ensure(alloc: std.mem.Allocator, n_list: *std.ArrayList([]const u8), l_list: *std.ArrayList([]const u8), map: *std.StringHashMapUnmanaged(usize), id: []const u8, lbl: ?[]const u8) !usize {
            if (map.get(id)) |i| {
                if (lbl) |l| if (l.len > 0) {
                    l_list.items[i] = try alloc.dupe(u8, l);
                };
                return i;
            }
            const i = n_list.items.len;
            const oid = try alloc.dupe(u8, id);
            const olbl = try alloc.dupe(u8, lbl orelse id);
            try n_list.append(alloc, oid);
            try l_list.append(alloc, olbl);
            try map.put(alloc, oid, i);
            return i;
        }
    };

    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "%%") or std.mem.startsWith(u8, line, "sequenceDiagram")) continue;
        if (std.mem.startsWith(u8, line, "participant ") or std.mem.startsWith(u8, line, "actor ")) {
            const rest = std.mem.trim(u8, line[(std.mem.indexOfScalar(u8, line, ' ').? + 1)..], " \t");
            if (std.mem.indexOf(u8, rest, " as ")) |as_i| {
                const id = std.mem.trim(u8, rest[0..as_i], " \t");
                const lbl = std.mem.trim(u8, rest[as_i + 4 ..], " \t");
                _ = try Helper.ensure(a, &names, &labels, &idx_map, id, lbl);
            } else {
                _ = try Helper.ensure(a, &names, &labels, &idx_map, rest, null);
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "Note ") or std.mem.startsWith(u8, line, "note ")) {
            const txt = if (std.mem.indexOfScalar(u8, line, ':')) |ci| std.mem.trim(u8, line[ci + 1 ..], " \t") else line;
            try events.append(a, .{ .note = .{ .text = try a.dupe(u8, txt) } });
            continue;
        }
        if (std.mem.startsWith(u8, line, "alt ") or std.mem.startsWith(u8, line, "else") or
            std.mem.startsWith(u8, line, "loop ") or std.mem.startsWith(u8, line, "opt "))
        {
            try events.append(a, .{ .divider = .{ .label = try a.dupe(u8, line) } });
            continue;
        }
        if (std.mem.eql(u8, line, "end") or std.mem.startsWith(u8, line, "activate ") or std.mem.startsWith(u8, line, "deactivate ")) continue;

        // Parse message arrows: -->>, ->>, -->, ->, -x
        const arrows = [_]struct { tok: []const u8, dashed: bool }{
            .{ .tok = "-->>", .dashed = true },
            .{ .tok = "->>", .dashed = false },
            .{ .tok = "-->", .dashed = true },
            .{ .tok = "->", .dashed = false },
            .{ .tok = "-x", .dashed = false },
        };
        for (arrows) |ar| {
            if (std.mem.indexOf(u8, line, ar.tok)) |ai| {
                const left = std.mem.trim(u8, line[0..ai], " \t");
                var right_full = std.mem.trim(u8, line[ai + ar.tok.len ..], " \t+-");
                var msg_text: []const u8 = "";
                if (std.mem.indexOfScalar(u8, right_full, ':')) |ci| {
                    msg_text = std.mem.trim(u8, right_full[ci + 1 ..], " \t");
                    right_full = std.mem.trim(u8, right_full[0..ci], " \t+-");
                }
                if (left.len > 0 and right_full.len > 0) {
                    const fi = try Helper.ensure(a, &names, &labels, &idx_map, left, null);
                    const ti = try Helper.ensure(a, &names, &labels, &idx_map, right_full, null);
                    try events.append(a, .{ .msg = .{ .from = fi, .to = ti, .text = try a.dupe(u8, msg_text), .dashed = ar.dashed } });
                }
                break;
            }
        }
    }

    const n = names.items.len;
    if (n == 0) return null;

    // Column spacing between lifelines
    const gap = @min(@max((max_width -| 8) / @max(n, 1), 14), 24);
    const centers = try a.alloc(usize, n);
    for (0..n) |i| centers[i] = 2 + i * gap + gap / 2;
    const total_w = @min(centers[n - 1] + gap / 2 + 2, @max(max_width, 24));

    var out: std.ArrayList(u8) = .empty;
    try pal.paint(&out, a, pal.muted, "╭─ mermaid · sequenceDiagram");
    try out.append(a, '\n');

    // Participant boxes (top, label, bottom)
    for (0..3) |r| {
        try pal.paint(&out, a, pal.border, "│ ");
        var col: usize = 0;
        for (0..n) |i| {
            const lbl = labels.items[i];
            const bw = @min(palette.visibleWidth(lbl) + 4, gap -| 1);
            const start = centers[i] -| (bw / 2);
            if (start > col) {
                try out.appendNTimes(a, ' ', start - col);
                col = start;
            }
            const nd: Node = .{ .id = names.items[i], .label = lbl, .shape = .rounded };
            try drawNodeRow(&out, a, pal, nd, @max(bw, 4), r);
            col += @max(bw, 4);
        }
        try out.append(a, '\n');
    }

    for (events.items) |ev| {
        switch (ev) {
            .divider => |d| {
                try pal.paint(&out, a, pal.border, "│ ");
                try pal.paint(&out, a, pal.warn, "── ");
                try pal.paint(&out, a, pal.warn, d.label);
                try pal.paint(&out, a, pal.warn, " ──");
                try out.append(a, '\n');
            },
            .note => |nt| {
                try pal.paint(&out, a, pal.border, "│   ");
                try pal.paint(&out, a, pal.muted, "✎ ");
                try pal.paint(&out, a, pal.text, nt.text);
                try out.append(a, '\n');
            },
            .msg => |m| {
                const left_i = @min(m.from, m.to);
                const right_i = @max(m.from, m.to);
                const c1 = centers[left_i];
                const c2 = centers[right_i];

                // Label row above arrow
                if (m.text.len > 0) {
                    try pal.paint(&out, a, pal.border, "│ ");
                    const lw = palette.visibleWidth(m.text);
                    const span = if (c2 > c1) c2 - c1 else 0;
                    const label_start = if (c2 > c1) c1 + 1 + (span -| lw) / 2 else c1 + 2;
                    var col: usize = 0;
                    for (0..n) |i| {
                        if (centers[i] >= label_start and centers[i] < label_start + lw) continue;
                        if (centers[i] > col) {
                            if (col <= label_start and label_start < centers[i]) {
                                try out.appendNTimes(a, ' ', label_start - col);
                                try pal.paint(&out, a, pal.text, m.text);
                                col = label_start + lw;
                            }
                            if (centers[i] > col) {
                                try out.appendNTimes(a, ' ', centers[i] - col);
                                try pal.paint(&out, a, pal.border, "│");
                                col = centers[i] + 1;
                            }
                        }
                    }
                    if (col <= label_start) {
                        try out.appendNTimes(a, ' ', label_start - col);
                        try pal.paint(&out, a, pal.text, m.text);
                    }
                    try out.append(a, '\n');
                }

                // Arrow row
                try pal.paint(&out, a, pal.border, "│ ");
                var col: usize = 0;
                if (m.from == m.to) {
                    // Self-message
                    for (0..n) |i| {
                        if (centers[i] > col) try out.appendNTimes(a, ' ', centers[i] - col);
                        if (i == m.from) {
                            try pal.paint(&out, a, pal.accent, "├─╮");
                            col = centers[i] + 3;
                        } else {
                            try pal.paint(&out, a, pal.border, "│");
                            col = centers[i] + 1;
                        }
                    }
                } else {
                    const line_unit = if (m.dashed) "╌" else "─";
                    for (0..n) |i| {
                        if (i < left_i or i > right_i) {
                            if (centers[i] > col) try out.appendNTimes(a, ' ', centers[i] - col);
                            try pal.paint(&out, a, pal.border, "│");
                            col = centers[i] + 1;
                        } else if (i == left_i) {
                            if (c1 > col) try out.appendNTimes(a, ' ', c1 - col);
                            try pal.paint(&out, a, pal.border, "│");
                            const inner = c2 -| (c1 + 1);
                            if (m.from < m.to) {
                                // Left -> Right
                                try pal.open(&out, a, pal.secondary);
                                try palette.repeatStr(&out, a, line_unit, inner -| 1);
                                try pal.close(&out, a);
                                try pal.paint(&out, a, pal.accent, "▶");
                            } else {
                                // Right -> Left
                                try pal.paint(&out, a, pal.accent, "◀");
                                try pal.open(&out, a, pal.secondary);
                                try palette.repeatStr(&out, a, line_unit, inner -| 1);
                                try pal.close(&out, a);
                            }
                            try pal.paint(&out, a, pal.border, "│");
                            col = c2 + 1;
                        }
                    }
                }
                try out.append(a, '\n');
            },
        }
    }

    try pal.paint(&out, a, pal.border, "╰");
    try palette.repeatStr(&out, a, "─", @min(total_w, max_width -| 1));
    return try out.toOwnedSlice(a);
}

// =============================================================================
// State Diagram Renderer
// =============================================================================

fn renderStateDiagram(a: std.mem.Allocator, pal: palette.Palette, src: []const u8, max_width: usize) !?[]u8 {
    var g: Graph = .{};
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "%%") or std.mem.startsWith(u8, line, "stateDiagram")) continue;
        if (std.mem.indexOf(u8, line, "-->")) |ai| {
            const left = std.mem.trim(u8, line[0..ai], " \t");
            var right = std.mem.trim(u8, line[ai + 3 ..], " \t");
            var lbl: []const u8 = "";
            if (std.mem.indexOfScalar(u8, right, ':')) |ci| {
                lbl = std.mem.trim(u8, right[ci + 1 ..], " \t");
                right = std.mem.trim(u8, right[0..ci], " \t");
            }
            const l_id = if (std.mem.eql(u8, left, "[*]")) "__start__" else left;
            const l_lbl = if (std.mem.eql(u8, left, "[*]")) "◉ Start" else left;
            const r_id = if (std.mem.eql(u8, right, "[*]")) "__end__" else right;
            const r_lbl = if (std.mem.eql(u8, right, "[*]")) "◎ End" else right;
            const fi = try g.ensureNode(a, l_id, l_lbl, .rounded);
            const ti = try g.ensureNode(a, r_id, r_lbl, .rounded);
            try g.edges.append(a, .{ .from = fi, .to = ti, .label = try a.dupe(u8, lbl), .style = .solid });
        }
    }
    if (g.nodes.items.len == 0) return null;
    const num_layers = try g.assignLayers(a);
    return try renderFlowchartVertical(a, pal, &g, num_layers, max_width);
}

// =============================================================================
// Pie Chart Renderer
// =============================================================================

fn renderPie(a: std.mem.Allocator, pal: palette.Palette, src: []const u8, max_width: usize) !?[]u8 {
    const Slice = struct { label: []const u8, value: f64 };
    var title: []const u8 = "pie";
    var slices: std.ArrayList(Slice) = .empty;
    var total: f64 = 0;

    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "%%")) continue;
        if (std.mem.startsWith(u8, line, "pie")) {
            if (std.mem.indexOf(u8, line, "title ")) |ti| {
                title = std.mem.trim(u8, line[ti + 6 ..], " \t\"");
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "title ")) {
            title = std.mem.trim(u8, line[6..], " \t\"");
            continue;
        }
        if (std.mem.indexOfScalar(u8, line, ':')) |ci| {
            const lbl = trimQuotes(line[0..ci]);
            const val_str = std.mem.trim(u8, line[ci + 1 ..], " \t");
            const val = std.fmt.parseFloat(f64, val_str) catch continue;
            if (val > 0 and lbl.len > 0) {
                try slices.append(a, .{ .label = lbl, .value = val });
                total += val;
            }
        }
    }
    if (slices.items.len == 0 or total <= 0) return null;

    var max_lbl_w: usize = 0;
    for (slices.items) |s| max_lbl_w = @max(max_lbl_w, palette.visibleWidth(s.label));
    max_lbl_w = @min(max_lbl_w, 24);
    const bar_max = @min(@max(max_width -| (max_lbl_w + 18), 10), 32);

    const bar_styles = [_]palette.Style{ pal.accent, pal.secondary, pal.ok, pal.keyword, pal.warn, pal.err };
    var out: std.ArrayList(u8) = .empty;
    try pal.paint(&out, a, pal.muted, "╭─ mermaid · ");
    try pal.paint(&out, a, pal.accent, title);
    try out.append(a, '\n');

    for (slices.items, 0..) |s, idx| {
        const pct = (s.value / total) * 100.0;
        const filled: usize = @intFromFloat(@round((s.value / total) * @as(f64, @floatFromInt(bar_max))));
        try pal.paint(&out, a, pal.border, "│ ");
        try pal.paint(&out, a, pal.text, s.label);
        const lw = palette.visibleWidth(s.label);
        if (lw < max_lbl_w) try out.appendNTimes(a, ' ', max_lbl_w - lw);
        try out.appendSlice(a, "  ");
        const style = bar_styles[idx % bar_styles.len];
        try pal.open(&out, a, style);
        try palette.repeatStr(&out, a, "█", @max(filled, 1));
        try pal.close(&out, a);
        try pal.open(&out, a, pal.border);
        try palette.repeatStr(&out, a, "░", bar_max -| @max(filled, 1));
        try pal.close(&out, a);
        var pct_buf: [32]u8 = undefined;
        const pct_txt = std.fmt.bufPrint(&pct_buf, "  {d:.1}%", .{pct}) catch "";
        try pal.paint(&out, a, pal.muted, pct_txt);
        try out.append(a, '\n');
    }
    try pal.paint(&out, a, pal.border, "╰");
    try palette.repeatStr(&out, a, "─", @min(max_lbl_w + bar_max + 12, max_width -| 1));
    return try out.toOwnedSlice(a);
}

test "mermaid renders flowchart, sequenceDiagram, stateDiagram, and pie cleanly" {
    const a = std.testing.allocator;
    const pal = palette.Palette.init(.none, .amber);

    const flow = (try renderAlloc(a, pal, "flowchart TD\n  A[User] -->|prompt| B{Agent}\n  B --> C[(Session)]", 80)).?;
    defer a.free(flow);
    try std.testing.expect(std.mem.indexOf(u8, flow, "User") != null);
    try std.testing.expect(std.mem.indexOf(u8, flow, "Agent") != null);
    try std.testing.expect(std.mem.indexOf(u8, flow, "Session") != null);
    try std.testing.expect(std.mem.indexOf(u8, flow, "prompt") != null);

    const seq = (try renderAlloc(a, pal, "sequenceDiagram\n  User->>Agent: Run tests\n  Agent-->>User: All passed", 80)).?;
    defer a.free(seq);
    try std.testing.expect(std.mem.indexOf(u8, seq, "Run tests") != null);
    try std.testing.expect(std.mem.indexOf(u8, seq, "All passed") != null);
    try std.testing.expect(std.mem.indexOf(u8, seq, "▶") != null);
    try std.testing.expect(std.mem.indexOf(u8, seq, "◀") != null);

    const pie = (try renderAlloc(a, pal, "pie title Languages\n  \"Zig\" : 70\n  \"Python\" : 30", 80)).?;
    defer a.free(pie);
    try std.testing.expect(std.mem.indexOf(u8, pie, "70.0%") != null);
    try std.testing.expect(std.mem.indexOf(u8, pie, "█") != null);
}
