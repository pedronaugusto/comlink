//! The Claude Code plugin's manifest against the package's: one version, the manifest's, so a
//! release cannot ship a plugin that names another and plugin users are offered what was released.

const std = @import("std");
const strand = @import("strand");
const test_paths = @import("test_paths");

/// The part of `.claude-plugin/plugin.json` this test reads.
const Plugin = struct { version: []const u8 = "" };

test "the plugin's manifest names the package's version" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const plugin = try strand.json.parseLeaky(Plugin, arena.allocator(), @embedFile("plugin.json"), .{ .ignore_unknown_fields = true }, .{});
    try std.testing.expectEqualStrings(test_paths.version, plugin.version);
}
