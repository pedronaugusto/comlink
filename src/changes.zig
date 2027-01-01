//! One message's edits of a document, each counted in the text the one before it left. The text is
//! held in pieces in a balanced tree, each subtree knowing how many units and lines it holds: an
//! edit finds its place and is made in the time of the tree's height, however long the text and
//! wherever the edit before it was, and the text is joined once, after the last.
const std = @import("std");
const position = @import("position.zig");
const protocol = @import("protocol.zig");

const Allocator = std.mem.Allocator;
const Change = protocol.DidChangeParams.Change;

/// `before` with each of `changes` made in order, on `a`. A range is counted in `encoding`, and a
/// place past its line's end, or past the text, is that end; a change without a range is the whole
/// text. Counted in UTF-16, an edit that cuts a surrogate pair leaves U+FFFD for the half it
/// keeps, one unit as the editor's own half is, so the edits after it land where they were counted.
pub fn applied(a: Allocator, before: []const u8, changes: []const Change, encoding: position.Encoding) Allocator.Error![]const u8 {
    var text: Text = .{ .a = a, .encoding = encoding };
    try text.set(before);
    for (changes) |change| {
        const range = change.range orelse {
            try text.set(change.text);
            continue;
        };
        const start = text.unitAt(range.start);
        try text.replace(start, @max(start, text.unitAt(range.end)), change.text);
    }
    return text.joined();
}

/// What a piece, or a subtree of them, holds.
const Count = struct {
    bytes: usize = 0,
    units: usize = 0,
    newlines: usize = 0,

    fn of(node: ?*const Node) Count {
        return if (node) |some| some.all else .{};
    }

    fn plus(one: Count, other: Count) Count {
        return .{ .bytes = one.bytes + other.bytes, .units = one.units + other.units, .newlines = one.newlines + other.newlines };
    }
};

/// A piece of the text, and the root of the pieces before and after it: a treap, whose height is
/// logarithmic as the priorities are random, whatever the edits are.
const Node = struct {
    piece: []const u8,
    own: Count,
    /// `own`, and what both subtrees hold.
    all: Count,
    /// No less than any below it.
    priority: u64,
    left: ?*Node = null,
    right: ?*Node = null,

    fn sum(node: *Node) void {
        node.all = Count.of(node.left).plus(node.own).plus(.of(node.right));
    }
};

const Text = struct {
    a: Allocator,
    encoding: position.Encoding,
    root: ?*Node = null,
    priorities: std.Random.SplitMix64 = .init(0),

    /// The longest piece, in bytes: what an edit reads at most of each piece it cuts.
    const piece_max = 1024;
    const replacement = "\u{fffd}";

    fn set(self: *Text, bytes: []const u8) Allocator.Error!void {
        self.root = try self.pieces(bytes);
    }

    /// Puts `bytes` where the units from `start` to `end` were.
    fn replace(self: *Text, start: usize, end: usize, bytes: []const u8) Allocator.Error!void {
        const before, const rest = try self.split(self.root, start);
        // Counted in bytes, a cut inside a character is made before it.
        _, const after = try self.split(rest, end - Count.of(before).units);
        self.root = merged(merged(before, try self.pieces(bytes)), after);
    }

    fn joined(self: *const Text) Allocator.Error![]const u8 {
        var out: std.ArrayList(u8) = try .initCapacity(self.a, Count.of(self.root).bytes);
        append(&out, self.root);
        return out.items;
    }

    fn append(out: *std.ArrayList(u8), root: ?*const Node) void {
        const top = root orelse return;
        append(out, top.left);
        out.appendSliceAssumeCapacity(top.piece);
        append(out, top.right);
    }

    /// The tree of `bytes`, which its pieces are slices of.
    fn pieces(self: *Text, bytes: []const u8) Allocator.Error!?*Node {
        var root: ?*Node = null;
        var rest = bytes;
        while (rest.len > 0) {
            var end = @min(rest.len, piece_max);
            // No character in two pieces: the last three bytes of one are never its start.
            while (end < rest.len and end > piece_max - 3 and isContinuation(rest[end])) end -= 1;
            root = merged(root, try self.node(rest[0..end]));
            rest = rest[end..];
        }
        return root;
    }

    /// The tree of the one piece `bytes`; none where it is empty.
    fn node(self: *Text, bytes: []const u8) Allocator.Error!?*Node {
        if (bytes.len == 0) return null;
        const made = try self.a.create(Node);
        const own = self.counted(bytes);
        made.* = .{ .piece = bytes, .own = own, .all = own, .priority = self.priorities.next() };
        return made;
    }

    fn counted(self: *const Text, bytes: []const u8) Count {
        return .{
            .bytes = bytes.len,
            .units = switch (self.encoding) {
                .@"utf-8" => bytes.len,
                .@"utf-16" => units: {
                    var units: usize = 0;
                    var index: usize = 0;
                    while (index < bytes.len) {
                        const length = characterLength(bytes[index..]);
                        units += self.unitsOf(length);
                        index += length;
                    }
                    break :units units;
                },
            },
            .newlines = std.mem.countScalar(u8, bytes, '\n'),
        };
    }

    /// The units of a character of `length` bytes.
    fn unitsOf(self: *const Text, length: usize) usize {
        return switch (self.encoding) {
            .@"utf-8" => length,
            .@"utf-16" => if (length == 4) 2 else 1,
        };
    }

    /// The tree `root` in two: its first `units`, and the rest.
    fn split(self: *Text, root: ?*Node, units: usize) Allocator.Error!struct { ?*Node, ?*Node } {
        const top = root orelse return .{ null, null };
        const before = Count.of(top.left).units;
        if (units <= before) {
            const first, top.left = try self.split(top.left, units);
            top.sum();
            return .{ first, top };
        }
        if (units >= before + top.own.units) {
            top.right, const second = try self.split(top.right, units - before - top.own.units);
            top.sum();
            return .{ top, second };
        }
        const character = self.characterAt(top.piece, units - before);
        const cut = self.encoding == .@"utf-16" and character.inside;
        const half = if (cut) replacement else "";
        const first = merged(top.left, merged(try self.node(top.piece[0..character.start]), try self.node(half)));
        const after = if (cut) character.start + character.length else character.start;
        return .{ first, merged(merged(try self.node(half), try self.node(top.piece[after..])), top.right) };
    }

    /// The character that holds unit `units` of `piece`, which has more; `inside` where it begins
    /// before that unit.
    fn characterAt(self: *const Text, piece: []const u8, units: usize) struct { start: usize, length: usize, inside: bool } {
        var index: usize = 0;
        var passed: usize = 0;
        while (true) {
            const length = characterLength(piece[index..]);
            const after = passed + self.unitsOf(length);
            if (after > units) return .{ .start = index, .length = length, .inside = passed < units };
            passed = after;
            index += length;
        }
    }

    /// The unit `at` names: a line past the last is the text's end, a character past its line's end
    /// is the line's end, before the `\r\n` or `\n`.
    fn unitAt(self: *const Text, at: position.Position) usize {
        const line: usize = at.line;
        const all = Count.of(self.root).units;
        const start = self.lineStart(line) orelse return all;
        var end = if (self.lineStart(line + 1)) |next| next - 1 else all;
        if (end > start and self.byteAt(end - 1) == '\r') end -= 1;
        return @min(start + at.character, end);
    }

    /// The unit line `line` starts at; null where the text has fewer lines.
    fn lineStart(self: *const Text, line: usize) ?usize {
        if (line == 0) return 0;
        var next = self.root;
        var newlines = line;
        var passed: usize = 0;
        while (next) |top| {
            const before = Count.of(top.left);
            if (newlines <= before.newlines) {
                next = top.left;
                continue;
            }
            newlines -= before.newlines;
            passed += before.units;
            if (newlines > top.own.newlines) {
                newlines -= top.own.newlines;
                passed += top.own.units;
                next = top.right;
                continue;
            }
            var end: usize = 0;
            for (0..newlines) |_| end = std.mem.findScalarPos(u8, top.piece, end, '\n').? + 1; // safe: the piece holds `newlines` of them
            return passed + self.counted(top.piece[0..end]).units;
        }
        return null;
    }

    /// The first byte of the character that holds unit `unit`, which the text has.
    fn byteAt(self: *const Text, unit: usize) u8 {
        var top = self.root.?; // safe: the text has the unit
        var units = unit;
        while (true) {
            const before = Count.of(top.left).units;
            if (units < before) {
                top = top.left.?; // safe: it holds `before` units, more than `units`
                continue;
            }
            units -= before;
            if (units < top.own.units) return top.piece[self.characterAt(top.piece, units).start];
            units -= top.own.units;
            top = top.right.?; // safe: the text has the unit, and none before this subtree is it
        }
    }
};

/// The tree of `first`'s pieces and then `second`'s.
fn merged(first: ?*Node, second: ?*Node) ?*Node {
    const one = first orelse return second;
    const other = second orelse return first;
    if (one.priority >= other.priority) {
        one.right = merged(one.right, other);
        one.sum();
        return one;
    }
    other.left = merged(one, other.left);
    other.sum();
    return other;
}

/// The length of the character `bytes` begins with; a byte that begins none is one of its own, as in
/// a file that is no UTF-8.
fn characterLength(bytes: []const u8) usize {
    const length = std.unicode.utf8ByteSequenceLength(bytes[0]) catch return 1;
    if (length > bytes.len) return 1;
    for (bytes[1..length]) |byte| if (!isContinuation(byte)) return 1;
    return length;
}

fn isContinuation(byte: u8) bool {
    return byte & 0xc0 == 0x80;
}
