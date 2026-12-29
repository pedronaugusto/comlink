//! Document highlight: every place in one document that names what the name at the cursor names,
//! and whether it is written there. Nothing outside the document is asked about, as an editor asks
//! this whenever the cursor moves.
const std = @import("std");
const glint = @import("glint");
const Workspace = @import("Workspace.zig");
const Ast = std.zig.Ast;

pub const Highlight = struct { start: u32, end: u32, access: enum { read, write } };

/// The places of `id` that name the declaration the name at byte `at` names, in their order. A place
/// nothing says the meaning of is none. Empty where the name is no declaration's.
pub fn of(workspace: *Workspace, a: std.mem.Allocator, id: Workspace.FileId, at: usize) (Workspace.ViewError || glint.Typed.Error)![]const Highlight {
    var reading: Workspace.Reading = undefined;
    try workspace.readDocument(&reading, a, id);
    defer reading.end();
    const tree = reading.tree();
    const model = reading.model();
    const cursor = Workspace.tokenAt(tree, at) orelse return &.{};
    const wanted = try Workspace.declarationAt(a, &reading, cursor) orelse return &.{};
    const spelling = try Workspace.identifierText(a, tree.tokenSlice(cursor));
    // Each name's place, and the document's own declarations, by the token of the name.
    var places = try Workspace.memberPlaces(a, tree);
    for (model.references) |reference| {
        const place = try places.getOrPut(a, reference.token);
        if (!place.found_existing) place.value_ptr.* = .{ .bound = reference.node };
    }
    var declarations: std.AutoHashMapUnmanaged(Ast.TokenIndex, glint.binding.Decl) = .empty;
    for (model.declarations, 0..) |declared, index|
        try declarations.put(a, declared.token, .{ .file = reading.here, .index = @fromBackingInt(@intCast(index)) }); // safe: declarations are counted in u32
    const written = try writes(a, tree);
    var out: std.ArrayList(Highlight) = .empty;
    for (tree.tokens.items(.tag), 0..) |tag, index| {
        if (tag != .identifier) continue;
        const token: Ast.TokenIndex = @intCast(index); // safe: a tree's tokens are counted in u32
        if (!std.mem.eql(u8, try Workspace.identifierText(a, tree.tokenSlice(token)), spelling)) continue;
        try workspace.io.checkCancel();
        const start, const end = Workspace.tokenSpan(tree, token);
        if (declarations.get(token)) |decl| {
            if (std.meta.eql(decl, wanted)) try out.append(a, .{ .start = start, .end = end, .access = if (given(tree, reading.declaration(decl))) .write else .read });
            continue;
        }
        const place = places.get(token) orelse continue;
        const named = try Workspace.namedAt(&reading.types, reading.here, tree, place, spelling);
        if (named != .decl or !std.meta.eql(named.decl, wanted)) continue;
        try out.append(a, .{
            .start = start,
            .end = end,
            .access = switch (place) {
                .bound => |node| if (written.contains(node)) .write else .read,
                // `.name = value` gives the field its value.
                .init, .asm_output => .write,
                .enum_literal, .reflected => .read,
            },
        });
    }
    return out.items;
}

/// Whether the declaration is given a value where it is written.
fn given(tree: *const Ast, declared: Workspace.Declaration) bool {
    if (declared.kind != .variable) return false;
    const variable = tree.fullVarDecl(declared.node) orelse return true; // One of `const a, const b = f();`.
    return variable.ast.init_node != .none;
}

/// The places an assignment of `tree` writes, each a name or a member access.
fn writes(a: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error!std.AutoHashMapUnmanaged(Ast.Node.Index, void) {
    var out: std.AutoHashMapUnmanaged(Ast.Node.Index, void) = .empty;
    for (tree.nodes.items(.tag), 0..) |tag, index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index)); // safe: a tree's nodes are counted in u32
        if (tag == .assign_destructure) {
            for (tree.assignDestructure(node).ast.variables) |variable| try out.put(a, variable, {});
        } else if (std.mem.startsWith(u8, @tagName(tag), "assign")) try out.put(a, tree.nodeData(node).node_and_node[0], {});
    }
    return out;
}

const t = std.testing;

test "every place of the document that names it, with those that write it apart" {
    var workspace: Workspace = undefined;
    try workspace.init(t.allocator, t.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\const Point = struct { x: u8 = 0 };
        \\fn use(p: *Point, x: u8) void {
        \\    p.x = x;
        \\    p.x += p.x;
        \\    p.* = .{ .x = x };
        \\    var y: u8 = x;
        \\    y, _ = .{ y, 1 };
        \\    p.any(x);
        \\}
        \\const x = 1;
        \\
    ;
    const id = try workspace.file("/w/a.zig");
    try workspace.update(id, text);
    const Case = struct { at: []const u8, shown: []const u8 };
    // Each place by its line, `w` where it is written.
    for ([_]Case{
        .{ .at = "x: u8 =", .shown = "1 3w 4w 4 5w " },
        .{ .at = "x: u8)", .shown = "2 3 5 6 8 " },
        .{ .at = "y: u8", .shown = "6w 7w 7 " },
        .{ .at = "x = 1;", .shown = "10w " },
        .{ .at = "Point,", .shown = "1w 2 " },
        .{ .at = "any", .shown = "" },
        .{ .at = "struct", .shown = "" },
    }) |case| {
        var shown: std.ArrayList(u8) = .empty;
        for (try of(&workspace, a, id, std.mem.find(u8, text, case.at).?)) |each| {
            const line = std.mem.countScalar(u8, text[0..each.start], '\n') + 1;
            try shown.appendSlice(a, try a.print("{d}{s} ", .{ line, if (each.access == .write) "w" else "" }));
        }
        try t.expectEqualStrings(case.shown, shown.items);
    }
}
