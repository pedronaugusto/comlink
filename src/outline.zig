//! What a file declares, read from its tree alone: each container's members, wherever the
//! container is written, and the tests, each with the text it spans and the one it is written in.
//! `textDocument/documentSymbol` gives it as it is, `workspace/symbol` searches it in every file,
//! and the call hierarchy names the function a call is written in by it.
const std = @import("std");
const Ast = std.zig.Ast;

pub const Kind = enum { function, method, field, enum_member, variable, constant, module, structure, enumeration, @"test", file };

/// One declaration. `start` to `end` is all of it, `name_start` to `name_end` its name; a test is
/// named as it is written (`test "pairs"`).
pub const Symbol = struct {
    name: []const u8,
    kind: Kind,
    start: u32,
    end: u32,
    name_start: u32,
    name_end: u32,
    /// The declaration it is written in, by its place in the outline: a container's, or the
    /// function's whose body holds the container.
    parent: ?u32 = null,

    /// Whether code runs in it: what the call hierarchy calls a caller.
    pub fn runs(symbol: Symbol) bool {
        return switch (symbol.kind) {
            .function, .method, .@"test" => true,
            else => false,
        };
    }
};

/// The declarations of `tree`, in the order they are written; of one that does not parse, whose
/// nodes are not all there, what its tokens show (`shown`). Names point into the tree's source.
pub fn of(a: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error![]Symbol {
    var out: std.ArrayList(Symbol) = .empty;
    if (tree.mode != .zig) return out.items;
    if (tree.errors.len != 0) return shown(a, tree);
    for (tree.rootDecls()) |member| try add(a, tree, member, null, &out);
    // Past the root, which is a container of its own and is read above.
    for (1..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index)); // safe: a tree's nodes are counted in u32
        var buffer: [2]Ast.Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, node) orelse continue;
        for (container.ast.members) |member| try add(a, tree, member, tree.tokenTag(container.ast.main_token), &out);
    }
    std.mem.sort(Symbol, out.items, {}, struct {
        fn less(_: void, left: Symbol, right: Symbol) bool {
            return left.start < right.start or (left.start == right.start and left.end > right.end);
        }
    }.less);
    // Declarations nest or are apart, so the one a declaration is in is the last still open.
    var open: std.ArrayList(u32) = .empty;
    for (out.items, 0..) |*symbol, index| {
        while (open.items.len != 0 and out.items[open.items[open.items.len - 1]].end <= symbol.start) _ = open.pop();
        if (open.items.len != 0) symbol.parent = open.items[open.items.len - 1];
        try open.append(a, @intCast(index)); // safe: fewer declarations than nodes
    }
    return out.items;
}

/// The functions, constants, variables and tests a text that does not parse shows by its tokens:
/// each `fn`, `const` or `var` before a name, and each `test`, none in another. A function or a
/// test goes on to where the next one starts, a constant or a variable is its name.
fn shown(a: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error![]Symbol {
    var out: std.ArrayList(Symbol) = .empty;
    const tags = tree.tokens.items(.tag);
    const starts = tree.tokens.items(.start);
    var open: ?usize = null;
    // Of each bracket still open, whether it is part of a pointer type, and of the one last
    // closed: the `const` after a call or an index is a declaration's.
    var brackets: std.ArrayList(bool) = .empty;
    var closed_pointer = false;
    for (tags, 0..) |tag, index| {
        const token: Ast.TokenIndex = @intCast(index); // safe: a tree's tokens are counted in u32
        const kind: Kind = switch (tag) {
            // `align(1)`, `addrspace(.gs)`.
            .l_paren => {
                try brackets.append(a, index > 0 and (tags[index - 1] == .keyword_align or tags[index - 1] == .keyword_addrspace));
                continue;
            },
            // `[]`, `[*]`, `[*c]`, `[*:0]`, `[:0]`.
            .l_bracket => {
                try brackets.append(a, index + 1 < tags.len and (tags[index + 1] == .r_bracket or tags[index + 1] == .asterisk or tags[index + 1] == .colon));
                continue;
            },
            .r_paren, .r_bracket => {
                closed_pointer = brackets.pop() orelse false;
                continue;
            },
            .keyword_fn => .function,
            .keyword_const => .constant,
            .keyword_var => .variable,
            .keyword_test => .@"test",
            else => continue,
        };
        const named = index + 1 < tags.len and (tags[index + 1] == .identifier or (kind == .@"test" and tags[index + 1] == .string_literal));
        if (!named and kind != .@"test") continue; // `*const u8`, `fn (u32) void`: a type.
        // `*const T`, `[]const u8`, `*align(1) const T`: a pointer's, not a declaration's.
        if (kind == .constant and index > 0) switch (tags[index - 1]) {
            .asterisk, .keyword_volatile, .keyword_allowzero => continue,
            .r_paren, .r_bracket => if (closed_pointer) continue,
            else => {},
        };
        const name_token = if (named) token + 1 else token;
        const name_end = starts[name_token] + @as(u32, @intCast(tree.tokenSlice(name_token).len)); // safe: a source is under 4 GiB
        const name_start = starts[name_token];
        const runs = kind == .function or kind == .@"test";
        if (runs) {
            if (open) |last| out.items[last].end = starts[token];
            open = out.items.len;
        }
        try out.append(a, .{
            .name = tree.source[if (kind == .@"test") starts[token] else name_start..name_end],
            .kind = kind,
            .start = starts[token],
            .end = if (runs) @intCast(tree.source.len) else name_end, // safe: as above
            .name_start = name_start,
            .name_end = name_end,
        });
    }
    return out.items;
}

/// Where the last name of `symbol`'s value starts, where the value is a name or a member access
/// (`const f = a.b.f;`): another name of what that names. Null for any other.
pub fn aliased(tree: *const Ast, symbol: Symbol) ?u32 {
    if (tree.errors.len != 0) return null;
    for (tree.nodes.items(.tag), 0..) |tag, index| switch (tag) {
        .simple_var_decl, .global_var_decl, .local_var_decl, .aligned_var_decl => {
            const variable = tree.fullVarDecl(@fromBackingInt(@intCast(index))).?; // safe: as in `of`
            if (tree.tokenStart(variable.ast.mut_token + 1) != symbol.name_start or tree.tokenTag(variable.ast.mut_token) != .keyword_const) continue;
            const value = variable.ast.init_node.unwrap() orelse return null;
            return switch (tree.nodeTag(value)) {
                .identifier => tree.tokenStart(tree.nodeMainToken(value)),
                .field_access => tree.tokenStart(tree.nodeData(value).node_and_token[1]),
                else => null,
            };
        },
        else => {},
    };
    return null;
}

/// The innermost declaration code runs in at byte `at`: a function, else a test; null in none
/// (a container's own code: a field's default, a `const`'s value).
pub fn running(outline: []const Symbol, at: usize) ?u32 {
    var found: ?u32 = null;
    for (outline, 0..) |symbol, index| {
        if (symbol.start > at) break;
        if (symbol.runs() and at < symbol.end) found = @intCast(index); // safe: fewer declarations than nodes
    }
    return found;
}

/// The innermost declaration byte `at` is in, whatever it is; null in none.
pub fn innermost(outline: []const Symbol, at: usize) ?u32 {
    var found: ?u32 = null;
    for (outline, 0..) |symbol, index| {
        if (symbol.start > at) break;
        if (at < symbol.end) found = @intCast(index); // safe: as above
    }
    return found;
}

/// The declaration a call at byte `at` is written in, as the call hierarchy names it: the function
/// or test it runs in, else the declaration whose value it is part of; null in none, the file's own.
pub fn holder(outline: []const Symbol, at: usize) ?u32 {
    return running(outline, at) orelse innermost(outline, at);
}

fn add(a: std.mem.Allocator, tree: *const Ast, member: Ast.Node.Index, container: ?std.zig.Token.Tag, out: *std.ArrayList(Symbol)) std.mem.Allocator.Error!void {
    var buffer: [1]Ast.Node.Index = undefined;
    const name_token, const kind: Kind = if (tree.fullFnProto(&buffer, member)) |function|
        .{ function.name_token orelse return, if (container == null) .function else .method }
    else if (tree.fullVarDecl(member)) |variable|
        .{ variable.ast.mut_token + 1, declares(tree, variable) }
    else if (tree.fullContainerField(member)) |given| field: {
        var field = given;
        // A tag with no type (`enum { slow }`) parses as a tuple's field: outside a struct it is a name.
        if (container) |keyword| if (keyword != .keyword_struct) field.convertToNonTupleLike(tree);
        if (field.ast.tuple_like) return; // A tuple's field has no name.
        break :field .{ field.ast.main_token, if (container == .keyword_enum) .enum_member else .field };
    } else if (tree.nodeTag(member) == .test_decl)
        .{ tree.nodeData(member).opt_token_and_node[0].unwrap() orelse tree.nodeMainToken(member), .@"test" }
    else
        return; // A `comptime` block declares nothing.
    const starts = tree.tokens.items(.start);
    const last = tree.lastToken(member);
    const name_end = starts[name_token] + @as(u32, @intCast(tree.tokenSlice(name_token).len)); // safe: a source is under 4 GiB
    try out.append(a, .{
        .name = tree.source[if (kind == .@"test") starts[tree.nodeMainToken(member)] else starts[name_token]..name_end],
        .kind = kind,
        .start = starts[tree.firstToken(member)],
        .end = starts[last] + @as(u32, @intCast(tree.tokenSlice(last).len)), // safe: as above
        .name_start = starts[name_token],
        .name_end = name_end,
    });
}

/// What a variable's value makes it: a type written in place, a file, else a value.
fn declares(tree: *const Ast, variable: Ast.full.VarDecl) Kind {
    if (tree.tokenTag(variable.ast.mut_token) == .keyword_var) return .variable;
    const value = variable.ast.init_node.unwrap() orelse return .constant;
    var buffer: [2]Ast.Node.Index = undefined;
    if (tree.fullContainerDecl(&buffer, value)) |container| return if (tree.tokenTag(container.ast.main_token) == .keyword_enum) .enumeration else .structure;
    return switch (tree.nodeTag(value)) {
        .error_set_decl => .enumeration,
        .builtin_call_two, .builtin_call_two_comma => if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(value)), "@import")) .module else .constant,
        else => .constant,
    };
}

/// Each call of `tree`, by the token of the name it calls (`f` in `f()`, `g` in `x.g()`, `init` in
/// `.init()`), in the order of the tokens; a call of anything else (`table[i]()`) names no function.
/// Of a tree that does not parse, each name before a parenthesis but a function's own.
pub fn calls(a: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error![]const Ast.TokenIndex {
    var out: std.ArrayList(Ast.TokenIndex) = .empty;
    if (tree.errors.len != 0) {
        const tags = tree.tokens.items(.tag);
        for (tags[0..tags.len -| 1], 0..) |tag, index| if (tag == .identifier and tags[index + 1] == .l_paren and (index == 0 or tags[index - 1] != .keyword_fn))
            try out.append(a, @intCast(index)); // safe: a tree's tokens are counted in u32
        return out.items;
    }
    for (0..tree.nodes.len) |index| {
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, @fromBackingInt(@intCast(index))) orelse continue; // safe: as in `of`
        switch (tree.nodeTag(call.ast.fn_expr)) {
            .identifier => try out.append(a, tree.nodeMainToken(call.ast.fn_expr)),
            .field_access => try out.append(a, tree.nodeData(call.ast.fn_expr).node_and_token[1]),
            .enum_literal => try out.append(a, tree.nodeMainToken(call.ast.fn_expr)),
            else => {},
        }
    }
    std.mem.sort(Ast.TokenIndex, out.items, {}, std.sort.asc(Ast.TokenIndex));
    return out.items;
}

const t = std.testing;

const sample =
    \\const std = @import("std");
    \\
    \\/// A pair.
    \\pub const Pair = struct {
    \\    left: u32,
    \\    right: u32 = 0,
    \\
    \\    pub fn sum(p: Pair) u32 {
    \\        return add(p.left, p.right);
    \\    }
    \\};
    \\const Mode = enum { slow, fast };
    \\const Pick = union(enum) { none, one: u32 };
    \\const Two = struct { u32, u8 };
    \\pub fn Box(comptime T: type) type {
    \\    return struct {
    \\        value: T,
    \\        fn get(b: @This()) T {
    \\            return b.value;
    \\        }
    \\    };
    \\}
    \\var count: u32 = 0;
    \\fn add(a: u32, b: u32) u32 {
    \\    const local = a + b;
    \\    return local;
    \\}
    \\extern fn far() void;
    \\test "pairs" {
    \\    _ = (Pair{ .left = 1 }).sum();
    \\}
    \\test {
    \\    const pair: Pair = .make(1);
    \\    _ = pair;
    \\}
    \\
;

test "an outline is each container's members and the tests, in the order written, each in the one it is written in" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tree = try Ast.parse(a, sample, .{});
    const outline = try of(a, &tree);
    var text: std.Io.Writer.Allocating = .init(a);
    for (outline) |symbol| try text.writer.print("{s}{s} {t}\n", .{ if (symbol.parent) |up| try a.print("{s} > ", .{outline[up].name}) else "", symbol.name, symbol.kind });
    try t.expectEqualStrings(
        \\std module
        \\Pair structure
        \\Pair > left field
        \\Pair > right field
        \\Pair > sum method
        \\Mode enumeration
        \\Mode > slow enum_member
        \\Mode > fast enum_member
        \\Pick structure
        \\Pick > none field
        \\Pick > one field
        \\Two structure
        \\Box function
        \\Box > value field
        \\Box > get method
        \\count variable
        \\add function
        \\far function
        \\test "pairs" test
        \\test test
        \\
    , text.written());
}

test "another name of a function is a constant whose value is its name" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const source = "const f = x.y.g;\nconst h = f;\nvar v = f;\nconst n = f();\n";
    const tree = try Ast.parse(a, source, .{});
    const outline = try of(a, &tree);
    try t.expectEqual(std.mem.find(u8, source, "g;").?, aliased(&tree, outline[0]).?);
    try t.expectEqual(std.mem.find(u8, source, "f;").?, aliased(&tree, outline[1]).?);
    try t.expect(aliased(&tree, outline[2]) == null);
    try t.expect(aliased(&tree, outline[3]) == null);
}

test "a call is in the innermost function or test it is written in, and is named by what it calls" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tree = try Ast.parse(a, sample, .{});
    const outline = try of(a, &tree);
    var text: std.Io.Writer.Allocating = .init(a);
    for (try calls(a, &tree)) |token| try text.writer.print("{s} in {s}\n", .{ tree.tokenSlice(token), outline[running(outline, tree.tokenStart(token)).?].name });
    try t.expectEqualStrings("add in sum\nsum in test \"pairs\"\nmake in test\n", text.written());
    try t.expect(running(outline, 0) == null);
}

test "a pointer's const is no declaration of a text that does not parse" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tree = try Ast.parse(a, "const a = ;\nfn f(p: *align(1) const T, q: **const U, r: *addrspace(.gs) const V, s: [:0]const W) void {}\n", .{});
    const outline = try of(a, &tree);
    try t.expectEqual(2, outline.len);
    try t.expectEqualStrings("a", outline[0].name);
    try t.expectEqualStrings("f", outline[1].name);
}

test "a constant after a call or an index with no semicolon is shown" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tree = try Ast.parse(a, "const a = f(@as([]const u8, g))\nconst b = c[0]\nconst d = 1;\n", .{});
    const outline = try of(a, &tree);
    try t.expectEqual(3, outline.len);
    for ([_][]const u8{ "a", "b", "d" }, outline) |name, symbol| try t.expectEqualStrings(name, symbol.name);
}

test "a text that does not parse shows the declarations and the calls its tokens do" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const tree = try Ast.parse(a, "const a = ;\nfn b(p: *const u8) void {\n    c(p);\n}\ntest \"d\" {\n    b(1);\n}\n", .{});
    const outline = try of(a, &tree);
    var text: std.Io.Writer.Allocating = .init(a);
    for (outline) |symbol| try text.writer.print("{s} {t}\n", .{ symbol.name, symbol.kind });
    for (try calls(a, &tree)) |token| try text.writer.print("{s} in {s}\n", .{ tree.tokenSlice(token), outline[running(outline, tree.tokenStart(token)).?].name });
    try t.expectEqualStrings("a constant\nb function\ntest \"d\" test\nc in b\nb in test \"d\"\n", text.written());
}
