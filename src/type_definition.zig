//! Go to type definition: the container whose value the name at the cursor is, wherever it is
//! written, through pointers, slices, optionals and error unions.
const std = @import("std");
const glint = @import("glint");
const Workspace = @import("Workspace.zig");
const Ast = std.zig.Ast;

/// Where the types of the name at byte `at` of `id` are declared: more than one where the compile
/// gives several (a generic function's parameter, a build's choice). None where no type is known, or
/// where it is one no source declares (`u8`), or a function's.
pub fn of(workspace: *Workspace, a: std.mem.Allocator, id: Workspace.FileId, at: usize) (Workspace.ViewError || glint.Typed.Error)![]const Workspace.Location {
    var reading: Workspace.Reading = undefined;
    try workspace.readDocument(&reading, a, id);
    defer reading.end();
    const token = Workspace.tokenAt(reading.tree(), at) orelse return &.{};
    const decl = try Workspace.declarationAt(a, &reading, token) orelse return &.{};
    const before = reading.types.written_reads;
    var held: std.ArrayList(glint.Typed.Container) = .empty;
    try containers(a, try reading.types.declaration(decl), &held);
    const written = reading.types.written_reads != before;
    var out: std.ArrayList(Workspace.Location) = .empty;
    each: for (held.items) |container| {
        const place = declared(&reading, container);
        const found: Workspace.Location = .{ .file = reading.projected.fileOf(container.file), .start = place[0], .end = place[1], .written = written };
        for (out.items) |known| if (std.meta.eql(known, found)) continue :each;
        try out.append(a, found);
    }
    return out.items;
}

/// The containers `value` is of, or that what it points at or holds is of.
fn containers(a: std.mem.Allocator, value: glint.Typed.Value, out: *std.ArrayList(glint.Typed.Container)) std.mem.Allocator.Error!void {
    switch (value) {
        .container, .instance => |held| try out.append(a, held),
        .pointer => |pointer| try containers(a, pointer.child.*, out),
        .array, .optional, .error_union => |inner| try containers(a, inner.*, out),
        .alternatives => |each| for (each) |one| try containers(a, one, out),
        .unknown, .primitive, .function, .error_set => {},
    }
}

/// Where `container` is declared: the name of the constant whose value it is, else its keyword (a
/// type function's, one written in place), else its file's start.
fn declared(reading: *const Workspace.Reading, container: glint.Typed.Container) struct { u32, u32 } {
    const source = reading.at(container.file);
    const tree = &source.file.tree;
    const scope = source.model.scopes[@backingInt(container.scope)];
    if (scope.kind == .file) return .{ 0, 0 };
    for (source.model.declarations) |each| {
        if (each.kind != .variable) continue;
        const variable = tree.fullVarDecl(each.node) orelse continue;
        if (variable.ast.init_node.unwrap() == scope.node) return Workspace.tokenSpan(tree, each.token);
    }
    var buffer: [2]Ast.Node.Index = undefined;
    const keyword = if (tree.fullContainerDecl(&buffer, scope.node)) |full| full.ast.main_token else tree.firstToken(scope.node);
    return Workspace.tokenSpan(tree, keyword);
}

const t = std.testing;

test "a value leads to the container it is of, and a value of the language's types nowhere" {
    var workspace: Workspace = undefined;
    try workspace.init(t.allocator, t.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\const b = @import("b.zig");
        \\const Point = struct { x: u8, whole: b };
        \\const Line = struct { from: *const Point };
        \\fn use(line: *Line, count: u8) void {
        \\    _ = line.from;
        \\    _ = line.from.whole;
        \\    _ = Point;
        \\    _ = count;
        \\}
        \\
    ;
    const id = try workspace.file("/w/a.zig");
    try workspace.update(id, text);
    const other = try workspace.file("/w/b.zig");
    try workspace.update(other, "y: u8,\n");
    const Case = struct { at: []const u8, name: ?[]const u8 };
    for ([_]Case{
        .{ .at = "line: *Line", .name = "Line = " },
        .{ .at = "line.from;", .name = "Line = " },
        .{ .at = "from;", .name = "Point = " },
        .{ .at = "Point;", .name = "Point = " },
        .{ .at = "count;", .name = null },
        .{ .at = "use(", .name = null },
    }) |case| {
        const found = try of(&workspace, a, id, std.mem.find(u8, text, case.at).?);
        try t.expectEqual(@intFromBool(case.name != null), found.len);
        if (case.name) |wanted| {
            try t.expectEqual(std.mem.find(u8, text, wanted).?, found[0].start);
            try t.expect(std.meta.eql(id, found[0].file));
        }
    }
    // A file is a struct: its start.
    const whole = try of(&workspace, a, id, std.mem.find(u8, text, "whole;").?);
    try t.expectEqual(1, whole.len);
    try t.expect(std.meta.eql(other, whole[0].file));
    try t.expectEqual(0, whole[0].start);
}
