//! A line diff: the replacements of whole lines that make one text another, the lines both share
//! left as they are, so an editor's cursor and folds outside the changes stay put. Myers' O(ND)
//! difference over lines, after the lines both begin and end with; past `max_changed` lines
//! inserted and deleted, the lines between those shared at the ends are one replacement.
const std = @import("std");

/// Lines `start..end` of the old text (byte offsets, each at a line's start or the text's end)
/// written over by `text`.
pub const Replacement = struct { start: u32, end: u32, text: []const u8 };

/// How many lines inserted and deleted the diff looks for a shortest edit across. Its trace holds
/// about the square of this many offsets.
pub const max_changed = 1500;

/// The replacements that make `old` into `new`, in order and apart; none where they are equal.
pub fn lines(a: std.mem.Allocator, old: []const u8, new: []const u8) std.mem.Allocator.Error![]const Replacement {
    const old_starts = try starts(a, old);
    const new_starts = try starts(a, new);
    const old_count = old_starts.len - 1;
    const new_count = new_starts.len - 1;
    var first: usize = 0;
    while (first < old_count and first < new_count and std.mem.eql(u8, line(old, old_starts, first), line(new, new_starts, first))) first += 1;
    var last: usize = 0;
    while (last < old_count - first and last < new_count - first and
        std.mem.eql(u8, line(old, old_starts, old_count - 1 - last), line(new, new_starts, new_count - 1 - last))) last += 1;
    const texts: Texts = .{
        .old = old,
        .new = new,
        .old_starts = old_starts[first .. old_count - last + 1],
        .new_starts = new_starts[first .. new_count - last + 1],
    };
    var out: std.ArrayList(Replacement) = .empty;
    if (texts.oldCount() == 0 and texts.newCount() == 0) return out.items;
    const matches = try shortest(a, texts) orelse {
        try out.append(a, texts.replacement(0, texts.oldCount(), 0, texts.newCount()));
        return out.items;
    };
    var i: usize = 0;
    var j: usize = 0;
    for (matches) |match| {
        if (i < match[0] or j < match[1]) try out.append(a, texts.replacement(i, match[0], j, match[1]));
        i = match[0] + 1;
        j = match[1] + 1;
    }
    if (i < texts.oldCount() or j < texts.newCount()) try out.append(a, texts.replacement(i, texts.oldCount(), j, texts.newCount()));
    return out.items;
}

/// Each line's start, then the text's end: a last line without its newline is a line.
fn starts(a: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    var at: usize = 0;
    while (at < text.len) {
        try out.append(a, @intCast(at));
        at = if (std.mem.findScalarPos(u8, text, at, '\n')) |end| end + 1 else text.len;
    }
    try out.append(a, @intCast(text.len));
    return out.items;
}

fn line(text: []const u8, line_starts: []const u32, index: usize) []const u8 {
    return text[line_starts[index]..line_starts[index + 1]];
}

/// The lines between those both texts begin and end with.
const Texts = struct {
    old: []const u8,
    new: []const u8,
    old_starts: []const u32,
    new_starts: []const u32,

    fn oldCount(texts: Texts) usize {
        return texts.old_starts.len - 1;
    }
    fn newCount(texts: Texts) usize {
        return texts.new_starts.len - 1;
    }
    fn same(texts: Texts, i: usize, j: usize) bool {
        return std.mem.eql(u8, line(texts.old, texts.old_starts, i), line(texts.new, texts.new_starts, j));
    }
    /// Old lines `i..i_end` written over by new lines `j..j_end`.
    fn replacement(texts: Texts, i: usize, i_end: usize, j: usize, j_end: usize) Replacement {
        return .{ .start = texts.old_starts[i], .end = texts.old_starts[i_end], .text = texts.new[texts.new_starts[j]..texts.new_starts[j_end]] };
    }
};

/// The pairs of lines a shortest edit keeps, in order; null past `max_changed`.
fn shortest(a: std.mem.Allocator, texts: Texts) std.mem.Allocator.Error!?[]const [2]usize {
    const n: isize = @intCast(texts.oldCount());
    const m: isize = @intCast(texts.newCount());
    const most: isize = @min(n + m, max_changed);
    // `v[k]`: the furthest old line reached on diagonal `k` (= x - y), at `k + most + 1`.
    const v = try a.alloc(isize, @intCast(2 * most + 3));
    @memset(v, 0);
    const offset = most + 1;
    // Before each round `d`, the diagonals `-d - 1..d + 1` of `v`: what the walk back reads.
    var trace: std.ArrayList([]const isize) = .empty;
    var d: isize = 0;
    const end = while (d <= most) : (d += 1) {
        try trace.append(a, try a.dupe(isize, v[@intCast(offset - d - 1)..@intCast(offset + d + 2)]));
        var k = -d;
        const found = while (k <= d) : (k += 2) {
            var x = if (k == -d or (k != d and v[@intCast(offset + k - 1)] < v[@intCast(offset + k + 1)])) v[@intCast(offset + k + 1)] else v[@intCast(offset + k - 1)] + 1;
            var y = x - k;
            while (x < n and y < m and texts.same(@intCast(x), @intCast(y))) : ({
                x += 1;
                y += 1;
            }) {}
            v[@intCast(offset + k)] = x;
            if (x >= n and y >= m) break true;
        } else false;
        if (found) break d;
    } else return null;
    var matches: std.ArrayList([2]usize) = .empty;
    var x = n;
    var y = m;
    var round = end;
    while (round >= 0) : (round -= 1) {
        const before = trace.items[@intCast(round)];
        // `before[k + round + 1]` is `v[k]` as round `round` began.
        const at = struct {
            fn get(held: []const isize, r: isize, k: isize) isize {
                return held[@intCast(k + r + 1)];
            }
        }.get;
        const k = x - y;
        const previous_k = if (round == 0) 0 else if (k == -round or (k != round and at(before, round, k - 1) < at(before, round, k + 1))) k + 1 else k - 1;
        const previous_x = if (round == 0) 0 else at(before, round, previous_k);
        const previous_y = previous_x - previous_k;
        while (x > previous_x and y > previous_y) {
            x -= 1;
            y -= 1;
            try matches.append(a, .{ @intCast(x), @intCast(y) });
        }
        x = previous_x;
        y = previous_y;
    }
    std.mem.reverse([2]usize, matches.items);
    return matches.items;
}

/// `old` with `replacements` made.
pub fn apply(a: std.mem.Allocator, old: []const u8, replacements: []const Replacement) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (replacements) |each| {
        try out.appendSlice(a, old[at..each.start]);
        try out.appendSlice(a, each.text);
        at = each.end;
    }
    try out.appendSlice(a, old[at..]);
    return out.items;
}

test "any two texts: the replacements, in order and apart, make the old the new, and touch no line both keep at the ends" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const random = prng.random();
    const pieces = [_][]const u8{ "a\n", "b\n", "c\n", "a", "\n", "dd\n" };
    for (0..4000) |_| {
        _ = arena.reset(.retain_capacity);
        var texts: [2]std.ArrayList(u8) = .{ .empty, .empty };
        for (&texts) |*text| for (0..random.uintLessThan(usize, 14)) |_| try text.appendSlice(a, pieces[random.uintLessThan(usize, pieces.len)]);
        const old = texts[0].items;
        const new = texts[1].items;
        const made = try lines(a, old, new);
        try std.testing.expectEqualStrings(new, try apply(a, old, made));
        for (made, 0..) |each, index| {
            try std.testing.expect(each.start <= each.end);
            try std.testing.expect(each.start != each.end or each.text.len != 0);
            // A kept line between any two.
            if (index > 0) try std.testing.expect(made[index - 1].end < each.start);
            try std.testing.expect(each.start == 0 or old[each.start - 1] == '\n');
        }
        if (std.mem.eql(u8, old, new)) try std.testing.expectEqual(@as(usize, 0), made.len);
    }
}

test "a change of one line among many replaces that line alone" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const made = try lines(a, "one\ntwo\nthree\nfour\nfive\n", "one\ntwo\n3\nfour\nfive\nsix\n");
    try std.testing.expectEqual(@as(usize, 2), made.len);
    try std.testing.expectEqual(@as(u32, 8), made[0].start);
    try std.testing.expectEqual(@as(u32, 14), made[0].end);
    try std.testing.expectEqualStrings("3\n", made[0].text);
    try std.testing.expectEqual(@as(u32, 24), made[1].start);
    try std.testing.expectEqualStrings("six\n", made[1].text);
}

test "past the most changed lines it looks across, the lines between the shared ends are one replacement" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    try old.appendSlice(a, "head\n");
    try new.appendSlice(a, "head\n");
    for (0..max_changed) |index| {
        try old.print(a, "old {d}\n", .{index});
        try new.print(a, "new {d}\n", .{index});
    }
    try old.appendSlice(a, "tail\n");
    try new.appendSlice(a, "tail\n");
    const made = try lines(a, old.items, new.items);
    try std.testing.expectEqual(@as(usize, 1), made.len);
    try std.testing.expectEqual(@as(u32, 5), made[0].start);
    try std.testing.expectEqualStrings(new.items, try apply(a, old.items, made));
}
