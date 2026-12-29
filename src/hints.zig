//! Inlay hints: the type of a constant, a variable or a capture whose text writes none, as the
//! compile found it, and the name of the parameter an argument is given for.
const std = @import("std");
const glint = @import("glint");
const Workspace = @import("Workspace.zig");
const Ast = std.zig.Ast;

/// A text to show at byte `at` of the document, which holds none of it.
pub const Hint = struct {
    at: u32,
    kind: enum { type, parameter },
    /// The type, or the parameter's name.
    text: []const u8,
};

/// The hints of `id` between the bytes `from` and `to`, in the order of their places. None of a text
/// that does not parse. A type is the compile's: a text it has not seen has none to show.
pub fn of(workspace: *Workspace, a: std.mem.Allocator, id: Workspace.FileId, from: usize, to: usize) (Workspace.ViewError || glint.Typed.Error)![]const Hint {
    if (workspace.current(id).?.parse.tree.errors.len != 0) return &.{};
    var reading: Workspace.Reading = undefined;
    try workspace.readDocument(&reading, a, id);
    defer reading.end();
    var out: std.ArrayList(Hint) = .empty;
    const tree = reading.tree();
    for (reading.model().declarations, 0..) |declared, index| {
        const start, const end = Workspace.tokenSpan(tree, declared.token);
        if (end < from or start > to) continue;
        try workspace.io.checkCancel();
        const decl: glint.binding.Decl = .{ .file = reading.here, .index = @fromBackingInt(@intCast(index)) }; // safe: declarations are counted in u32
        if (!try untyped(a, &reading, decl)) continue;
        const text = try Workspace.typeText(a, reading.types.project, try reading.types.declaration(decl)) orelse continue;
        try out.append(a, .{ .at = end, .kind = .type, .text = try a.dupe(u8, text) });
    }
    for (0..tree.nodes.len) |index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index)); // safe: a tree's nodes are counted in u32
        var buffer: [1]Ast.Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        if (call.ast.params.len == 0) continue;
        if (tree.tokenStart(tree.lastToken(node)) < from or tree.tokenStart(tree.nodeMainToken(node)) > to) continue;
        try workspace.io.checkCancel();
        try arguments(a, &reading, node, from, to, &out);
    }
    std.mem.sort(Hint, out.items, {}, struct {
        fn less(_: void, left: Hint, right: Hint) bool {
            return left.at < right.at;
        }
    }.less);
    return out.items;
}

/// Whether `decl` is a value whose text leaves its type out: a `const` or a `var` with neither a type
/// nor a value that says it, or a capture. The name of a type, a function or a file is none, and a
/// name `_` is no declaration.
fn untyped(a: std.mem.Allocator, reading: *Workspace.Reading, decl: glint.binding.Decl) glint.Typed.Error!bool {
    const tree = reading.tree();
    const declared = reading.declaration(decl);
    switch (declared.kind) {
        .capture => return true,
        .parameter, .field, .function => return false,
        .variable => {},
    }
    const variable = tree.fullVarDecl(declared.node) orelse return false;
    if (variable.ast.type_node != .none) return false;
    const value = variable.ast.init_node.unwrap() orelse return false;
    if (says(tree, value)) return false;
    switch (try reading.types.declaration(decl)) {
        .container, .function, .unknown => return false,
        // `const Int = u8;`: what glint gives for the type is what it gives for a value of it.
        .primitive => {
            const project = reading.types.project;
            const last = switch (try glint.binding.origin(a, project, decl)) {
                .decl => |end| end,
                .none, .unknown => decl,
            };
            const owner = &project.at(last.file).file.tree;
            const named = owner.fullVarDecl(reading.declaration(last).node) orelse return true;
            const written = named.ast.init_node.unwrap() orelse return true;
            return owner.nodeTag(written) != .identifier or !Workspace.primitiveType(owner.tokenSlice(owner.nodeMainToken(written)));
        },
        else => return true,
    }
}

/// Whether the value at `node` says its type where it is written: a literal, or a type before one.
fn says(tree: *const Ast, node: Ast.Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .number_literal, .char_literal, .string_literal, .multiline_string_literal, .error_value => true,
        .identifier => std.zig.primitives.isPrimitive(tree.tokenSlice(tree.nodeMainToken(node))),
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@as"),
        .address_of, .@"try", .@"comptime" => says(tree, tree.nodeData(node).node),
        else => {
            var buffer: [2]Ast.Node.Index = undefined;
            if (tree.fullStructInit(&buffer, node)) |literal| return literal.ast.type_expr != .none;
            if (tree.fullArrayInit(&buffer, node)) |literal| return literal.ast.type_expr != .none;
            return false;
        },
    };
}

/// The name of each parameter the arguments of the call at `node` are given for, where the
/// argument does not say it. None where it is not known what is called, or one of several.
fn arguments(a: std.mem.Allocator, reading: *Workspace.Reading, node: Ast.Node.Index, from: usize, to: usize, out: *std.ArrayList(Hint)) glint.Typed.Error!void {
    const tree = reading.tree();
    const call = try glint.Typed.calls.at(&reading.types, reading.here, node) orelse return;
    const function = switch (call.callee) {
        .function => |function| function,
        .choice, .any => return,
    };
    const given = switch (call.args) {
        .known => |args| args,
        .unknown => return,
    };
    const owner = &reading.at(function.file).file.tree;
    var buffer: [1]Ast.Node.Index = undefined;
    const proto = owner.fullFnProto(&buffer, reading.declaration(function).node) orelse return;
    var each = proto.iterate(owner);
    var index: usize = 0;
    while (each.next()) |parameter| : (index += 1) {
        if (index >= given.len) return;
        if (index == 0 and call.receiver == .bound) continue;
        const name = owner.tokenSlice(parameter.name_token orelse continue);
        const at = tree.tokenStart(tree.firstToken(given[index]));
        if (at < from or at > to or std.mem.eql(u8, name, "_") or names(tree, given[index], name)) continue;
        try out.append(a, .{ .at = at, .kind = .parameter, .text = try a.dupe(u8, name) });
    }
}

/// Whether the argument at `node` ends in `name` itself: `count`, `self.count`, `&count`, `try count()`.
fn names(tree: *const Ast, node: Ast.Node.Index, name: []const u8) bool {
    var at = node;
    while (true) switch (tree.nodeTag(at)) {
        .address_of, .@"try", .@"comptime" => at = tree.nodeData(at).node,
        .identifier => return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(at)), name),
        .field_access => return std.mem.eql(u8, tree.tokenSlice(tree.nodeData(at).node_and_token[1]), name),
        .deref => at = tree.nodeData(at).node,
        .unwrap_optional, .grouped_expression => at = tree.nodeData(at).node_and_token[0],
        else => {
            var buffer: [1]Ast.Node.Index = undefined;
            const call = tree.fullCall(&buffer, at) orelse return false;
            at = call.ast.fn_expr;
        },
    };
}

const t = std.testing;

/// `text` with each hint written where it is shown.
fn shown(a: std.mem.Allocator, workspace: *Workspace, text: []const u8, from: usize, to: usize) ![]const u8 {
    const id = try workspace.file("/w/a.zig");
    try workspace.update(id, text);
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (try of(workspace, a, id, from, to)) |hint| {
        try out.appendSlice(a, text[at..hint.at]);
        at = hint.at;
        for ([_][]const u8{ "<", hint.text, ">" }) |part| try out.appendSlice(a, part);
    }
    try out.appendSlice(a, text[at..]);
    return out.items;
}

const declared_text =
    \\const Point = struct {
    \\    x: i32,
    \\    fn sum(p: Point, by: i32) i32 {
    \\        return p.x + by;
    \\    }
    \\};
    \\const Int = u8;
    \\const Same = Int;
    \\fn put(into: *Point, count: usize, _: u8) void {
    \\    _ = .{ into, count };
    \\}
    \\
;

test "an argument is given its parameter's name, but where it says it" {
    var workspace: Workspace = undefined;
    try workspace.init(t.allocator, t.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const used =
        \\fn use(p: Point, count: usize) void {
        \\    put(&p, 1, 2);
        \\    put(&p, count, 2);
        \\    _ = p.sum(3);
        \\    _ = Point.sum(p, 3);
        \\    p.any(4);
        \\}
        \\
    ;
    const hinted =
        \\fn use(p: Point, count: usize) void {
        \\    put(<into>&p, <count>1, 2);
        \\    put(<into>&p, count, 2);
        \\    _ = p.sum(<by>3);
        \\    _ = Point.sum(p, <by>3);
        \\    p.any(4);
        \\}
        \\
    ;
    try t.expectEqualStrings(declared_text ++ hinted, try shown(a, &workspace, declared_text ++ used, 0, 1000));
    // Only what is asked for: the third call.
    const line = std.mem.find(u8, used, "    _ = p.sum(3)").? + declared_text.len;
    const one = try shown(a, &workspace, declared_text ++ used, line, line + "    _ = p.sum(3);".len);
    try t.expectEqual(1, std.mem.countScalar(u8, one, '<'));
    try t.expect(std.mem.find(u8, one, "p.sum(<by>3)") != null);
}

// With one, the type a value's text leaves out is hinted: `compiling_test.zig`.
test "with no compile no type is hinted, and a text that does not parse has no hints" {
    var workspace: Workspace = undefined;
    try workspace.init(t.allocator, t.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const used = declared_text ++
        \\const put_again = put;
        \\fn use(p: Point) void {
        \\    const one = 1;
        \\    const made = Point{ .x = 1 };
        \\    const added = p.sum(one);
        \\    _ = .{ made, added };
        \\}
        \\
    ;
    const hinted = try std.mem.replaceOwned(u8, a, used, "p.sum(one)", "p.sum(<by>one)");
    try t.expectEqualStrings(hinted, try shown(a, &workspace, used, 0, used.len));
    const broken = "fn f(a: u8) void {\n    f(1;\n}\n";
    try t.expectEqualStrings(broken, try shown(a, &workspace, broken, 0, broken.len));
}
