//! Dual-scope atomic memory store with bilingual English/CJK BM25 search and bounded context snippets.
const std = @import("std");

pub const max_entries: usize = 500;
pub const max_key_bytes: usize = 128;
pub const max_value_bytes: usize = 8 * 1024;
pub const max_snippet_bytes: usize = 3600;
const max_store_file_bytes: usize = 8 * 1024 * 1024;

pub const Scope = enum {
    project,
    global,

    pub fn label(self: Scope) []const u8 {
        return switch (self) {
            .project => "project",
            .global => "global",
        };
    }
};

pub const SearchScope = enum {
    all,
    project,
    global,

    pub fn label(self: SearchScope) []const u8 {
        return switch (self) {
            .all => "all",
            .project => "project",
            .global => "global",
        };
    }
};

pub const Entry = struct {
    key: []const u8,
    value: []const u8,
    tags: []const []const u8 = &.{},
    pinned: bool = false,
    updated_at: i64 = 0,
    scope: Scope = .project,
};

pub const StoreData = struct {
    entries: std.StringArrayHashMapUnmanaged(Entry) = .empty,
    turns: u64 = 0,
    last_turn_at: i64 = 0,
};

pub const ScoredEntry = struct {
    entry: Entry,
    score: f64 = 0,
};

pub fn resolveAgentDir(a: std.mem.Allocator, env: *const std.process.Environ.Map) ![]const u8 {
    if (env.get("ZPI_AGENT_DIR")) |dir| {
        if (dir.len > 0) return dir;
    }
    if (env.get("PI_CODING_AGENT_DIR")) |dir| {
        if (dir.len > 0) return dir;
    }
    const home = env.get("HOME") orelse return error.MissingHome;
    return try std.fs.path.join(a, &.{ home, ".zpi", "agent" });
}

pub fn storePath(a: std.mem.Allocator, env: *const std.process.Environ.Map, cwd: []const u8, scope: Scope) ![]const u8 {
    return switch (scope) {
        .project => try std.fs.path.join(a, &.{ cwd, ".zpi", "memories.json" }),
        .global => blk: {
            const agent_dir = try resolveAgentDir(a, env);
            break :blk try std.fs.path.join(a, &.{ agent_dir, "memories.json" });
        },
    };
}

pub fn nowSeconds(io: std.Io) i64 {
    return @intCast(@divTrunc(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s));
}

pub fn loadStore(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, cwd: []const u8, scope: Scope) StoreData {
    const path = storePath(a, env, cwd, scope) catch return .{};
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(max_store_file_bytes)) catch return .{};
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .parse_numbers = true }) catch return .{};
    if (parsed != .object) return .{};

    var out: StoreData = .{};
    if (parsed.object.get("stats")) |st| {
        if (st == .object) {
            if (st.object.get("turns")) |t| {
                if (t == .integer and t.integer >= 0) out.turns = @intCast(t.integer);
            }
            if (st.object.get("lastTurnAt")) |lt| {
                if (lt == .integer) out.last_turn_at = lt.integer;
            }
        }
    }
    if (parsed.object.get("entries")) |entries_val| {
        if (entries_val == .object) {
            var it = entries_val.object.iterator();
            while (it.next()) |kv| {
                if (kv.value_ptr.* != .object) continue;
                const obj = kv.value_ptr.object;
                const val_v = obj.get("value") orelse continue;
                if (val_v != .string) continue;
                var tags_list: std.ArrayList([]const u8) = .empty;
                if (obj.get("tags")) |tv| {
                    if (tv == .array) {
                        for (tv.array.items) |item| {
                            if (item == .string and item.string.len > 0) {
                                tags_list.append(a, item.string) catch continue;
                            }
                        }
                    }
                }
                const pinned = if (obj.get("pinned")) |pv| (pv == .bool and pv.bool) else false;
                const updated_at: i64 = if (obj.get("updatedAt")) |uv| switch (uv) {
                    .integer => |n| n,
                    else => 0,
                } else 0;
                out.entries.put(a, kv.key_ptr.*, .{
                    .key = kv.key_ptr.*,
                    .value = val_v.string,
                    .tags = tags_list.items,
                    .pinned = pinned,
                    .updated_at = updated_at,
                    .scope = scope,
                }) catch continue;
            }
        }
    }
    return out;
}

pub fn saveStore(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, cwd: []const u8, scope: Scope, data: StoreData) !void {
    const path = try storePath(a, env, cwd, scope);
    if (std.fs.path.dirname(path)) |parent| {
        try std.Io.Dir.cwd().createDirPath(io, parent);
    }

    var entries_obj: std.json.ObjectMap = .empty;
    var it = data.entries.iterator();
    while (it.next()) |kv| {
        const e = kv.value_ptr.*;
        var item_obj: std.json.ObjectMap = .empty;
        try item_obj.put(a, "value", .{ .string = e.value });
        var tags_arr = std.json.Array.init(a);
        for (e.tags) |t| try tags_arr.append(.{ .string = t });
        try item_obj.put(a, "tags", .{ .array = tags_arr });
        try item_obj.put(a, "pinned", .{ .bool = e.pinned });
        try item_obj.put(a, "updatedAt", .{ .integer = e.updated_at });
        try entries_obj.put(a, kv.key_ptr.*, .{ .object = item_obj });
    }

    var stats_obj: std.json.ObjectMap = .empty;
    try stats_obj.put(a, "turns", .{ .integer = @intCast(data.turns) });
    try stats_obj.put(a, "lastTurnAt", .{ .integer = data.last_turn_at });

    var root: std.json.ObjectMap = .empty;
    try root.put(a, "version", .{ .integer = 1 });
    try root.put(a, "entries", .{ .object = entries_obj });
    try root.put(a, "stats", .{ .object = stats_obj });

    const encoded = try std.json.Stringify.valueAlloc(a, std.json.Value{ .object = root }, .{ .whitespace = .indent_2 });
    const payload = try std.fmt.allocPrint(a, "{s}\n", .{encoded});

    var rand: [8]u8 = undefined;
    io.random(&rand);
    const tmp_path = try std.fmt.allocPrint(a, "{s}.{x}.tmp", .{ path, &rand });
    const fd = try std.posix.openat(
        std.Io.Dir.cwd().handle,
        tmp_path,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true },
        0o600,
    );
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    var ok = false;
    defer {
        file.close(io);
        if (!ok) std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};
    }
    try file.writeStreamingAll(io, payload);
    try std.Io.Dir.rename(std.Io.Dir.cwd(), tmp_path, std.Io.Dir.cwd(), path, io);
    ok = true;
}

pub fn collectRecords(a: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, cwd: []const u8, scope: SearchScope) ![]Entry {
    var list: std.ArrayList(Entry) = .empty;
    if (scope == .all or scope == .project) {
        const ps = loadStore(a, io, env, cwd, .project);
        var it = ps.entries.iterator();
        while (it.next()) |kv| try list.append(a, kv.value_ptr.*);
    }
    if (scope == .all or scope == .global) {
        const gs = loadStore(a, io, env, cwd, .global);
        var it = gs.entries.iterator();
        while (it.next()) |kv| try list.append(a, kv.value_ptr.*);
    }
    return list.items;
}

fn isCjk(cp: u21) bool {
    return (cp >= 0x3400 and cp <= 0x9FFF) or (cp >= 0xF900 and cp <= 0xFAFF);
}

fn isAsciiWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

pub fn tokenize(a: std.mem.Allocator, text: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    var prev_cjk_slice: ?[]const u8 = null;

    while (i < text.len) {
        const byte = text[i];
        if (byte < 0x80) {
            prev_cjk_slice = null;
            if (isAsciiWord(byte)) {
                const start = i;
                while (i < text.len and text[i] < 0x80 and isAsciiWord(text[i])) : (i += 1) {}
                const raw = text[start..i];
                const lower = try std.ascii.allocLowerString(a, raw);
                try out.append(a, lower);
                if (std.mem.indexOfAny(u8, lower, "-_.") != null) {
                    var parts = std.mem.tokenizeAny(u8, lower, "-_.");
                    while (parts.next()) |part| {
                        if (part.len >= 2) try out.append(a, part);
                    }
                }
            } else {
                i += 1;
            }
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch {
                prev_cjk_slice = null;
                i += 1;
                continue;
            };
            if (i + seq_len > text.len) break;
            const slice = text[i .. i + seq_len];
            const cp = std.unicode.utf8Decode(slice) catch {
                prev_cjk_slice = null;
                i += 1;
                continue;
            };
            i += seq_len;
            if (isCjk(cp)) {
                try out.append(a, slice);
                if (prev_cjk_slice) |prev| {
                    const bigram = try std.fmt.allocPrint(a, "{s}{s}", .{ prev, slice });
                    try out.append(a, bigram);
                }
                prev_cjk_slice = slice;
            } else {
                prev_cjk_slice = null;
            }
        }
    }
    return out.items;
}

fn containsIgnoreCaseAscii(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0 or needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var match = true;
        for (0..needle.len) |j| {
            const a_ch = haystack[i + j];
            const b_ch = needle[j];
            if (a_ch < 0x80 and b_ch < 0x80) {
                if (std.ascii.toLower(a_ch) != std.ascii.toLower(b_ch)) {
                    match = false;
                    break;
                }
            } else if (a_ch != b_ch) {
                match = false;
                break;
            }
        }
        if (match) return true;
    }
    return false;
}

fn buildTf(a: std.mem.Allocator, tokens: []const []const u8) !std.StringHashMapUnmanaged(u32) {
    var tf: std.StringHashMapUnmanaged(u32) = .empty;
    for (tokens) |t| {
        const gop = try tf.getOrPut(a, t);
        if (gop.found_existing) gop.value_ptr.* += 1 else gop.value_ptr.* = 1;
    }
    return tf;
}

fn defaultCompare(_: void, a_item: ScoredEntry, b_item: ScoredEntry) bool {
    if (a_item.entry.pinned != b_item.entry.pinned) return a_item.entry.pinned;
    if (a_item.entry.scope != b_item.entry.scope) return a_item.entry.scope == .project;
    if (a_item.entry.updated_at != b_item.entry.updated_at) return a_item.entry.updated_at > b_item.entry.updated_at;
    return std.mem.order(u8, a_item.entry.key, b_item.entry.key) == .lt;
}

fn scoreCompare(_: void, a_item: ScoredEntry, b_item: ScoredEntry) bool {
    if (a_item.score != b_item.score) return a_item.score > b_item.score;
    return a_item.entry.updated_at > b_item.entry.updated_at;
}

pub fn searchRecords(
    a: std.mem.Allocator,
    records: []const Entry,
    query: []const u8,
    tag_filter: []const u8,
    limit: usize,
) ![]ScoredEntry {
    const clean_tag = std.mem.trim(u8, tag_filter, " \t\r\n");
    var filtered: std.ArrayList(Entry) = .empty;
    for (records) |rec| {
        if (clean_tag.len > 0) {
            var has_tag = false;
            for (rec.tags) |t| {
                if (std.ascii.eqlIgnoreCase(t, clean_tag)) {
                    has_tag = true;
                    break;
                }
            }
            if (!has_tag) continue;
        }
        try filtered.append(a, rec);
    }

    const clean_query = std.mem.trim(u8, query, " \t\r\n");
    if (clean_query.len == 0) {
        var out: std.ArrayList(ScoredEntry) = .empty;
        for (filtered.items) |rec| try out.append(a, .{ .entry = rec, .score = 0 });
        std.mem.sort(ScoredEntry, out.items, {}, defaultCompare);
        return out.items[0..@min(limit, out.items.len)];
    }

    const raw_q_tokens = try tokenize(a, clean_query);
    var q_seen: std.StringHashMapUnmanaged(void) = .empty;
    var q_tokens: std.ArrayList([]const u8) = .empty;
    for (raw_q_tokens) |qt| {
        const gop = try q_seen.getOrPut(a, qt);
        if (!gop.found_existing) try q_tokens.append(a, qt);
    }
    if (q_tokens.items.len == 0 or filtered.items.len == 0) return &.{};

    const DocInfo = struct {
        rec: Entry,
        key_tf: std.StringHashMapUnmanaged(u32),
        tag_tf: std.StringHashMapUnmanaged(u32),
        val_tf: std.StringHashMapUnmanaged(u32),
        doc_len: f64,
    };

    var docs = try a.alloc(DocInfo, filtered.items.len);
    var total_len: f64 = 0;
    for (filtered.items, 0..) |rec, idx| {
        const k_toks = try tokenize(a, rec.key);
        const joined_tags = try std.mem.join(a, " ", rec.tags);
        const t_toks = try tokenize(a, joined_tags);
        const v_toks = try tokenize(a, rec.value);
        const dlen: f64 = @floatFromInt(@max(@as(usize, 1), k_toks.len + t_toks.len + v_toks.len));
        total_len += dlen;
        docs[idx] = .{
            .rec = rec,
            .key_tf = try buildTf(a, k_toks),
            .tag_tf = try buildTf(a, t_toks),
            .val_tf = try buildTf(a, v_toks),
            .doc_len = dlen,
        };
    }

    const n_docs: f64 = @floatFromInt(docs.len);
    const avg_len: f64 = @max(1.0, total_len / n_docs);
    var df: std.StringHashMapUnmanaged(usize) = .empty;
    for (q_tokens.items) |qt| {
        var count: usize = 0;
        for (docs) |d| {
            if (d.key_tf.contains(qt) or d.tag_tf.contains(qt) or d.val_tf.contains(qt)) count += 1;
        }
        try df.put(a, qt, count);
    }

    const k1: f64 = 1.2;
    const b_param: f64 = 0.75;
    var scored: std.ArrayList(ScoredEntry) = .empty;

    for (docs) |d| {
        var score: f64 = 0;
        for (q_tokens.items) |qt| {
            const doc_freq = df.get(qt) orelse 0;
            if (doc_freq == 0) continue;
            const df_f: f64 = @floatFromInt(doc_freq);
            const idf = @log(1.0 + (n_docs - df_f + 0.5) / (df_f + 0.5));
            const kf: f64 = @floatFromInt(d.key_tf.get(qt) orelse 0);
            const tf: f64 = @floatFromInt(d.tag_tf.get(qt) orelse 0);
            const vf: f64 = @floatFromInt(d.val_tf.get(qt) orelse 0);
            const wtf = kf * 3.0 + tf * 2.5 + vf * 1.0;
            if (wtf > 0) {
                score += idf * ((wtf * (k1 + 1.0)) / (wtf + k1 * (1.0 - b_param + b_param * (d.doc_len / avg_len))));
            }
        }
        if (containsIgnoreCaseAscii(d.rec.key, clean_query)) {
            score += 2.0;
        } else if (containsIgnoreCaseAscii(d.rec.value, clean_query)) {
            score += 0.8;
        }
        if (score > 0) {
            if (d.rec.pinned) score += 0.35;
            if (d.rec.scope == .project) score += 0.15;
            try scored.append(a, .{ .entry = d.rec, .score = score });
        }
    }

    std.mem.sort(ScoredEntry, scored.items, {}, scoreCompare);
    return scored.items[0..@min(limit, scored.items.len)];
}

fn snippetRank(e: Entry) u8 {
    if (e.pinned and e.scope == .project) return 0;
    if (e.pinned and e.scope == .global) return 1;
    if (e.scope == .project) return 2;
    return 3;
}

fn snippetCompare(_: void, a_item: Entry, b_item: Entry) bool {
    const ra = snippetRank(a_item);
    const rb = snippetRank(b_item);
    if (ra != rb) return ra < rb;
    if (a_item.updated_at != b_item.updated_at) return a_item.updated_at > b_item.updated_at;
    return std.mem.order(u8, a_item.key, b_item.key) == .lt;
}

pub fn buildContextSnippet(
    a: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    max_bytes: usize,
) !?[]const u8 {
    const records = try collectRecords(a, io, env, cwd, .all);
    if (records.len == 0) return null;

    std.mem.sort(Entry, records, {}, snippetCompare);

    const header = "Persistent memories (use `zpi_memory__recall` to search all, `zpi_memory__remember` to update):";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, header);
    var included: usize = 0;

    for (records) |r| {
        var compact: std.ArrayList(u8) = .empty;
        var prev_space = false;
        for (std.mem.trim(u8, r.value, " \t\r\n")) |ch| {
            if (ch == '\r' or ch == '\n' or ch == '\t' or ch == ' ') {
                if (!prev_space) {
                    try compact.append(a, ' ');
                    prev_space = true;
                }
            } else {
                try compact.append(a, ch);
                prev_space = false;
            }
            if (compact.items.len >= 260) break;
        }
        const pin_tag = if (r.pinned) "[pinned] " else "";
        const scope_tag = if (r.scope == .global) "[global] " else "";
        const tags_joined = if (r.tags.len > 0) try std.fmt.allocPrint(a, " ({s})", .{try std.mem.join(a, ", ", r.tags)}) else "";
        const row = try std.fmt.allocPrint(a, "\n- {s}{s}{s}{s}: {s}", .{ pin_tag, scope_tag, r.key, tags_joined, compact.items });
        if (out.items.len + row.len + 64 > max_bytes) break;
        try out.appendSlice(a, row);
        included += 1;
    }

    if (included == 0) return null;
    if (records.len > included) {
        const tail = try std.fmt.allocPrint(a, "\n- ... ({d} more memories available via zpi_memory__recall)", .{records.len - included});
        try out.appendSlice(a, tail);
    }
    return out.items;
}

test "memory store: dual scope persistence, bilingual BM25 search, and bounded context snippet" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const ws = try std.fs.path.join(a, &.{ root, "ws" });
    const agent_dir = try std.fs.path.join(a, &.{ root, "agent" });
    try std.Io.Dir.cwd().createDirPath(io, ws);
    try std.Io.Dir.cwd().createDirPath(io, agent_dir);

    var env = std.process.Environ.Map.init(a);
    try env.put("ZPI_AGENT_DIR", agent_dir);

    // Empty store returns null context snippet
    try std.testing.expect((try buildContextSnippet(a, io, &env, ws, max_snippet_bytes)) == null);

    var proj = loadStore(a, io, &env, ws, .project);
    try proj.entries.put(a, "build-cmd", .{
        .key = "build-cmd",
        .value = "Use zig build test -Ddebug for fast unit tests",
        .tags = &.{ "zig", "ci" },
        .pinned = true,
        .updated_at = 100,
        .scope = .project,
    });
    try proj.entries.put(a, "release-rule", .{
        .key = "release-rule",
        .value = "发布前必须通过全平台 CI，遵循语义化版本规范",
        .tags = &.{"规范"},
        .pinned = false,
        .updated_at = 200,
        .scope = .project,
    });
    try saveStore(a, io, &env, ws, .project, proj);

    var glob = loadStore(a, io, &env, ws, .global);
    try glob.entries.put(a, "reply-lang", .{
        .key = "reply-lang",
        .value = "Prefer concise Chinese responses",
        .tags = &.{"style"},
        .pinned = true,
        .updated_at = 150,
        .scope = .global,
    });
    try saveStore(a, io, &env, ws, .global, glob);

    const all = try collectRecords(a, io, &env, ws, .all);
    try std.testing.expectEqual(@as(usize, 3), all.len);

    // English BM25 search
    const en_hits = try searchRecords(a, all, "zig debug tests", "", 10);
    try std.testing.expectEqual(@as(usize, 1), en_hits.len);
    try std.testing.expectEqualStrings("build-cmd", en_hits[0].entry.key);

    // Chinese BM25 search
    const zh_hits = try searchRecords(a, all, "语义化版本", "", 10);
    try std.testing.expectEqual(@as(usize, 1), zh_hits.len);
    try std.testing.expectEqualStrings("release-rule", zh_hits[0].entry.key);

    // Context snippet orders pinned project -> pinned global -> recent project
    const snippet = (try buildContextSnippet(a, io, &env, ws, max_snippet_bytes)).?;
    const idx_proj = std.mem.indexOf(u8, snippet, "build-cmd").?;
    const idx_glob = std.mem.indexOf(u8, snippet, "reply-lang").?;
    const idx_rest = std.mem.indexOf(u8, snippet, "release-rule").?;
    try std.testing.expect(idx_proj < idx_glob and idx_glob < idx_rest);
}
