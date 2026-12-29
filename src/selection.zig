//! Selection ranges: what a selection grows to from a place in a document: the token there, then
//! each expression, statement, bracket's content and declaration around it, to the whole text.
const std = @import("std");
const Ast = std.zig.Ast;

/// Bytes `start` to `end`.
pub const Span = struct { start: u32, end: u32 };

/// The most spans given for one place; the outermost past it are left out but the whole text.
pub const max_spans = 48;

/// The document's parts a selection may grow to, found once for every cursor.
pub const Parts = struct {
    tree: *const Ast,
    spans: []const Span,

    /// A tree that does not parse has no expressions to trust: its brackets alone are read.
    pub fn init(a: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error!Parts {
        var spans: std.ArrayList(Span) = .empty;
        if (tree.errors.len == 0) try nodes(a, tree, &spans);
        var open: std.ArrayList(struct { closed_by: std.zig.Token.Tag, start: u32, end: u32 }) = .empty;
        for (tree.tokens.items(.tag), 0..) |tag, index| {
            const token: Ast.TokenIndex = @intCast(index); // safe: a tree's tokens are counted in u32
            const closed_by: std.zig.Token.Tag = switch (tag) {
                .l_brace => .r_brace,
                .l_paren => .r_paren,
                .l_bracket => .r_bracket,
                .r_brace, .r_paren, .r_bracket => {
                    // One that closes none is passed over; one that closes an outer one ends those in it.
                    const outer = for (0..open.items.len) |back| {
                        if (open.items[open.items.len - 1 - back].closed_by == tag) break open.items.len - 1 - back;
                    } else continue;
                    const opened = open.items[outer];
                    open.shrinkRetainingCapacity(outer);
                    try spans.append(a, .{ .start = opened.end, .end = tree.tokenStart(token) });
                    try spans.append(a, .{ .start = opened.start, .end = ended(tree, token) });
                    continue;
                },
                else => continue,
            };
            try open.append(a, .{ .closed_by = closed_by, .start = tree.tokenStart(token), .end = ended(tree, token) });
        }
        return .{ .tree = tree, .spans = spans.items };
    }

    /// The spans of `tree`'s nodes, and the widest that ends at a token with the semicolon or the comma
    /// after it: a statement, an argument, a field, and none of what they are made of.
    fn nodes(a: std.mem.Allocator, tree: *const Ast, spans: *std.ArrayList(Span)) std.mem.Allocator.Error!void {
        // Where the widest node that ends at each token starts.
        const widest = try a.alloc(?u32, tree.tokens.len);
        @memset(widest, null);
        for (1..tree.nodes.len) |index| {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(index)); // safe: a tree's nodes are counted in u32
            const start = tree.tokenStart(tree.firstToken(node));
            const last = tree.lastToken(node);
            try spans.append(a, .{ .start = start, .end = ended(tree, last) });
            widest[last] = @min(start, widest[last] orelse start);
        }
        for (widest, 0..) |from, index| {
            const start = from orelse continue;
            const after: Ast.TokenIndex = @intCast(index + 1); // safe: a tree's tokens are counted in u32
            if (after < tree.tokens.len) switch (tree.tokenTag(after)) {
                .semicolon, .comma => try spans.append(a, .{ .start = start, .end = ended(tree, after) }),
                else => {},
            };
        }
    }

    /// The spans around byte `at`, the innermost first, each within the next; the last is the text.
    pub fn around(parts: *const Parts, a: std.mem.Allocator, at: usize) std.mem.Allocator.Error![]const Span {
        var found: std.ArrayList(Span) = .empty;
        const tree = parts.tree;
        for (parts.spans) |span| if (span.start <= at and at <= span.end) try found.append(a, span);
        var under: ?Ast.TokenIndex = null;
        for (tree.tokens.items(.tag), 0..) |tag, index| {
            const token: Ast.TokenIndex = @intCast(index); // safe: a tree's tokens are counted in u32
            if (tree.tokenStart(token) > at) break;
            // Between two, the one that starts there, but a name that ends there.
            if (tag != .eof and at <= ended(tree, token) and (under == null or tree.tokenTag(under.?) != .identifier)) under = token;
        }
        if (under) |token| try found.append(a, .{ .start = tree.tokenStart(token), .end = ended(tree, token) });
        std.mem.sort(Span, found.items, {}, struct {
            fn less(_: void, left: Span, right: Span) bool {
                return left.end - left.start < right.end - right.start;
            }
        }.less);
        const whole: Span = .{ .start = 0, .end = @intCast(tree.source.len) }; // safe: a source is under 4 GiB
        var out: std.ArrayList(Span) = .empty;
        for (found.items) |span| {
            if (out.items.len == max_spans - 1) break;
            if (out.items.len != 0) {
                const inner = out.items[out.items.len - 1];
                if (std.meta.eql(inner, span) or span.start > inner.start or span.end < inner.end) continue;
            }
            try out.append(a, span);
        }
        if (out.items.len == 0 or !std.meta.eql(out.items[out.items.len - 1], whole)) try out.append(a, whole);
        return out.items;
    }
};

fn ended(tree: *const Ast, token: Ast.TokenIndex) u32 {
    return tree.tokenStart(token) + @as(u32, @intCast(tree.tokenSlice(token).len)); // safe: a source is under 4 GiB
}

const t = std.testing;

fn expectSpans(text: [:0]const u8, cursor: []const u8, expected: []const []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try Ast.parse(a, text, .{ .mode = .zig });
    defer tree.deinit(a);
    const parts: Parts = try .init(a, &tree);
    const found = try parts.around(a, std.mem.find(u8, text, cursor).?);
    try t.expectEqual(expected.len + 1, found.len);
    for (expected, found[0..expected.len]) |wanted, span| try t.expectEqualStrings(wanted, text[span.start..span.end]);
    try t.expectEqualStrings(text, text[found[found.len - 1].start..found[found.len - 1].end]);
}

test "a selection grows from the token through what holds it to the text" {
    try expectSpans("fn f() void {\n    g(a + b, c);\n}\n", "b,", &.{
        "b",
        "a + b",
        "a + b,",
        "a + b, c",
        "(a + b, c)",
        "g(a + b, c)",
        "g(a + b, c);",
        "\n    g(a + b, c);\n",
        "{\n    g(a + b, c);\n}",
        "fn f() void {\n    g(a + b, c);\n}",
    });
}

test "a text that does not parse grows by its brackets, and an empty one is itself" {
    try expectSpans("g(a b, [c], ;\n) x", "c", &.{ "c", "[c]", "a b, [c], ;\n", "(a b, [c], ;\n)" });
    // A bracket that closes none ends none.
    try expectSpans("{ a ) b } x", "b", &.{ "b", " a ) b ", "{ a ) b }" });
    try expectSpans("", "", &.{});
}
