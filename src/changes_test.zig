//! A document's edits as an editor counts them, held to a model of the editor: its text as UTF-16
//! units, every edit made on those.
const std = @import("std");
const shakedown = @import("shakedown");
const position = @import("position.zig");
const protocol = @import("protocol.zig");
const applyChanges = @import("Server.zig").applyChanges;
const t = std.testing;

const Change = protocol.DidChangeParams.Change;

/// A change of the characters from `start` to `end`, one past the last, of line `line`.
fn edit(line: u32, start: u32, end: u32, text: []const u8) Change {
    return .{ .range = .{ .start = .{ .line = line, .character = start }, .end = .{ .line = line, .character = end } }, .text = text };
}

test "an edit that begins or ends inside a surrogate pair leaves as many units as the editor has, and the next one lands where it was counted" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { before: []const u8, changes: []const Change, after: []const u8 }{
        // The pair's first half removed, its second, and one put between the two.
        .{ .before = "\u{1f600}x", .changes = &.{ edit(0, 0, 1, ""), edit(0, 2, 2, "!") }, .after = "\u{fffd}x!" },
        .{ .before = "\u{1f600}x", .changes = &.{ edit(0, 1, 2, "\u{fffd}"), edit(0, 3, 3, "!") }, .after = "\u{fffd}\u{fffd}x!" },
        .{ .before = "\u{1f600}x", .changes = &.{ edit(0, 1, 1, "-"), edit(0, 4, 4, "!") }, .after = "\u{fffd}-\u{fffd}x!" },
        // From inside one pair to inside the next.
        .{ .before = "a\u{1f600}b\u{1f601}c", .changes = &.{ edit(0, 2, 5, ""), edit(0, 3, 3, "!") }, .after = "a\u{fffd}\u{fffd}!c" },
    };
    for (cases) |case| try t.expectEqualStrings(case.after, try applyChanges(a, case.before, case.changes, .@"utf-16"));
    // Counted in bytes, a place inside a character is its start.
    try t.expectEqualStrings("-\u{1f600}x", try applyChanges(a, "\u{1f600}x", &.{edit(0, 1, 2, "-")}, .@"utf-8"));
}

test "a range past its line or past the text ends there, before the line's end, and one that ends before it starts is empty" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]position.Encoding{ .@"utf-8", .@"utf-16" }) |encoding| {
        try t.expectEqualStrings("ab!\r\ncd\n", try applyChanges(a, "ab\r\ncd\n", &.{edit(0, 9, 9, "!")}, encoding));
        try t.expectEqualStrings("ab\ncd!", try applyChanges(a, "ab\ncd", &.{edit(1, std.math.maxInt(u32), std.math.maxInt(u32), "!")}, encoding));
        try t.expectEqualStrings("ab\n!", try applyChanges(a, "ab\n", &.{edit(std.math.maxInt(u32), 0, 0, "!")}, encoding));
        try t.expectEqualStrings("a!b", try applyChanges(a, "ab", &.{edit(0, 1, 0, "!")}, encoding));
        try t.expectEqualStrings("!", try applyChanges(a, "", &.{edit(0, 0, 0, "!")}, encoding));
    }
}

/// Where the editor's text has `at`, as a unit: in the line, before its end.
fn unitOf(units: []const u16, at: position.Position) usize {
    var start: usize = 0;
    for (0..at.line) |_| start = (std.mem.findScalarPos(u16, units, start, '\n') orelse return units.len) + 1;
    var end = std.mem.findScalarPos(u16, units, start, '\n') orelse units.len;
    if (end > start and units[end - 1] == '\r') end -= 1;
    return @min(start + at.character, end);
}

fn edited(_: void, c: *shakedown.Case) !void {
    const words = [_][]const u8{ "", "a", "\n", "\r\n", "\u{1f600}", "\u{e9}", "\u{fffd}", "const x = 1;\n", "\u{1f600}\u{1f601}" };
    const a = c.gpa;
    var before: std.ArrayList(u8) = .empty;
    for (0..shakedown.gen.intRange(c.source, u8, 0, 12)) |_| try before.appendSlice(a, words[shakedown.gen.intRange(c.source, u8, 0, words.len - 1)]);
    var editor: std.ArrayList(u16) = .empty;
    try editor.appendSlice(a, try std.unicode.utf8ToUtf16LeAlloc(a, before.items));
    const changes = try a.alloc(Change, shakedown.gen.intRange(c.source, u8, 1, 8));
    for (changes) |*change| {
        const start: position.Position = .{ .line = shakedown.gen.intRange(c.source, u8, 0, 5), .character = shakedown.gen.intRange(c.source, u8, 0, 14) };
        const end: position.Position = .{ .line = start.line + shakedown.gen.intRange(c.source, u8, 0, 1), .character = shakedown.gen.intRange(c.source, u8, 0, 14) };
        change.* = .{ .range = .{ .start = start, .end = end }, .text = words[shakedown.gen.intRange(c.source, u8, 0, words.len - 1)] };
        const from = unitOf(editor.items, start);
        const to = @max(from, unitOf(editor.items, end));
        try editor.replaceRange(a, from, to - from, try std.unicode.utf8ToUtf16LeAlloc(a, change.text));
    }
    const served = try std.unicode.utf8ToUtf16LeAlloc(a, try applyChanges(a, before.items, changes, .@"utf-16"));
    try t.expectEqual(editor.items.len, served.len);
    // Unit for unit the editor's, but for a half of a pair that was cut.
    for (editor.items, served) |wanted, unit| if (unit != wanted) {
        if (unit != 0xfffd or !std.unicode.isSurrogateCodepoint(wanted)) return error.UnitNotTheEditors;
        c.reached("half a pair");
    };
}

test "any edits leave the text the editor holds, unit for unit, U+FFFD where a pair was cut" {
    try shakedown.check(t.allocator, {}, edited, .{ .reach = &.{"half a pair"} });
}

test "fifty thousand edits in a text of sixteen megabytes take the time of the edits, not of the text for each" {
    // Looked for from the text's start, they are 10^12 bytes and more: the run ends the test long before.
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = 64;
    const lines = (16 << 20) / line;
    const before = try a.alloc(u8, lines * line);
    @memset(before, 'x');
    for (0..lines) |index| before[(index + 1) * line - 1] = '\n';
    const changes = try a.alloc(Change, 50_000);
    // Every fifth line, its first two characters made one, from the last up, as an editor replaces all.
    for (changes, 0..) |*change, index| change.* = edit(@intCast((changes.len - 1 - index) * 5), 0, 2, "y");
    const after = try applyChanges(a, before, changes, .@"utf-16");
    try t.expectEqual(before.len - changes.len, after.len);
    try t.expectEqual(changes.len, std.mem.countScalar(u8, after, 'y'));
    // And in one line of that length, where a character is counted from the line's start.
    @memset(before, 'x');
    for (changes, 0..) |*change, index| change.* = edit(0, @intCast(index * 300), @intCast(index * 300 + 1), "y");
    const long = try applyChanges(a, before, changes, .@"utf-16");
    try t.expectEqual(before.len, long.len);
    for (0..changes.len) |index| try t.expectEqual('y', long[index * 300]);
}
