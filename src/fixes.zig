//! Quick fixes of what the compiler refuses of a document's names: one never used is discarded or its
//! capture left out, a discard of a used one is taken out, a `var` never changed is a `const`, and one
//! declared nowhere is imported (`importing`). Each is made from the errors AstGen gives of the text
//! itself, so they are never of an older one.
const std = @import("std");
const glint = @import("glint");
const Workspace = @import("Workspace.zig");
const action = @import("action.zig");
const importing = @import("importing.zig");
const Ast = std.zig.Ast;

/// The fixes of the errors that meet bytes `from` to `to` of `id`, whose text comlink has.
pub fn of(workspace: *Workspace, a: std.mem.Allocator, id: Workspace.FileId, from: usize, to: usize) (Workspace.PackageError || Workspace.ViewError || glint.Typed.Error)![]const action.Action {
    var out: std.ArrayList(action.Action) = .empty;
    const undeclared = "use of undeclared identifier '";
    var missing: ?action.Action.Error = null;
    {
        const parse = workspace.current(id).?.parse;
        const zir = parse.zir orelse return out.items;
        if (parse.tree.errors.len != 0 or !zir.hasCompileErrors()) return out.items;
        var wip: std.zig.ErrorBundle.Wip = try .init(a);
        try wip.addZirErrorMessages(zir, parse.tree, parse.source, workspace.path(id));
        const bundle = try wip.toOwnedBundle("");
        for (bundle.getMessages()) |index| {
            const message = bundle.getErrorMessage(index);
            if (message.src_loc == .none) continue;
            const at = bundle.getSourceLocation(message.src_loc);
            if (at.span_start > to or at.span_end < from) continue;
            const said: action.Action.Error = .{ .start = at.span_start, .message = bundle.nullTerminatedString(message.msg) };
            if (std.mem.startsWith(u8, said.message, undeclared)) {
                if (missing == null) missing = said;
            } else if (try named(a, &parse.tree, said)) |fix| try out.append(a, fix);
        }
    }
    // Last: it reads the package, and the text may be read again as it does.
    if (missing) |said| for (try importing.missing(workspace, a, id, said.start)) |found| {
        var fix = found;
        fix.mends = said;
        try out.append(a, fix);
    };
    return out.items;
}

/// The fix of what is said of a name at its token; null where there is none.
fn named(a: std.mem.Allocator, tree: *const Ast, said: action.Action.Error) std.mem.Allocator.Error!?action.Action {
    const token = Workspace.tokenAt(tree, said.start) orelse return null;
    if (token == 0 or tree.tokenTag(token) != .identifier or tree.tokenStart(token) != said.start) return null;
    const name = tree.tokenSlice(token);
    const Fix = struct { []const u8, ?[]const action.Edit };
    const title, const edits = fix: {
        if (std.mem.eql(u8, said.message, "local variable is never mutated"))
            break :fix Fix{ try a.print("Make `{s}` a const", .{name}), try alone(a, constant(tree, token)) };
        if (std.mem.startsWith(u8, said.message, "pointless discard of "))
            break :fix Fix{ try a.print("Remove the discard of `{s}`", .{name}), try alone(a, undiscarded(tree, token)) };
        if (std.mem.eql(u8, said.message, "unused function parameter"))
            break :fix Fix{ try a.print("Discard `{s}`", .{name}), try alone(a, try parameter(a, tree, token)) };
        if (std.mem.eql(u8, said.message, "unused local constant") or std.mem.eql(u8, said.message, "unused local variable"))
            break :fix Fix{ try a.print("Discard `{s}`", .{name}), try alone(a, try local(a, tree, token)) };
        if (std.mem.eql(u8, said.message, "unused capture") or std.mem.eql(u8, said.message, "unused switch tag capture"))
            break :fix Fix{ try a.print("Leave out the capture `{s}`", .{name}), switch (counter(tree, token)) {
                .none => try alone(a, capture(tree, token)),
                .kept => null,
                .edits => |both| try a.dupe(action.Edit, &both),
            } };
        return null;
    };
    return .{
        .title = title,
        .kind = .quickfix,
        .edits = edits orelse return null,
        .preferred = true,
        .mends = said,
    };
}

fn alone(a: std.mem.Allocator, edit: ?action.Edit) std.mem.Allocator.Error!?[]const action.Edit {
    return try a.dupe(action.Edit, &.{edit orelse return null});
}

/// `const` for the `var` before the name; a `comptime var` has no such other form.
fn constant(tree: *const Ast, token: Ast.TokenIndex) ?action.Edit {
    if (tree.tokenTag(token - 1) != .keyword_var or (token > 1 and tree.tokenTag(token - 2) == .keyword_comptime)) return null;
    const start = tree.tokenStart(token - 1);
    return .{ .start = start, .end = start + @as(u32, "var".len), .text = "const" };
}

/// `_ = name;` taken out, with its line where it is alone on it.
fn undiscarded(tree: *const Ast, token: Ast.TokenIndex) ?action.Edit {
    if (token < 2 or tree.tokenTag(token - 1) != .equal or !std.mem.eql(u8, tree.tokenSlice(token - 2), "_") or tree.tokenTag(token + 1) != .semicolon) return null;
    const source = tree.source;
    var start: usize = tree.tokenStart(token - 2);
    var end: usize = tree.tokenStart(token + 1) + 1;
    const line = action.lineStart(source, start);
    if (std.mem.trim(u8, source[line..start], " \t").len == 0 and action.lineEnd(source, end) == end) {
        start = line;
        end = if (std.mem.findScalarPos(u8, source, end, '\n')) |newline| newline + 1 else source.len;
    } else if (end < source.len and source[end] == ' ') end += 1;
    return .{ .start = @intCast(start), .end = @intCast(end), .text = "" }; // safe: a source is under 4 GiB
}

/// `_ = name;` as the first statement of the function whose parameter it is.
fn parameter(a: std.mem.Allocator, tree: *const Ast, token: Ast.TokenIndex) std.mem.Allocator.Error!?action.Edit {
    // The innermost function whose parameters hold it: the last to start before it.
    var body: ?Ast.TokenIndex = null;
    var latest: Ast.TokenIndex = 0;
    for (tree.nodes.items(.tag), 0..) |tag, index| {
        if (tag != .fn_decl) continue;
        const proto, const block = tree.nodeData(@fromBackingInt(@intCast(index))).node_and_node; // safe: a tree's nodes are counted in u32
        const first = tree.firstToken(proto);
        if (first > token or tree.lastToken(proto) < token or (body != null and first < latest)) continue;
        latest = first;
        body = tree.firstToken(block);
    }
    const open = body orelse return null;
    if (tree.tokenTag(open) != .l_brace) return null;
    const source = tree.source;
    const at = tree.tokenStart(open) + 1;
    const indent = action.indentation(source, at);
    const name = tree.tokenSlice(token);
    if (tree.tokenTag(open + 1) == .r_brace) if (std.mem.trim(u8, source[at..tree.tokenStart(open + 1)], " \t\r\n").len == 0) return .{
        .start = at,
        .end = tree.tokenStart(open + 1),
        .text = try a.print("\n{s}    _ = {s};\n{s}", .{ indent, name, indent }),
    };
    const line = action.afterLine(source, at) orelse return .{ .start = at, .end = at, .text = try a.print(" _ = {s};", .{name}) };
    return .{ .start = @intCast(line), .end = @intCast(line), .text = try a.print("\n{s}    _ = {s};", .{ indent, name }) }; // safe: a source is under 4 GiB
}

/// `_ = name;` after the statement that declares it.
fn local(a: std.mem.Allocator, tree: *const Ast, token: Ast.TokenIndex) std.mem.Allocator.Error!?action.Edit {
    // The declaration, or the destructuring it is a part of: the smallest that holds it.
    var statement: ?Ast.Node.Index = null;
    for (tree.nodes.items(.tag), 0..) |tag, index| {
        const node: Ast.Node.Index = @fromBackingInt(@intCast(index)); // safe: a tree's nodes are counted in u32
        const whole = switch (tag) {
            .simple_var_decl, .aligned_var_decl, .local_var_decl => tree.nodeMainToken(node) + 1 == token and tree.fullVarDecl(node).?.ast.init_node != .none,
            .assign_destructure => for (tree.assignDestructure(node).ast.variables) |variable| {
                if (tree.fullVarDecl(variable)) |declared| if (declared.ast.mut_token + 1 == token) break true;
            } else false,
            else => false,
        };
        if (whole) statement = node;
    }
    const semicolon = tree.lastToken(statement orelse return null) + 1;
    if (tree.tokenTag(semicolon) != .semicolon) return null;
    const source = tree.source;
    const at = tree.tokenStart(semicolon) + 1;
    const name = tree.tokenSlice(token);
    const line = action.afterLine(source, at) orelse return .{ .start = at, .end = at, .text = try a.print(" _ = {s};", .{name}) };
    return .{
        .start = @intCast(line), // safe: a source is under 4 GiB
        .end = @intCast(line), // safe: as above
        .text = try a.print("\n{s}_ = {s};", .{ action.indentation(source, tree.tokenStart(tree.firstToken(statement.?))), name }),
    };
}

/// What leaves out the capture of a `for`'s count with no end (`0..`), which Zig does not let be `_`.
const Counter = union(enum) {
    /// The capture is of something else.
    none,
    /// Where it starts from is worked out by other code, which would go with it.
    kept,
    /// The count taken out of the inputs, and the capture out of the captures.
    edits: [2]action.Edit,
};

fn counter(tree: *const Ast, token: Ast.TokenIndex) Counter {
    var position: usize = 0;
    var open = token - 1;
    while (tree.tokenTag(open) != .pipe) : (open -= 1) {
        if (open == 0) return .none;
        if (tree.tokenTag(open) == .comma) position += 1;
    }
    const inputs = for (tree.nodes.items(.tag), 0..) |tag, index| {
        if (tag != .@"for" and tag != .for_simple) continue;
        const loop = tree.fullFor(@fromBackingInt(@intCast(index))).?; // safe: a tree's nodes are counted in u32
        if (loop.payload_token == open + 1) break loop.ast.inputs;
    } else return .none;
    if (inputs.len < 2 or position >= inputs.len or tree.nodeTag(inputs[position]) != .for_range) return .none;
    const from, const to = tree.nodeData(inputs[position]).node_and_opt_node;
    if (to != .none) return .none;
    switch (tree.nodeTag(from)) {
        .number_literal, .identifier, .field_access => {},
        else => return .kept,
    }
    // With the comma before it, or for the first the one after.
    if (position == 0) return .{ .edits = .{
        .{ .start = tree.tokenStart(tree.firstToken(inputs[0])), .end = tree.tokenStart(tree.firstToken(inputs[1])), .text = "" },
        .{ .start = tree.tokenStart(token), .end = tree.tokenStart(token + 2), .text = "" },
    } };
    _, const input_end = Workspace.tokenSpan(tree, tree.lastToken(inputs[position]));
    _, const capture_end = Workspace.tokenSpan(tree, token);
    return .{ .edits = .{
        .{ .start = tree.tokenStart(tree.lastToken(inputs[position - 1]) + 1), .end = input_end, .text = "" },
        .{ .start = tree.tokenStart(token - 1), .end = capture_end, .text = "" },
    } };
}

/// The capture written `_`, or left out with its bars where Zig takes no `_` there.
fn capture(tree: *const Ast, token: Ast.TokenIndex) ?action.Edit {
    const by_pointer = tree.tokenTag(token - 1) == .asterisk;
    const first = if (by_pointer) token - 1 else token;
    var open = first - 1;
    while (tree.tokenTag(open) != .pipe) : (open -= 1) if (open == 0) return null;
    var close = token + 1;
    while (tree.tokenTag(close) != .pipe) : (close += 1) if (close == tree.tokens.len - 1) return null;
    if (open == 0) return null;
    const start = tree.tokenStart(first);
    const discard: action.Edit = .{ .start = start, .end = tree.tokenStart(token) + @as(u32, @intCast(tree.tokenSlice(token).len)), .text = "_" }; // safe: a source is under 4 GiB
    const left_out: action.Edit = .{ .start = tree.tokenStart(open), .end = tree.tokenStart(close + 1), .text = "" };
    return switch (tree.tokenTag(open - 1)) {
        .keyword_catch, .keyword_errdefer => left_out,
        .equal_angle_bracket_right => {
            // A prong's value may be `_` only beside its tag, and its tag never.
            if (first == open + 1) return if (tree.tokenTag(token + 1) == .comma) discard else left_out;
            if (std.mem.eql(u8, tree.tokenSlice(open + 1), "_")) return left_out;
            return .{ .start = tree.tokenStart(first - 1), .end = discard.end, .text = "" };
        },
        else => discard,
    };
}

const t = std.testing;

/// Expects the one fix at `|` in `text` to make it `expected`.
fn expectFixed(text: []const u8, title: []const u8, expected: []const u8) !void {
    var workspace: Workspace = undefined;
    try workspace.init(t.allocator, t.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at = std.mem.find(u8, text, "<>").?;
    const source = try std.mem.concat(a, u8, &.{ text[0..at], text[at + 2 ..] });
    const id = try workspace.file("/w/a.zig");
    try workspace.update(id, source);
    const found = try of(&workspace, a, id, at, at);
    try t.expectEqual(1, found.len);
    try t.expectEqualStrings(title, found[0].title);
    try t.expectEqualStrings(expected, try action.applied(a, source, found[0].edits));
    // What it mends is gone, and nothing it did is refused.
    try workspace.update(id, expected);
    for (try of(&workspace, a, id, 0, expected.len)) |left| try t.expect(!std.mem.eql(u8, left.mends.?.message, found[0].mends.?.message));
}

test "a local never used is discarded after its statement, a parameter first in its function" {
    try expectFixed("fn f() void {\n    const <>x = 1; // One.\n}\n", "Discard `x`", "fn f() void {\n    const x = 1; // One.\n    _ = x;\n}\n");
    try expectFixed("fn f() void { const <>x = 1; }\n", "Discard `x`", "fn f() void { const x = 1; _ = x; }\n");
    try expectFixed("fn f(p: anytype) void {\n    const a, const <>b = p;\n    _ = a;\n}\n", "Discard `b`", "fn f(p: anytype) void {\n    const a, const b = p;\n    _ = b;\n    _ = a;\n}\n");
    try expectFixed("fn f(<>x: u8) void {}\n", "Discard `x`", "fn f(x: u8) void {\n    _ = x;\n}\n");
    try expectFixed("fn f(<>x: u8) u8 { return 1; }\n", "Discard `x`", "fn f(x: u8) u8 { _ = x; return 1; }\n");
    try expectFixed("const S = struct {\n    fn f(<>x: u8) u8 {\n        return 1;\n    }\n};\n", "Discard `x`", "const S = struct {\n    fn f(x: u8) u8 {\n        _ = x;\n        return 1;\n    }\n};\n");
}

test "a variable never changed is a constant, and a discard of a used name is taken out" {
    try expectFixed("fn f() u8 {\n    var <>x: u8 = 1;\n    return x;\n}\n", "Make `x` a const", "fn f() u8 {\n    const x: u8 = 1;\n    return x;\n}\n");
    try expectFixed("fn f(x: u8) u8 {\n    _ = <>x;\n    return x;\n}\n", "Remove the discard of `x`", "fn f(x: u8) u8 {\n    return x;\n}\n");
}

test "a capture is `_` where Zig takes one, and else left out" {
    try expectFixed("fn f(p: ?u8) void {\n    if (p) |<>x| {}\n}\n", "Leave out the capture `x`", "fn f(p: ?u8) void {\n    if (p) |_| {}\n}\n");
    try expectFixed("fn f(p: []u8) void {\n    for (p, 0..) |*<>x, i| p[i] = 1;\n}\n", "Leave out the capture `x`", "fn f(p: []u8) void {\n    for (p, 0..) |_, i| p[i] = 1;\n}\n");
    try expectFixed("fn f(p: []u8) void {\n    for (p, 0..) |x, <>i| _ = x;\n}\n", "Leave out the capture `i`", "fn f(p: []u8) void {\n    for (p) |x| _ = x;\n}\n");
    try expectFixed("fn f(p: []u8) void {\n    for (0.., p) |<>i, *x| x.* = 1;\n}\n", "Leave out the capture `i`", "fn f(p: []u8) void {\n    for (p) |*x| x.* = 1;\n}\n");
    try expectFixed("fn f(p: []u8) void {\n    for (p, 0..9) |x, <>i| _ = x;\n}\n", "Leave out the capture `i`", "fn f(p: []u8) void {\n    for (p, 0..9) |x, _| _ = x;\n}\n");
    try expectFixed("fn f(p: anyerror!u8) u8 {\n    return p catch |<>err| 1;\n}\n", "Leave out the capture `err`", "fn f(p: anyerror!u8) u8 {\n    return p catch 1;\n}\n");
    try expectFixed("fn f(p: U) void {\n    switch (p) {\n        .a => |<>x| {},\n    }\n}\nconst U = union(enum) { a: u8 };\n", "Leave out the capture `x`", "fn f(p: U) void {\n    switch (p) {\n        .a => {},\n    }\n}\nconst U = union(enum) { a: u8 };\n");
    try expectFixed("fn f(p: U) u8 {\n    return switch (p) {\n        inline else => |x, <>tag| x,\n    };\n}\nconst U = union(enum) { a: u8 };\n", "Leave out the capture `tag`", "fn f(p: U) u8 {\n    return switch (p) {\n        inline else => |x| x,\n    };\n}\nconst U = union(enum) { a: u8 };\n");
}
