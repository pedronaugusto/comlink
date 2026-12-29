//! Signature help: what the call at the cursor calls, each parameter as its declaration writes it,
//! and which one the argument at the cursor is. The callee is the one glint finds
//! (`glint.Typed.calls`): by name, by the receiver's type, or by the type of a literal's place.
const std = @import("std");
const glint = @import("glint");
const Workspace = @import("Workspace.zig");
const words = @import("words.zig");
const Ast = std.zig.Ast;

/// A parameter's text, from and to in its signature's `label`.
pub const Parameter = struct { start: u32, end: u32 };

pub const Signature = struct {
    /// `fn sum(p: Point, by: i32) i32`, on one line.
    label: []const u8,
    parameters: []const Parameter,
    documentation: ?[]const u8,
    /// Whether arguments past the last parameter are taken (`...`).
    variadic: bool,
};

/// What a call may call: more than one where a build picks one of several. `active` is the parameter
/// the argument at the cursor is, from 0, counted in the declaration's own: a value a method is
/// called on is its first. Null in a call of no argument that takes none.
pub const Help = struct { signatures: []const Signature, active: u32 };

/// The innermost call whose parentheses byte `at` of `id` is in, and what it calls; null in none,
/// and in one whose callee nothing names. A text that does not parse as it is written is read with
/// the argument and the parentheses it lacks.
pub fn help(workspace: *Workspace, a: std.mem.Allocator, id: Workspace.FileId, at: usize) (Workspace.ViewError || glint.Typed.Error)!?Help {
    var reading: Workspace.Reading = undefined;
    if (!try workspace.readAt(&reading, a, id, at, &.{ "", Workspace.placeholder })) return null;
    defer reading.end();
    const tree = reading.tree();
    const call = innermost(tree, at) orelse return null;
    if (tree.tokenTag(tree.nodeMainToken(call.node)) == .builtin) {
        const signature = try builtin(a, try workspace.builtins(), tree.tokenSlice(tree.nodeMainToken(call.node))) orelse return null;
        return .{ .signatures = try a.dupe(Signature, &.{signature}), .active = call.argument };
    }
    const types = &reading.types;
    const known = try glint.Typed.calls.at(types, reading.here, call.node) orelse return null;
    var out: std.ArrayList(Signature) = .empty;
    switch (known.callee) {
        .function => |function| try add(a, &reading, function, &out),
        .choice => |each| for (each) |function| try add(a, &reading, function, &out),
        // A function a field or a variable holds: the type it is declared with says what it takes.
        .any => if (try held(a, &reading, known.callee_expr)) |signature| try out.append(a, signature),
    }
    if (out.items.len == 0) return null;
    return .{ .signatures = out.items, .active = call.argument + @intFromBool(known.receiver == .bound) };
}

const Call = struct { node: Ast.Node.Index, argument: u32 };

/// The call with the last `(` before byte `at`, of those not closed before it, and which argument of
/// it the byte is in: the commas after its arguments, before the byte.
fn innermost(tree: *const Ast, at: usize) ?Call {
    var found: ?struct { node: Ast.Node.Index, open: Ast.TokenIndex } = null;
    for (tree.nodes.items(.tag), 0..) |tag, index| switch (tag) {
        .call, .call_comma, .call_one, .call_one_comma, .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => {
            const node: Ast.Node.Index = @fromBackingInt(@intCast(index)); // safe: a tree's nodes are counted in u32
            // A builtin's node is its name.
            const open = tree.nodeMainToken(node) + @intFromBool(tree.tokenTag(tree.nodeMainToken(node)) == .builtin);
            if (tree.tokenStart(open) >= at or tree.tokenStart(tree.lastToken(node)) < at) continue;
            if (found == null or found.?.open < open) found = .{ .node = node, .open = open };
        },
        else => {},
    };
    const call = found orelse return null;
    var buffer: [1]Ast.Node.Index = undefined;
    var builtin_buffer: [2]Ast.Node.Index = undefined;
    const arguments = tree.builtinCallParams(&builtin_buffer, call.node) orelse tree.fullCall(&buffer, call.node).?.ast.params;
    var argument: u32 = 0;
    for (arguments) |given| {
        const after = tree.lastToken(given) + 1;
        if (tree.tokenTag(after) == .comma and tree.tokenStart(after) < at) argument += 1;
    }
    return .{ .node = call.node, .argument = argument };
}

/// The signature the language reference gives the builtin `name`; null where it gives none.
fn builtin(a: std.mem.Allocator, builtins: *const words.Builtins, name: []const u8) std.mem.Allocator.Error!?Signature {
    const known = builtins.get(name) orelse return null;
    if (std.mem.eql(u8, known.signature, name)) return null;
    const label = try words.oneLine(a, known.signature);
    var parameters: std.ArrayList(Parameter) = .empty;
    const variadic = for (try words.parameters(a, label)) |span| {
        if (std.mem.eql(u8, label[span.start..span.end], "...")) break true;
        try parameters.append(a, .{ .start = span.start, .end = span.end });
    } else false;
    return .{ .label = label, .parameters = parameters.items, .documentation = known.summary, .variadic = variadic };
}

fn add(a: std.mem.Allocator, reading: *const Workspace.Reading, function: glint.binding.Decl, out: *std.ArrayList(Signature)) std.mem.Allocator.Error!void {
    const tree = &reading.at(function.file).file.tree;
    var buffer: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, reading.declaration(function).node) orelse return;
    try out.append(a, try written(a, tree, proto, reading.declaration(function).name, try Workspace.docComment(a, reading.types.project, function)));
}

/// The signature of the function pointer the declaration `callee` names is declared with.
fn held(a: std.mem.Allocator, reading: *Workspace.Reading, callee: Ast.Node.Index) (std.mem.Allocator.Error || glint.Typed.Error)!?Signature {
    const project = reading.types.project;
    var named = callee;
    // `hook.?(…)`: what is called is what the optional holds.
    while (reading.tree().nodeTag(named) == .unwrap_optional) named = reading.tree().nodeData(named).node_and_token[0];
    const decl = switch (try reading.types.definition(reading.here, named)) {
        .decl => |decl| decl,
        .none, .unknown => return null,
    };
    const tree = &project.at(decl.file).file.tree;
    var node = glint.Typed.writtenType(project, decl) orelse return null;
    if (tree.nodeTag(node) == .optional_type) node = tree.nodeData(node).node;
    if (tree.fullPtrType(node)) |pointer| node = pointer.ast.child_type;
    var buffer: [1]Ast.Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, node) orelse return null;
    return try written(a, tree, proto, reading.declaration(decl).name, try Workspace.docComment(a, project, decl));
}

/// `proto` on one line, named `name`: what stands between its tokens in the source, a line break and
/// the comments beside one but a space.
fn written(a: std.mem.Allocator, tree: *const Ast, proto: Ast.full.FnProto, name: []const u8, documentation: ?[]const u8) std.mem.Allocator.Error!Signature {
    var label: std.ArrayList(u8) = .empty;
    var parameters: std.ArrayList(Parameter) = .empty;
    var variadic = false;
    for ([_][]const u8{ "fn ", name, "(" }) |part| try label.appendSlice(a, part);
    var each = proto.iterate(tree);
    while (each.next()) |parameter| {
        if (parameters.items.len != 0) try label.appendSlice(a, ", ");
        const start = label.items.len;
        const first = parameter.comptime_noalias orelse parameter.name_token orelse parameter.anytype_ellipsis3 orelse
            tree.firstToken(parameter.type_expr orelse continue);
        const last = parameter.anytype_ellipsis3 orelse tree.lastToken(parameter.type_expr orelse continue);
        try appendTokens(a, tree, first, last, &label);
        if (tree.tokenTag(last) == .ellipsis3) variadic = true;
        try parameters.append(a, .{ .start = @intCast(start), .end = @intCast(label.items.len) }); // safe: a source is under 4 GiB
    }
    try label.appendSlice(a, ")");
    if (proto.ast.return_type.unwrap()) |result| {
        try label.append(a, ' ');
        // `!T`: the set is inferred, and its mark is the token before the type.
        if (tree.tokenTag(tree.firstToken(result) - 1) == .bang) try label.append(a, '!');
        try appendTokens(a, tree, tree.firstToken(result), tree.lastToken(result), &label);
    }
    return .{ .label = label.items, .parameters = parameters.items, .documentation = documentation, .variadic = variadic };
}

fn appendTokens(a: std.mem.Allocator, tree: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex, out: *std.ArrayList(u8)) std.mem.Allocator.Error!void {
    var token = first;
    while (token <= last) : (token += 1) {
        if (tree.tokenTag(token) == .doc_comment) continue;
        if (token != first) {
            const before = token - 1;
            const end = tree.tokenStart(before) + tree.tokenSlice(before).len;
            if (end != tree.tokenStart(token)) try out.append(a, ' ');
        }
        try out.appendSlice(a, tree.tokenSlice(token));
    }
}

const t = std.testing;

/// `help` in `/w/a.zig`, whose text is `text` without its `|`, which is the cursor.
fn asked(workspace: *Workspace, a: std.mem.Allocator, text: []const u8) !?Help {
    const at = std.mem.findScalar(u8, text, '|').?;
    const id = try workspace.file("/w/a.zig");
    try workspace.update(id, try std.mem.concat(a, u8, &.{ text[0..at], text[at + 1 ..] }));
    return help(workspace, a, id, at);
}

const declared =
    \\const Point = struct {
    \\    x: i32,
    \\    hook: ?*const fn (u8, [:0]const u8) void,
    \\    /// Both, and `by`.
    \\    fn sum(p: Point, by: i32) !i32 {
    \\        return p.x + by;
    \\    }
    \\};
    \\fn call(
    \\    // Not its text.
    \\    comptime T: type,
    \\    /// What it is of.
    \\    value: T,
    \\) void {
    \\    _ = value;
    \\}
    \\extern fn printf(format: [*:0]const u8, ...) c_int;
    \\
;

test "the signature is the callee's, and the active parameter the argument's the cursor is in" {
    const Case = struct { call: []const u8, label: []const u8, active: u32, parameter: ?[]const u8 };
    var workspace: Workspace = undefined;
    try workspace.init(t.allocator, t.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const call_label = "fn call(comptime T: type, value: T) void";
    const sum_label = "fn sum(p: Point, by: i32) !i32";
    for ([_]Case{
        .{ .call = "call(|);", .label = call_label, .active = 0, .parameter = "comptime T: type" },
        .{ .call = "call(u8, |)", .label = call_label, .active = 1, .parameter = "value: T" },
        // Still being written: no argument yet, no parenthesis, no semicolon.
        .{ .call = "call(|", .label = call_label, .active = 0, .parameter = "comptime T: type" },
        .{ .call = "call(u8, |", .label = call_label, .active = 1, .parameter = "value: T" },
        // A method's receiver is its first parameter; called through its type it is an argument.
        .{ .call = "_ = p.sum(|1);", .label = sum_label, .active = 1, .parameter = "by: i32" },
        .{ .call = "_ = Point.sum(|p, 1);", .label = sum_label, .active = 0, .parameter = "p: Point" },
        // The innermost call, and past its end the one around it.
        .{ .call = "call(u8, p.sum(1|));", .label = sum_label, .active = 1, .parameter = "by: i32" },
        .{ .call = "call(u8, p.sum(1)|);", .label = call_label, .active = 1, .parameter = "value: T" },
        // A comma inside an argument is not the call's.
        .{ .call = "call(.{ 1, 2, |3 }, 4);", .label = call_label, .active = 0, .parameter = "comptime T: type" },
        .{ .call = "_ = printf(\"\", 1, |2);", .label = "fn printf(format: [*:0]const u8, ...) c_int", .active = 2, .parameter = null },
        .{ .call = "p.hook.?(1, |\"\");", .label = "fn hook(u8, [:0]const u8) void", .active = 1, .parameter = "[:0]const u8" },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.call});
        const found = (try asked(&workspace, a, try std.mem.concat(a, u8, &.{ declared, "fn use(p: Point) void {\n    ", case.call, "\n}\n" }))) orelse return error.NoSignature;
        try t.expectEqual(1, found.signatures.len);
        const signature = found.signatures[0];
        try t.expectEqualStrings(case.label, signature.label);
        try t.expectEqual(case.active, found.active);
        if (case.parameter) |text| {
            const parameter = signature.parameters[found.active];
            try t.expectEqualStrings(text, signature.label[parameter.start..parameter.end]);
        } else try t.expect(signature.variadic and found.active >= signature.parameters.len);
    }
}

test "the doc comment comes with it; outside a call, and in one of no known callee, there is none" {
    var workspace: Workspace = undefined;
    try workspace.init(t.allocator, t.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = (try asked(&workspace, a, declared ++ "fn use(p: Point) void {\n    _ = p.sum(|1);\n}\n")).?;
    try t.expectEqualStrings("Both, and `by`.", found.signatures[0].documentation.?);
    for ([_][]const u8{
        declared ++ "fn use(p: Point) void {\n    _ = p|.sum(1);\n}\n",
        declared ++ "fn use(p: Point) void {\n    _ = p.sum(1)|;\n}\n",
        declared ++ "fn use(p: anytype) void {\n    p.any(|1);\n}\n",
        declared ++ "fn use() void {\n    ) ( |\n}\n",
        "|",
    }) |text| try t.expectEqual(null, try asked(&workspace, a, text));
}

test "a builtin's signature is its language reference's, and there is none without one" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "langref.html", .data =
        \\<h3 id="as">@as</h3><pre>@as(comptime T: type, expression) T</pre><p>A <em>coercion</em>.</p><p>More.</p>
        \\<h3 id="max">@max</h3><pre>@max(...) T</pre>
    });
    var workspace: Workspace = undefined;
    try workspace.init(t.allocator, t.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    workspace.langref = try workspace.names.intern(try tmp.dir.realPathFileAlloc(t.io, "langref.html", a));
    const as = (try asked(&workspace, a, "const x = @as(u8, |1);\n")).?;
    try t.expectEqualStrings("@as(comptime T: type, expression) T", as.signatures[0].label);
    try t.expectEqualStrings("A coercion.", as.signatures[0].documentation.?);
    try t.expectEqual(1, as.active);
    try t.expectEqual(2, as.signatures[0].parameters.len);
    const max = (try asked(&workspace, a, "const x = @max(1, |2);\n")).?;
    try t.expect(max.signatures[0].variadic and max.signatures[0].parameters.len == 0);
    // One it does not hold.
    try t.expectEqual(null, try asked(&workspace, a, "const x = @min(1, |2);\n"));
}
