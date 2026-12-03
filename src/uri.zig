//! Documents are named by `file:` URIs, the files by absolute paths: one turned into the other,
//! percent-escapes read and written. Only `file:` URIs name documents comlink reads.
const std = @import("std");

/// The absolute path a `file:` URI names, on `a`; null for another scheme or an escape that is
/// no two hex digits.
pub fn toPath(a: std.mem.Allocator, uri: []const u8) std.mem.Allocator.Error!?[]u8 {
    const prefix = "file://";
    if (!std.mem.startsWith(u8, uri, prefix)) return null;
    var rest = uri[prefix.len..];
    // `file://host/path`: only the local host's files are read.
    if (rest.len == 0 or rest[0] != '/') {
        const slash = std.mem.findScalar(u8, rest, '/') orelse return null;
        if (!std.mem.eql(u8, rest[0..slash], "localhost")) return null;
        rest = rest[slash..];
    }
    // `file:///C:/x` on Windows: the drive is the path's start.
    if (rest.len >= 3 and rest[0] == '/' and std.ascii.isAlphabetic(rest[1]) and (rest[2] == ':' or (rest.len >= 5 and std.mem.eql(u8, rest[2..5], "%3A")))) rest = rest[1..];
    var out: std.ArrayList(u8) = try .initCapacity(a, rest.len);
    errdefer out.deinit(a);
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
        const value = std.fmt.parseInt(u8, rest[index + 1 .. index + 3], 16) catch {
            out.deinit(a);
            return null;
        };
        out.appendAssumeCapacity(value);
        index += 2;
    }
    return try out.toOwnedSlice(a);
}

/// The `file:` URI of the absolute path `path`, on `a`: every byte but unreserved ones and `/`
/// escaped, as editors write them.
pub fn fromPath(a: std.mem.Allocator, path: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.appendSlice(a, "file://");
    // A Windows path (`C:\x`) is written `file:///C:/x`.
    if (path.len >= 2 and path[1] == ':') try out.append(a, '/');
    for (path) |byte| {
        const kept = std.ascii.isAlphanumeric(byte) or byte == '/' or byte == '-' or byte == '.' or byte == '_' or byte == '~';
        if (kept) {
            try out.append(a, byte);
        } else if (byte == '\\') {
            try out.append(a, '/');
        } else if (byte == ':' and out.items.len == "file:///".len + 1) {
            try out.append(a, ':');
        } else {
            try out.print(a, "%{X:0>2}", .{byte});
        }
    }
    return out.toOwnedSlice(a);
}

test "a file URI names its path, escapes read" {
    const a = std.testing.allocator;
    const path = (try toPath(a, "file:///home/me/a%20b/c.zig")).?;
    defer a.free(path);
    try std.testing.expectEqualStrings("/home/me/a b/c.zig", path);
    const local = (try toPath(a, "file://localhost/x.zig")).?;
    defer a.free(local);
    try std.testing.expectEqualStrings("/x.zig", local);
    const drive = (try toPath(a, "file:///C%3A/src/a.zig")).?;
    defer a.free(drive);
    try std.testing.expectEqualStrings("C:/src/a.zig", drive);
    try std.testing.expect(try toPath(a, "untitled:Untitled-1") == null);
    try std.testing.expect(try toPath(a, "file://other/x.zig") == null);
    try std.testing.expect(try toPath(a, "file:///a%2") == null);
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
