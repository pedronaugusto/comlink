//! The session's watcher, over an `Io` that fails where a test says.
const std = @import("std");
const shakedown = @import("shakedown");
const Watch = @import("Watch.zig");

test "a watcher canceled as it takes an old socket away ends canceled, and leaves no lock" {
    if (!Watch.supported) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [Watch.max_path]u8 = undefined;
    // From the working directory, as the whole path is too long for a socket.
    const path = try std.mem.print(&buffer, ".zig-cache/tmp/{s}/w.sock", .{&tmp.sub_path});
    const fio = try shakedown.FaultIo.init(std.testing.allocator, std.testing.io, .{});
    defer fio.deinit();
    // A watcher that went on past the cancel would find its address taken.
    try fio.setPlan(&.{
        .{ .at = .{ .nth = .{ .call = .dirDeleteFile, .n = 1 } }, .fault = .cancel },
        .{ .at = .{ .nth = .{ .call = .netListenUnix, .n = 1 } }, .fault = .{ .fail = error.AddressInUse } },
    });
    try std.testing.expectError(error.Canceled, Watch.serve(std.testing.allocator, fio.io(), path, ".", 1));
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "w.sock.lock", .{}));
}
