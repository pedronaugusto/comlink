const std = @import("std");
const b = @import("b.zig");

pub fn main() void {
    var counter: b.Counter = .{ .count = b.start };
    counter.bump();
    std.debug.assert(counter.count == 2);
}
