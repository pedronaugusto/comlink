//! Semantic tokens: each name of a document by what it names, so an editor colours a type, a
//! parameter or a field as one wherever it is written. A name whose declaration nothing says is
//! left out, and the editor's own colours stand there.
const std = @import("std");
const glint = @import("glint");
const Workspace = @import("Workspace.zig");
const Ast = std.zig.Ast;

/// What a token is, in the order `protocol.SemanticTokensLegend` names them (LSP 3.17's
/// `SemanticTokenTypes`). A union or an opaque type is a `struct`, as LSP has no name of its own for
/// one.
pub const Kind = enum { namespace, type, @"enum", @"struct", typeParameter, parameter, variable, property, enumMember, function, method, keyword, comment, string, number };

/// What more is said of one, a bit each, in the order `protocol.SemanticTokensLegend` names them
/// (LSP 3.17's `SemanticTokenModifiers`).
pub const Modifiers = packed struct(u32) {
    declaration: bool = false,
    readonly: bool = false,
    defaultLibrary: bool = false,
    documentation: bool = false,
    _: u28 = 0,
};

/// The kinds' names, each at the number it is written as.
pub const kind_names = names: {
    const kinds = std.enums.values(Kind);
    var out: [kinds.len][]const u8 = undefined;
    for (&out, kinds) |*to, kind| to.* = @tagName(kind);
    const made = out;
    break :names made;
};

/// The modifiers' names, each at its bit.
pub const modifier_names = [_][]const u8{ "declaration", "readonly", "defaultLibrary", "documentation" };

/// A token of the document, on one line.
pub const Token = struct { start: u32, end: u32, kind: Kind, modifiers: Modifiers = .{} };

/// The tokens of `id` that meet the bytes `from` to `to`, in order: its names, and with `syntax` its
/// keywords, literals and comments too, for an editor that has no colours of its own beneath
/// these. Null for a text that does not parse, whose names nothing is known of.
pub fn of(workspace: *Workspace, a: std.mem.Allocator, id: Workspace.FileId, from: usize, to: usize, syntax: bool) (Workspace.ViewError || glint.Typed.Error)!?[]const Token {
    if (workspace.current(id).?.parse.tree.errors.len != 0) return null;
    var reading: Workspace.Reading = undefined;
    try workspace.readDocument(&reading, a, id);
    defer reading.end();
    const tree = reading.tree();
    var names: Names = try .init(a, &reading);
    var out: std.ArrayList(Token) = .empty;
    // Past the end of the token before: comments are what stands between two.
    var gap: usize = 0;
    var in_error_set = false;
    for (tree.tokens.items(.tag), 0..) |tag, index| {
        const token: Ast.TokenIndex = @intCast(index); // safe: a tree's tokens are counted in u32
        const start = tree.tokenStart(token);
        const end = start + tree.tokenSlice(token).len;
        if (syntax) try comments(a, tree.source, gap, start, from, to, &out);
        gap = end;
        if (tag == .l_brace and index != 0 and tree.tokenTag(token - 1) == .keyword_error) in_error_set = true;
        if (tag == .r_brace) in_error_set = false;
        if (start >= to or end <= from) continue;
        const class: ?Class = switch (tag) {
            .identifier => if (in_error_set or (index > 1 and tree.tokenTag(token - 1) == .period and tree.tokenTag(token - 2) == .keyword_error))
                .{ .kind = .enumMember, .modifiers = .{ .declaration = in_error_set, .readonly = true } }
            else named: {
                try workspace.io.checkCancel();
                break :named try names.at(token);
            },
            .builtin => .{ .kind = .function, .modifiers = .{ .defaultLibrary = true } },
            else => if (syntax) syntactic(tag) else null,
        };
        if (class) |known| try out.append(a, .{ .start = start, .end = @intCast(end), .kind = known.kind, .modifiers = known.modifiers }); // safe: a source is under 4 GiB
    }
    return out.items;
}

const Class = struct { kind: Kind, modifiers: Modifiers = .{} };

fn syntactic(tag: std.zig.Token.Tag) ?Class {
    return switch (tag) {
        .string_literal, .multiline_string_literal_line, .char_literal => .{ .kind = .string },
        .number_literal => .{ .kind = .number },
        .doc_comment, .container_doc_comment => .{ .kind = .comment, .modifiers = .{ .documentation = true } },
        else => if (std.mem.startsWith(u8, @tagName(tag), "keyword_")) .{ .kind = .keyword } else null,
    };
}

/// The comments of `source` between two tokens, which the tree does not keep.
fn comments(a: std.mem.Allocator, source: []const u8, first: usize, last: usize, from: usize, to: usize, out: *std.ArrayList(Token)) std.mem.Allocator.Error!void {
    var at = first;
    while (std.mem.findPos(u8, source[0..last], at, "//")) |start| {
        const line = std.mem.findScalarPos(u8, source[0..last], start, '\n') orelse last;
        at = line;
        const end = if (source[line - 1] == '\r') line - 1 else line;
        if (start < to and end > from) try out.append(a, .{ .start = @intCast(start), .end = @intCast(end), .kind = .comment }); // safe: a source is under 4 GiB
    }
}

/// The document's names by what they name, each declaration read once.
const Names = struct {
    a: std.mem.Allocator,
    reading: *Workspace.Reading,
    /// The places the document's names are, by token.
    places: std.AutoHashMapUnmanaged(Ast.TokenIndex, Workspace.Place),
    /// The document's own declarations, by the token of their name.
    declared: std.AutoHashMapUnmanaged(Ast.TokenIndex, glint.binding.Decl) = .empty,
    known: std.AutoHashMapUnmanaged(glint.binding.Decl, Class) = .empty,

    fn init(a: std.mem.Allocator, reading: *Workspace.Reading) std.mem.Allocator.Error!Names {
        var names: Names = .{ .a = a, .reading = reading, .places = try Workspace.memberPlaces(a, reading.tree()) };
        // A literal's member the model keeps as a name too is typed by its place.
        for (reading.model().references) |reference| {
            const place = try names.places.getOrPut(a, reference.token);
            if (!place.found_existing) place.value_ptr.* = .{ .bound = reference.node };
        }
        for (reading.model().declarations, 0..) |declaration, index|
            try names.declared.put(a, declaration.token, .{ .file = reading.here, .index = @fromBackingInt(@intCast(index)) }); // safe: declarations are counted in u32
        return names;
    }

    fn at(names: *Names, token: Ast.TokenIndex) glint.Typed.Error!?Class {
        if (names.declared.get(token)) |decl| {
            var class = try names.of(decl);
            class.modifiers.declaration = true;
            return class;
        }
        const tree = names.reading.tree();
        const place = names.places.get(token) orelse return null; // A label, or `_`.
        const spelling = tree.tokenSlice(token);
        if (place == .bound and tree.nodeTag(place.bound) == .identifier and std.zig.primitives.isPrimitive(spelling)) {
            return if (isType(spelling)) .{ .kind = .type, .modifiers = .{ .defaultLibrary = true } } else .{ .kind = .keyword };
        }
        const name = try Workspace.identifierText(names.a, spelling);
        return switch (try Workspace.namedAt(&names.reading.types, names.reading.here, tree, place, name)) {
            .decl => |decl| try names.of(decl),
            // Nothing says what it names; what a struct literal gives a value is a field of its type.
            .none, .unknown => if (place == .init) .{ .kind = .property } else null,
        };
    }

    fn of(names: *Names, decl: glint.binding.Decl) glint.Typed.Error!Class {
        if (names.known.get(decl)) |class| return class;
        const class = try names.read(decl);
        try names.known.put(names.a, decl, class);
        return class;
    }

    fn read(names: *Names, decl: glint.binding.Decl) glint.Typed.Error!Class {
        const project = names.reading.types.project;
        const source = project.at(decl.file);
        const tree = &source.file.tree;
        const record = names.reading.declaration(decl);
        const scope = &source.model.scopes[@backingInt(record.scope)];
        switch (record.kind) {
            .function => return .{ .kind = if (scope.kind == .container) .method else .function },
            .capture => return .{ .kind = .variable, .modifiers = .{ .readonly = true } },
            .field => return .{ .kind = if (names.reading.types.kindOf(.{ .file = decl.file, .scope = record.scope }) == .keyword_enum) .enumMember else .property },
            .parameter => {
                const written = glint.Typed.writtenType(project, decl);
                const of_type = if (written) |node| std.mem.eql(u8, tree.getNodeSource(node), "type") else false;
                return .{ .kind = if (of_type) .typeParameter else .parameter, .modifiers = .{ .readonly = true } };
            },
            .variable => {},
        }
        const variable = tree.fullVarDecl(record.node) orelse return .{ .kind = .variable };
        if (tree.tokenTag(variable.ast.mut_token) == .keyword_var) return .{ .kind = .variable };
        var class: Class = .{ .kind = try names.constant(decl) };
        class.modifiers.readonly = true;
        return class;
    }

    /// What the `const` at `start` names, through the names it is another name of: a file, a type, a
    /// function, or a value.
    fn constant(names: *Names, start: glint.binding.Decl) glint.Typed.Error!Kind {
        const project = names.reading.types.project;
        const decl = switch (try glint.binding.origin(names.a, project, start)) {
            .decl => |end| end,
            .none, .unknown => start,
        };
        const record = names.reading.declaration(decl);
        if (!std.meta.eql(decl, start) and record.kind != .variable) return (try names.of(decl)).kind;
        switch (try glint.binding.declared(names.a, project, decl)) {
            .namespace => |held| return names.container(held),
            // One of several, a build's each: of one kind where they agree.
            .choice => |parts| {
                var kind: ?Kind = null;
                for (parts) |part| {
                    const each = if (part == .namespace) names.container(part.namespace) else .type;
                    if (kind != null and kind != each) return .type;
                    kind = each;
                }
                return kind orelse .variable;
            },
            .typed, .none, .unknown => {},
        }
        const tree = &project.at(decl.file).file.tree;
        const variable = tree.fullVarDecl(record.node) orelse return .variable;
        const value = variable.ast.init_node.unwrap() orelse return .variable;
        return switch (tree.nodeTag(value)) {
            .identifier => if (isType(tree.tokenSlice(tree.nodeMainToken(value)))) .type else .variable,
            .optional_type, .array_type, .array_type_sentinel, .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range, .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto, .error_union, .error_set_decl, .merge_error_sets => .type,
            else => .variable,
        };
    }

    fn container(names: *const Names, held: glint.binding.Namespace) Kind {
        const model = &names.reading.at(held.file).model;
        if (model.scopes[@backingInt(held.scope)].kind != .file)
            return if (names.reading.types.kindOf(.{ .file = held.file, .scope = held.scope }) == .keyword_enum) .@"enum" else .@"struct";
        // A file is a struct: one with fields is made values of, and one with none only names things.
        for (model.declarations) |each| if (each.kind == .field and each.scope == held.scope) return .@"struct";
        return .namespace;
    }
};

/// Whether `spelling` is a type of the language's, not one of its values.
fn isType(spelling: []const u8) bool {
    for ([_][]const u8{ "true", "false", "null", "undefined" }) |value| if (std.mem.eql(u8, spelling, value)) return false;
    return std.zig.primitives.isPrimitive(spelling);
}

const t = std.testing;

const text =
    \\const b = @import("b.zig");
    \\const Point = struct {
    \\    x: u8,
    \\    fn sum(p: Point) u8 {
    \\        return p.x;
    \\    }
    \\};
    \\const Color = enum { red };
    \\const Other = Point;
    \\const Bytes = []const u8;
    \\const call = b.call;
    \\fn use(comptime T: type, given: Other) !void {
    \\    var count: T = undefined;
    \\    count = given.sum();
    \\    const color: Color = .red;
    \\    _ = Point{ .x = 1 };
    \\    call(color, true) catch |err| return err;
    \\    return error.Bad; // Said.
    \\}
    \\
;

/// `kind` of each token of `text`, as `name:kind`, a `+` before a declaration's.
fn shown(a: std.mem.Allocator, given: []const Token) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (given, 0..) |token, index| {
        if (index != 0) try out.append(a, ' ');
        if (token.modifiers.declaration) try out.append(a, '+');
        for ([_][]const u8{ text[token.start..token.end], ":", @tagName(token.kind) }) |part| try out.appendSlice(a, part);
    }
    return out.items;
}

test "each name is what the declaration it names is, wherever that is written" {
    var workspace: Workspace = undefined;
    try workspace.init(t.allocator, t.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = try workspace.file("/w/a.zig");
    try workspace.update(id, text);
    try workspace.update(try workspace.file("/w/b.zig"), "pub fn call(c: anytype, on: bool) !void {\n    _ = .{ c, on };\n}\n");
    const whole = (try of(&workspace, a, id, 0, text.len, false)).?;
    try t.expectEqualStrings("+b:namespace @import:function " ++
        "+Point:struct +x:property u8:type +sum:method +p:parameter Point:struct u8:type p:parameter x:property " ++
        "+Color:enum +red:enumMember +Other:struct Point:struct +Bytes:type u8:type +call:function b:namespace call:function " ++
        "+use:function +T:typeParameter type:type +given:parameter Other:struct void:type " ++
        "+count:variable T:typeParameter undefined:keyword count:variable given:parameter sum:method " ++
        "+color:variable Color:enum red:enumMember Point:struct x:property " ++
        "call:function color:variable true:keyword +err:variable err:variable Bad:enumMember", try shown(a, whole));
    // A part of it is what the whole has there.
    const line = std.mem.find(u8, text, "const Bytes").?;
    try t.expectEqualStrings("+Bytes:type u8:type", try shown(a, (try of(&workspace, a, id, line, line + "const Bytes = []const u8;".len, false)).?));
    // To an editor with no colours beneath, the syntax's too.
    const last = std.mem.find(u8, text, "return error.Bad").?;
    try t.expectEqualStrings("return:keyword error:keyword Bad:enumMember // Said.:comment", try shown(a, (try of(&workspace, a, id, last, text.len, true)).?));
}

test "a text that does not parse has no tokens to give, and an unknown name none" {
    var workspace: Workspace = undefined;
    try workspace.init(t.allocator, t.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = try workspace.file("/w/a.zig");
    try workspace.update(id, "const a = ;\n");
    try t.expectEqual(null, try of(&workspace, a, id, 0, 12, true));
    try workspace.update(id, "fn f(p: anytype) void {\n    p.any = missing;\n}\n");
    var found: std.ArrayList(u8) = .empty;
    for ((try of(&workspace, a, id, 0, 100, false)).?) |token| for ([_][]const u8{ @tagName(token.kind), " " }) |part| try found.appendSlice(a, part);
    // `f`, `p`, `void` and `p`; neither `any` nor `missing`.
    try t.expectEqualStrings("function parameter type parameter ", found.items);
}
