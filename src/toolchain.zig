//! The Zig comlink reads `std` from and configures builds with.
const std = @import("std");
const conduit = @import("conduit");

/// Zig's library directory, from `zig env`'s `lib_dir`: `std` and the test runners are there.
pub fn libDir(a: std.mem.Allocator, io: std.Io, zig: []const u8) ![]const u8 {
    var child = try conduit.Child.spawn(a, io, .{ .argv = &.{ zig, "env" }, .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .ignore } } });
    defer child.deinit(io);
    var result = try child.output(a, io, .{});
    defer result.deinit();
    const text = result.stdout();
    const key = ".lib_dir = \"";
    const start = (std.mem.find(u8, text, key) orelse return error.NoStdDir) + key.len;
    const end = std.mem.findScalarPos(u8, text, start, '"') orelse return error.NoStdDir;
    return std.zig.string_literal.parseAlloc(a, text[start - 1 .. end + 1]);
}
