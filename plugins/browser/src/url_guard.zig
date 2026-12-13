//! Navigation URL safety checks for `zpi-browser`.
//! Permits `http://` and `https://` including local dev servers (`localhost`,
//! `127.0.0.1`, `[::1]`), while blocking dangerous schemes (`file://`,
//! `javascript:`, `chrome://`, `data:`) and cloud metadata endpoints.
const std = @import("std");

pub const Error = error{
    EmptyUrl,
    UrlTooLong,
    UnsafeScheme,
    MissingHost,
    BlockedMetadataHost,
};

pub fn validateNavigationUrl(raw: []const u8) Error![]const u8 {
    const url = std.mem.trim(u8, raw, " \t\r\n");
    if (url.len == 0) return error.EmptyUrl;
    if (url.len > 4096) return error.UrlTooLong;
    for (url) |c| {
        if (c < 0x20 or c == 0x7f) return error.UnsafeScheme;
    }

    const rest = if (startsWithIgnoreCase(url, "http://"))
        url["http://".len..]
    else if (startsWithIgnoreCase(url, "https://"))
        url["https://".len..]
    else
        return error.UnsafeScheme;

    const authority_end = std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len;
    const authority = rest[0..authority_end];
    if (authority.len == 0) return error.MissingHost;

    // Strip optional userinfo@
    const hostport = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at| authority[at + 1 ..] else authority;
    if (hostport.len == 0) return error.MissingHost;

    var host: []const u8 = hostport;
    if (hostport[0] == '[') {
        const close = std.mem.indexOfScalar(u8, hostport, ']') orelse return error.MissingHost;
        host = hostport[1..close];
    } else if (std.mem.indexOfScalar(u8, hostport, ':')) |colon| {
        host = hostport[0..colon];
    }
    host = std.mem.trimEnd(u8, host, ".");
    if (host.len == 0) return error.MissingHost;

    if (isBlockedMetadataHost(host)) return error.BlockedMetadataHost;
    return url;
}

fn isBlockedMetadataHost(host: []const u8) bool {
    inline for (.{
        "169.254.169.254",
        "169.254.170.2",
        "100.100.100.200",
        "metadata.google.internal",
        "metadata.goog",
        "metadata",
        "fd00:ec2::254",
        "0.0.0.0",
    }) |blocked| {
        if (eqlIgnoreCase(host, blocked)) return true;
    }
    if (startsWithIgnoreCase(host, "169.254.")) return true;
    return false;
}

fn startsWithIgnoreCase(haystack: []const u8, prefix: []const u8) bool {
    if (haystack.len < prefix.len) return false;
    for (haystack[0..prefix.len], prefix) |a, b| {
        if (std.ascii.toLower(a) != std.ascii.toLower(b)) return false;
    }
    return true;
}

fn eqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |ca, cb| {
        if (std.ascii.toLower(ca) != std.ascii.toLower(cb)) return false;
    }
    return true;
}

test "url_guard allows localhost and https while blocking file and cloud metadata" {
    _ = try validateNavigationUrl("http://localhost:3000/dashboard");
    _ = try validateNavigationUrl("http://127.0.0.1:5173/");
    _ = try validateNavigationUrl("https://zpi.yuchu.me/docs/");
    _ = try validateNavigationUrl("http://[::1]:8080/api");

    try std.testing.expectError(error.UnsafeScheme, validateNavigationUrl("file:///etc/passwd"));
    try std.testing.expectError(error.UnsafeScheme, validateNavigationUrl("javascript:alert(1)"));
    try std.testing.expectError(error.UnsafeScheme, validateNavigationUrl("chrome://settings"));
    try std.testing.expectError(error.BlockedMetadataHost, validateNavigationUrl("http://169.254.169.254/latest/meta-data/"));
    try std.testing.expectError(error.BlockedMetadataHost, validateNavigationUrl("http://metadata.google.internal/computeMetadata/v1/"));
    try std.testing.expectError(error.BlockedMetadataHost, validateNavigationUrl("http://[fd00:ec2::254]/latest/"));
}
