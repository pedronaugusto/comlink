//! What a struct literal or a `switch` leaves out, written in: the fields that have no default, and the
//! tags no case names. Which there are is the type's own declaration, found as completion finds it; a
//! type that is not known, or that may be one of several, is not filled.
const std = @import("std");
const glint = @import("glint");
const Workspace = @import("Workspace.zig");
const action = @import("action.zig");
const Ast = std.zig.Ast;
const Node = Ast.Node;

pub const Error = Workspace.ViewError || glint.Typed.Error;

/// The filling of the struct literal or the `switch` byte `at` of `id` is in, the innermost; null where
/// there is none, or nothing to fill in it.
pub fn of(workspace: *Workspace, a: std.mem.Allocator, id: Workspace.FileId, at: usize) Error!?action.Action {
    const parse = &workspace.current(id).?.parse;
    if (parse.tree.errors.len != 0) return null;
    const found = innermost(&parse.tree, at) orelse return null;
    var reading: Workspace.Reading = undefined;
    try workspace.readDocument(&reading, a, id);
    defer reading.end();
    // The document's own text, parsed as it was: its nodes are the same.
    return switch (found) {
        .literal => |node| literal(a, &reading, node),
        .@"switch" => |node| cases(a, &reading, node),
    };
}

const Found = union(enum) { literal: Node.Index, @"switch": Node.Index };

/// The innermost struct literal or `switch` that byte `at` is in, and no more of: null within a value or
/// a case, which are other code.
fn innermost(tree: *const Ast, at: usize) ?Found {
    var found: ?Found = null;
    var within: []const Node.Index = &.{};
    var narrowest: usize = std.math.maxInt(usize);
    var values: [2]Node.Index = undefined;
    for (0..tree.nodes.len) |index| {
        const node: Node.Index = @fromBackingInt(@intCast(index)); // safe: a tree's nodes are counted in u32
        var buffer: [2]Node.Index = undefined;
        const parts: []const Node.Index, const each: Found = if (tree.fullStructInit(&buffer, node)) |init|
            .{ init.ast.fields, .{ .literal = node } }
        else if (tree.fullSwitch(node)) |chosen|
            .{ chosen.ast.cases, .{ .@"switch" = node } }
        else
            continue;
        const start = tree.tokenStart(tree.firstToken(node));
        _, const end = Workspace.tokenSpan(tree, tree.lastToken(node));
        // Of two around it the inner is the narrower.
        if (at < start or at > end or end - start >= narrowest) continue;
        narrowest = end - start;
        found = each;
        // A short literal's fields are in `buffer`.
        within = if (parts.len <= values.len) short: {
            @memcpy(values[0..parts.len], parts);
            break :short values[0..parts.len];
        } else parts;
    }
    for (within) |part| {
        const start = tree.tokenStart(tree.firstToken(part));
        _, const end = Workspace.tokenSpan(tree, tree.lastToken(part));
        if (at >= start and at < end) return null;
    }
    return found;
}

/// The one container `value` is, or is a value of; null where it is none, or one of several.
fn held(value: glint.Typed.Value) ?glint.Typed.Container {
    return switch (value) {
        .container, .instance => |container| container,
        else => null,
    };
}

/// A field or a tag of a container: its name as it is written, and whether a literal may leave it out.
const Member = struct { name: []const u8, optional: bool };

/// The fields or the tags `container` declares, in its order; null for one whose fields have no names.
fn membersOf(a: std.mem.Allocator, reading: *const Workspace.Reading, container: glint.Typed.Container) std.mem.Allocator.Error!?[]const Member {
    const source = reading.at(container.file);
    const tree = &source.file.tree;
    const node = source.model.scopes[@backingInt(container.scope)].node;
    var buffer: [2]Node.Index = undefined;
    const members = if (node == .root) tree.rootDecls() else (tree.fullContainerDecl(&buffer, node) orelse return null).ast.members;
    var out: std.ArrayList(Member) = .empty;
    for (members) |each| {
        const field = source.model.containerField(tree, each) orelse continue;
        if (field.ast.tuple_like) return null;
        try out.append(a, .{ .name = try a.dupe(u8, tree.tokenSlice(field.ast.main_token)), .optional = field.ast.value_expr != .none or field.comptime_token != null });
    }
    return out.items;
}

/// The fields the literal at `node` leaves out that have no default, each `undefined`.
fn literal(a: std.mem.Allocator, reading: *Workspace.Reading, node: Node.Index) Error!?action.Action {
    const tree = reading.tree();
    var buffer: [2]Node.Index = undefined;
    const written = tree.fullStructInit(&buffer, node).?.ast;
    const fields = try a.dupe(Node.Index, written.fields);
    const types = &reading.types;
    const value = if (written.type_expr.unwrap()) |named| try types.typeValue(reading.here, named, 0) else try types.placeType(reading.here, node);
    const container = held(value) orelse return null;
    if (types.kindOf(container) != .keyword_struct) return null;
    const members = try membersOf(a, reading, container) orelse return null;
    var missing: std.ArrayList([]const u8) = .empty;
    for (members) |member| {
        if (member.optional) continue;
        for (fields) |field| {
            // `.name = value`: the name is two tokens before the value.
            if (try spelledAlike(a, tree.tokenSlice(tree.firstToken(field) - 2), member.name)) break;
        } else try missing.append(a, try a.print(".{s} = undefined", .{member.name}));
    }
    if (missing.items.len == 0) return null;
    return .{
        .title = "Fill in the fields left out, each `undefined`",
        .kind = .@"refactor.rewrite",
        .edits = try listed(a, tree, .{ .open = written.lbrace, .close = tree.lastToken(node) }, missing.items),
    };
}

/// The tags the `switch` at `node` has no case for, each with a case that panics. Null where an
/// `else` takes them.
fn cases(a: std.mem.Allocator, reading: *Workspace.Reading, node: Node.Index) Error!?action.Action {
    const tree = reading.tree();
    const chosen = tree.fullSwitch(node).?.ast;
    const types = &reading.types;
    const container = held(try types.resolve(reading.here, chosen.condition)) orelse return null;
    if (!tagged(reading, container)) return null;
    const members = try membersOf(a, reading, container) orelse return null;
    var named: std.ArrayList([]const u8) = .empty;
    for (chosen.cases) |case| {
        const values = tree.fullSwitchCase(case).?.ast.values;
        if (values.len == 0) return null; // `else`.
        for (values) |value| switch (tree.nodeTag(value)) {
            .enum_literal => try named.append(a, tree.tokenSlice(tree.nodeMainToken(value))),
            .field_access => try named.append(a, tree.tokenSlice(tree.nodeData(value).node_and_token[1])),
            .identifier => if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(value)), "_")) try named.append(a, "_") else return null,
            else => return null, // Which tag it is, the text does not say.
        };
    }
    var missing: std.ArrayList([]const u8) = .empty;
    for (members) |member| {
        for (named.items) |name| {
            if (try spelledAlike(a, name, member.name)) break;
        } else {
            // An enum that is not exhaustive ends in `_`, and so does a switch over it.
            const dot = if (std.mem.eql(u8, member.name, "_")) "" else ".";
            try missing.append(a, try a.print("{s}{s} => @panic(\"TODO\")", .{ dot, member.name }));
        }
    }
    if (missing.items.len == 0) return null;
    // `switch (condition) {`
    const open = tree.lastToken(chosen.condition) + 2;
    if (tree.tokenTag(open) != .l_brace) return null;
    return .{
        .title = "Add the missing cases, each a panic",
        .kind = .@"refactor.rewrite",
        .edits = try listed(a, tree, .{ .open = open, .close = tree.lastToken(node), .lines = true }, missing.items),
    };
}

/// Whether `container` is an enum, or a union with a tag.
fn tagged(reading: *const Workspace.Reading, container: glint.Typed.Container) bool {
    const source = reading.at(container.file);
    const node = source.model.scopes[@backingInt(container.scope)].node;
    if (node == .root) return false;
    const tree = &source.file.tree;
    var buffer: [2]Node.Index = undefined;
    const declared = tree.fullContainerDecl(&buffer, node) orelse return false;
    return switch (tree.tokenTag(declared.ast.main_token)) {
        .keyword_enum => true,
        .keyword_union => declared.ast.enum_token != null or declared.ast.arg != .none,
        else => false,
    };
}

/// Whether two names as written are one: `@"a"` is `a`.
fn spelledAlike(a: std.mem.Allocator, one: []const u8, other: []const u8) std.mem.Allocator.Error!bool {
    if (std.mem.eql(u8, one, other)) return true;
    return std.mem.eql(u8, try said(a, one) orelse return false, try said(a, other) orelse return false);
}

/// The name an identifier as written says; null for one Zig refuses.
fn said(a: std.mem.Allocator, written: []const u8) std.mem.Allocator.Error!?[]const u8 {
    return Workspace.identifierText(a, written) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidIdentifier => null,
    };
}

/// The braces of a list: its first token and its last. `lines`: each part is on a line of its own,
/// whatever there is already.
const Braces = struct { open: Ast.TokenIndex, close: Ast.TokenIndex, lines: bool = false };

/// `parts` added at the end of a list, on lines where it has its own or `lines` says so, else in it. Each
/// edit is where the text is, so a comment in it stays.
fn listed(a: std.mem.Allocator, tree: *const Ast, braces: Braces, parts: []const []const u8) std.mem.Allocator.Error![]const action.Edit {
    const source = tree.source;
    const close = tree.tokenStart(braces.close);
    _, const last_end = Workspace.tokenSpan(tree, braces.close - 1);
    const empty = braces.close == braces.open + 1;
    const own_line = std.mem.trim(u8, source[action.lineStart(source, close)..close], " \t").len == 0;
    var edits: std.ArrayList(action.Edit) = .empty;
    // The last part there is ends in a comma before another follows.
    const comma = !empty and tree.tokenTag(braces.close - 1) != .comma;
    if (!braces.lines and !own_line) {
        const joined = try std.mem.join(a, ", ", parts);
        const start: u32 = if (empty) tree.tokenStart(braces.open) + 1 else last_end;
        const before = if (comma) ", " else " ";
        return a.dupe(action.Edit, &.{.{ .start = start, .end = close, .text = try std.mem.concat(a, u8, &.{ before, joined, " " }) }});
    }
    const indent = action.indentation(source, if (own_line) close else tree.tokenStart(braces.open));
    // A line of a multiline string ends with its line: a comma there would be the string's.
    const string = tree.tokenTag(braces.close - 1) == .multiline_string_literal_line;
    if (comma) try edits.append(a, .{ .start = last_end, .end = last_end, .text = if (string) try a.print("\n{s}    ,", .{indent}) else "," });
    var text: std.ArrayList(u8) = .empty;
    // Before the line the brace is on, or in place of what is before it on its line.
    const start: u32 = if (own_line) @intCast(action.lineStart(source, close)) else last_end; // safe: a source is under 4 GiB
    if (!own_line) try text.append(a, '\n');
    for (parts) |part| try text.print(a, "{s}    {s},\n", .{ indent, part });
    if (!own_line) try text.appendSlice(a, indent);
    try edits.append(a, .{ .start = start, .end = if (own_line) start else close, .text = text.items });
    return edits.items;
}

const t = std.testing;

/// Expects the filling at the `|` in `marked`, before `types`, to make `expected`; null for none.
fn expectFilled(marked: []const u8, expected: ?[]const u8) !void {
    const types =
        \\const Point = struct {
        \\    x: i32,
        \\    y: i32 = 0,
        \\    @"a b": bool,
        \\    fn sum(p: Point) i32 {
        \\        return p.x;
        \\    }
        \\};
        \\const Pair = struct { u8, u8 };
        \\const Color = enum { red, green, blue };
        \\const Shape = union(enum) { circle: u32, none };
        \\const Open = enum(u8) { a, _ };
        \\const Bare = union { a: u8, b: u8 };
        \\
    ;
    var workspace: Workspace = undefined;
    try workspace.init(t.allocator, t.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at = std.mem.findScalar(u8, marked, '|').?;
    const source = try std.mem.concat(a, u8, &.{ marked[0..at], marked[at + 1 ..], types });
    const id = try workspace.file("/w/a.zig");
    try workspace.update(id, source);
    const made = try of(&workspace, a, id, at);
    const wanted = expected orelse return t.expectEqual(null, made);
    const filled = try action.applied(a, source, made.?.edits);
    try t.expectEqualStrings(try std.mem.concat(a, u8, &.{ wanted, types }), filled);
    // It parses, and has nothing left out.
    try workspace.update(id, filled);
    try t.expectEqual(0, workspace.current(id).?.parse.tree.errors.len);
    try t.expectEqual(null, try of(&workspace, a, id, at));
}

test "a literal's fields without a default are filled in" {
    try expectFilled("const p = Point{|};\n", "const p = Point{ .x = undefined, .@\"a b\" = undefined };\n");
    try expectFilled("const p: Point = .{ .x = 1| };\n", "const p: Point = .{ .x = 1, .@\"a b\" = undefined };\n");
    try expectFilled("const p: Point = .{\n    .x = 1, // One.|\n};\n", "const p: Point = .{\n    .x = 1, // One.\n    .@\"a b\" = undefined,\n};\n");
    try expectFilled("const p: Point = .{\n    .x = 1|\n};\n", "const p: Point = .{\n    .x = 1,\n    .@\"a b\" = undefined,\n};\n");
    try expectFilled("const p: Point = .{\n    .x =\n    \\\\one|\n};\n", "const p: Point = .{\n    .x =\n    \\\\one\n    ,\n    .@\"a b\" = undefined,\n};\n");
}

test "a switch's missing tags are given cases" {
    try expectFilled("fn f(c: Color) void {\n    switch (c|) {\n        .red => {},\n    }\n}\n", "fn f(c: Color) void {\n    switch (c) {\n        .red => {},\n        .green => @panic(\"TODO\"),\n        .blue => @panic(\"TODO\"),\n    }\n}\n");
    try expectFilled("fn f(s: Shape) u32 {\n    return switch (s) {|};\n}\n", "fn f(s: Shape) u32 {\n    return switch (s) {\n        .circle => @panic(\"TODO\"),\n        .none => @panic(\"TODO\"),\n    };\n}\n");
    try expectFilled("fn f(o: Open) void {\n    switch (o) {|\n        Open.a => {}\n    }\n}\n", "fn f(o: Open) void {\n    switch (o) {\n        Open.a => {},\n        _ => @panic(\"TODO\"),\n    }\n}\n");
}

test "what is whole, not known, or of another kind is not filled" {
    for ([_][]const u8{
        "const p = Point{ .x = 1, .@\"a b\" = true| };\n",
        "const p = other(.{|});\n",
        "const p: Pair = .{|};\n",
        "const b: Bare = .{|};\n",
        "fn f(c: Color) void {\n    switch (c) {|\n        .red => {},\n        else => {},\n    }\n}\n",
        "fn f(n: u8) void {\n    switch (n) {|\n        0 => {},\n    }\n}\n",
        "fn f(b: Bare) void {\n    switch (b) {|}\n}\n",
        // In a case: other code than the switch's own.
        "fn f(c: Color) void {\n    switch (c) {\n        .red => {|},\n    }\n}\n",
        "const x = |1;\n",
    }) |marked| try expectFilled(marked, null);
}
