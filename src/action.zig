//! What a code action does to a document, whatever offers it: the text it replaces, or the reason it
//! cannot. A change is proved right by what makes it; one that cannot be is refused, never made.
const std = @import("std");

/// `text` in place of bytes `start` to `end`.
pub const Edit = struct { start: u32, end: u32, text: []const u8 };

/// LSP's CodeActionKind, each a path of names an editor may ask for by any of its beginnings.
pub const Kind = enum {
    quickfix,
    @"refactor.extract",
    @"refactor.inline",
    @"refactor.rewrite",
    @"source.organizeImports",

    /// Whether an editor that asks for `asked` alone is given this kind.
    pub fn answers(kind: Kind, asked: []const u8) bool {
        const name = @tagName(kind);
        return asked.len == 0 or (std.mem.startsWith(u8, name, asked) and (name.len == asked.len or name[asked.len] == '.'));
    }
};

pub const Action = struct {
    title: []const u8,
    kind: Kind,
    /// Of one document, none over another, in their order. None for one refused.
    edits: []const Edit = &.{},
    /// Why it cannot be done.
    refused: ?[]const u8 = null,
    /// The one an editor may do without asking which.
    preferred: bool = false,
    /// The compile error it mends.
    mends: ?Error = null,

    /// A compile error: where it starts in the document, and its message.
    pub const Error = struct { start: u32, message: []const u8 };
};

/// The bytes of `source` that indent the line byte `at` is in.
pub fn indentation(source: []const u8, at: usize) []const u8 {
    const line = lineStart(source, at);
    var end = line;
    while (end < source.len and (source[end] == ' ' or source[end] == '\t')) end += 1;
    return source[line..end];
}

/// Where the line byte `at` is in starts.
pub fn lineStart(source: []const u8, at: usize) usize {
    return if (std.mem.findScalarLast(u8, source[0..at], '\n')) |newline| newline + 1 else 0;
}

/// Where the line byte `at` is in ends, before its line break.
pub fn lineEnd(source: []const u8, at: usize) usize {
    const end = std.mem.findScalarPos(u8, source, at, '\n') orelse return source.len;
    return if (end > at and source[end - 1] == '\r') end - 1 else end;
}

/// Where a line may be added after what ends at byte `at`: past a comment on its line. Null where
/// more code follows on it.
pub fn afterLine(source: []const u8, at: usize) ?usize {
    const end = lineEnd(source, at);
    const rest = std.mem.trimStart(u8, source[at..end], " \t");
    return if (rest.len == 0 or std.mem.startsWith(u8, rest, "//")) end else null;
}

/// `source` with `edits` made: what a test reads.
pub fn applied(a: std.mem.Allocator, source: []const u8, edits: []const Edit) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (edits) |edit| {
        try out.appendSlice(a, source[at..edit.start]);
        try out.appendSlice(a, edit.text);
        at = edit.end;
    }
    try out.appendSlice(a, source[at..]);
    return out.items;
}

const t = std.testing;

test "a kind answers for itself and what it is under, not for a name it only begins with" {
    try t.expect(Kind.@"refactor.extract".answers("refactor"));
    try t.expect(Kind.@"refactor.extract".answers("refactor.extract"));
    try t.expect(Kind.quickfix.answers(""));
    try t.expect(!Kind.@"refactor.extract".answers("refactor.extract.function"));
    try t.expect(!Kind.@"refactor.extract".answers("ref"));
    try t.expect(!Kind.@"refactor.inline".answers("refactor.extract"));
}

test "a line is added past a comment, and not before code" {
    try t.expectEqual(7, afterLine("a; // b\r\n\nc", 2));
    try t.expectEqual(null, afterLine("a; b;", 2));
    try t.expectEqual(2, afterLine("a;", 2));
    try t.expectEqualStrings("\t ", indentation("x\n\t y", 5));
}
