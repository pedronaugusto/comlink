const uri = @import("uri.zig");

pub fn open(given: []const u8) []const u8 {
    return uri.toPath(given);
}
