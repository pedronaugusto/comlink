//! Documents are named by `file:` URIs, the files by absolute paths: one turned into the other,
//! percent-escapes read and written. Only `file:` URIs name documents comlink reads.
const std = @import("std");
const builtin = @import("builtin");

/// How a system spells paths: Windows takes `\` and `/` and a drive letter in either case; in a
/// POSIX name `\` and `:` are bytes as any other.
pub const Style = enum { posix, windows };
/// How this one does.
pub const host: Style = if (builtin.target.os.tag == .windows) .windows else .posix;

/// The absolute path a `file:` URI names, on `a`; null for another scheme or an escape that is
/// no two hex digits.
pub fn toPath(a: std.mem.Allocator, uri: []const u8) std.mem.Allocator.Error!?[]u8 {
    return toPathIn(host, a, uri);
}

fn toPathIn(style: Style, a: std.mem.Allocator, uri: []const u8) std.mem.Allocator.Error!?[]u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return null;
    var rest = uri[prefix.len..];
    var share = false;
    // `file://host/path`: another host's files are read where the system names them, as Windows does
    // those a server shares (`\\server\share`).
    if (rest.len == 0 or rest[0] != '/') {
        const slash = std.mem.findScalar(u8, rest, '/') orelse return null;
        if (std.mem.eql(u8, rest[0..slash], "localhost")) rest = rest[slash..] else if (style == .windows) share = true else return null;
    }
    // `file:///C:/x` on Windows: the drive is the path's start.
    if (style == .windows and rest.len >= 3 and rest[0] == '/' and std.ascii.isAlphabetic(rest[1]) and (rest[2] == ':' or (rest.len >= 5 and std.ascii.eqlIgnoreCase(rest[2..5], "%3A")))) rest = rest[1..];
    var out: std.ArrayList(u8) = try .initCapacity(a, rest.len + 2);
    errdefer out.deinit(a);
    if (share) out.appendSliceAssumeCapacity("//");
    var index: usize = 0;
    while (index < rest.len) : (index += 1) {
        const byte = rest[index];
        if (byte != '%') {
            out.appendAssumeCapacity(byte);
            continue;
        }
        if (index + 2 >= rest.len) {
            out.deinit(a);
            return null;
        }
        // Two digits, never a sign and one: `parseInt` would take `%+1`.
        var value: [1]u8 = undefined;
        _ = std.fmt.hexToBytes(&value, rest[index + 1 .. index + 3]) catch {
            out.deinit(a);
            return null;
        };
        out.appendAssumeCapacity(value[0]);
        index += 2;
    }
    return try out.toOwnedSlice(a);
}

/// The `file:` URI of the absolute path `path`, on `a`: every byte but unreserved ones and `/`
/// escaped, as editors write them.
pub fn fromPath(a: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]u8 {
    return fromPathIn(host, a, path);
}

fn fromPathIn(style: Style, a: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "file://");
    // A Windows path (`C:\x`) is written `file:///C:/x`.
    const drive = style == .windows and path.len >= 2 and path[1] == ':';
    if (drive) try out.append(a, '/');
    // One on a share (`\\server\share\x`) is written `file://server/share/x`.
    const from: usize = if (style == .windows and onShare(path)) 2 else 0;
    for (path[from..], from..) |byte, index| {
        const kept = std.ascii.isAlphanumeric(byte) or byte == '/' or byte == '-' or byte == '.' or byte == '_' or byte == '~';
        if (kept) {
            try out.append(a, byte);
        } else if (style == .windows and byte == '\\') {
            try out.append(a, '/');
        } else if (drive and index == 1) {
            try out.append(a, ':');
        } else {
            try out.print(a, "%{X:0>2}", .{byte});
        }
    }
    return out.toOwnedSlice(a);
}

/// Whether a Windows path names a file a server shares: `\\server\`, the server no device's `?` or `.`,
/// nor `localhost`, which a URI writes for the files that are no share's.
fn onShare(path: []const u8) bool {
    if (path.len < 3 or std.mem.findNone(u8, path[0..2], "\\/") != null) return false;
    const end = std.mem.findAnyPos(u8, path, 2, "\\/") orelse return false;
    const server = path[2..end];
    return for ([_][]const u8{ "", "?", ".", "localhost" }) |none| {
        if (std.mem.eql(u8, server, none)) break false;
    } else true;
}

test "a file URI names its path, escapes read" {
    const a = std.testing.allocator;
    const path = (try toPath(a, "file:///home/me/a%20b/c.zig")).?;
    defer a.free(path);
    try std.testing.expectEqualStrings("/home/me/a b/c.zig", path);
    const local = (try toPath(a, "file://localhost/x.zig")).?;
    defer a.free(local);
    try std.testing.expectEqualStrings("/x.zig", local);
    try std.testing.expect(try toPath(a, "untitled:Untitled-1") == null);
    try std.testing.expect(try toPathIn(.posix, a, "file://other/x.zig") == null);
    try std.testing.expect(try toPath(a, "file:///a%2") == null);
    try std.testing.expect(try toPath(a, "file:///a%+1b") == null);
    try std.testing.expect(try toPath(a, "file:///a%-0b") == null);
}

test "a path's URI reads back as the path" {
    const a = std.testing.allocator;
    const written = try fromPath(a, "/home/me/a b/c+d.zig");
    defer a.free(written);
    try std.testing.expectEqualStrings("file:///home/me/a%20b/c%2Bd.zig", written);
    const back = (try toPath(a, written)).?;
    defer a.free(back);
    try std.testing.expectEqualStrings("/home/me/a b/c+d.zig", back);
}

test "a drive and `\\` are Windows's: elsewhere they are bytes of a name" {
    const a = std.testing.allocator;
    const cases = [_]struct { style: Style, path: []const u8, uri: []const u8, back: []const u8 }{
        .{ .style = .windows, .path = "C:\\src\\a.zig", .uri = "file:///C:/src/a.zig", .back = "C:/src/a.zig" },
        .{ .style = .windows, .path = "\\\\server\\share\\a b.zig", .uri = "file://server/share/a%20b.zig", .back = "//server/share/a b.zig" },
        .{ .style = .windows, .path = "//wsl.localhost/Ubuntu/a.zig", .uri = "file://wsl.localhost/Ubuntu/a.zig", .back = "//wsl.localhost/Ubuntu/a.zig" },
        // A device's path names no server.
        .{ .style = .windows, .path = "\\\\?\\C:\\a.zig", .uri = "file:////%3F/C%3A/a.zig", .back = "//?/C:/a.zig" },
        .{ .style = .posix, .path = "/w/a\\b.zig", .uri = "file:///w/a%5Cb.zig", .back = "/w/a\\b.zig" },
        .{ .style = .posix, .path = "/c:/x.zig", .uri = "file:///c%3A/x.zig", .back = "/c:/x.zig" },
    };
    for (cases) |case| {
        const written = try fromPathIn(case.style, a, case.path);
        defer a.free(written);
        try std.testing.expectEqualStrings(case.uri, written);
        const back = (try toPathIn(case.style, a, written)).?;
        defer a.free(back);
        try std.testing.expectEqualStrings(case.back, back);
    }
    for ([_][]const u8{ "file:///C%3A/src/a.zig", "file:///C%3a/src/a.zig", "file://localhost/C:/src/a.zig" }) |given| {
        const escaped = (try toPathIn(.windows, a, given)).?;
        defer a.free(escaped);
        try std.testing.expectEqualStrings("C:/src/a.zig", escaped);
    }
}
