//! Folding ranges: what an editor may hide of a document, read from its lines and its brackets, so
//! a text that does not parse folds as well as one that does.
const std = @import("std");
const Ast = std.zig.Ast;

pub const Kind = enum { bracket, comment, imports, string };

/// A part of the document over more than one line, byte `start` to `end`: from past a bracket to the
/// one that closes it, or from the end of a run's first line to the end of its last. `depth` is how
/// many brackets are open around it.
pub const Fold = struct { start: u32, end: u32, kind: Kind, depth: u32 };

/// The folds of `tree`'s text, by where they start.
pub fn of(a: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error![]const Fold {
    const source = tree.source;
    var out: std.ArrayList(Fold) = .empty;
    const Open = struct { closed_by: std.zig.Token.Tag, end: u32 };
    var open: std.ArrayList(Open) = .empty;
    // Where the depth changes, for the runs of lines.
    var depths: std.ArrayList(struct { at: u32, depth: u32 }) = .empty;
    for (tree.tokens.items(.tag), 0..) |tag, index| {
        const start = tree.tokens.items(.start)[index];
        const closed_by: std.zig.Token.Tag = switch (tag) {
            .l_brace => .r_brace,
            .l_paren => .r_paren,
            .l_bracket => .r_bracket,
            .r_brace, .r_paren, .r_bracket => {
                // One that closes none is passed over; one that closes an outer one ends those in it.
                const outer = for (0..open.items.len) |back| {
                    if (open.items[open.items.len - 1 - back].closed_by == tag) break open.items.len - 1 - back;
                } else continue;
                if (std.mem.findScalar(u8, source[open.items[outer].end..start], '\n') != null)
                    try out.append(a, .{ .start = open.items[outer].end, .end = start, .kind = .bracket, .depth = @intCast(outer) }); // safe: fewer brackets than bytes, under 4 GiB
                open.shrinkRetainingCapacity(outer);
                try depths.append(a, .{ .at = start, .depth = @intCast(outer) }); // safe: as above
                continue;
            },
            else => continue,
        };
        try open.append(a, .{ .closed_by = closed_by, .end = start + 1 });
        try depths.append(a, .{ .at = start, .depth = @intCast(open.items.len) }); // safe: as above
    }
    var run: ?Run = null;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var at: usize = 0;
    while (lines.next()) |whole| {
        const line = std.mem.trimEnd(u8, whole, "\r");
        const kind = runOf(std.mem.trimStart(u8, line, " \t"));
        if (run) |held| if (!std.meta.eql(held.kind, kind)) {
            if (held.end > held.first_end) try out.append(a, .{ .start = held.first_end, .end = held.end, .kind = held.kind.?.kind, .depth = 0 });
            run = null;
        };
        const end: u32 = @intCast(at + line.len); // safe: a source is under 4 GiB
        if (run) |*held| held.end = end else if (kind != null) run = .{ .kind = kind, .first_end = end, .end = end };
        at += whole.len + 1;
    }
    if (run) |held| if (held.end > held.first_end) try out.append(a, .{ .start = held.first_end, .end = held.end, .kind = held.kind.?.kind, .depth = 0 });
    std.mem.sort(Fold, out.items, {}, struct {
        fn less(_: void, left: Fold, right: Fold) bool {
            return left.start < right.start or (left.start == right.start and left.end > right.end);
        }
    }.less);
    var next: usize = 0;
    var depth: u32 = 0;
    for (out.items) |*fold| {
        while (next < depths.items.len and depths.items[next].at < fold.start) : (next += 1) depth = depths.items[next].depth;
        if (fold.kind != .bracket) fold.depth = depth;
    }
    return out.items;
}

/// The run a line is in: lines of one mark, one after the other.
const Mark = struct { kind: Kind, mark: enum { plain, doc, container_doc, import, string } };
const Run = struct { kind: ?Mark, first_end: u32, end: u32 };

/// What a line, past its indentation, is of. A comment and a line of a multiline string are told by
/// how they start, as neither starts within anything else.
fn runOf(line: []const u8) ?Mark {
    if (std.mem.startsWith(u8, line, "//!")) return .{ .kind = .comment, .mark = .container_doc };
    if (std.mem.startsWith(u8, line, "///") and !std.mem.startsWith(u8, line, "////")) return .{ .kind = .comment, .mark = .doc };
    if (std.mem.startsWith(u8, line, "//")) return .{ .kind = .comment, .mark = .plain };
    if (std.mem.startsWith(u8, line, "\\\\")) return .{ .kind = .string, .mark = .string };
    const declared = if (std.mem.startsWith(u8, line, "pub ")) line["pub ".len..] else line;
    if (std.mem.startsWith(u8, declared, "const ") and std.mem.find(u8, line, " = @import(\"") != null) return .{ .kind = .imports, .mark = .import };
    return null;
}

/// At most `limit` of `folds`, in their order: the outermost where there are more.
pub fn limited(a: std.mem.Allocator, folds: []const Fold, limit: usize) std.mem.Allocator.Error![]const Fold {
    if (folds.len <= limit) return folds;
    const kept = try a.dupe(Fold, folds);
    std.mem.sort(Fold, kept, {}, struct {
        fn less(_: void, left: Fold, right: Fold) bool {
            return left.depth < right.depth;
        }
    }.less);
    std.mem.sort(Fold, kept[0..limit], {}, struct {
        fn less(_: void, left: Fold, right: Fold) bool {
            return left.start < right.start;
        }
    }.less);
    return kept[0..limit];
}

const t = std.testing;

/// Each fold of `text` as `kind first-last@depth`, its lines counted from 1.
fn shown(a: std.mem.Allocator, given: [:0]const u8, limit: usize) ![]const u8 {
    var tree = try Ast.parse(a, given, .{ .mode = .zig });
    defer tree.deinit(a);
    var out: std.ArrayList(u8) = .empty;
    for (try limited(a, try of(a, &tree), limit)) |fold| {
        const first = std.mem.countScalar(u8, given[0..fold.start], '\n') + 1;
        const last = std.mem.countScalar(u8, given[0..fold.end], '\n') + 1;
        try out.appendSlice(a, try a.print("{t} {d}-{d}@{d}\n", .{ fold.kind, first, last, fold.depth }));
    }
    return out.items;
}

const text =
    \\//! What it is,
    \\//! at length.
    \\const std = @import("std");
    \\pub const b = @import("b.zig");
    \\
    \\/// One.
    \\const S = struct {
    \\    // Two
    \\    // lines.
    \\    fn f(
    \\        a: u8,
    \\    ) void {
    \\        g(.{
    \\            a,
    \\        });
    \\        _ = .{ a, a };
    \\        const s =
    \\            \\one {
    \\            \\two
    \\        ;
    \\        _ = s;
    \\    }
    \\};
    \\
;

test "brackets, runs of comments, imports and string lines fold, one line does not" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings(
        \\comment 1-2@0
        \\imports 3-4@0
        \\bracket 7-23@0
        \\comment 8-9@1
        \\bracket 10-12@1
        \\bracket 12-22@1
        \\bracket 13-15@2
        \\bracket 13-15@3
        \\string 18-19@2
        \\
    , try shown(a, text, 100));
    // An editor that takes fewer gets the outermost.
    try t.expectEqualStrings("comment 1-2@0\nimports 3-4@0\nbracket 7-23@0\n", try shown(a, text, 3));
}

test "a text that does not parse folds by the brackets it has" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // A parenthesis never closed ends with the block around it; a brace that closes nothing is none.
    try t.expectEqualStrings("bracket 1-3@0\n", try shown(a, "fn f() void {\n    g(\n}\n}\n", 100));
    try t.expectEqualStrings("", try shown(a, "", 100));
}
