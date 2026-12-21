const std = @import("std");
const uri = @import("uri.zig");

fn length(given: []const u8) usize {
    return uri.toPath(given).len;
}

test "a path is what follows the scheme" {
    try std.testing.expectEqualStrings("/a", uri.toPath("file:///a"));
    try std.testing.expectEqual(2, length("file:///a"));
}
