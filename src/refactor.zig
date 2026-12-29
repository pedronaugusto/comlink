//! An expression given a name, and a name's value written where it is used: `Extract` and `Inline`.
//! Both move an expression over other code, so both rest on one proof: that what is evaluated between
//! the two places neither changes it nor is changed by it, and that it is evaluated as often as
//! before. Where the text does not prove that, the action is refused with the reason.
const std = @import("std");
const glint = @import("glint");
const Workspace = @import("Workspace.zig");
const action = @import("action.zig");
const Ast = std.zig.Ast;
const Node = Ast.Node;

pub const Error = Workspace.ViewError || glint.Typed.Error;

/// What evaluating an expression meets, the least first.
const Effect = enum {
    /// Nothing that changes: literals, constants, parameters, types.
    fixed,
    /// The same, checked as it is worked out: a sum that may overflow.
    checked,
    /// Memory that other code may write, or an index into it.
    reads,
    /// Other code, which may do anything: a call, a `try`.
    acts,

    fn atLeast(effect: Effect, other: Effect) bool {
        return @backingInt(effect) >= @backingInt(other);
    }
};

const Code = struct {
    a: std.mem.Allocator,
    reading: *Workspace.Reading,

    fn tree(code: Code) *const Ast {
        return code.reading.tree();
    }

    fn text(code: Code, node: Node.Index) []const u8 {
        const start, const end = code.span(node);
        return code.tree().source[start..end];
    }

    fn span(code: Code, node: Node.Index) struct { u32, u32 } {
        const start, _ = Workspace.tokenSpan(code.tree(), code.tree().firstToken(node));
        _, const end = Workspace.tokenSpan(code.tree(), code.tree().lastToken(node));
        return .{ start, end };
    }

    fn above(code: Code, node: Node.Index) ?Node.Index {
        return code.reading.model().parentOf(node);
    }

    /// What `node` itself meets, what it is made of aside; null for what is not moved: control flow,
    /// a function or a container written in place, a builtin that is about its place.
    fn effectOf(code: Code, node: Node.Index) Error!?Effect {
        const file = code.tree();
        return switch (file.nodeTag(node)) {
            .identifier => code.named(node),
            .field_access => try code.member(node),
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => if (still.has(file.tokenSlice(file.nodeMainToken(node)))) .checked else null,
            else => |tag| plain(tag),
        };
    }

    fn named(code: Code, node: Node.Index) ?Effect {
        const file = code.tree();
        const name = file.tokenSlice(file.nodeMainToken(node));
        if (std.mem.eql(u8, name, "_") or std.zig.primitives.isPrimitive(name)) return .fixed;
        const reference = code.reading.model().reference(node) orelse return null;
        const declared = code.reading.model().declarations[@backingInt(reference.declaration orelse return null)];
        return if (declared.kind == .variable and !constant(file, declared.node)) .reads else .fixed;
    }

    /// A member of a container is what its declaration is, and a field of a value held by itself is
    /// part of it: any other is read through a pointer, or is not known to be otherwise.
    fn member(code: Code, node: Node.Index) Error!Effect {
        const types = &code.reading.types;
        switch (try glint.binding.definition(code.a, types.project, code.reading.here, node)) {
            .decl => |decl| {
                const declared = code.reading.declaration(decl);
                if (declared.kind == .function) return .fixed;
                if (declared.kind == .variable) return if (constant(&code.reading.at(decl.file).file.tree, declared.node)) .fixed else .reads;
            },
            .none, .unknown, .typed => {},
        }
        return switch (try types.resolve(code.reading.here, code.tree().nodeData(node).node_and_token[0])) {
            .instance, .container => .fixed,
            else => .reads,
        };
    }

    /// The most the whole of `node` meets; null where a part of it is not moved.
    fn whole(code: Code, node: Node.Index) Error!?Effect {
        const file = code.tree();
        const first = file.firstToken(node);
        const last = file.lastToken(node);
        var most: Effect = .fixed;
        for (file.nodes.items(.main_token), 0..) |main, index| {
            // A node's main token is its own, so those in the span are of the nodes in it.
            if (main < first or main > last) continue;
            const met = try code.effectOf(@fromBackingInt(@intCast(index))) orelse return null; // safe: a tree's nodes are counted in u32
            if (met.atLeast(most)) most = met;
        }
        return most;
    }

    /// The statement of a block that holds `node`, and the block; null outside a function's.
    fn statementOf(code: Code, node: Node.Index) ?struct { Node.Index, Node.Index } {
        var at = node;
        while (code.above(at)) |up| : (at = up) switch (code.tree().nodeTag(up)) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => return .{ at, up },
            .root, .fn_decl => return null,
            else => {
                var buffer: [2]Node.Index = undefined;
                if (code.tree().fullContainerDecl(&buffer, up) != null) return null;
            },
        };
        return null;
    }

    /// Why `node`, which meets `effect`, is not known to give the same before `statement`, the one that
    /// holds it; null where it is.
    fn stays(code: Code, statement: Node.Index, node: Node.Index, effect: Effect) Error!?[]const u8 {
        const file = code.tree();
        var around: std.AutoHashMapUnmanaged(Node.Index, void) = .empty;
        try around.put(code.a, node, {});
        var at = node;
        while (at != statement) {
            const up = code.above(at) orelse return "it is no part of a statement";
            if (!carries(file, up, at)) return "the statement evaluates it only on some path, or more than once";
            if (effect == .acts) if (try code.fixedPlace(up, at)) |why| return why;
            try around.put(code.a, up, {});
            at = up;
        }
        if (effect == .fixed) return null;
        const first = file.firstToken(statement);
        const start = file.firstToken(node);
        for (file.nodes.items(.main_token), 0..) |main, index| {
            if (main < first or main >= start) continue;
            const before: Node.Index = @fromBackingInt(@intCast(index)); // safe: a tree's nodes are counted in u32
            if (around.contains(before) or code.written(before)) continue;
            const met = try code.effectOf(before) orelse return "what the statement evaluates before it is not known to leave it as it is";
            if (met == .acts) return "the statement calls something before it, which may change it";
            if (effect == .acts and met != .fixed) return "the statement reads something before it, which it may change";
        }
        return null;
    }

    /// Whether `node` is the field an assignment writes, whose place is taken and not its value.
    fn written(code: Code, node: Node.Index) bool {
        const file = code.tree();
        const up = code.above(node) orelse return false;
        return file.nodeTag(node) == .field_access and file.nodeTag(up) == .assign and file.nodeData(up).node_and_node[0] == node;
    }

    /// Why the call at `at`, an operand of `up`, may have to be known at compile time, as a name's value
    /// that a call gives is not.
    fn fixedPlace(code: Code, up: Node.Index, at: Node.Index) Error!?[]const u8 {
        const why = "it may have to be known at compile time where it is written";
        const file = code.tree();
        if (file.fullArrayType(up) != null or file.fullPtrType(up) != null) return why;
        const call = try glint.Typed.calls.at(&code.reading.types, code.reading.here, up) orelse return null;
        if (call.callee_expr == at) return null;
        const function = switch (call.callee) {
            .function => |function| function,
            .choice, .any => return why,
        };
        const given = switch (call.args) {
            .known => |given| given,
            .unknown => return why,
        };
        const index = std.mem.findScalar(Node.Index, given, at) orelse return null;
        const owner = &code.reading.at(function.file).file.tree;
        var buffer: [1]Node.Index = undefined;
        const proto = owner.fullFnProto(&buffer, code.reading.declaration(function).node) orelse return why;
        if (proto.ast.return_type.unwrap()) |returned| if (std.mem.eql(u8, owner.tokenSlice(owner.firstToken(returned)), "type")) return why;
        var parameters = proto.iterate(owner);
        for (0..index) |_| _ = parameters.next() orelse return why;
        const parameter = parameters.next() orelse return why;
        const marked = parameter.comptime_noalias orelse return null;
        return if (owner.tokenTag(marked) == .keyword_comptime) why else null;
    }
};

/// The builtins that give a value of their operands alone.
const still: std.StaticStringMap(void) = .initComptime(.{
    .{"@as"},          .{"@sizeOf"},          .{"@alignOf"},         .{"@bitSizeOf"},       .{"@offsetOf"},    .{"@TypeOf"},     .{"@typeName"},
    .{"@typeInfo"},    .{"@This"},            .{"@hasDecl"},         .{"@hasField"},        .{"@import"},      .{"@embedFile"},  .{"@intCast"},
    .{"@truncate"},    .{"@bitCast"},         .{"@ptrCast"},         .{"@alignCast"},       .{"@constCast"},   .{"@floatCast"},  .{"@floatFromInt"},
    .{"@intFromEnum"}, .{"@enumFromInt"},     .{"@backingInt"},      .{"@fromBackingInt"},  .{"@intFromBool"}, .{"@intFromPtr"}, .{"@intFromError"},
    .{"@min"},         .{"@max"},             .{"@abs"},             .{"@divFloor"},        .{"@divTrunc"},    .{"@divExact"},   .{"@mod"},
    .{"@rem"},         .{"@clz"},             .{"@ctz"},             .{"@popCount"},        .{"@byteSwap"},    .{"@bitReverse"}, .{"@tagName"},
    .{"@errorName"},   .{"@addWithOverflow"}, .{"@subWithOverflow"}, .{"@mulWithOverflow"}, .{"@shlExact"},    .{"@shrExact"},   .{"@Vector"},
});

/// The builtins whose type is their place's.
const cast: std.StaticStringMap(void) = .initComptime(.{
    .{"@intCast"},     .{"@truncate"},       .{"@bitCast"},    .{"@ptrCast"},   .{"@alignCast"}, .{"@floatCast"}, .{"@floatFromInt"},
    .{"@enumFromInt"}, .{"@fromBackingInt"}, .{"@ptrFromInt"}, .{"@errorCast"}, .{"@splat"},
});

/// What a node of `tag` meets by itself; null for one that is not moved, or whose text says it.
fn plain(tag: Node.Tag) ?Effect {
    return switch (tag) {
        .number_literal, .char_literal, .string_literal, .multiline_string_literal, .enum_literal, .error_value, .grouped_expression => .fixed,
        .optional_type, .error_union, .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range, .array_type, .array_type_sentinel, .merge_error_sets => .fixed,
        .struct_init_one, .struct_init_one_comma, .struct_init_dot_two, .struct_init_dot_two_comma, .struct_init_dot, .struct_init_dot_comma, .struct_init, .struct_init_comma => .fixed,
        .array_init_one, .array_init_one_comma, .array_init_dot_two, .array_init_dot_two_comma, .array_init_dot, .array_init_dot_comma, .array_init, .array_init_comma => .fixed,
        .address_of, .bool_not, .bool_and, .bool_or, .bit_and, .bit_or, .bit_xor, .bit_not, .@"orelse", .@"catch" => .fixed,
        .equal_equal, .bang_equal, .less_than, .greater_than, .less_or_equal, .greater_or_equal, .add_wrap, .sub_wrap, .mul_wrap, .negation_wrap, .add_sat, .sub_sat, .mul_sat, .shl_sat => .fixed,
        .add, .sub, .mul, .div, .mod, .shl, .shr, .negation, .array_cat, .unreachable_literal => .checked,
        .array_access, .deref, .unwrap_optional, .slice, .slice_open, .slice_sentinel => .reads,
        .call, .call_comma, .call_one, .call_one_comma, .@"try" => .acts,
        else => null,
    };
}

/// Whether `up` evaluates its part `at` whenever it is evaluated, and once.
fn carries(tree: *const Ast, up: Node.Index, at: Node.Index) bool {
    return switch (tree.nodeTag(up)) {
        .bool_and, .bool_or, .@"orelse", .@"catch" => tree.nodeData(up).node_and_node[0] == at,
        .@"if", .if_simple => tree.fullIf(up).?.ast.cond_expr == at,
        .@"for", .for_simple => std.mem.findScalar(Node.Index, tree.fullFor(up).?.ast.inputs, at) != null,
        .@"switch", .switch_comma => tree.fullSwitch(up).?.ast.condition == at,
        .local_var_decl, .simple_var_decl, .aligned_var_decl => tree.fullVarDecl(up).?.ast.init_node.unwrap() == at,
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => builtin: {
            const name = tree.tokenSlice(tree.nodeMainToken(up));
            // These look at what they are given and do not evaluate it, or take a literal alone.
            for ([_][]const u8{ "@TypeOf", "@import", "@embedFile", "@offsetOf" }) |each| if (std.mem.eql(u8, name, each)) break :builtin false;
            for ([_][]const u8{ "@memcpy", "@memset", "@memmove" }) |each| if (std.mem.eql(u8, name, each)) break :builtin true;
            break :builtin still.has(name);
        },
        .assign, .assign_add, .assign_sub, .assign_mul, .assign_div, .assign_mod, .assign_shl, .assign_shr, .assign_bit_and, .assign_bit_or, .assign_bit_xor => true,
        .assign_add_wrap, .assign_sub_wrap, .assign_mul_wrap, .assign_add_sat, .assign_sub_sat, .assign_mul_sat, .assign_shl_sat => true,
        .@"return", .@"break", .for_range => true,
        else => |tag| plain(tag) != null,
    };
}

/// Whether the declaration at `node` is a `const`.
fn constant(tree: *const Ast, node: Node.Index) bool {
    const declared = tree.fullVarDecl(node) orelse return false;
    return tree.tokenTag(declared.ast.mut_token) == .keyword_const;
}

/// Whether the place of `node` is used, and not its value alone: its address is taken, it is written,
/// or sliced, or captured by pointer, or part of it is. `methods`: a call on it counts, as the
/// method may take its address.
fn placeUsed(code: Code, node: Node.Index, methods: bool) bool {
    const tree = code.tree();
    var at = node;
    while (true) {
        const up = code.above(at) orelse return false;
        const within = switch (tree.nodeTag(up)) {
            .field_access, .unwrap_optional => true,
            .grouped_expression => true,
            .array_access => tree.nodeData(up).node_and_node[0] == at,
            .slice, .slice_open, .slice_sentinel => return tree.fullSlice(up).?.ast.sliced == at,
            .address_of, .assign_destructure => return true,
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => field: {
                var buffer: [2]Node.Index = undefined;
                const given = tree.builtinCallParams(&buffer, up).?;
                break :field std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(up)), "@field") and given.len != 0 and given[0] == at;
            },
            .call, .call_comma, .call_one, .call_one_comma => {
                var buffer: [1]Node.Index = undefined;
                return methods and tree.fullCall(&buffer, up).?.ast.fn_expr == at;
            },
            .@"if", .if_simple => return if (tree.fullIf(up).?.payload_token) |payload| tree.tokenTag(payload) == .asterisk else false,
            .@"for", .for_simple => {
                var token = tree.fullFor(up).?.payload_token;
                while (tree.tokenTag(token) != .pipe) : (token += 1) if (tree.tokenTag(token) == .asterisk) return true;
                return false;
            },
            .@"switch", .switch_comma => {
                for (tree.fullSwitch(up).?.ast.cases) |case| if (tree.fullSwitchCase(case).?.payload_token) |payload| if (tree.tokenTag(payload) == .asterisk) return true;
                return false;
            },
            .@"while", .while_simple, .while_cont => return if (tree.fullWhile(up).?.payload_token) |payload| tree.tokenTag(payload) == .asterisk else false,
            else => |tag| return assigns(tag) and tree.nodeData(up).node_and_node[0] == at,
        };
        if (!within) return false;
        at = up;
    }
}

fn assigns(tag: Node.Tag) bool {
    return switch (tag) {
        .assign, .assign_add, .assign_sub, .assign_mul, .assign_div, .assign_mod, .assign_shl, .assign_shr, .assign_bit_and, .assign_bit_or, .assign_bit_xor => true,
        .assign_add_wrap, .assign_sub_wrap, .assign_mul_wrap, .assign_add_sat, .assign_sub_sat, .assign_mul_sat, .assign_shl_sat => true,
        else => false,
    };
}

/// Whether the type of `node` is its place's to say: `.{ ... }`, `.name`, `.init(x)`, `@intCast(x)`.
fn typedByPlace(tree: *const Ast, node: Node.Index) bool {
    var at = node;
    while (true) switch (tree.nodeTag(at)) {
        .enum_literal => return true,
        .struct_init_dot_two, .struct_init_dot_two_comma, .struct_init_dot, .struct_init_dot_comma => return true,
        .array_init_dot_two, .array_init_dot_two_comma, .array_init_dot, .array_init_dot_comma => return true,
        .identifier => return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(at)), "undefined"),
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => return cast.has(tree.tokenSlice(tree.nodeMainToken(at))),
        .@"try", .address_of => at = tree.nodeData(at).node,
        .grouped_expression, .unwrap_optional => at = tree.nodeData(at).node_and_token[0],
        .field_access => at = tree.nodeData(at).node_and_token[0],
        .@"orelse", .@"catch" => {
            const value, const other = tree.nodeData(at).node_and_node;
            if (cast.has(tree.tokenSlice(tree.nodeMainToken(other))) or tree.nodeTag(other) == .enum_literal) return true;
            at = value;
        },
        .call, .call_comma, .call_one, .call_one_comma => {
            var buffer: [1]Node.Index = undefined;
            at = tree.fullCall(&buffer, at).?.ast.fn_expr;
        },
        else => return false,
    };
}

/// Names the expression that is the whole of bytes `from` to `to` of `id`, spaces around it aside, in a
/// constant before its statement. Null where they are no expression in a function's body.
pub fn extract(workspace: *Workspace, a: std.mem.Allocator, id: Workspace.FileId, from: usize, to: usize) Error!?action.Action {
    const parse = &workspace.current(id).?.parse;
    if (parse.tree.errors.len != 0) return null;
    const blank = " \t\r\n";
    const start = from + (to - from) - std.mem.trimStart(u8, parse.source[from..to], blank).len;
    const end = from + std.mem.trimEnd(u8, parse.source[from..to], blank).len;
    if (start >= end) return null;
    var reading: Workspace.Reading = undefined;
    try workspace.readDocument(&reading, a, id);
    defer reading.end();
    const code: Code = .{ .a = a, .reading = &reading };
    const node = try expression(code, start, end) orelse return null;
    const statement, _ = code.statementOf(node) orelse return null;
    if (statement == node) return null;
    var extracted: action.Action = .{ .title = "Extract into a constant", .kind = .@"refactor.extract" };
    const tree = code.tree();
    const effect = try code.whole(node) orelse {
        extracted.refused = "it holds control flow, a declaration or a builtin that is about where it is written";
        return extracted;
    };
    extracted.refused = if (typedByPlace(tree, node))
        "its type comes from where it is written"
    else if (placeUsed(code, node, true))
        "its place is used here, and a constant would be a copy of it"
    else
        try code.stays(statement, node, effect);
    if (extracted.refused != null) return extracted;
    const name = try newName(code, node);
    const at = tree.tokenStart(tree.firstToken(statement));
    const source = tree.source;
    extracted.title = try a.print("Extract into the constant `{s}`", .{name});
    extracted.edits = try a.dupe(action.Edit, &.{
        .{ .start = at, .end = at, .text = try a.print("const {s} = {s};\n{s}", .{ name, source[start..end], action.indentation(source, at) }) },
        .{ .start = @intCast(start), .end = @intCast(end), .text = try apart(a, source, start, end, name) }, // safe: a source is under 4 GiB
    });
    return extracted;
}

/// `name` for bytes `start` to `end`, with a space where it would run into a word beside it: `return(x)`.
fn apart(a: std.mem.Allocator, source: []const u8, start: usize, end: usize, name: []const u8) std.mem.Allocator.Error![]const u8 {
    const before = if (start != 0 and wordly(source[start - 1])) " " else "";
    const after = if (end < source.len and wordly(source[end])) " " else "";
    return std.mem.concat(a, u8, &.{ before, name, after });
}

fn wordly(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// The expression whose tokens are those of bytes `start` to `end`, the outermost of several.
fn expression(code: Code, start: usize, end: usize) Error!?Node.Index {
    const tree = code.tree();
    const first = for (tree.tokens.items(.start), 0..) |each, index| {
        if (each == start) break index;
    } else return null;
    var found: ?Node.Index = null;
    for (tree.nodes.items(.main_token), 0..) |main, index| {
        if (main < first or tree.tokenStart(main) >= end) continue;
        const node: Node.Index = @fromBackingInt(@intCast(index)); // safe: a tree's nodes are counted in u32
        if (node == .root) continue;
        const node_start, const node_end = code.span(node);
        if (node_start != start or node_end != end) continue;
        const tag = tree.nodeTag(node);
        const operand = plain(tag) != null or tag == .identifier or tag == .field_access or tree.tokenTag(main) == .builtin;
        const control = tag == .@"catch" or tree.fullIf(node) != null or tree.fullSwitch(node) != null;
        if (!operand and !control) continue;
        // A parent is wider or as wide: the last in the chain is the outermost.
        if (found) |inner| {
            var up = code.above(inner);
            while (up) |each| : (up = code.above(each)) if (each == node) {
                found = node;
                break;
            };
        } else found = node;
    }
    return found;
}

/// A name nothing in the file declares or uses: the expression's last, where that is one, else `value`.
fn newName(code: Code, node: Node.Index) std.mem.Allocator.Error![]const u8 {
    const tree = code.tree();
    const base = if (tree.nodeTag(node) == .field_access) last: {
        const name = tree.tokenSlice(tree.nodeData(node).node_and_token[1]);
        break :last if (std.mem.startsWith(u8, name, "@")) "value" else name;
    } else "value";
    var name: []const u8 = base;
    var count: u32 = 1;
    while (taken(code, name)) {
        count += 1;
        name = try code.a.print("{s}_{d}", .{ base, count });
    }
    return name;
}

fn taken(code: Code, name: []const u8) bool {
    if (std.zig.primitives.isPrimitive(name)) return true;
    for (code.reading.model().declarations) |declared| if (declared.kind != .field and std.mem.eql(u8, declared.name, name)) return true;
    for (code.reading.model().references) |reference| {
        if (reference.unknown == .literal_context) continue;
        if (std.mem.eql(u8, code.tree().tokenSlice(reference.token), name)) return true;
    }
    return false;
}

/// Writes the value of the local constant whose name is at byte `at` of `id`, or the one used there, where it
/// is used, and takes its declaration out. Null where the name there is no such constant's.
pub fn inlined(workspace: *Workspace, a: std.mem.Allocator, id: Workspace.FileId, at: usize) Error!?action.Action {
    const parse = &workspace.current(id).?.parse;
    if (parse.tree.errors.len != 0) return null;
    const token = Workspace.tokenAt(&parse.tree, at) orelse return null;
    if (parse.tree.tokenTag(token) != .identifier) return null;
    var reading: Workspace.Reading = undefined;
    try workspace.readDocument(&reading, a, id);
    defer reading.end();
    const code: Code = .{ .a = a, .reading = &reading };
    const model = reading.model();
    const tree = code.tree();
    const index = for (model.declarations, 0..) |declared, index| {
        if (declared.token == token) break index;
    } else for (model.references) |reference| {
        if (reference.token == token) break @backingInt(reference.declaration orelse return null);
    } else return null;
    const declared = model.declarations[index];
    const function = model.functionOf(declared.token) orelse return null;
    if (declared.kind != .variable or !constant(tree, declared.node)) return null;
    const variable = tree.fullVarDecl(declared.node).?;
    const value = variable.ast.init_node.unwrap() orelse return null;
    const statement, const block = code.statementOf(value) orelse return null;
    // A part of a destructuring has no value of its own.
    if (statement != declared.node) return null;
    var made: action.Action = .{ .title = try a.print("Inline `{s}`", .{tree.tokenSlice(declared.token)}), .kind = .@"refactor.inline" };
    var uses: std.ArrayList(Node.Index) = .empty;
    for (model.references) |reference| {
        if (reference.declaration) |named| {
            if (@backingInt(named) == index) try uses.append(a, reference.node);
        } else if (reference.unknown == .unresolved and std.mem.eql(u8, tree.tokenSlice(reference.token), tree.tokenSlice(declared.token))) {
            made.refused = "a name spelled as it is not known to be another's";
            return made;
        }
    }
    made.refused = try unmoved(code, .{ .variable = variable, .value = value, .statement = statement, .block = block, .function = function }, uses.items);
    if (made.refused != null) return made;
    var edits: std.ArrayList(action.Edit) = .empty;
    try edits.append(a, removed(code, declared.node));
    std.mem.sort(Node.Index, uses.items, tree, struct {
        fn less(file: *const Ast, one: Node.Index, other: Node.Index) bool {
            return file.nodeMainToken(one) < file.nodeMainToken(other);
        }
    }.less);
    for (uses.items) |use| {
        const start, const end = code.span(use);
        try edits.append(a, .{ .start = start, .end = end, .text = try valueAt(code, variable, value, use) });
    }
    made.edits = edits.items;
    return made;
}

/// A local constant to be inlined: its statement, the block that is in, and the function.
const Local = struct { variable: Ast.full.VarDecl, value: Node.Index, statement: Node.Index, block: Node.Index, function: Node.Index };

/// Why the constant's value is not known to be the same at its uses; null where it is.
fn unmoved(code: Code, local: Local, uses: []const Node.Index) Error!?[]const u8 {
    const tree = code.tree();
    if (uses.len == 0) return "nothing uses it";
    const written = local.variable.ast;
    if (written.align_node != .none or written.addrspace_node != .none or written.section_node != .none or local.variable.comptime_token != null)
        return "its declaration says more than its type";
    if (written.type_node == .none and typedByPlace(tree, local.value)) return "its value has no type of its own, and its uses may give it another";
    if (std.mem.find(u8, code.text(local.value), "\\\\") != null) return "a multiline string takes whole lines";
    for (uses) |use| {
        if (code.reading.model().functionOf(tree.nodeMainToken(use)) != local.function) return "a function declared inside this one uses it";
        // A container's own declaration, where what the value names may be another thing.
        if (code.statementOf(use) == null) return "a declaration inside this function uses it";
        if (placeUsed(code, use, false)) return "its address is taken";
        const up = code.above(use) orelse return "a use of it is no part of an expression";
        if (tree.nodeTag(up) == .assign and std.mem.eql(u8, tree.tokenSlice(tree.firstToken(up)), "_")) return "it is discarded, which its value could not be";
    }
    const effect = try code.whole(local.value) orelse return "its value holds control flow, a declaration or a builtin that is about where it is written";
    if (!effect.atLeast(.reads)) return null;
    // What may be another later is moved to the next statement alone.
    if (uses.len != 1) return "its value may not be the same at each of its uses";
    const statement, const block = code.statementOf(uses[0]) orelse return "its use is in no statement";
    var buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, local.block).?;
    const position = std.mem.findScalar(Node.Index, statements, local.statement) orelse return "its declaration is no statement";
    if (block != local.block or position + 1 == statements.len or statements[position + 1] != statement)
        return "what runs between it and its use may change its value";
    return code.stays(statement, uses[0], effect);
}

/// The value as it is written at `use`: with its type where the declaration gave one, and in
/// parentheses where the operators around it could take it apart.
fn valueAt(code: Code, variable: Ast.full.VarDecl, value: Node.Index, use: Node.Index) std.mem.Allocator.Error![]const u8 {
    const tree = code.tree();
    const text = code.text(value);
    if (variable.ast.type_node.unwrap()) |written| return code.a.print("@as({s}, {s})", .{ code.text(written), text });
    const single = switch (tree.nodeTag(value)) {
        .identifier, .number_literal, .char_literal, .string_literal, .enum_literal, .error_value, .grouped_expression => true,
        .field_access, .array_access, .deref, .unwrap_optional, .slice, .slice_open, .slice_sentinel => true,
        .call, .call_comma, .call_one, .call_one_comma, .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => true,
        else => false,
    };
    const up = code.above(use).?;
    const alone = switch (tree.nodeTag(up)) {
        // Its value, and not its type.
        .local_var_decl, .simple_var_decl, .aligned_var_decl => tree.fullVarDecl(up).?.ast.init_node.unwrap() == use,
        .grouped_expression, .@"return", .assign, .struct_init_dot_two, .struct_init_dot_two_comma, .struct_init_dot, .struct_init_dot_comma => true,
        .call, .call_comma, .call_one, .call_one_comma => called: {
            var buffer: [1]Node.Index = undefined;
            break :called tree.fullCall(&buffer, up).?.ast.fn_expr != use;
        },
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => true,
        else => false,
    };
    return if (single or alone) text else code.a.print("({s})", .{text});
}

/// The declaration at `node` taken out, with its line where it is alone on it.
fn removed(code: Code, node: Node.Index) action.Edit {
    const tree = code.tree();
    const source = tree.source;
    var start: usize = tree.tokenStart(tree.firstToken(node));
    var end: usize = tree.tokenStart(tree.lastToken(node) + 1) + 1; // Its semicolon.
    const line = action.lineStart(source, start);
    if (std.mem.trim(u8, source[line..start], " \t").len == 0 and std.mem.trim(u8, source[end..action.lineEnd(source, end)], " \t").len == 0) {
        start = line;
        end = if (std.mem.findScalarPos(u8, source, end, '\n')) |newline| newline + 1 else source.len;
    } else if (end < source.len and source[end] == ' ') end += 1;
    return .{ .start = @intCast(start), .end = @intCast(end), .text = "" }; // safe: a source is under 4 GiB
}

const t = std.testing;

const Want = union(enum) { text: []const u8, refused, none };

/// What the tests' functions name.
const rest =
    \\fn g(n: anytype) void {
    \\    _ = n;
    \\}
    \\fn made() !u8 {
    \\    return 1;
    \\}
    \\const S = struct {
    \\    count: usize,
    \\    open: bool,
    \\    list: List,
    \\    fn pop(s: *S) usize {
    \\        s.count -= 1;
    \\        return s.count;
    \\    }
    \\};
    \\const List = struct {
    \\    fn clear(_: *List) void {}
    \\};
    \\
;

/// Expects the action at the `«` and `»` in `marked`, a selection to extract or a name to inline, to make
/// `want`, `rest` after both.
fn expectMade(comptime which: enum { extract, inlined }, marked: []const u8, want: Want) !void {
    var workspace: Workspace = undefined;
    try workspace.init(t.allocator, t.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const from = std.mem.find(u8, marked, "«").?;
    const to = std.mem.find(u8, marked, "»").? - "«".len;
    const source = try std.mem.concat(a, u8, &.{ marked[0..from], marked[from + "«".len ..][0 .. to - from], marked[to + "«".len + "»".len ..], rest });
    const id = try workspace.file("/w/a.zig");
    try workspace.update(id, source);
    const made = switch (which) {
        .extract => try extract(&workspace, a, id, from, to),
        .inlined => try inlined(&workspace, a, id, from),
    };
    switch (want) {
        .none => try t.expectEqual(null, made),
        .refused => try t.expect(made.?.refused != null and made.?.edits.len == 0),
        .text => |text| {
            try t.expectEqual(null, made.?.refused);
            try t.expectEqualStrings(try std.mem.concat(a, u8, &.{ text, rest }), try action.applied(a, source, made.?.edits));
        },
    }
}

test "an expression is given a name before its statement" {
    try expectMade(.extract, "fn f(n: u8) u8 {\n    return g(«n + 1»);\n}\n", .{ .text = "fn f(n: u8) u8 {\n    const value = n + 1;\n    return g(value);\n}\n" });
    try expectMade(.extract, "fn f(s: *S) void {\n    if («s.count» == 0) return;\n}\n", .{ .text = "fn f(s: *S) void {\n    const count = s.count;\n    if (count == 0) return;\n}\n" });
    try expectMade(.extract, "fn f(value: u8) u8 {\n    return«(value)» + 1;\n}\n", .{ .text = "fn f(value: u8) u8 {\n    const value_2 = (value);\n    return value_2 + 1;\n}\n" });
    // Spaces around it, and a call with nothing before it.
    try expectMade(.extract, "fn f() !void {\n    const x =« try made()»;\n    _ = x + 1;\n}\n", .{ .text = "fn f() !void {\n    const value = try made();\n    const x = value;\n    _ = x + 1;\n}\n" });
}

test "what a name would change is not extracted" {
    // Evaluated on one path, or at each turn.
    try expectMade(.extract, "fn f(s: []u8, i: usize) bool {\n    return i < s.len and «s[i]» == 0;\n}\n", .refused);
    try expectMade(.extract, "fn f(s: *S) void {\n    while («s.count» != 0) s.pop();\n}\n", .refused);
    try expectMade(.extract, "fn f(s: *S) void {\n    if (s.open) g(«s.count»);\n}\n", .refused);
    // Something before it may change it, or it what is before it.
    try expectMade(.extract, "fn f(s: *S) u8 {\n    return s.pop() + «s.count»;\n}\n", .refused);
    try expectMade(.extract, "fn f(s: *S) u8 {\n    return s.count + «s.pop()»;\n}\n", .refused);
    // No type of its own, or a place and no value.
    try expectMade(.extract, "fn f() void {\n    g(«.{ .a = 1 }»);\n}\n", .refused);
    try expectMade(.extract, "fn f(n: u32) void {\n    g(«@intCast(n)»);\n}\n", .refused);
    try expectMade(.extract, "fn f(s: *S) void {\n    g(&«s.count»);\n}\n", .refused);
    try expectMade(.extract, "fn f(s: *S) void {\n    «s.list».clear();\n}\n", .refused);
    try expectMade(.extract, "fn f(s: *S) void {\n    «s.count» = 1;\n}\n", .refused);
    try expectMade(.extract, "fn f() usize {\n    return @sizeOf(@TypeOf(«g()»));\n}\n", .refused);
    // A call is not known at compile time once a name has its value.
    try expectMade(.extract, "fn f() void {\n    k(«h()»);\n}\nfn k(comptime n: u8) void {\n    _ = n;\n}\nfn h() u8 {\n    return 1;\n}\n", .refused);
}

test "what is no expression of a function's body is not offered" {
    try expectMade(.extract, "const x = «1 + 2»;\n", .none);
    try expectMade(.extract, "fn f(n: u8) u8 {\n    return n «+ 1»;\n}\n", .none);
    try expectMade(.extract, "fn f(n: u8) u8 {\n    «return n»;\n}\n", .none);
    try expectMade(.extract, "fn f(n: u8) u8 {\n    return«  »n;\n}\n", .none);
}

test "a constant is written where it is used" {
    const each = "fn f(n: u8) u8 {\n    return (n + 1) * (n + 1);\n}\n";
    try expectMade(.inlined, "fn f(n: u8) u8 {\n    const «»m = n + 1;\n    return m * m;\n}\n", .{ .text = each });
    try expectMade(.inlined, "fn f(n: u8) u8 {\n    const m = n + 1;\n    return «»m * m;\n}\n", .{ .text = each });
    try expectMade(.inlined, "fn f(n: u8) void {\n    const «»m: u16 = n;\n    g(m);\n}\n", .{ .text = "fn f(n: u8) void {\n    g(@as(u16, n));\n}\n" });
    // A type of several parts in parentheses, and none about a value that stands alone.
    const sets = "const A = error{A};\nconst B = error{B};\n";
    try expectMade(.inlined, sets ++ "fn f() void {\n    const «»E = A || B;\n    const e: E = error.A;\n    g(e);\n}\n", .{ .text = sets ++ "fn f() void {\n    const e: (A || B) = error.A;\n    g(e);\n}\n" });
    try expectMade(.inlined, "fn f(n: u8) void {\n    const «»m = n + 1;\n    const o: u8 = m;\n    g(o);\n}\n", .{ .text = "fn f(n: u8) void {\n    const o: u8 = n + 1;\n    g(o);\n}\n" });
    // Read or called, in the next statement alone.
    try expectMade(.inlined, "fn f(s: *S) void {\n    const «»m = s.pop();\n    g(m);\n}\n", .{ .text = "fn f(s: *S) void {\n    g(s.pop());\n}\n" });
}

test "a constant whose value may be another at its use is not inlined" {
    try expectMade(.inlined, "fn f(s: *S) void {\n    const «»m = s.count;\n    s.pop();\n    g(m);\n}\n", .refused);
    try expectMade(.inlined, "fn f(s: *S) void {\n    const «»m = s.pop();\n    g(m + m);\n}\n", .refused);
    try expectMade(.inlined, "fn f(s: *S) void {\n    const «»m = s.count;\n    while (m != 0) s.pop();\n}\n", .refused);
    try expectMade(.inlined, "fn f(n: u8) void {\n    const «»m = n + 1;\n    g(&m);\n}\n", .refused);
    try expectMade(.inlined, "fn f() void {\n    const «»m = @This();\n    const T = struct { x: ?*const m };\n    g(T{ .x = null });\n}\n", .refused);
    try expectMade(.inlined, "fn f() void {\n    const «»m = .{ .a = 1 };\n    g(m);\n}\n", .refused);
    try expectMade(.inlined, "fn f(n: u8) void {\n    var «»m = n;\n    m += 1;\n}\n", .none);
    try expectMade(.inlined, "const «»m = 1;\nfn f() u8 {\n    return m;\n}\n", .none);
}
