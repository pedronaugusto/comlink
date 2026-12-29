//! Completion over texts as an editor holds them while a name is written: a member access with
//! no member yet, a name half written, an enum literal, a name in scope, an `@import`'s string.
const std = @import("std");
const Workspace = @import("Workspace.zig");
const t = std.testing;

const shapes =
    \\const b = @import("b.zig");
    \\
    \\const Point = struct {
    \\    x: i32,
    \\    y: i32,
    \\
    \\    /// Both coordinates added.
    \\    pub fn sum(p: Point) i32 {
    \\        return p.x + p.y;
    \\    }
    \\    pub const origin: Point = .{ .x = 0, .y = 0 };
    \\};
    \\
    \\const Color = enum { red, green };
    \\
    \\fn use(p: Point, count: u32) i32 {
    \\    const first = count;
    \\    const second = HOLE
    \\    const third = first;
    \\    _ = third;
    \\    return second;
    \\}
    \\
;

const other =
    \\pub const shown = 1;
    \\const hidden = 2;
    \\pub fn call() void {}
    \\
;

/// `shapes` with `fill` where `HOLE` is, and the cursor's offset there, past `fill`.
fn written(a: std.mem.Allocator, fill: []const u8, ending: []const u8) !struct { []const u8, usize } {
    const hole = std.mem.find(u8, shapes, "HOLE").?;
    const text = try std.mem.concat(a, u8, &.{ shapes[0..hole], fill, ending, shapes[hole + "HOLE".len ..] });
    return .{ text, hole + fill.len };
}

fn labels(a: std.mem.Allocator, offered: Workspace.Completions) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (offered.items, 0..) |item, index| {
        if (index != 0) try out.append(a, ' ');
        try out.appendSlice(a, item.label);
    }
    return out.items;
}

const Fixture = struct {
    workspace: Workspace,
    arena: std.heap.ArenaAllocator,
    id: Workspace.FileId,

    fn init(self: *Fixture, text: []const u8) !void {
        try self.workspace.init(t.allocator, t.io);
        errdefer self.workspace.deinit();
        self.arena = .init(t.allocator);
        self.id = try self.workspace.file("/w/a.zig");
        try self.workspace.update(self.id, text);
        try self.workspace.update(try self.workspace.file("/w/b.zig"), other);
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.workspace.deinit();
    }

    fn offered(self: *Fixture, at: usize) ![]const u8 {
        const a = self.arena.allocator();
        return labels(a, (try self.workspace.completion(a, self.id, at)).?);
    }
};

test "a member access with no member yet offers the value's fields and functions, by the type its source writes" {
    const a = t.allocator;
    const text, const at = try written(a, "p.", "");
    defer a.free(text);
    var fixture: Fixture = undefined;
    try fixture.init(text);
    defer fixture.deinit();
    const found = (try fixture.workspace.completion(fixture.arena.allocator(), fixture.id, at)).?;
    try t.expectEqualStrings("x y sum", try labels(fixture.arena.allocator(), found));
    try t.expect(found.written);
    try t.expectEqual(at, found.start);
    try t.expectEqual(at, found.end);
    const sum = found.items[2];
    try t.expectEqual(Workspace.Completion.Kind.function, sum.kind);
    try t.expectEqualStrings("pub fn sum(p: Point) i32", sum.detail.?);
    try t.expectEqualStrings("Both coordinates added.", sum.documentation.?);
    try t.expectEqual(Workspace.Completion.Kind.field, found.items[0].kind);
}

test "the brackets an editor closed itself leave a statement that lacks its semicolon readable" {
    const a = t.allocator;
    for ([_][2][]const u8{ .{ "use(p.", ")" }, .{ "use(.{p.", "})" } }) |around| {
        const text, const at = try written(a, around[0], around[1]);
        defer a.free(text);
        var fixture: Fixture = undefined;
        try fixture.init(text);
        defer fixture.deinit();
        try t.expectEqualStrings("x y sum", try fixture.offered(at));
    }
}

test "a name half written is replaced whole, and a type offers its declarations, not its fields" {
    const a = t.allocator;
    const text, const at = try written(a, "Point.ori", "");
    defer a.free(text);
    var fixture: Fixture = undefined;
    try fixture.init(text);
    defer fixture.deinit();
    const found = (try fixture.workspace.completion(fixture.arena.allocator(), fixture.id, at - 1)).?;
    try t.expectEqualStrings("sum origin", try labels(fixture.arena.allocator(), found));
    try t.expectEqual(at - 3, found.start);
    try t.expectEqual(at, found.end);
}

test "an enum's tags are its type's members" {
    const a = t.allocator;
    const text, const at = try written(a, "Color.", ";");
    defer a.free(text);
    var fixture: Fixture = undefined;
    try fixture.init(text);
    defer fixture.deinit();
    const found = (try fixture.workspace.completion(fixture.arena.allocator(), fixture.id, at)).?;
    try t.expectEqualStrings("red green", try labels(fixture.arena.allocator(), found));
    try t.expectEqual(Workspace.Completion.Kind.enum_member, found.items[0].kind);
}

test "an enum literal of a variable that writes its type offers that type's tags, with no compiled types" {
    const text = "const Color = enum { red, green };\nvar held: Color = .;\n";
    var fixture: Fixture = undefined;
    try fixture.init(text);
    defer fixture.deinit();
    try t.expectEqualStrings("red green", try fixture.offered(text.len - ";\n".len));
}

test "another file's members are its public ones" {
    const a = t.allocator;
    const text, const at = try written(a, "b.", "");
    defer a.free(text);
    var fixture: Fixture = undefined;
    try fixture.init(text);
    defer fixture.deinit();
    try t.expectEqualStrings("shown call", try fixture.offered(at));
}

test "a name in a block offers what is declared before it, outward to the file's" {
    const a = t.allocator;
    const text, const at = try written(a, "", "");
    defer a.free(text);
    var fixture: Fixture = undefined;
    try fixture.init(text);
    defer fixture.deinit();
    // Not `second`, whose own declaration this is, nor `third`, written after it.
    try t.expectEqualStrings("first p count b Point Color use", try fixture.offered(at));
    const found = (try fixture.workspace.completion(fixture.arena.allocator(), fixture.id, at)).?;
    const kinds = [_]Workspace.Completion.Kind{ .constant, .variable, .variable, .module, .type, .type, .function };
    for (found.items, kinds) |item, kind| try t.expectEqual(kind, item.kind);
}

test "an @import's string offers the files beside it" {
    const text = "const b = @import(\"\");\n";
    var fixture: Fixture = undefined;
    try fixture.init(text);
    defer fixture.deinit();
    const at = std.mem.find(u8, text, "\"\"").? + 1;
    const found = (try fixture.workspace.completion(fixture.arena.allocator(), fixture.id, at)).?;
    try t.expectEqualStrings("b.zig", try labels(fixture.arena.allocator(), found));
    try t.expectEqual(Workspace.Completion.Kind.file, found.items[0].kind);
    try t.expectEqual(at, found.start);
}

test "a name may be one of the language's words, a member none, and a builtin is told by its `@`" {
    const a = t.allocator;
    for ([_]struct { []const u8, Workspace.Completions.Words, bool, usize }{
        .{ "fir", .everywhere, false, 3 },
        .{ "p.", .none, false, 0 },
        .{ "@", .builtins, false, 1 },
        .{ "@int", .builtins, false, 4 },
        .{ "1 + @as", .builtins, true, 3 },
    }) |case| {
        const fill, const kind, const called, const length = case;
        const text, const at = try written(a, fill, if (called) "(i32, 1);" else ";");
        defer a.free(text);
        var fixture: Fixture = undefined;
        try fixture.init(text);
        defer fixture.deinit();
        const found = (try fixture.workspace.completion(fixture.arena.allocator(), fixture.id, at)).?;
        try t.expectEqual(kind, found.words);
        try t.expectEqual(called, found.called);
        try t.expectEqual(at - length, found.start);
        try t.expectEqual(at, found.end);
    }
}

test "a function is offered with its parameters' names, a method on a value without the value's" {
    const a = t.allocator;
    for ([_]struct { []const u8, []const u8, []const []const u8 }{
        .{ "p.", "sum", &.{} },
        .{ "Point.", "sum", &.{"p"} },
        .{ "", "use", &.{ "p", "count" } },
    }) |case| {
        const fill, const name, const parameters = case;
        const text, const at = try written(a, fill, "");
        defer a.free(text);
        var fixture: Fixture = undefined;
        try fixture.init(text);
        defer fixture.deinit();
        const found = (try fixture.workspace.completion(fixture.arena.allocator(), fixture.id, at)).?;
        const item = for (found.items) |item| {
            if (std.mem.eql(u8, item.label, name)) break item;
        } else return error.NotOffered;
        try t.expectEqual(parameters.len, item.parameters.?.len);
        for (parameters, item.parameters.?) |wanted, given| try t.expectEqualStrings(wanted, given);
    }
}

test "hovering a builtin says what its language reference does, or how many arguments it takes" {
    var fixture: Fixture = undefined;
    try fixture.init("const x = @alignCast(y);\n");
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const found = (try fixture.workspace.hover(a, fixture.id, 12)).?;
    try t.expectEqualStrings("```zig\n@alignCast\n```\n\nTakes 1 argument.", found.text);
    try t.expectEqual(10, found.start);
    try t.expectEqual(20, found.end);
}
