//! Extended multi-language terminal syntax highlighter (~30 languages)
//! framed in a clean rounded card with subtle line numbers and theme colors.
const std = @import("std");
const palette = @import("palette.zig");

const Lang = enum {
    zig,
    rust,
    go,
    c_cpp,
    java_kt,
    swift,
    js_ts,
    python,
    ruby,
    shell,
    sql,
    json,
    yaml,
    toml,
    html_xml,
    css,
    dockerfile,
    makefile,
    lua,
    graphql,
    proto,
    plain,
};

fn detectLang(raw: []const u8) ?Lang {
    const t = std.mem.trim(u8, raw, " \t");
    if (t.len == 0) return null;
    if (eqlAnyIgnoreCase(t, &.{ "diff", "patch" })) return null; // Let Zpi's built-in diff highlighter handle diffs.
    if (eqlAnyIgnoreCase(t, &.{"zig"})) return .zig;
    if (eqlAnyIgnoreCase(t, &.{ "rs", "rust" })) return .rust;
    if (eqlAnyIgnoreCase(t, &.{ "go", "golang" })) return .go;
    if (eqlAnyIgnoreCase(t, &.{ "c", "h", "cpp", "cc", "cxx", "hpp", "c++" })) return .c_cpp;
    if (eqlAnyIgnoreCase(t, &.{ "java", "kt", "kotlin", "cs", "csharp", "scala" })) return .java_kt;
    if (eqlAnyIgnoreCase(t, &.{"swift"})) return .swift;
    if (eqlAnyIgnoreCase(t, &.{ "js", "jsx", "mjs", "cjs", "javascript", "ts", "tsx", "mts", "cts", "typescript" })) return .js_ts;
    if (eqlAnyIgnoreCase(t, &.{ "py", "python", "python3" })) return .python;
    if (eqlAnyIgnoreCase(t, &.{ "rb", "ruby", "ex", "elixir" })) return .ruby;
    if (eqlAnyIgnoreCase(t, &.{ "sh", "bash", "zsh", "shell", "fish", "console" })) return .shell;
    if (eqlAnyIgnoreCase(t, &.{ "sql", "postgres", "postgresql", "sqlite", "mysql" })) return .sql;
    if (eqlAnyIgnoreCase(t, &.{ "json", "jsonc", "jsonl" })) return .json;
    if (eqlAnyIgnoreCase(t, &.{ "yaml", "yml" })) return .yaml;
    if (eqlAnyIgnoreCase(t, &.{ "toml", "ini", "conf" })) return .toml;
    if (eqlAnyIgnoreCase(t, &.{ "html", "htm", "xml", "svg" })) return .html_xml;
    if (eqlAnyIgnoreCase(t, &.{ "css", "scss", "sass", "less" })) return .css;
    if (eqlAnyIgnoreCase(t, &.{ "dockerfile", "docker" })) return .dockerfile;
    if (eqlAnyIgnoreCase(t, &.{ "makefile", "make", "mk" })) return .makefile;
    if (eqlAnyIgnoreCase(t, &.{"lua"})) return .lua;
    if (eqlAnyIgnoreCase(t, &.{ "graphql", "gql" })) return .graphql;
    if (eqlAnyIgnoreCase(t, &.{ "proto", "protobuf" })) return .proto;
    return .plain;
}

fn eqlAnyIgnoreCase(s: []const u8, list: []const []const u8) bool {
    for (list) |item| {
        if (std.ascii.eqlIgnoreCase(s, item)) return true;
    }
    return false;
}

fn hasSlashComments(lang: Lang) bool {
    return switch (lang) {
        .zig, .rust, .go, .c_cpp, .java_kt, .swift, .js_ts, .css, .proto, .json => true,
        else => false,
    };
}

fn hasHashComments(lang: Lang) bool {
    return switch (lang) {
        .python, .ruby, .shell, .yaml, .toml, .dockerfile, .makefile, .graphql => true,
        else => false,
    };
}

fn hasDashComments(lang: Lang) bool {
    return lang == .sql or lang == .lua;
}

fn isKeyword(lang: Lang, word: []const u8) bool {
    const list: []const []const u8 = switch (lang) {
        .zig => &.{ "const", "var", "pub", "fn", "return", "if", "else", "while", "for", "switch", "try", "catch", "defer", "errdefer", "struct", "enum", "union", "error", "comptime", "inline", "test", "break", "continue", "orelse", "and", "or", "async", "await", "extern", "export", "threadlocal", "volatile" },
        .rust => &.{ "fn", "let", "mut", "pub", "struct", "enum", "impl", "trait", "for", "in", "while", "loop", "if", "else", "match", "return", "use", "mod", "crate", "where", "async", "await", "move", "ref", "type", "const", "static", "unsafe", "extern", "as", "dyn", "break", "continue" },
        .go => &.{ "package", "import", "func", "var", "const", "type", "struct", "interface", "map", "chan", "go", "defer", "select", "case", "default", "if", "else", "for", "range", "switch", "return", "break", "continue", "fallthrough" },
        .c_cpp => &.{ "const", "static", "extern", "inline", "struct", "enum", "union", "typedef", "sizeof", "return", "if", "else", "for", "while", "do", "switch", "case", "default", "break", "continue", "class", "namespace", "template", "typename", "virtual", "override", "public", "private", "protected", "auto", "using", "new", "delete", "constexpr", "noexcept" },
        .java_kt => &.{ "package", "import", "class", "interface", "enum", "object", "fun", "val", "var", "public", "private", "protected", "static", "final", "abstract", "override", "return", "if", "else", "when", "switch", "case", "for", "while", "try", "catch", "finally", "throw", "new", "extends", "implements", "suspend", "data", "sealed", "async", "await" },
        .swift => &.{ "import", "func", "let", "var", "struct", "class", "enum", "protocol", "extension", "guard", "if", "else", "switch", "case", "default", "for", "in", "while", "return", "throw", "throws", "try", "catch", "async", "await", "actor", "public", "private", "internal", "static", "mutating", "init", "deinit" },
        .js_ts => &.{ "const", "let", "var", "function", "return", "if", "else", "for", "of", "in", "while", "switch", "case", "default", "break", "continue", "try", "catch", "finally", "throw", "new", "class", "extends", "implements", "interface", "type", "enum", "import", "export", "from", "as", "async", "await", "typeof", "keyof", "readonly", "public", "private", "protected" },
        .python => &.{ "def", "class", "return", "yield", "if", "elif", "else", "for", "in", "while", "break", "continue", "pass", "import", "from", "as", "try", "except", "finally", "raise", "with", "lambda", "async", "await", "and", "or", "not", "is", "global", "nonlocal", "match", "case" },
        .ruby => &.{ "def", "end", "class", "module", "if", "elsif", "else", "unless", "case", "when", "while", "until", "for", "do", "return", "yield", "begin", "rescue", "ensure", "raise", "require", "include", "extend", "attr_reader", "attr_accessor", "fn", "defp", "defmodule" },
        .shell => &.{ "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until", "case", "esac", "function", "local", "export", "return", "exit", "set", "unset", "readonly", "echo", "printf", "cd", "exec" },
        .sql => &.{ "SELECT", "FROM", "WHERE", "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "ON", "GROUP", "BY", "ORDER", "ASC", "DESC", "LIMIT", "OFFSET", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE", "CREATE", "TABLE", "INDEX", "VIEW", "DROP", "ALTER", "ADD", "PRIMARY", "KEY", "FOREIGN", "REFERENCES", "NOT", "NULL", "AND", "OR", "IN", "AS", "DISTINCT", "HAVING", "UNION", "ALL", "CASE", "WHEN", "THEN", "ELSE", "END", "WITH" },
        .dockerfile => &.{ "FROM", "RUN", "CMD", "LABEL", "EXPOSE", "ENV", "ADD", "COPY", "ENTRYPOINT", "VOLUME", "USER", "WORKDIR", "ARG", "HEALTHCHECK", "SHELL", "AS" },
        .lua => &.{ "local", "function", "end", "if", "then", "elseif", "else", "for", "in", "while", "do", "repeat", "until", "return", "break", "and", "or", "not" },
        .graphql => &.{ "type", "interface", "enum", "input", "scalar", "union", "query", "mutation", "subscription", "fragment", "on", "schema", "directive", "extend", "implements" },
        .proto => &.{ "syntax", "package", "import", "option", "message", "enum", "service", "rpc", "returns", "repeated", "optional", "oneof", "map", "reserved" },
        else => &.{},
    };
    for (list) |kw| {
        if (lang == .sql or lang == .dockerfile) {
            if (std.ascii.eqlIgnoreCase(word, kw)) return true;
        } else if (std.mem.eql(u8, word, kw)) return true;
    }
    return false;
}

fn isConstant(word: []const u8) bool {
    const list = [_][]const u8{ "true", "false", "null", "nil", "none", "None", "True", "False", "undefined", "NaN", "self", "Self", "this", "super", "ok", "err", "Some", "Ok", "Err" };
    for (list) |c| if (std.mem.eql(u8, word, c)) return true;
    return false;
}

fn isTypeName(lang: Lang, word: []const u8) bool {
    if (word.len == 0) return false;
    const primitives = [_][]const u8{
        "u8",      "u16",     "u32",       "u64",    "u128",   "usize",    "i8",        "i16",   "i32",  "i64",     "i128",   "isize",
        "f16",     "f32",     "f64",       "bool",   "void",   "anyerror", "anyopaque", "str",   "char", "int",     "float",  "double",
        "long",    "short",   "byte",      "string", "number", "boolean",  "unknown",   "never", "any",  "uint8",   "uint16", "uint32",
        "uint64",  "int8",    "int16",     "int32",  "int64",  "float32",  "float64",   "rune",  "INT",  "INTEGER", "BIGINT", "TEXT",
        "VARCHAR", "BOOLEAN", "TIMESTAMP", "JSONB",  "UUID",
    };
    for (primitives) |p| {
        if (lang == .sql) {
            if (std.ascii.eqlIgnoreCase(word, p)) return true;
        } else if (std.mem.eql(u8, word, p)) return true;
    }
    // PascalCase identifiers (e.g. String, Vec, ArrayList, Result, Option)
    if (word.len >= 2 and std.ascii.isUpper(word[0]) and std.ascii.isLower(word[1])) return true;
    return false;
}

pub fn renderAlloc(a: std.mem.Allocator, pal: palette.Palette, lang_raw: []const u8, src: []const u8, max_width: usize) !?[]u8 {
    const lang = detectLang(lang_raw) orelse return null;
    const trimmed_lang = std.mem.trim(u8, lang_raw, " \t");

    // Split lines & compute line-number gutter width
    var raw_lines: std.ArrayList([]const u8) = .empty;
    defer raw_lines.deinit(a);
    var it = std.mem.splitScalar(u8, src, '\n');
    while (it.next()) |line| {
        try raw_lines.append(a, std.mem.trimEnd(u8, line, "\r"));
    }
    while (raw_lines.items.len > 1 and raw_lines.items[raw_lines.items.len - 1].len == 0) {
        _ = raw_lines.pop();
    }

    const show_nums = raw_lines.items.len >= 2 and max_width >= 36;
    var num_digits: usize = 1;
    var tmp_n = raw_lines.items.len;
    while (tmp_n >= 10) : (tmp_n /= 10) num_digits += 1;

    const frame_w = @min(@max(max_width, 20), 120);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);

    // Top border: ╭─ lang ──────────
    try pal.paint(&out, a, pal.border, "╭─ ");
    try pal.paint(&out, a, pal.accent, trimmed_lang);
    try pal.paint(&out, a, pal.border, " ");
    const used_top = 4 + palette.visibleWidth(trimmed_lang);
    try pal.open(&out, a, pal.border);
    try palette.repeatStr(&out, a, "─", frame_w -| used_top);
    try pal.close(&out, a);

    var in_block_comment = false;
    for (raw_lines.items, 0..) |line, idx| {
        try out.append(a, '\n');
        try pal.paint(&out, a, pal.border, "│");
        if (show_nums) {
            var nbuf: [16]u8 = undefined;
            const nstr = std.fmt.bufPrint(&nbuf, "{d}", .{idx + 1}) catch "";
            try out.append(a, ' ');
            try out.appendNTimes(a, ' ', num_digits -| nstr.len);
            try pal.paint(&out, a, pal.muted, nstr);
            try pal.paint(&out, a, pal.border, " │ ");
        } else {
            try out.append(a, ' ');
        }
        try highlightLine(&out, a, pal, lang, line, &in_block_comment);
    }

    // Bottom border: ╰────────────────
    try out.append(a, '\n');
    try pal.open(&out, a, pal.border);
    try out.appendSlice(a, "╰");
    try palette.repeatStr(&out, a, "─", frame_w -| 1);
    try pal.close(&out, a);

    return try out.toOwnedSlice(a);
}

fn highlightLine(out: *std.ArrayList(u8), a: std.mem.Allocator, pal: palette.Palette, lang: Lang, line: []const u8, in_block_comment: *bool) !void {
    if (pal.mode == .none) {
        try out.appendSlice(a, line);
        return;
    }

    // Special key: value highlighting for YAML / TOML / JSON
    if (lang == .toml and std.mem.startsWith(u8, std.mem.trimStart(u8, line, " \t"), "[")) {
        try pal.paint(out, a, pal.accent, line);
        return;
    }

    var i: usize = 0;
    while (i < line.len) {
        if (in_block_comment.*) {
            if (std.mem.indexOfPos(u8, line, i, "*/")) |end_i| {
                try pal.paint(out, a, pal.comment, line[i .. end_i + 2]);
                i = end_i + 2;
                in_block_comment.* = false;
                continue;
            }
            try pal.paint(out, a, pal.comment, line[i..]);
            return;
        }

        const c = line[i];

        // Comments
        if (hasSlashComments(lang) and i + 1 < line.len and c == '/' and line[i + 1] == '/') {
            try pal.paint(out, a, pal.comment, line[i..]);
            return;
        }
        if (hasSlashComments(lang) and i + 1 < line.len and c == '/' and line[i + 1] == '*') {
            if (std.mem.indexOfPos(u8, line, i + 2, "*/")) |end_i| {
                try pal.paint(out, a, pal.comment, line[i .. end_i + 2]);
                i = end_i + 2;
                continue;
            }
            try pal.paint(out, a, pal.comment, line[i..]);
            in_block_comment.* = true;
            return;
        }
        if (hasHashComments(lang) and c == '#') {
            try pal.paint(out, a, pal.comment, line[i..]);
            return;
        }
        if (hasDashComments(lang) and i + 1 < line.len and c == '-' and line[i + 1] == '-') {
            try pal.paint(out, a, pal.comment, line[i..]);
            return;
        }

        // Strings
        if (c == '"' or c == '\'' or (c == '`' and (lang == .js_ts or lang == .go or lang == .shell))) {
            // Avoid Rust lifetime `'a` being treated as a char literal
            if (c == '\'' and lang == .rust and i + 2 < line.len and line[i + 2] != '\'') {
                var j = i + 1;
                while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '_')) : (j += 1) {}
                try pal.paint(out, a, pal.decorator, line[i..j]);
                i = j;
                continue;
            }
            var j = i + 1;
            var esc = false;
            while (j < line.len) : (j += 1) {
                if (esc) {
                    esc = false;
                    continue;
                }
                if (line[j] == '\\') {
                    esc = true;
                    continue;
                }
                if (line[j] == c) {
                    j += 1;
                    break;
                }
            }
            // In JSON, object keys (`"key":`) get type/accent color
            const after = std.mem.trimStart(u8, line[j..], " \t");
            const style = if (lang == .json and after.len > 0 and after[0] == ':') pal.secondary else pal.string;
            try pal.paint(out, a, style, line[i..j]);
            i = j;
            continue;
        }

        // Decorators / Zig builtins / C preprocessor (`@import`, `@decorator`, `#include`)
        if (c == '@' or (lang == .c_cpp and c == '#')) {
            var j = i + 1;
            while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '_')) : (j += 1) {}
            if (j > i + 1) {
                try pal.paint(out, a, pal.decorator, line[i..j]);
                i = j;
                continue;
            }
        }

        // HTML/XML tags
        if (lang == .html_xml and c == '<') {
            var j = i + 1;
            if (j < line.len and line[j] == '/') j += 1;
            while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '-' or line[j] == ':')) : (j += 1) {}
            if (j > i + 1) {
                try pal.paint(out, a, pal.keyword, line[i..j]);
                i = j;
                continue;
            }
        }

        // Numbers
        if (std.ascii.isDigit(c)) {
            var j = i + 1;
            while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '_' or line[j] == '.')) : (j += 1) {}
            try pal.paint(out, a, pal.number, line[i..j]);
            i = j;
            continue;
        }

        // Identifiers / keywords / types / function calls / YAML keys
        if (std.ascii.isAlphabetic(c) or c == '_') {
            var j = i + 1;
            while (j < line.len and (std.ascii.isAlphanumeric(line[j]) or line[j] == '_' or (lang == .yaml and line[j] == '-'))) : (j += 1) {}
            const word = line[i..j];
            const after_ws = std.mem.trimStart(u8, line[j..], " \t");
            if ((lang == .yaml or lang == .toml) and after_ws.len > 0 and (after_ws[0] == ':' or after_ws[0] == '=')) {
                try pal.paint(out, a, pal.secondary, word);
            } else if (isKeyword(lang, word)) {
                try pal.paint(out, a, pal.keyword, word);
            } else if (isConstant(word)) {
                try pal.paint(out, a, pal.number, word);
            } else if (isTypeName(lang, word)) {
                try pal.paint(out, a, pal.type_name, word);
            } else if (j < line.len and line[j] == '(') {
                try pal.paint(out, a, pal.func, word);
            } else {
                try pal.paint(out, a, pal.text, word);
            }
            i = j;
            continue;
        }

        // Punctuation / UTF-8 non-ASCII char
        const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
        const end = @min(line.len, i + n);
        try out.appendSlice(a, line[i..end]);
        i = end;
    }
}

test "code highlights multiple languages with line numbers and skips diff" {
    const a = std.testing.allocator;
    const pal = palette.Palette.init(.truecolor, .amber);

    try std.testing.expect((try renderAlloc(a, pal, "diff", "+added\n-removed", 80)) == null);

    const rs = (try renderAlloc(a, pal, "rust", "pub fn add(a: i32, b: i32) -> i32 {\n    a + b // sum\n}", 80)).?;
    defer a.free(rs);
    try std.testing.expect(std.mem.indexOf(u8, rs, "╭─ ") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "rust") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "1") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "2") != null);
    try std.testing.expect(std.mem.indexOf(u8, rs, "\x1b[38;2;198;120;221mfn\x1b[0m") != null);
}
