//! A file's imports: the one a name declared nowhere may be missing, and the order they are written in.
const std = @import("std");
const glint = @import("glint");
const Workspace = @import("Workspace.zig");
const action = @import("action.zig");
const Ast = std.zig.Ast;

/// The most imports offered for one name.
pub const max_offered = 8;

/// The imports that would declare the name at byte `at` of `id`, which nothing in scope does: a module
/// of that name, a file of that name, and the public declarations of that name in files `id` may
/// import, those written shortest first. A file may be imported where it is in the directory of the
/// module's root, or under `id`'s own where no build said what module that is, and no other module
/// has it. None where something else in the file is called that, which the import would clash with.
pub fn missing(workspace: *Workspace, a: std.mem.Allocator, id: Workspace.FileId, at: usize) (Workspace.PackageError || Workspace.ViewError || glint.Typed.Error)![]const action.Action {
    const text = try a.dupe(u8, workspace.current(id).?.parse.source);
    const spelled = spelled: {
        const tree = &workspace.current(id).?.parse.tree;
        const token = Workspace.tokenAt(tree, at) orelse return &.{};
        if (tree.tokenTag(token) != .identifier) return &.{};
        break :spelled try a.dupe(u8, tree.tokenSlice(token));
    };
    const name = try a.dupe(u8, try Workspace.identifierText(a, spelled));
    // A package too large, or with a file not to be read, offers what is read of it.
    workspace.readPackage(a, id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        error.PackageTooLarge, error.RootTooLarge, error.PackageFileNotRead => {},
        else => |other| return other,
    };
    // The text the edits are counted in is the one asked about.
    const now = workspace.current(id) orelse return &.{};
    if (!std.mem.eql(u8, now.parse.source, text)) return &.{};
    {
        var reading: Workspace.Reading = undefined;
        try workspace.readDocument(&reading, a, id);
        defer reading.end();
        for (reading.model().declarations) |declared| if (declared.kind != .field and std.mem.eql(u8, declared.name, name)) return &.{};
    }
    var written: std.ArrayList([]const u8) = .empty;
    const own = workspace.record(id).module;
    for ([_][]const u8{ "std", "builtin", "root" }) |each| if (std.mem.eql(u8, each, name)) try written.append(a, try a.print("@import(\"{s}\")", .{each}));
    if (own) |module| for (workspace.modules[module].imports) |binding| {
        const called = try a.dupe(u8, binding.name);
        std.mem.replaceScalar(u8, called, '-', '_');
        if (std.mem.eql(u8, called, name)) try written.append(a, try a.print("@import(\"{s}\")", .{binding.name}));
    };
    const whole = written.items.len;
    var files = workspace.paths.valueIterator();
    while (files.next()) |each| {
        if (!std.mem.eql(u8, std.Io.Dir.path.stem(workspace.path(each.*)), name)) continue;
        const spelling = try importable(workspace, a, id, each.*) orelse continue;
        if (std.mem.endsWith(u8, spelling, ".zig")) try written.append(a, try a.print("@import(\"{s}\")", .{spelling}));
    }
    for (try declaring(workspace, a, name)) |each| {
        const spelling = try importable(workspace, a, id, each) orelse continue;
        try written.append(a, try a.print("@import(\"{s}\").{s}", .{ spelling, spelled }));
    }
    std.mem.sort([]const u8, written.items[whole..], {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return left.len < right.len or (left.len == right.len and std.mem.order(u8, left, right) == .lt);
        }
    }.less);
    const offered = written.items[0..@min(written.items.len, max_offered)];
    const out = try a.alloc(action.Action, offered.len);
    for (out, offered) |*to, value| to.* = .{
        .title = try a.print("Add `const {s} = {s};`", .{ spelled, value }),
        .kind = .quickfix,
        .edits = try a.dupe(action.Edit, &.{try added(a, &workspace.current(id).?.parse.tree, spelled, value)}),
        .preferred = offered.len == 1,
    };
    return out;
}

/// What `from` spells `target` as in an `@import`: a module's name for its root, a path from its own
/// directory for a file of its module; null for one it cannot import.
fn importable(workspace: *Workspace, a: std.mem.Allocator, from: Workspace.FileId, target: Workspace.FileId) std.mem.Allocator.Error!?[]const u8 {
    if (std.meta.eql(from, target)) return null;
    const path = workspace.path(target);
    const module = workspace.record(from).module;
    if (module) |own| for (workspace.modules[own].imports) |binding| {
        const root = workspace.modules[binding.module].root orelse continue;
        if (std.mem.eql(u8, workspace.names.get(root), path)) return binding.name;
    };
    if (workspace.current(target) == null or !std.mem.endsWith(u8, path, ".zig")) return null;
    if (workspace.record(target).module) |other| if (module != other) return null;
    const root = if (module) |own| workspace.names.get(workspace.modules[own].root orelse return null) else workspace.path(from);
    if (!Workspace.within(std.Io.Dir.path.dirname(root) orelse return null, path)) return null;
    return try relative(a, std.Io.Dir.path.dirname(workspace.path(from)) orelse return null, path);
}

/// `path` from `directory` on, both canonical, as an `@import` spells it: with `/` everywhere.
fn relative(a: std.mem.Allocator, directory: []const u8, path: []const u8) std.mem.Allocator.Error![]const u8 {
    var below = std.mem.tokenizeAny(u8, path, separators);
    var above = std.mem.tokenizeAny(u8, directory, separators);
    var out: std.ArrayList(u8) = .empty;
    while (above.peek()) |part| {
        if (!std.mem.eql(u8, part, below.peek() orelse break)) break;
        _ = above.next();
        _ = below.next();
    }
    while (above.next()) |_| try out.appendSlice(a, "../");
    while (below.next()) |part| {
        try out.appendSlice(a, part);
        if (below.peek() != null) try out.append(a, '/');
    }
    return out.items;
}

const separators = if (std.Io.Dir.path.sep == '\\') "\\/" else "/";

/// The files that declare `name` publicly, at their top. The index gives the files that spell it, and
/// each is read once.
fn declaring(workspace: *Workspace, a: std.mem.Allocator, name: []const u8) (std.mem.Allocator.Error || std.Io.Cancelable)![]const Workspace.FileId {
    var spelling: std.array_hash_map.Auto(Workspace.FileId, void) = .empty;
    for (workspace.spotsOf(name)) |spot| try spelling.put(a, workspace.paths.get(spot.path) orelse continue, {});
    var out: std.ArrayList(Workspace.FileId) = .empty;
    for (spelling.keys()) |id| {
        try workspace.io.checkCancel();
        const generation = workspace.current(id) orelse continue;
        const tree = &generation.parse.tree;
        if (tree.mode == .zig and tree.errors.len == 0 and try declares(a, tree, name)) try out.append(a, id);
    }
    return out.items;
}

/// Whether `tree`'s file declares `name` publicly, at its top.
fn declares(a: std.mem.Allocator, tree: *const Ast, name: []const u8) std.mem.Allocator.Error!bool {
    for (tree.rootDecls()) |node| {
        var buffer: [1]Ast.Node.Index = undefined;
        const visible, const token = if (tree.fullVarDecl(node)) |variable|
            .{ variable.visib_token != null, variable.ast.mut_token + 1 }
        else if (tree.fullFnProto(&buffer, node)) |function|
            .{ function.visib_token != null, function.name_token orelse continue }
        else
            continue;
        if (!visible) continue;
        const declared = Workspace.identifierText(a, tree.tokenSlice(token)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidIdentifier => continue, // It names nothing.
        };
        if (std.mem.eql(u8, declared, name)) return true;
    }
    return false;
}

/// `const name = value;` as a line of its own: among the first imports, before the first one that is
/// ordered after it; in a file with none, before the first declaration and what is said of it.
fn added(a: std.mem.Allocator, tree: *const Ast, name: []const u8, value: []const u8) std.mem.Allocator.Error!action.Edit {
    const source = tree.source;
    const line = try a.print("const {s} = {s};\n", .{ name, value });
    const runs = try runsOf(a, tree);
    if (runs.len != 0) {
        const quote = std.mem.findScalar(u8, value, '"').? + 1;
        const wanted: Import = .{ .start = 0, .end = 0, .path = value[quote..std.mem.findScalarPos(u8, value, quote, '"').?] };
        const last = runs[0][runs[0].len - 1];
        const before = for (runs[0]) |each| {
            if (Import.less({}, wanted, each)) break each.start;
        } else null;
        if (before) |at| return .{ .start = at, .end = at, .text = line };
        return .{ .start = last.end, .end = last.end, .text = try a.print("\nconst {s} = {s};", .{ name, value }) };
    }
    const decls = tree.rootDecls();
    if (decls.len == 0) return .{ .start = @intCast(source.len), .end = @intCast(source.len), .text = line }; // safe: a source is under 4 GiB
    var at = action.lineStart(source, tree.tokenStart(tree.firstToken(decls[0])));
    while (at > 0) {
        const above = action.lineStart(source, at - 1);
        const said = std.mem.trimStart(u8, source[above..at], " \t");
        if (!std.mem.startsWith(u8, said, "//") or std.mem.startsWith(u8, said, "//!")) break;
        at = above;
    }
    return .{ .start = @intCast(at), .end = @intCast(at), .text = try std.mem.concat(a, u8, &.{ line, "\n" }) }; // safe: a source is under 4 GiB
}

/// An import written on lines of its own: bytes `start` to `end`, its doc comment and a comment
/// after it with it, no line break; and what it imports.
const Import = struct {
    start: u32,
    end: u32,
    path: []const u8,

    /// `std`, then the modules, then the files, each by name, as letters of either case.
    fn less(_: void, left: Import, right: Import) bool {
        if (left.rank() != right.rank()) return left.rank() < right.rank();
        return switch (std.ascii.orderIgnoreCase(left.path, right.path)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.order(u8, left.path, right.path) == .lt,
        };
    }

    fn rank(import: Import) u2 {
        if (std.mem.eql(u8, import.path, "std")) return 0;
        return if (std.mem.endsWith(u8, import.path, ".zig") or std.mem.endsWith(u8, import.path, ".zon")) 2 else 1;
    }
};

/// The runs of imports at the top of `tree`'s file, each on the line after the one before.
fn runsOf(a: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error![]const []const Import {
    var runs: std.ArrayList([]const Import) = .empty;
    if (tree.mode != .zig or tree.errors.len != 0) return runs.items;
    var run: std.ArrayList(Import) = .empty;
    for (tree.rootDecls()) |node| {
        const import = importOf(tree, node);
        const follows = if (import) |each| run.items.len != 0 and follows: {
            const between = tree.source[run.items[run.items.len - 1].end..each.start];
            break :follows std.mem.eql(u8, between, "\n") or std.mem.eql(u8, between, "\r\n");
        } else false;
        if (!follows and run.items.len != 0) try runs.append(a, try run.toOwnedSlice(a));
        if (import) |each| try run.append(a, each);
    }
    if (run.items.len != 0) try runs.append(a, run.items);
    return runs.items;
}

/// The import the declaration `node` is, or of a member of one (`@import("a.zig").B`).
fn importOf(tree: *const Ast, node: Ast.Node.Index) ?Import {
    const declared = tree.fullVarDecl(node) orelse return null;
    if (tree.tokenTag(declared.ast.mut_token) != .keyword_const) return null;
    var value = declared.ast.init_node.unwrap() orelse return null;
    while (tree.nodeTag(value) == .field_access) value = tree.nodeData(value).node_and_token[0];
    var buffer: [2]Ast.Node.Index = undefined;
    const given = tree.builtinCallParams(&buffer, value) orelse return null;
    if (given.len != 1 or tree.nodeTag(given[0]) != .string_literal or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(value)), "@import")) return null;
    const path = tree.tokenSlice(tree.nodeMainToken(given[0]));
    const semicolon = tree.lastToken(node) + 1;
    if (tree.tokenTag(semicolon) != .semicolon) return null;
    var first = tree.firstToken(node);
    while (first > 0 and tree.tokenTag(first - 1) == .doc_comment) first -= 1;
    const start = tree.tokenStart(first);
    if (action.lineStart(tree.source, start) != start) return null;
    const end = action.afterLine(tree.source, tree.tokenStart(semicolon) + 1) orelse return null;
    return .{ .start = start, .end = @intCast(end), .path = path[1 .. path.len - 1] }; // safe: a source is under 4 GiB
}

/// The edits that put each run of imports in order: `std`, the modules, the files. Their order says
/// nothing to the compiler, and a comment on a line of its own or an empty line ends a run, so
/// what someone grouped stays so. None for a file in order.
pub fn ordered(a: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error![]const action.Edit {
    var out: std.ArrayList(action.Edit) = .empty;
    for (try runsOf(a, tree)) |run| {
        if (std.sort.isSorted(Import, run, {}, Import.less)) continue;
        const sorted = try a.dupe(Import, run);
        std.mem.sort(Import, sorted, {}, Import.less);
        var text: std.ArrayList(u8) = .empty;
        for (sorted, 0..) |import, index| {
            if (index != 0) try text.append(a, '\n');
            try text.appendSlice(a, tree.source[import.start..import.end]);
        }
        try out.append(a, .{ .start = run[0].start, .end = run[run.len - 1].end, .text = text.items });
    }
    return out.items;
}

const t = std.testing;

fn expectOrdered(text: [:0]const u8, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tree = try Ast.parse(a, text, .{ .mode = .zig });
    defer tree.deinit(a);
    try t.expectEqualStrings(expected, try action.applied(a, text, try ordered(a, &tree)));
}

test "each run of imports is ordered by what it imports, its comments with it" {
    try expectOrdered(
        \\//! A file.
        \\const b = @import("b.zig"); // Of b.
        \\const glint = @import("glint");
        \\/// The other.
        \\pub const A = @import("A.zig").A;
        \\const std = @import("std");
        \\
        \\const y = @import("y.zig");
        \\// Apart.
        \\const x = @import("x.zig");
        \\const Ast = std.zig.Ast;
        \\
    ,
        \\//! A file.
        \\const std = @import("std");
        \\const glint = @import("glint");
        \\/// The other.
        \\pub const A = @import("A.zig").A;
        \\const b = @import("b.zig"); // Of b.
        \\
        \\const y = @import("y.zig");
        \\// Apart.
        \\const x = @import("x.zig");
        \\const Ast = std.zig.Ast;
        \\
    );
    try expectOrdered("const b = @import(\"b\"); const a = @import(\"a\");\n", "const b = @import(\"b\"); const a = @import(\"a\");\n");
}

test "a file's path is spelled from the importer's directory" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("b.zig", try relative(a, "/w/src", "/w/src/b.zig"));
    try t.expectEqualStrings("deep/b.zig", try relative(a, "/w/src", "/w/src/deep/b.zig"));
    try t.expectEqualStrings("../../b.zig", try relative(a, "/w/src/one/two", "/w/src/b.zig"));
    try t.expectEqualStrings("../srcs/b.zig", try relative(a, "/w/src", "/w/srcs/b.zig"));
}

test "a name declared nowhere is offered as the module, the file or the public declaration it may be" {
    var workspace: Workspace = undefined;
    try workspace.init(t.allocator, t.io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "//! Said.\n\n/// Of f.\nfn f() void {\n    _ = Point;\n    _ = shape;\n    _ = std;\n    _ = hidden;\n    const taken = 1;\n    _ = taken;\n}\nfn g() void {\n    _ = taken;\n}\n";
    const id = try workspace.file("/w/a.zig");
    try workspace.update(id, text);
    try workspace.update(try workspace.file("/w/shape.zig"), "pub const Point = struct {};\nconst hidden = 1;\n");
    try workspace.update(try workspace.file("/w/in/taken.zig"), "pub fn Point() void {}\n");
    // Not beneath the file: nothing says a module holds both.
    try workspace.update(try workspace.file("/v/shape.zig"), "pub const Point = 1;\n");
    for ([_]struct { []const u8, []const []const u8 }{
        .{ "Point", &.{ "const Point = @import(\"shape.zig\").Point;", "const Point = @import(\"in/taken.zig\").Point;" } },
        .{ "shape", &.{"const shape = @import(\"shape.zig\");"} },
        .{ "std", &.{"const std = @import(\"std\");"} },
        .{ "hidden", &.{} },
        // A local elsewhere in the file would shadow it.
        .{ "taken;\n}\n", &.{} },
    }) |case| {
        const at, const lines = case;
        const found = try missing(&workspace, a, id, if (lines.len == 0) std.mem.findLast(u8, text, at).? else std.mem.find(u8, text, at).?);
        try t.expectEqual(lines.len, found.len);
        for (lines, found) |line, each| try t.expectEqualStrings(
            try std.mem.concat(a, u8, &.{ "//! Said.\n\n", line, "\n\n/// Of f.\n" }),
            (try action.applied(a, text, each.edits))[0 .. "//! Said.\n\n".len + line.len + "\n\n/// Of f.\n".len],
        );
    }
}

test "an import is added where the ones there are ordered" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "const std = @import(\"std\");\nconst b = @import(\"b.zig\");\n\nconst x = 1;\n";
    var tree = try Ast.parse(a, text, .{ .mode = .zig });
    defer tree.deinit(a);
    for ([_]struct { []const u8, []const u8, []const u8 }{
        .{ "a", "@import(\"a.zig\")", "const std = @import(\"std\");\nconst a = @import(\"a.zig\");\nconst b = @import(\"b.zig\");\n\nconst x = 1;\n" },
        .{ "C", "@import(\"c.zig\").C", "const std = @import(\"std\");\nconst b = @import(\"b.zig\");\nconst C = @import(\"c.zig\").C;\n\nconst x = 1;\n" },
    }) |case| {
        const name, const value, const expected = case;
        try t.expectEqualStrings(expected, try action.applied(a, text, &.{try added(a, &tree, name, value)}));
    }
}
