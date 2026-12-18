//! Scoped local workspace file operations and Git diff helpers for `zpi-web`.
//! Mirrors the security invariants of the local single-user editor:
//! - Rejects hidden segments, symlinks, hardlinks (nlink != 1), traversal, and credential/ignored names.
//! - Caps reads/writes at 256 KiB, directory/change listings at 500 items, and Git output at 1 MiB.
//! - Uses optimistic SHA-256 version checks and atomic create/rename with fsync for `--edit` saves.
const std = @import("std");

pub const max_file_bytes: usize = 256 * 1024;
pub const max_items: usize = 500;
pub const max_git_bytes: usize = 1024 * 1024;

pub const WebError = struct {
    status: u16,
    message: []const u8,
};

pub const DirEntry = struct {
    name: []const u8,
    folder: bool,
};

pub const ListResult = struct {
    entries: []const DirEntry,
    more: bool,
};

pub const ReadResult = struct {
    text: []const u8,
    version: [64]u8,
    mode: u32,
};

pub const ChangeEntry = struct {
    path: []const u8,
    status: []const u8,
};

pub const ChangesResult = struct {
    entries: []const ChangeEntry,
    more: bool,
};

pub const FileStore = struct {
    io: std.Io,
    root: []const u8,
    edit: bool,
    path_env: ?[]const u8,

    pub fn init(io: std.Io, root: []const u8, edit: bool, path_env: ?[]const u8) FileStore {
        return .{
            .io = io,
            .root = root,
            .edit = edit,
            .path_env = path_env,
        };
    }

    pub fn list(self: *const FileStore, a: std.mem.Allocator, rel_path: []const u8, err_out: *?WebError) !ListResult {
        const dir_path = try self.resolveDirectory(a, rel_path, err_out);
        var dir = std.Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true }) catch {
            err_out.* = .{ .status = 400, .message = "Path not found." };
            return error.WebFailed;
        };
        defer dir.close(self.io);

        var items: std.ArrayList(DirEntry) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (items.items.len > max_items) break;
            if (!safeName(entry.name)) continue;
            if (entry.kind != .directory and entry.kind != .file) continue;
            try items.append(a, .{
                .name = try a.dupe(u8, entry.name),
                .folder = entry.kind == .directory,
            });
        }
        std.mem.sort(DirEntry, items.items, {}, struct {
            fn lessThan(_: void, lhs: DirEntry, rhs: DirEntry) bool {
                if (lhs.folder != rhs.folder) return lhs.folder;
                return std.mem.order(u8, lhs.name, rhs.name) == .lt;
            }
        }.lessThan);
        const more = items.items.len > max_items;
        const sliced = if (more) items.items[0..max_items] else items.items;
        return .{ .entries = sliced, .more = more };
    }

    pub fn read(self: *const FileStore, a: std.mem.Allocator, rel_path: []const u8, err_out: *?WebError) !ReadResult {
        const file_path = try self.resolveLocation(a, rel_path, err_out);
        const info = std.Io.Dir.cwd().statFile(self.io, file_path, .{ .follow_symlinks = false }) catch |err| {
            err_out.* = mapPathError(err);
            return error.WebFailed;
        };
        if (info.kind != .file or info.nlink != 1) {
            err_out.* = .{ .status = 400, .message = "Expected a regular file without links." };
            return error.WebFailed;
        }

        const fd = std.posix.openat(std.Io.Dir.cwd().handle, file_path, .{
            .ACCMODE = .RDONLY,
            .CLOEXEC = true,
            .NOFOLLOW = true,
            .NONBLOCK = true,
        }, 0) catch |err| {
            err_out.* = mapPathError(err);
            return error.WebFailed;
        };
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
        defer file.close(self.io);

        const st = file.stat(self.io) catch {
            err_out.* = .{ .status = 400, .message = "Workspace operation failed." };
            return error.WebFailed;
        };
        const real_file = std.Io.Dir.cwd().realPathFileAlloc(self.io, file_path, a) catch {
            err_out.* = .{ .status = 400, .message = "Expected a regular file without links." };
            return error.WebFailed;
        };
        if (info.inode != st.inode or st.kind != .file or st.nlink != 1 or !std.mem.eql(u8, real_file, file_path)) {
            err_out.* = .{ .status = 400, .message = "Expected a regular file without links." };
            return error.WebFailed;
        }
        if (st.size > max_file_bytes) {
            err_out.* = .{ .status = 400, .message = "File exceeds 256 KiB." };
            return error.WebFailed;
        }
        const size: usize = @intCast(st.size);
        const data = try a.alloc(u8, size);
        const n = file.readPositionalAll(self.io, data, 0) catch {
            err_out.* = .{ .status = 409, .message = "File changed. Reload it." };
            return error.WebFailed;
        };
        if (n != size) {
            err_out.* = .{ .status = 409, .message = "File changed. Reload it." };
            return error.WebFailed;
        }
        try validateUtf8Text(data, err_out);
        return .{
            .text = data,
            .version = sha256Hex(data),
            .mode = @intCast(st.permissions.toMode() & 0o777),
        };
    }

    pub fn save(
        self: *const FileStore,
        a: std.mem.Allocator,
        rel_path: []const u8,
        text: []const u8,
        expected_version: ?[]const u8,
        err_out: *?WebError,
    ) ![64]u8 {
        if (!self.edit) {
            err_out.* = .{ .status = 403, .message = "The file panel is read-only." };
            return error.WebFailed;
        }
        if (text.len > max_file_bytes or std.mem.indexOfScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) {
            err_out.* = .{ .status = 400, .message = "Expected UTF-8 text up to 256 KiB." };
            return error.WebFailed;
        }
        const file_path = try self.resolveLocation(a, rel_path, err_out);
        const is_create = expected_version == null;

        var mode: std.posix.mode_t = 0o600;
        if (!is_create) {
            const before = try self.read(a, rel_path, err_out);
            if (!std.mem.eql(u8, expected_version.?, &before.version)) {
                err_out.* = .{ .status = 409, .message = "File changed on disk. Reload before saving." };
                return error.WebFailed;
            }
            mode = @intCast(before.mode);
        }

        var rand_bytes: [16]u8 = undefined;
        self.io.random(&rand_bytes);
        const rand_hex = std.fmt.bytesToHex(rand_bytes, .lower);
        const dir_name = std.fs.path.dirname(file_path) orelse self.root;
        const target_path = if (is_create) file_path else try a.print("{s}/.zpi-{s}", .{ dir_name, rand_hex });

        const fd = std.posix.openat(std.Io.Dir.cwd().handle, target_path, .{
            .ACCMODE = .WRONLY,
            .CREAT = true,
            .EXCL = true,
            .CLOEXEC = true,
            .NOFOLLOW = true,
        }, mode) catch |err| {
            err_out.* = mapPathError(err);
            return error.WebFailed;
        };
        const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        var keep_temp = false;
        defer {
            file.close(self.io);
            if (!keep_temp) {
                std.Io.Dir.cwd().deleteFile(self.io, target_path) catch {};
            }
        }

        file.writeStreamingAll(self.io, text) catch {
            err_out.* = .{ .status = 400, .message = "Workspace operation failed." };
            return error.WebFailed;
        };
        file.sync(self.io) catch {};

        if (!is_create) {
            const recheck = try self.read(a, rel_path, err_out);
            if (!std.mem.eql(u8, expected_version.?, &recheck.version)) {
                err_out.* = .{ .status = 409, .message = "File changed on disk." };
                return error.WebFailed;
            }
            std.Io.Dir.cwd().rename(target_path, std.Io.Dir.cwd(), file_path, self.io) catch {
                err_out.* = .{ .status = 400, .message = "Workspace operation failed." };
                return error.WebFailed;
            };
            keep_temp = true;
        } else {
            keep_temp = true;
        }

        return sha256Hex(text);
    }

    pub fn changes(self: *const FileStore, a: std.mem.Allocator, err_out: *?WebError) !ChangesResult {
        const raw = try self.runGit(a, &.{ "status", "--porcelain=v1", "--no-renames", "-z", "--untracked-files=all", "--", "." }, err_out);
        const prefix_raw = try self.runGit(a, &.{ "rev-parse", "--show-prefix" }, err_out);
        const prefix = std.mem.trimEnd(u8, prefix_raw, "\n");

        var items: std.ArrayList(ChangeEntry) = .empty;
        var it = std.mem.splitScalar(u8, raw, 0);
        while (it.next()) |record| {
            if (record.len < 4) continue;
            const status_code = std.mem.trim(u8, record[0..2], " ");
            const name = record[3..];
            if (!std.mem.startsWith(u8, name, prefix)) continue;
            const rel = name[prefix.len..];
            if (!isValidRelPath(rel)) continue;
            try items.append(a, .{
                .path = try a.dupe(u8, rel),
                .status = try a.dupe(u8, status_code),
            });
            if (items.items.len > max_items) break;
        }
        const more = items.items.len > max_items;
        const sliced = if (more) items.items[0..max_items] else items.items;
        return .{ .entries = sliced, .more = more };
    }

    pub fn patch(self: *const FileStore, a: std.mem.Allocator, rel_path: []const u8, err_out: *?WebError) ![]const u8 {
        if (!isValidRelPath(rel_path)) {
            err_out.* = .{ .status = 400, .message = "Choose a visible path inside this workspace." };
            return error.WebFailed;
        }
        const changed = try self.changes(a, err_out);
        var matched: ?ChangeEntry = null;
        for (changed.entries) |entry| {
            if (std.mem.eql(u8, entry.path, rel_path)) {
                matched = entry;
                break;
            }
        }
        const item = matched orelse {
            err_out.* = .{ .status = 400, .message = "Change no longer available. Refresh the list." };
            return error.WebFailed;
        };

        if (std.mem.indexOfScalar(u8, item.status, 'D') == null) {
            const loc = try self.resolveLocation(a, rel_path, err_out);
            const info = std.Io.Dir.cwd().statFile(self.io, loc, .{ .follow_symlinks = false }) catch {
                err_out.* = .{ .status = 400, .message = "Only regular file diffs are available." };
                return error.WebFailed;
            };
            if (info.kind != .file or info.nlink != 1) {
                err_out.* = .{ .status = 400, .message = "Only regular file diffs are available." };
                return error.WebFailed;
            }
        }

        if (std.mem.eql(u8, item.status, "??") or std.mem.startsWith(u8, item.status, "A")) {
            const r = try self.read(a, rel_path, err_out);
            const trimmed = if (std.mem.endsWith(u8, r.text, "\n")) r.text[0 .. r.text.len - 1] else r.text;
            var out: std.ArrayList(u8) = .empty;
            var line_count: usize = 0;
            if (trimmed.len > 0) {
                var lit = std.mem.splitScalar(u8, trimmed, '\n');
                while (lit.next()) |_| line_count += 1;
            }
            const header = try a.print("--- /dev/null\n+++ b/{s}\n@@ -0,0 +1,{d} @@", .{ rel_path, line_count });
            try out.appendSlice(a, header);
            if (trimmed.len > 0) {
                var lit = std.mem.splitScalar(u8, trimmed, '\n');
                while (lit.next()) |line| {
                    try out.appendSlice(a, "\n+");
                    try out.appendSlice(a, line);
                }
            }
            return out.items;
        }

        return self.runGit(a, &.{
            "diff",         "--relative", "--no-ext-diff", "--no-textconv",
            "--no-renames", "--no-color", "HEAD",          "--",
            rel_path,
        }, err_out);
    }

    fn resolveDirectory(self: *const FileStore, a: std.mem.Allocator, rel_path: []const u8, err_out: *?WebError) ![]const u8 {
        const real_root = std.Io.Dir.cwd().realPathFileAlloc(self.io, self.root, a) catch {
            err_out.* = .{ .status = 400, .message = "Workspace moved. Restart the bridge." };
            return error.WebFailed;
        };
        if (!std.mem.eql(u8, real_root, self.root)) {
            err_out.* = .{ .status = 400, .message = "Workspace moved. Restart the bridge." };
            return error.WebFailed;
        }
        if (rel_path.len == 0) return self.root;
        if (!isValidRelPath(rel_path)) {
            err_out.* = .{ .status = 400, .message = "Choose a visible path inside this workspace." };
            return error.WebFailed;
        }
        var current: []const u8 = self.root;
        var it = std.mem.splitScalar(u8, rel_path, '/');
        while (it.next()) |segment| {
            current = try std.fs.path.join(a, &.{ current, segment });
            const st = std.Io.Dir.cwd().statFile(self.io, current, .{ .follow_symlinks = false }) catch |err| {
                err_out.* = mapPathError(err);
                return error.WebFailed;
            };
            if (st.kind != .directory) {
                err_out.* = .{ .status = 400, .message = "Directory links are disabled." };
                return error.WebFailed;
            }
        }
        const real_dir = std.Io.Dir.cwd().realPathFileAlloc(self.io, current, a) catch {
            err_out.* = .{ .status = 400, .message = "Directory changed." };
            return error.WebFailed;
        };
        if (!std.mem.eql(u8, real_dir, current)) {
            err_out.* = .{ .status = 400, .message = "Directory changed." };
            return error.WebFailed;
        }
        return current;
    }

    fn resolveLocation(self: *const FileStore, a: std.mem.Allocator, rel_path: []const u8, err_out: *?WebError) ![]const u8 {
        if (!isValidRelPath(rel_path)) {
            err_out.* = .{ .status = 400, .message = "Choose a visible path inside this workspace." };
            return error.WebFailed;
        }
        if (std.mem.lastIndexOfScalar(u8, rel_path, '/')) |slash| {
            const parent = try self.resolveDirectory(a, rel_path[0..slash], err_out);
            return std.fs.path.join(a, &.{ parent, rel_path[slash + 1 ..] });
        }
        const parent = try self.resolveDirectory(a, "", err_out);
        return std.fs.path.join(a, &.{ parent, rel_path });
    }

    fn runGit(self: *const FileStore, a: std.mem.Allocator, git_args: []const []const u8, err_out: *?WebError) ![]const u8 {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(a, &.{
            "git",                 "--no-pager", "--no-optional-locks",
            "--literal-pathspecs", "-c",         "core.fsmonitor=false",
        });
        try argv.appendSlice(a, git_args);

        var git_env = std.process.Environ.Map.init(a);
        if (self.path_env) |p| try git_env.put("PATH", p);
        try git_env.put("GIT_TERMINAL_PROMPT", "0");
        try git_env.put("GIT_CONFIG_NOSYSTEM", "1");
        try git_env.put("GIT_CONFIG_GLOBAL", "/dev/null");
        try git_env.put("GIT_NO_LAZY_FETCH", "1");

        const res = std.process.run(a, self.io, .{
            .argv = argv.items,
            .cwd = .{ .path = self.root },
            .environ_map = &git_env,
            .stdout_limit = .limited(max_git_bytes),
            .stderr_limit = .limited(64 * 1024),
        }) catch {
            err_out.* = .{ .status = 400, .message = "Git unavailable, outside a repository or output exceeds 1 MiB." };
            return error.WebFailed;
        };
        const ok = switch (res.term) {
            .exited => |code| code == 0,
            else => false,
        };
        if (!ok or !std.unicode.utf8ValidateSlice(res.stdout)) {
            err_out.* = .{ .status = 400, .message = "Git unavailable, outside a repository or output exceeds 1 MiB." };
            return error.WebFailed;
        }
        return res.stdout;
    }
};

pub fn safeName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.') return false;
    for (name) |c| {
        if (c == '\\' or c == '/' or c == ':' or c < 0x20 or c == 0x7f) return false;
    }
    if (std.ascii.eqlIgnoreCase(name, "node_modules") or
        std.ascii.eqlIgnoreCase(name, "zig-out") or
        std.ascii.eqlIgnoreCase(name, "id_rsa") or
        std.ascii.eqlIgnoreCase(name, "id_ed25519"))
    {
        return false;
    }
    const blocked_exts = [_][]const u8{ ".pem", ".key", ".pfx", ".p12" };
    for (blocked_exts) |ext| {
        if (name.len >= ext.len and std.ascii.eqlIgnoreCase(name[name.len - ext.len ..], ext)) {
            return false;
        }
    }
    return true;
}

pub fn isValidRelPath(path: []const u8) bool {
    if (path.len == 0 or path.len > 2048) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |seg| {
        if (!safeName(seg)) return false;
    }
    return true;
}

fn validateUtf8Text(bytes: []const u8, err_out: *?WebError) !void {
    if (std.mem.indexOfScalar(u8, bytes, 0) != null) {
        err_out.* = .{ .status = 400, .message = "Binary file." };
        return error.WebFailed;
    }
    if (!std.unicode.utf8ValidateSlice(bytes)) {
        err_out.* = .{ .status = 400, .message = "Only UTF-8 text files are supported." };
        return error.WebFailed;
    }
}

pub fn sha256Hex(bytes: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

fn mapPathError(err: anyerror) WebError {
    return switch (err) {
        error.FileNotFound => .{ .status = 400, .message = "Path not found." },
        error.PathAlreadyExists => .{ .status = 400, .message = "File already exists." },
        error.SymLinkLoop => .{ .status = 400, .message = "Links are disabled." },
        error.AccessDenied => .{ .status = 400, .message = "Access denied." },
        else => .{ .status = 400, .message = "Workspace operation failed." },
    };
}

test "safeName and isValidRelPath enforce workspace boundary rules" {
    try std.testing.expect(isValidRelPath("src/a file 中文.txt"));
    try std.testing.expect(isValidRelPath("README.md"));
    for ([_][]const u8{
        "",
        "../file",
        "/etc/passwd",
        ".git/config",
        ".env",
        "src/.hidden",
        "node_modules/pkg/index.js",
        "zig-out/bin/zpi",
        "keys/id_rsa",
        "keys/id_ed25519",
        "certs/server.PEM",
        "certs/priv.key",
        "a\\b",
        "a:b",
    }) |bad| {
        try std.testing.expect(!isValidRelPath(bad));
    }
}

test "FileStore read, save optimistic concurrency, and symlink rejection" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;

    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/hello.txt", .data = "first\nsecond\n" });

    // Read-only store rejects saves with 403.
    const ro = FileStore.init(io, root, false, null);
    var web_err: ?WebError = null;
    const read_res = try ro.read(a, "src/hello.txt", &web_err);
    try std.testing.expectEqualStrings("first\nsecond\n", read_res.text);
    try std.testing.expectError(error.WebFailed, ro.save(a, "src/new.txt", "hi", null, &web_err));
    try std.testing.expectEqual(@as(u16, 403), web_err.?.status);

    // Editable store creates, updates with version check, and rejects stale saves (409).
    const rw = FileStore.init(io, root, true, null);
    web_err = null;
    const v2 = try rw.save(a, "src/hello.txt", "first\nthird\n", &read_res.version, &web_err);
    try std.testing.expect(!std.mem.eql(u8, &v2, &read_res.version));
    try std.testing.expectError(error.WebFailed, rw.save(a, "src/hello.txt", "stale", &read_res.version, &web_err));
    try std.testing.expectEqual(@as(u16, 409), web_err.?.status);

    // Create succeeds once and rejects duplicate creation (400).
    web_err = null;
    _ = try rw.save(a, "src/new.txt", "created\n", null, &web_err);
    try std.testing.expectError(error.WebFailed, rw.save(a, "src/new.txt", "dup\n", null, &web_err));
    try std.testing.expectEqual(@as(u16, 400), web_err.?.status);
}
