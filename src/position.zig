//! An editor's positions in a document and the byte offsets the parser keeps. A position is a
//! line and a character, the character counted in the units the session agreed on: UTF-8 bytes
//! where the editor offers them (LSP 3.17's `positionEncodings`), else UTF-16 code units, the
//! protocol's default.
const std = @import("std");

/// The units a position's character counts.
pub const Encoding = enum {
    @"utf-8",
    @"utf-16",

    /// The encoding the editor's offer lets the server take: UTF-8 where offered, else UTF-16.
    pub fn chosen(offered: []const []const u8) Encoding {
        for (offered) |each| if (std.mem.eql(u8, each, "utf-8")) return .@"utf-8";
        return .@"utf-16";
    }
};

/// A position as the protocol writes it.
pub const Position = struct { line: u32, character: u32 };

/// A range as the protocol writes it: `end` one past its last character.
pub const Range = struct { start: Position, end: Position };

/// The byte offset of `at` in `text`. A line past the last is the end of the text; a character
/// past its line's end is the line's end, as the protocol asks; one inside a character's UTF-8
/// bytes or UTF-16 pair is that character's start.
pub fn offset(text: []const u8, at: Position, encoding: Encoding) usize {
    var start: usize = 0;
    var line: u32 = 0;
    while (line < at.line) : (line += 1) {
        const newline = std.mem.findScalarPos(u8, text, start, '\n') orelse return text.len;
        start = newline + 1;
    }
    const end = std.mem.findScalarPos(u8, text, start, '\n') orelse text.len;
    const content_end = if (end > start and text[end - 1] == '\r') end - 1 else end;
    var units: u32 = 0;
    var index = start;
    while (index < content_end) {
        const length = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
        const width: u32 = switch (encoding) {
            .@"utf-8" => length,
            .@"utf-16" => if (length == 4) 2 else 1,
        };
        if (units + width > at.character) break;
        units += width;
        index = @min(index + length, content_end);
    }
    return index;
}

/// The position of byte offset `at` in `text`; an offset past the text is its end.
pub fn position(text: []const u8, at: usize, encoding: Encoding) Position {
    const end = @min(at, text.len);
    var line: u32 = 0;
    var start: usize = 0;
    while (std.mem.findScalarPos(u8, text[0..end], start, '\n')) |newline| {
        line += 1;
        start = newline + 1;
    }
    var units: u32 = 0;
    var index = start;
    while (index < end) {
        const length = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
        units += switch (encoding) {
            .@"utf-8" => length,
            .@"utf-16" => if (length == 4) 2 else 1,
        };
        index += length;
    }
    return .{ .line = line, .character = units };
}

test "UTF-16 counts a character past the basic plane as two units, UTF-8 counts bytes" {
    // "a😀b": the emoji is 4 bytes, 2 UTF-16 units.
    const text = "x\na\xf0\x9f\x98\x80b\n";
    try std.testing.expectEqual(@as(usize, 7), offset(text, .{ .line = 1, .character = 3 }, .@"utf-16"));
    try std.testing.expectEqual(@as(usize, 7), offset(text, .{ .line = 1, .character = 5 }, .@"utf-8"));
    try std.testing.expectEqual(Position{ .line = 1, .character = 3 }, position(text, 7, .@"utf-16"));
    try std.testing.expectEqual(Position{ .line = 1, .character = 5 }, position(text, 7, .@"utf-8"));
}

test "a character past its line ends at the line, a line past the text at its end" {
    const text = "ab\r\ncd";
    try std.testing.expectEqual(@as(usize, 2), offset(text, .{ .line = 0, .character = 9 }, .@"utf-16"));
    try std.testing.expectEqual(@as(usize, 6), offset(text, .{ .line = 5, .character = 0 }, .@"utf-16"));
    try std.testing.expectEqual(Position{ .line = 1, .character = 2 }, position(text, 99, .@"utf-8"));
}

test "UTF-8 is chosen where offered, else UTF-16" {
    try std.testing.expectEqual(Encoding.@"utf-8", Encoding.chosen(&.{ "utf-16", "utf-8" }));
    try std.testing.expectEqual(Encoding.@"utf-16", Encoding.chosen(&.{"utf-32"}));
}
