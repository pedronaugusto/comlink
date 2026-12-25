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
    return walked(text, .{ .byte = start, .at = .{ .line = line, .character = 0 } }, end, encoding);
}

/// The position of byte `end`, reached from `mark`, a character's start in the same line.
fn walked(text: []const u8, mark: Lines.Mark, end: usize, encoding: Encoding) Position {
    var units = mark.at.character;
    var index = mark.byte;
    while (index < end) {
        const length = std.unicode.utf8ByteSequenceLength(text[index]) catch 1;
        units += switch (encoding) {
            .@"utf-8" => length,
            .@"utf-16" => if (length == 4) 2 else 1,
        };
        index += length;
    }
    return .{ .line = mark.at.line, .character = units };
}

/// A text's positions by lookup, for an answer that holds many: where each line starts, and each
/// `stride` bytes of a long line, so a position is found by a search and a walk of no more than
/// `stride` bytes and a character, wherever in the text it is.
pub const Lines = struct {
    text: []const u8,
    encoding: Encoding,
    /// In order; the first is the text's start.
    marks: []const Mark,

    const stride = 4096;

    /// A character's start, and its position.
    pub const Mark = struct { byte: usize, at: Position };

    /// The table of `text`, which it reads as long as it is used; its marks are on `a`.
    pub fn init(a: std.mem.Allocator, text: []const u8, encoding: Encoding) std.mem.Allocator.Error!Lines {
        // One for each line, and in a line one for each whole `stride` of it.
        var marks: std.ArrayList(Mark) = try .initCapacity(a, std.mem.countScalar(u8, text, '\n') + 1 + text.len / stride);
        var mark: Mark = .{ .byte = 0, .at = .{ .line = 0, .character = 0 } };
        while (true) {
            marks.appendAssumeCapacity(mark);
            const end = std.mem.findScalarPos(u8, text, mark.byte, '\n') orelse text.len;
            while (end - mark.byte > stride) {
                // A character's start: `stride` bytes on, or past the character it is in.
                var next = mark.byte;
                while (next < mark.byte + stride) next += std.unicode.utf8ByteSequenceLength(text[next]) catch 1;
                if (next >= end) break;
                // Walked before the mark is written: the walk reads it.
                const at = walked(text, mark, next, encoding);
                mark = .{ .byte = next, .at = at };
                marks.appendAssumeCapacity(mark);
            }
            if (end == text.len) break;
            mark = .{ .byte = end + 1, .at = .{ .line = mark.at.line + 1, .character = 0 } };
        }
        return .{ .text = text, .encoding = encoding, .marks = marks.items };
    }

    /// The mark `byte` is reached from: the last at or before it.
    fn before(lines: Lines, byte: usize) Mark {
        var low: usize = 0;
        var high = lines.marks.len;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (lines.marks[middle].byte <= byte) low = middle else high = middle;
        }
        return lines.marks[low];
    }

    /// `position` of `byte`.
    pub fn of(lines: Lines, byte: usize) Position {
        const end = @min(byte, lines.text.len);
        return walked(lines.text, lines.before(end), end, lines.encoding);
    }

    /// The range from byte `start` to byte `end`.
    pub fn range(lines: Lines, start: usize, end: usize) Range {
        return .{ .start = lines.of(start), .end = lines.of(end) };
    }
};

test "a table of lines gives every offset the position a scan of the text does, from a mark near it" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Lines past the stride once and twice, a character of two units across it, and bytes that are
    // no UTF-8.
    var long: std.ArrayList(u8) = .empty;
    for (1..3) |times| {
        for (0..times * Lines.stride - 2) |_| try long.append(a, 'x');
        for (0..20) |_| try long.appendSlice(a, "\xf0\x9f\x98\x80\xc3\xa9b");
        try long.appendSlice(a, "\xf0\r\n\n\xff\n");
    }
    for ([_][]const u8{ "", "\n", "ab\r\ncd", "x\na\xf0\x9f\x98\x80b\n", "\xf0\n\nx", long.items }) |text| {
        for ([_]Encoding{ .@"utf-8", .@"utf-16" }) |encoding| {
            const lines: Lines = try .init(a, text, encoding);
            for (0..text.len + 2) |byte| {
                try std.testing.expectEqual(position(text, byte, encoding), lines.of(byte));
                const end = @min(byte, text.len);
                try std.testing.expect(end - lines.before(end).byte <= Lines.stride + 4);
            }
        }
    }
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
