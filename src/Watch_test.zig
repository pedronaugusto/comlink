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

test "a hook canceled while it asks the session's watcher is told so, not that none answers" {
    if (!Watch.supported) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // From the working directory, as the whole path is too long for a socket.
    const path = try a.print(".zig-cache/tmp/{s}/w.sock", .{&tmp.sub_path});
    const fio = try shakedown.FaultIo.init(gpa, io, .{});
    defer fio.deinit();
    // As it reaches for the watcher.
    try fio.setPlan(&.{.{ .at = .{ .nth = .{ .call = .netConnectUnix, .n = 1 } }, .fault = .cancel }});
    try std.testing.expectError(error.Canceled, Watch.ask(fio.io(), a, path, .present));
    try std.testing.expect(try Watch.ask(io, a, path, .present) == null);
    // As it waits for the answer of one that gives none.
    const address = try std.Io.net.UnixAddress.init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    var asking = try io.concurrent(Watch.ask, .{ io, a, path, Watch.Request.present });
    try std.testing.expectError(error.Canceled, asking.cancel(io));
}
