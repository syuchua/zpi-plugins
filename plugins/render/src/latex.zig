//! 2D Unicode LaTeX math parser & box layout engine for terminal display.
const std = @import("std");
const palette = @import("palette.zig");

const max_ast_depth = 32;

/// A 2D rectangular block of plain UTF-8 text rows with a horizontal baseline.
const Box = struct {
    rows: [][]u8,
    width: usize,
    baseline: usize,

    fn fromText(a: std.mem.Allocator, text: []const u8) !Box {
        const rows = try a.alloc([]u8, 1);
        rows[0] = try a.dupe(u8, text);
        return .{ .rows = rows, .width = palette.visibleWidth(text), .baseline = 0 };
    }

    fn empty(a: std.mem.Allocator) !Box {
        return fromText(a, "");
    }

    fn height(self: Box) usize {
        return self.rows.len;
    }

    fn paddedRow(a: std.mem.Allocator, text: []const u8, target_w: usize, align_mode: enum { left, center, right }) ![]u8 {
        const w = palette.visibleWidth(text);
        if (w >= target_w) return a.dupe(u8, text);
        const pad = target_w - w;
        const left = switch (align_mode) {
            .left => 0,
            .center => pad / 2,
            .right => pad,
        };
        const right = pad - left;
        var out: std.ArrayList(u8) = .empty;
        try out.appendNTimes(a, ' ', left);
        try out.appendSlice(a, text);
        try out.appendNTimes(a, ' ', right);
        return out.toOwnedSlice(a);
    }

    fn hcat(a: std.mem.Allocator, boxes: []const Box) !Box {
        if (boxes.len == 0) return empty(a);
        if (boxes.len == 1) return boxes[0];
        var max_above: usize = 0;
        var max_below: usize = 0;
        var total_w: usize = 0;
        for (boxes) |b| {
            max_above = @max(max_above, b.baseline);
            max_below = @max(max_below, b.rows.len - 1 - b.baseline);
            total_w += b.width;
        }
        const total_h = max_above + 1 + max_below;
        const rows = try a.alloc([]u8, total_h);
        for (0..total_h) |r| {
            var line: std.ArrayList(u8) = .empty;
            for (boxes) |b| {
                const top = max_above - b.baseline;
                if (r >= top and r < top + b.rows.len) {
                    const row_text = b.rows[r - top];
                    try line.appendSlice(a, row_text);
                    const rw = palette.visibleWidth(row_text);
                    if (rw < b.width) try line.appendNTimes(a, ' ', b.width - rw);
                } else {
                    try line.appendNTimes(a, ' ', b.width);
                }
            }
            rows[r] = try line.toOwnedSlice(a);
        }
        return .{ .rows = rows, .width = total_w, .baseline = max_above };
    }

    fn vstackCentered(a: std.mem.Allocator, parts: []const Box, baseline_row: usize) !Box {
        var max_w: usize = 0;
        var total_h: usize = 0;
        for (parts) |p| {
            max_w = @max(max_w, p.width);
            total_h += p.rows.len;
        }
        const rows = try a.alloc([]u8, total_h);
        var idx: usize = 0;
        for (parts) |p| {
            for (p.rows) |r| {
                rows[idx] = try paddedRow(a, r, max_w, .center);
                idx += 1;
            }
        }
        return .{ .rows = rows, .width = max_w, .baseline = @min(baseline_row, total_h -| 1) };
    }

    fn wrapDelims(a: std.mem.Allocator, inner: Box, left_ch: []const u8, right_ch: []const u8) !Box {
        const h = inner.height();
        if (h <= 1) {
            var line: std.ArrayList(u8) = .empty;
            try line.appendSlice(a, left_ch);
            try line.appendSlice(a, if (inner.rows.len > 0) inner.rows[0] else "");
            try line.appendSlice(a, right_ch);
            return fromText(a, try line.toOwnedSlice(a));
        }
        const rows = try a.alloc([]u8, h);
        const l_top = tallDelim(left_ch, .top);
        const l_mid = tallDelim(left_ch, .mid);
        const l_bot = tallDelim(left_ch, .bot);
        const r_top = tallDelim(right_ch, .top);
        const r_mid = tallDelim(right_ch, .mid);
        const r_bot = tallDelim(right_ch, .bot);
        const l_w = palette.visibleWidth(l_mid);
        const r_w = palette.visibleWidth(r_mid);
        for (0..h) |r| {
            const ld = if (r == 0) l_top else if (r + 1 == h) l_bot else l_mid;
            const rd = if (r == 0) r_top else if (r + 1 == h) r_bot else r_mid;
            var line: std.ArrayList(u8) = .empty;
            try line.appendSlice(a, ld);
            if (l_w > 0) try line.append(a, ' ');
            const row = inner.rows[r];
            try line.appendSlice(a, row);
            const rw = palette.visibleWidth(row);
            if (rw < inner.width) try line.appendNTimes(a, ' ', inner.width - rw);
            if (r_w > 0) try line.append(a, ' ');
            try line.appendSlice(a, rd);
            rows[r] = try line.toOwnedSlice(a);
        }
        return .{
            .rows = rows,
            .width = inner.width + l_w + r_w + (if (l_w > 0) @as(usize, 1) else 0) + (if (r_w > 0) @as(usize, 1) else 0),
            .baseline = inner.baseline,
        };
    }
};

fn tallDelim(ch: []const u8, pos: enum { top, mid, bot }) []const u8 {
    if (std.mem.eql(u8, ch, "(")) return switch (pos) {
        .top => "⎛",
        .mid => "⎜",
        .bot => "⎝",
    };
    if (std.mem.eql(u8, ch, ")")) return switch (pos) {
        .top => "⎞",
        .mid => "⎟",
        .bot => "⎠",
    };
    if (std.mem.eql(u8, ch, "[")) return switch (pos) {
        .top => "⎡",
        .mid => "⎢",
        .bot => "⎣",
    };
    if (std.mem.eql(u8, ch, "]")) return switch (pos) {
        .top => "⎤",
        .mid => "⎥",
        .bot => "⎦",
    };
    if (std.mem.eql(u8, ch, "{")) return switch (pos) {
        .top => "⎧",
        .mid => "⎨",
        .bot => "⎩",
    };
    if (std.mem.eql(u8, ch, "}")) return switch (pos) {
        .top => "⎫",
        .mid => "⎬",
        .bot => "⎭",
    };
    if (std.mem.eql(u8, ch, "|")) return "│";
    if (std.mem.eql(u8, ch, "‖")) return "‖";
    if (std.mem.eql(u8, ch, ".") or ch.len == 0) return "";
    return ch;
}

const Parser = struct {
    a: std.mem.Allocator,
    src: []const u8,
    pos: usize = 0,
    depth: usize = 0,

    fn eof(self: *const Parser) bool {
        return self.pos >= self.src.len;
    }

    fn peek(self: *const Parser) ?u8 {
        return if (self.pos < self.src.len) self.src[self.pos] else null;
    }

    fn skipSpaces(self: *Parser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
                self.pos += 1;
            } else break;
        }
    }

    fn parseSequence(self: *Parser, stop_char: ?u8, stop_token: ?[]const u8) anyerror!Box {
        if (self.depth >= max_ast_depth) return Box.empty(self.a);
        self.depth += 1;
        defer self.depth -= 1;

        var items: std.ArrayList(Box) = .empty;
        while (!self.eof()) {
            self.skipSpaces();
            if (self.eof()) break;
            if (stop_char) |sc| {
                if (self.peek().? == sc) {
                    self.pos += 1;
                    break;
                }
            }
            if (stop_token) |st| {
                if (std.mem.startsWith(u8, self.src[self.pos..], st)) {
                    break;
                }
            }
            const item = try self.parseAtomWithScripts(items.items.len == 0);
            if (item.width > 0 or item.rows.len > 1) {
                try items.append(self.a, item);
            }
        }
        return Box.hcat(self.a, items.items);
    }

    fn parseAtomWithScripts(self: *Parser, is_leading: bool) anyerror!Box {
        self.skipSpaces();
        if (self.eof()) return Box.empty(self.a);

        // Handle big operators with stacked limits (\sum, \prod, \int, \lim, etc.)
        if (self.peek().? == '\\') {
            const save = self.pos;
            const cmd = self.readCommand();
            if (bigOpSymbol(cmd)) |sym| {
                var sub_box: ?Box = null;
                var sup_box: ?Box = null;
                var i: usize = 0;
                while (i < 2) : (i += 1) {
                    self.skipSpaces();
                    if (self.peek() == '_' and sub_box == null) {
                        self.pos += 1;
                        sub_box = try self.parseGroupOrAtom();
                    } else if (self.peek() == '^' and sup_box == null) {
                        self.pos += 1;
                        sup_box = try self.parseGroupOrAtom();
                    } else break;
                }
                if (sub_box != null or sup_box != null) {
                    var stack: std.ArrayList(Box) = .empty;
                    var baseline_row: usize = 0;
                    if (sup_box) |sb| {
                        try stack.append(self.a, sb);
                        baseline_row = sb.height();
                    }
                    try stack.append(self.a, try Box.fromText(self.a, sym));
                    if (sub_box) |lb| try stack.append(self.a, lb);
                    const op_box = try Box.vstackCentered(self.a, stack.items, baseline_row);
                    const sp = try Box.fromText(self.a, " ");
                    return Box.hcat(self.a, &.{ op_box, sp });
                }
                const sym_box = try Box.fromText(self.a, sym);
                const sp = try Box.fromText(self.a, " ");
                return Box.hcat(self.a, &.{ sym_box, sp });
            }
            self.pos = save;
        }

        const base = try self.parseAtom(is_leading);
        var sup_box: ?Box = null;
        var sub_box: ?Box = null;

        var k: usize = 0;
        while (k < 2) : (k += 1) {
            self.skipSpaces();
            if (self.peek() == '^' and sup_box == null) {
                self.pos += 1;
                sup_box = try self.parseGroupOrAtom();
            } else if (self.peek() == '_' and sub_box == null) {
                self.pos += 1;
                sub_box = try self.parseGroupOrAtom();
            } else break;
        }

        if (sup_box == null and sub_box == null) return base;

        // Fast compact inline Unicode superscript/subscript when single-row & convertible!
        if (base.height() == 1) {
            if (sup_box != null and sub_box == null and sup_box.?.height() == 1) {
                if (try toUnicodeScriptAlloc(self.a, sup_box.?.rows[0], true)) |uni| {
                    return Box.hcat(self.a, &.{ base, try Box.fromText(self.a, uni) });
                }
            }
            if (sub_box != null and sup_box == null and sub_box.?.height() == 1) {
                if (try toUnicodeScriptAlloc(self.a, sub_box.?.rows[0], false)) |uni| {
                    return Box.hcat(self.a, &.{ base, try Box.fromText(self.a, uni) });
                }
            }
            if (sup_box != null and sub_box != null and sup_box.?.height() == 1 and sub_box.?.height() == 1) {
                const u_sub = try toUnicodeScriptAlloc(self.a, sub_box.?.rows[0], false);
                const u_sup = try toUnicodeScriptAlloc(self.a, sup_box.?.rows[0], true);
                if (u_sub != null and u_sup != null) {
                    return Box.hcat(self.a, &.{ base, try Box.fromText(self.a, u_sub.?), try Box.fromText(self.a, u_sup.?) });
                }
            }
        }

        // Fallback 2D vertical script box alongside base
        var parts: std.ArrayList(Box) = .empty;
        var base_row: usize = 0;
        if (sup_box) |sb| {
            try parts.append(self.a, sb);
            base_row = sb.height();
        }
        try parts.append(self.a, try Box.fromText(self.a, ""));
        if (sub_box) |lb| try parts.append(self.a, lb);
        var max_w: usize = 0;
        var total_h: usize = 0;
        for (parts.items) |p| {
            max_w = @max(max_w, p.width);
            total_h += p.height();
        }
        const rows = try self.a.alloc([]u8, total_h);
        var idx: usize = 0;
        for (parts.items) |p| {
            for (p.rows) |r| {
                rows[idx] = try Box.paddedRow(self.a, r, max_w, .left);
                idx += 1;
            }
        }
        const script_box: Box = .{ .rows = rows, .width = max_w, .baseline = base_row };
        return Box.hcat(self.a, &.{ base, script_box });
    }

    fn parseGroupOrAtom(self: *Parser) anyerror!Box {
        self.skipSpaces();
        if (self.eof()) return Box.empty(self.a);
        if (self.peek().? == '{') {
            self.pos += 1;
            return self.parseSequence('}', null);
        }
        return self.parseAtom(true);
    }

    fn readCommand(self: *Parser) []const u8 {
        if (self.pos >= self.src.len or self.src[self.pos] != '\\') return "";
        self.pos += 1;
        if (self.pos >= self.src.len) return "";
        const start = self.pos;
        if (!std.ascii.isAlphabetic(self.src[self.pos])) {
            self.pos += 1;
            return self.src[start..self.pos];
        }
        while (self.pos < self.src.len and std.ascii.isAlphabetic(self.src[self.pos])) : (self.pos += 1) {}
        return self.src[start..self.pos];
    }

    fn readBracedRaw(self: *Parser) []const u8 {
        self.skipSpaces();
        if (self.peek() != '{') return "";
        self.pos += 1;
        const start = self.pos;
        var depth: usize = 1;
        while (self.pos < self.src.len and depth > 0) : (self.pos += 1) {
            if (self.src[self.pos] == '{') depth += 1 else if (self.src[self.pos] == '}') depth -= 1;
        }
        const end = if (depth == 0) self.pos - 1 else self.pos;
        return self.src[start..end];
    }

    fn parseAtom(self: *Parser, is_leading: bool) anyerror!Box {
        self.skipSpaces();
        if (self.eof()) return Box.empty(self.a);
        const c = self.peek().?;
        if (c == '{') {
            self.pos += 1;
            return self.parseSequence('}', null);
        }
        if (c == '}') {
            self.pos += 1;
            return Box.empty(self.a);
        }
        if (c == '\\') {
            const cmd = self.readCommand();
            return self.handleCommand(cmd);
        }
        if (c == '+' or c == '-' or c == '=' or c == '<' or c == '>') {
            self.pos += 1;
            if (is_leading and (c == '+' or c == '-')) {
                const s = try std.fmt.allocPrint(self.a, "{c}", .{c});
                return Box.fromText(self.a, s);
            }
            const padded = try std.fmt.allocPrint(self.a, " {c} ", .{c});
            return Box.fromText(self.a, padded);
        }
        if (c == ',') {
            self.pos += 1;
            return Box.fromText(self.a, ", ");
        }
        if (c == ';') {
            self.pos += 1;
            return Box.fromText(self.a, "; ");
        }
        // Single UTF-8 codepoint
        const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const end = @min(self.src.len, self.pos + n);
        const slice = self.src[self.pos..end];
        self.pos = end;
        return Box.fromText(self.a, slice);
    }

    fn handleCommand(self: *Parser, cmd: []const u8) anyerror!Box {
        if (std.mem.eql(u8, cmd, "frac") or std.mem.eql(u8, cmd, "dfrac") or std.mem.eql(u8, cmd, "tfrac")) {
            const num = try self.parseGroupOrAtom();
            const den = try self.parseGroupOrAtom();
            const bar_w = @max(@max(num.width, den.width), 1) + 2;
            var bar_buf: std.ArrayList(u8) = .empty;
            try palette.repeatStr(&bar_buf, self.a, "─", bar_w);
            const bar_box = try Box.fromText(self.a, try bar_buf.toOwnedSlice(self.a));
            return Box.vstackCentered(self.a, &.{ num, bar_box, den }, num.height());
        }
        if (std.mem.eql(u8, cmd, "sqrt")) {
            self.skipSpaces();
            var idx_box: ?Box = null;
            if (self.peek() == '[') {
                self.pos += 1;
                idx_box = try self.parseSequence(']', null);
            }
            const inner = try self.parseGroupOrAtom();
            if (inner.height() <= 1) {
                var s: std.ArrayList(u8) = .empty;
                if (idx_box) |ib| {
                    if (try toUnicodeScriptAlloc(self.a, ib.rows[0], true)) |uni| {
                        try s.appendSlice(self.a, uni);
                    } else {
                        try s.appendSlice(self.a, ib.rows[0]);
                    }
                }
                try s.appendSlice(self.a, "√");
                if (inner.width > 1) {
                    try s.append(self.a, '(');
                    try s.appendSlice(self.a, inner.rows[0]);
                    try s.append(self.a, ')');
                } else {
                    try s.appendSlice(self.a, inner.rows[0]);
                }
                return Box.fromText(self.a, try s.toOwnedSlice(self.a));
            }
            // Multi-line radical box
            const h = inner.height();
            const rows = try self.a.alloc([]u8, h + 1);
            var top: std.ArrayList(u8) = .empty;
            try top.appendSlice(self.a, "  ┌");
            try palette.repeatStr(&top, self.a, "─", inner.width + 1);
            rows[0] = try top.toOwnedSlice(self.a);
            for (0..h) |r| {
                var line: std.ArrayList(u8) = .empty;
                if (r + 1 == h) {
                    try line.appendSlice(self.a, "╲ │ ");
                } else if (r == 0 and idx_box != null and idx_box.?.rows.len > 0) {
                    const lbl = idx_box.?.rows[0];
                    if (palette.visibleWidth(lbl) == 1) {
                        try line.appendSlice(self.a, lbl);
                        try line.appendSlice(self.a, " │ ");
                    } else {
                        try line.appendSlice(self.a, "  │ ");
                    }
                } else {
                    try line.appendSlice(self.a, "  │ ");
                }
                try line.appendSlice(self.a, inner.rows[r]);
                rows[r + 1] = try line.toOwnedSlice(self.a);
            }
            return .{ .rows = rows, .width = inner.width + 4, .baseline = inner.baseline + 1 };
        }
        if (std.mem.eql(u8, cmd, "left")) {
            const ld = self.readDelim();
            const inner = try self.parseSequence(null, "\\right");
            var rd: []const u8 = "";
            if (std.mem.startsWith(u8, self.src[self.pos..], "\\right")) {
                self.pos += "\\right".len;
                rd = self.readDelim();
            }
            return Box.wrapDelims(self.a, inner, ld, rd);
        }
        if (std.mem.eql(u8, cmd, "begin")) {
            const env_name = std.mem.trim(u8, self.readBracedRaw(), " \t");
            return self.parseEnvironment(env_name);
        }
        if (std.mem.eql(u8, cmd, "text") or std.mem.eql(u8, cmd, "mathrm") or std.mem.eql(u8, cmd, "mathbf") or
            std.mem.eql(u8, cmd, "mathit") or std.mem.eql(u8, cmd, "mathbb") or std.mem.eql(u8, cmd, "mathcal") or
            std.mem.eql(u8, cmd, "operatorname"))
        {
            const raw = self.readBracedRaw();
            if (std.mem.eql(u8, cmd, "mathbb")) {
                if (blackboardSymbol(std.mem.trim(u8, raw, " "))) |bb| return Box.fromText(self.a, bb);
            }
            return Box.fromText(self.a, raw);
        }
        if (std.mem.eql(u8, cmd, "hat") or std.mem.eql(u8, cmd, "bar") or std.mem.eql(u8, cmd, "vec") or
            std.mem.eql(u8, cmd, "tilde") or std.mem.eql(u8, cmd, "dot") or std.mem.eql(u8, cmd, "overline"))
        {
            const inner = try self.parseGroupOrAtom();
            if (inner.height() == 1 and inner.width == 1) {
                const mark: []const u8 = if (std.mem.eql(u8, cmd, "hat")) "\u{0302}" else if (std.mem.eql(u8, cmd, "bar") or std.mem.eql(u8, cmd, "overline")) "\u{0304}" else if (std.mem.eql(u8, cmd, "vec")) "\u{20D7}" else if (std.mem.eql(u8, cmd, "tilde")) "\u{0303}" else "\u{0307}";
                const combined = try std.fmt.allocPrint(self.a, "{s}{s}", .{ inner.rows[0], mark });
                return Box.fromText(self.a, combined);
            }
            if (std.mem.eql(u8, cmd, "overline") or std.mem.eql(u8, cmd, "bar")) {
                var bar: std.ArrayList(u8) = .empty;
                try palette.repeatStr(&bar, self.a, "─", @max(inner.width, 1));
                const bar_box = try Box.fromText(self.a, try bar.toOwnedSlice(self.a));
                return Box.vstackCentered(self.a, &.{ bar_box, inner }, inner.baseline + 1);
            }
            return inner;
        }
        if (std.mem.eql(u8, cmd, "binom")) {
            const top = try self.parseGroupOrAtom();
            const bot = try self.parseGroupOrAtom();
            const stacked = try Box.vstackCentered(self.a, &.{ top, bot }, top.height());
            return Box.wrapDelims(self.a, stacked, "(", ")");
        }
        if (std.mem.eql(u8, cmd, ",") or std.mem.eql(u8, cmd, ";") or std.mem.eql(u8, cmd, " ") or std.mem.eql(u8, cmd, "quad")) {
            return Box.fromText(self.a, if (std.mem.eql(u8, cmd, "quad")) "  " else " ");
        }
        if (std.mem.eql(u8, cmd, "qquad")) return Box.fromText(self.a, "    ");
        if (std.mem.eql(u8, cmd, "!")) return Box.empty(self.a);
        if (std.mem.eql(u8, cmd, "{")) return Box.fromText(self.a, "{");
        if (std.mem.eql(u8, cmd, "}")) return Box.fromText(self.a, "}");
        if (std.mem.eql(u8, cmd, "|")) return Box.fromText(self.a, "‖");
        if (std.mem.eql(u8, cmd, "\\")) return Box.fromText(self.a, " ");

        if (lookupSymbol(cmd)) |sym| return Box.fromText(self.a, sym);
        if (lookupFunction(cmd)) |fn_name| return Box.fromText(self.a, fn_name);
        return Box.fromText(self.a, cmd);
    }

    fn readDelim(self: *Parser) []const u8 {
        self.skipSpaces();
        if (self.eof()) return "";
        if (self.peek().? == '\\') {
            const cmd = self.readCommand();
            if (std.mem.eql(u8, cmd, "{")) return "{";
            if (std.mem.eql(u8, cmd, "}")) return "}";
            if (std.mem.eql(u8, cmd, "|")) return "‖";
            if (std.mem.eql(u8, cmd, "langle")) return "⟨";
            if (std.mem.eql(u8, cmd, "rangle")) return "⟩";
            if (std.mem.eql(u8, cmd, "lfloor")) return "⌊";
            if (std.mem.eql(u8, cmd, "rfloor")) return "⌋";
            if (std.mem.eql(u8, cmd, "lceil")) return "⌈";
            if (std.mem.eql(u8, cmd, "rceil")) return "⌉";
            return cmd;
        }
        const ch = self.src[self.pos .. self.pos + 1];
        self.pos += 1;
        return if (std.mem.eql(u8, ch, ".")) "" else ch;
    }

    fn parseEnvironment(self: *Parser, env_name: []const u8) anyerror!Box {
        const end_marker = try std.fmt.allocPrint(self.a, "\\end{{{s}}}", .{env_name});
        const start = self.pos;
        const end_idx = std.mem.indexOfPos(u8, self.src, start, end_marker) orelse self.src.len;
        const inner_src = self.src[start..end_idx];
        self.pos = if (end_idx < self.src.len) end_idx + end_marker.len else self.src.len;

        // Split rows by `\\` and columns by `&`
        var grid: std.ArrayList([]Box) = .empty;
        var max_cols: usize = 0;
        var row_it = std.mem.splitSequence(u8, inner_src, "\\\\");
        while (row_it.next()) |raw_row| {
            const trimmed_row = std.mem.trim(u8, raw_row, " \t\r\n");
            if (trimmed_row.len == 0) continue;
            var cols: std.ArrayList(Box) = .empty;
            var col_it = std.mem.splitScalar(u8, trimmed_row, '&');
            while (col_it.next()) |cell| {
                var sub = Parser{ .a = self.a, .src = std.mem.trim(u8, cell, " \t\r\n"), .depth = self.depth + 1 };
                try cols.append(self.a, try sub.parseSequence(null, null));
            }
            max_cols = @max(max_cols, cols.items.len);
            try grid.append(self.a, try cols.toOwnedSlice(self.a));
        }
        if (grid.items.len == 0 or max_cols == 0) return Box.empty(self.a);

        const col_widths = try self.a.alloc(usize, max_cols);
        @memset(col_widths, 0);
        for (grid.items) |row| {
            for (row, 0..) |cell, c| col_widths[c] = @max(col_widths[c], cell.width);
        }

        const is_cases = std.mem.eql(u8, env_name, "cases");
        const is_align = std.mem.startsWith(u8, env_name, "align") or std.mem.eql(u8, env_name, "gathered");
        var rendered_rows: std.ArrayList(Box) = .empty;
        for (grid.items) |row| {
            var row_cells: std.ArrayList(Box) = .empty;
            for (0..max_cols) |c| {
                if (c > 0) try row_cells.append(self.a, try Box.fromText(self.a, if (is_align) " " else "  "));
                const cell = if (c < row.len) row[c] else try Box.empty(self.a);
                const padded_rows = try self.a.alloc([]u8, cell.height());
                for (cell.rows, 0..) |cr, ri| {
                    padded_rows[ri] = try Box.paddedRow(self.a, cr, col_widths[c], if (is_cases or is_align) .left else .center);
                }
                try row_cells.append(self.a, .{ .rows = padded_rows, .width = col_widths[c], .baseline = cell.baseline });
            }
            try rendered_rows.append(self.a, try Box.hcat(self.a, row_cells.items));
        }

        var all_lines: std.ArrayList([]u8) = .empty;
        var total_w: usize = 0;
        for (rendered_rows.items) |rb| {
            total_w = @max(total_w, rb.width);
            for (rb.rows) |line| try all_lines.append(self.a, line);
        }
        const matrix_box: Box = .{
            .rows = try all_lines.toOwnedSlice(self.a),
            .width = total_w,
            .baseline = all_lines.items.len / 2,
        };
        if (std.mem.eql(u8, env_name, "bmatrix")) return Box.wrapDelims(self.a, matrix_box, "[", "]");
        if (std.mem.eql(u8, env_name, "pmatrix")) return Box.wrapDelims(self.a, matrix_box, "(", ")");
        if (std.mem.eql(u8, env_name, "Bmatrix")) return Box.wrapDelims(self.a, matrix_box, "{", "}");
        if (std.mem.eql(u8, env_name, "vmatrix")) return Box.wrapDelims(self.a, matrix_box, "|", "|");
        if (std.mem.eql(u8, env_name, "Vmatrix")) return Box.wrapDelims(self.a, matrix_box, "‖", "‖");
        if (is_cases) return Box.wrapDelims(self.a, matrix_box, "{", "");
        return matrix_box;
    }
};

fn bigOpSymbol(cmd: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, cmd, "sum")) return "∑";
    if (std.mem.eql(u8, cmd, "prod")) return "∏";
    if (std.mem.eql(u8, cmd, "int")) return "∫";
    if (std.mem.eql(u8, cmd, "iint")) return "∬";
    if (std.mem.eql(u8, cmd, "iiint")) return "∭";
    if (std.mem.eql(u8, cmd, "oint")) return "∮";
    if (std.mem.eql(u8, cmd, "bigcup")) return "⋃";
    if (std.mem.eql(u8, cmd, "bigcap")) return "⋂";
    if (std.mem.eql(u8, cmd, "lim")) return "lim";
    if (std.mem.eql(u8, cmd, "sup")) return "sup";
    if (std.mem.eql(u8, cmd, "inf")) return "inf";
    if (std.mem.eql(u8, cmd, "max")) return "max";
    if (std.mem.eql(u8, cmd, "min")) return "min";
    return null;
}

fn blackboardSymbol(raw: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, raw, "R")) return "ℝ";
    if (std.mem.eql(u8, raw, "N")) return "ℕ";
    if (std.mem.eql(u8, raw, "Z")) return "ℤ";
    if (std.mem.eql(u8, raw, "Q")) return "ℚ";
    if (std.mem.eql(u8, raw, "C")) return "ℂ";
    if (std.mem.eql(u8, raw, "E")) return "𝔼";
    if (std.mem.eql(u8, raw, "P")) return "ℙ";
    return null;
}

fn lookupFunction(cmd: []const u8) ?[]const u8 {
    const fns = [_][]const u8{
        "sin",  "cos",  "tan",  "cot", "sec", "csc",  "arcsin", "arccos", "arctan",
        "sinh", "cosh", "tanh", "log", "ln",  "exp",  "det",    "dim",    "ker",
        "gcd",  "deg",  "arg",  "Pr",  "mod", "bmod", "pmod",
    };
    for (fns) |f| {
        if (std.mem.eql(u8, cmd, f)) return f;
    }
    return null;
}

fn lookupSymbol(cmd: []const u8) ?[]const u8 {
    const map = .{
        .{ "alpha", "α" },
        .{ "beta", "β" },
        .{ "gamma", "γ" },
        .{ "delta", "δ" },
        .{ "epsilon", "ε" },
        .{ "varepsilon", "ε" },
        .{ "zeta", "ζ" },
        .{ "eta", "η" },
        .{ "theta", "θ" },
        .{ "vartheta", "ϑ" },
        .{ "iota", "ι" },
        .{ "kappa", "κ" },
        .{ "lambda", "λ" },
        .{ "mu", "μ" },
        .{ "nu", "ν" },
        .{ "xi", "ξ" },
        .{ "pi", "π" },
        .{ "rho", "ρ" },
        .{ "varrho", "ϱ" },
        .{ "sigma", "σ" },
        .{ "tau", "τ" },
        .{ "upsilon", "υ" },
        .{ "phi", "φ" },
        .{ "varphi", "φ" },
        .{ "chi", "χ" },
        .{ "psi", "ψ" },
        .{ "omega", "ω" },
        .{ "Gamma", "Γ" },
        .{ "Delta", "Δ" },
        .{ "Theta", "Θ" },
        .{ "Lambda", "Λ" },
        .{ "Xi", "Ξ" },
        .{ "Pi", "Π" },
        .{ "Sigma", "Σ" },
        .{ "Upsilon", "Υ" },
        .{ "Phi", "Φ" },
        .{ "Psi", "Ψ" },
        .{ "Omega", "Ω" },
        .{ "infty", "∞" },
        .{ "partial", "∂" },
        .{ "nabla", "∇" },
        .{ "pm", " ± " },
        .{ "mp", " ∓ " },
        .{ "times", " × " },
        .{ "cdot", " · " },
        .{ "div", " ÷ " },
        .{ "circ", " ∘ " },
        .{ "star", " ⋆ " },
        .{ "ast", " ∗ " },
        .{ "oplus", " ⊕ " },
        .{ "otimes", " ⊗ " },
        .{ "approx", " ≈ " },
        .{ "neq", " ≠ " },
        .{ "ne", " ≠ " },
        .{ "leq", " ≤ " },
        .{ "le", " ≤ " },
        .{ "geq", " ≥ " },
        .{ "ge", " ≥ " },
        .{ "equiv", " ≡ " },
        .{ "sim", " ∼ " },
        .{ "simeq", " ≃ " },
        .{ "cong", " ≅ " },
        .{ "propto", " ∝ " },
        .{ "ll", " ≪ " },
        .{ "gg", " ≫ " },
        .{ "forall", "∀" },
        .{ "exists", "∃" },
        .{ "nexists", "∄" },
        .{ "neg", "¬" },
        .{ "lnot", "¬" },
        .{ "land", " ∧ " },
        .{ "lor", " ∨ " },
        .{ "in", " ∈ " },
        .{ "notin", " ∉ " },
        .{ "ni", " ∋ " },
        .{ "subset", " ⊂ " },
        .{ "subseteq", " ⊆ " },
        .{ "supset", " ⊃ " },
        .{ "supseteq", " ⊇ " },
        .{ "cup", " ∪ " },
        .{ "cap", " ∩ " },
        .{ "setminus", " ∖ " },
        .{ "emptyset", "∅" },
        .{ "varnothing", "∅" },
        .{ "to", " → " },
        .{ "rightarrow", " → " },
        .{ "leftarrow", " ← " },
        .{ "leftrightarrow", " ↔ " },
        .{ "Rightarrow", " ⇒ " },
        .{ "Leftarrow", " ⇐ " },
        .{ "Leftrightarrow", " ⇔ " },
        .{ "implies", " ⟹ " },
        .{ "iff", " ⟺ " },
        .{ "mapsto", " ↦ " },
        .{ "dots", "…" },
        .{ "ldots", "…" },
        .{ "cdots", "⋯" },
        .{ "vdots", "⋮" },
        .{ "ddots", "⋱" },
        .{ "prime", "′" },
        .{ "degree", "°" },
        .{ "angle", "∠" },
        .{ "perp", " ⊥ " },
        .{ "parallel", " ∥ " },
        .{ "hbar", "ℏ" },
        .{ "ell", "ℓ" },
        .{ "Re", "ℜ" },
        .{ "Im", "ℑ" },
        .{ "aleph", "ℵ" },
        .{ "langle", "⟨" },
        .{ "rangle", "⟩" },
        .{ "lfloor", "⌊" },
        .{ "rfloor", "⌋" },
        .{ "lceil", "⌈" },
        .{ "rceil", "⌉" },
        .{ "mid", " │ " },
    };
    inline for (map) |entry| {
        if (std.mem.eql(u8, cmd, entry[0])) return entry[1];
    }
    return null;
}

fn toUnicodeScriptAlloc(a: std.mem.Allocator, text: []const u8, sup: bool) !?[]u8 {
    if (text.len == 0) return null;
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        const mapped: ?[]const u8 = if (sup) switch (c) {
            '0' => "⁰",
            '1' => "¹",
            '2' => "²",
            '3' => "³",
            '4' => "⁴",
            '5' => "⁵",
            '6' => "⁶",
            '7' => "⁷",
            '8' => "⁸",
            '9' => "⁹",
            '+' => "⁺",
            '-' => "⁻",
            '=' => "⁼",
            '(' => "⁽",
            ')' => "⁾",
            'n' => "ⁿ",
            'i' => "ⁱ",
            'T' => "ᵀ",
            ' ' => "",
            else => null,
        } else switch (c) {
            '0' => "₀",
            '1' => "₁",
            '2' => "₂",
            '3' => "₃",
            '4' => "₄",
            '5' => "₅",
            '6' => "₆",
            '7' => "₇",
            '8' => "₈",
            '9' => "₉",
            '+' => "₊",
            '-' => "₋",
            '=' => "₌",
            '(' => "₍",
            ')' => "₎",
            'a' => "ₐ",
            'e' => "ₑ",
            'h' => "ₕ",
            'i' => "ᵢ",
            'j' => "ⱼ",
            'k' => "ₖ",
            'l' => "ₗ",
            'm' => "ₘ",
            'n' => "ₙ",
            'o' => "ₒ",
            'p' => "ₚ",
            'r' => "ᵣ",
            's' => "ₛ",
            't' => "ₜ",
            'u' => "ᵤ",
            'v' => "ᵥ",
            'x' => "ₓ",
            ' ' => "",
            else => null,
        };
        const m = mapped orelse {
            out.deinit(a);
            return null;
        };
        try out.appendSlice(a, m);
    }
    return try out.toOwnedSlice(a);
}

pub fn renderAlloc(a: std.mem.Allocator, pal: palette.Palette, src: []const u8, width: usize) ![]u8 {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const aa = arena.allocator();

    const trimmed = std.mem.trim(u8, src, " \t\r\n");
    if (trimmed.len == 0) return a.dupe(u8, "");

    var parser = Parser{ .a = aa, .src = trimmed };
    const box = try parser.parseSequence(null, null);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    const inner_w = @min(@max(box.width + 4, 16), @max(width, 20));
    // Subtle top/bottom frame or clean left accent bar for equations
    for (box.rows, 0..) |row, idx| {
        if (idx > 0) try out.append(a, '\n');
        try pal.paint(&out, a, pal.accent, "┃");
        try out.appendSlice(a, "  ");
        const clean_row = std.mem.trimEnd(u8, row, " ");
        try styleMathLine(&out, a, pal, clean_row);
    }
    _ = inner_w;
    return out.toOwnedSlice(a);
}

fn styleMathLine(out: *std.ArrayList(u8), a: std.mem.Allocator, pal: palette.Palette, line: []const u8) !void {
    if (pal.mode == .none) {
        try out.appendSlice(a, line);
        return;
    }
    var i: usize = 0;
    while (i < line.len) {
        const n = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        const end = @min(line.len, i + n);
        const slice = line[i..end];
        const cp = std.unicode.utf8Decode(slice) catch 0;
        if (cp >= '0' and cp <= '9') {
            try pal.paint(out, a, pal.number, slice);
        } else if (cp == 0x2500 or cp == 0x2502 or cp == 0x250C or cp == 0x2572 or
            (cp >= 0x239B and cp <= 0x23AD))
        {
            // Fraction bars, radical lines, tall brackets
            try pal.paint(out, a, pal.border, slice);
        } else if (cp == 0x2211 or cp == 0x220F or cp == 0x222B or cp == 0x222C or cp == 0x222E or
            cp == 0x221A or cp == 0x221E or cp == 0x2202 or cp == 0x2207 or
            (cp >= 0x0391 and cp <= 0x03C9))
        {
            // Big ops, Greek, calculus symbols
            try pal.paint(out, a, pal.accent, slice);
        } else if (cp == '+' or cp == '-' or cp == '=' or cp == 0x00B1 or cp == 0x00D7 or
            cp == 0x2248 or cp == 0x2260 or cp == 0x2264 or cp == 0x2265 or cp == 0x2192 or cp == 0x21D2)
        {
            try pal.paint(out, a, pal.secondary, slice);
        } else {
            try pal.paint(out, a, pal.text, slice);
        }
        i = end;
    }
}

test "latex renders fractions, roots, sums, Greek letters, and matrices cleanly" {
    const a = std.testing.allocator;
    const pal = palette.Palette.init(.none, .amber);

    const frac = try renderAlloc(a, pal, "\\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}", 80);
    defer a.free(frac);
    try std.testing.expect(std.mem.indexOf(u8, frac, "±") != null);
    try std.testing.expect(std.mem.indexOf(u8, frac, "√(b² - 4ac)") != null);
    try std.testing.expect(std.mem.indexOf(u8, frac, "───") != null);
    try std.testing.expect(std.mem.indexOf(u8, frac, "2a") != null);

    const sum = try renderAlloc(a, pal, "\\sum_{i=1}^{n} i^2 = \\frac{n(n+1)(2n+1)}{6}", 80);
    defer a.free(sum);
    try std.testing.expect(std.mem.indexOf(u8, sum, "∑") != null);
    try std.testing.expect(std.mem.indexOf(u8, sum, "i = 1") != null);

    const mat = try renderAlloc(a, pal, "A = \\begin{bmatrix} 1 & 2 \\\\ 3 & 4 \\end{bmatrix}", 80);
    defer a.free(mat);
    try std.testing.expect(std.mem.indexOf(u8, mat, "⎡") != null);
    try std.testing.expect(std.mem.indexOf(u8, mat, "⎦") != null);
}
