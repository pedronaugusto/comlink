const std = @import("std");

pub fn greet(a: std.mem.Allocator, who: []const u8) ![]u8 {
    const greetingWord = "hello";
    return std.fmt.allocPrint(a, "{s} {s}", .{ greetingWord, who });
}
