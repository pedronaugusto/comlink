//! Rename: every place that names the declaration takes the new name, across files, member
//! accesses and literals' members among them; and a rename that could leave a use behind, or
//! write code Zig refuses, is refused with why.
const std = @import("std");
const Workspace = @import("Workspace.zig");
const t = std.testing;

const b_text =
    \\pub const Counter = struct {
    \\    count: u32 = 0,
    \\
    \\    pub fn bump(self: *Counter) void {
    \\        self.count += 1;
    \\    }
    \\};
    \\
    \\pub const Mode = enum { slow, fast };
    \\
    \\pub fn run(mode: Mode, counter: Counter) void {
    \\    _ = .{ mode, counter };
    \\}
    \\
;

/// Struct and enum literals at places glint types with no compile: a literal that writes its
/// type, and a call's arguments (by the parameters' written types).
const a_text =
    \\const b = @import("b.zig");
    \\
    \\pub fn main() void {
    \\    var counter: b.Counter = .{};
    \\    counter.bump();
    \\    const total = counter.count;
    \\    b.run(.slow, b.Counter{ .count = total });
    \\    b.run(.fast, .{ .count = 2 });
    \\}
    \\
;

const Fixture = struct {
    workspace: Workspace,
    /// The project, at `/w`.
    folder: Workspace.Folder,
    arena: std.heap.ArenaAllocator,
    a: Workspace.FileId,
    b: Workspace.FileId,

    fn init(self: *Fixture) !void {
        try self.workspace.init(t.allocator, t.io);
        errdefer self.workspace.deinit();
        try self.workspace.openFolder(&self.folder, "/w");
        self.arena = .init(t.allocator);
        self.b = try self.workspace.file("/w/b.zig");
        self.a = try self.workspace.file("/w/a.zig");
        try self.workspace.update(self.b, b_text);
        try self.workspace.update(self.a, a_text);
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.workspace.deinit();
    }

    /// The project at `root` in place of the one there was.
    fn movedTo(self: *Fixture, root: []const u8) !void {
        self.workspace.closeFolder(&self.folder);
        try self.workspace.openFolder(&self.folder, root);
    }

    /// Renames the name at the first `needle` of `id`'s text (at `skip` bytes into it) to
    /// `new_name`, in a project at `/w`.
    fn rename(self: *Fixture, id: Workspace.FileId, needle: []const u8, skip: usize, new_name: []const u8) !Workspace.Renamed {
        const text = self.workspace.current(id).?.parse.source;
        const at = std.mem.find(u8, text, needle).? + skip;
        return (try self.workspace.rename(self.arena.allocator(), id, at, new_name)).?;
    }

    /// `id`'s text with the edits that fall in it made.
    fn applied(self: *Fixture, renamed: Workspace.Renamed, id: Workspace.FileId, new_name: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(a, self.workspace.current(id).?.parse.source);
        var starts: std.ArrayList(Workspace.Location) = .empty;
        for (renamed.edits) |edit| if (std.meta.eql(edit.file, id)) try starts.append(a, edit);
        // From the last edit back, so each one's offsets still hold.
        std.mem.sort(Workspace.Location, starts.items, {}, struct {
            fn later(_: void, left: Workspace.Location, right: Workspace.Location) bool {
                return left.start > right.start;
            }
        }.later);
        for (starts.items) |edit| try text.replaceRange(a, edit.start, edit.end - edit.start, new_name);
        return text.items;
    }

    /// A third file of the project, `/w/c.zig`.
    fn c(self: *Fixture) !Workspace.FileId {
        return self.workspace.file("/w/c.zig");
    }

    /// `rest` after the path of the project's file `name` as the workspace keeps it, which a
    /// message names: `/w/c.zig` here, `\\w\\c.zig` on Windows.
    fn kept(self: *Fixture, name: []const u8, rest: []const u8) ![]const u8 {
        const id = (try self.workspace.find(try self.arena.allocator().print("/w/{s}", .{name}))) orelse return error.TestUnexpectedResult;
        return self.arena.allocator().print("{s}{s}", .{ self.workspace.path(id), rest });
    }

    fn refused(self: *Fixture, id: Workspace.FileId, needle: []const u8, skip: usize, new_name: []const u8, why: []const u8) !void {
        const renamed = try self.rename(id, needle, skip, new_name);
        switch (renamed) {
            .refused => |reason| if (std.mem.find(u8, reason, why) == null) {
                std.debug.print("refused for \"{s}\", not \"{s}\"\n", .{ reason, why });
                return error.TestUnexpectedResult;
            },
            .edits => return error.TestUnexpectedResult,
        }
    }
};

test "a field renamed is renamed at its declaration, its member accesses and the struct literals that set it, across files" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const renamed = try fixture.rename(fixture.b, "count", 0, "tally");
    try t.expectEqualStrings(
        \\pub const Counter = struct {
        \\    tally: u32 = 0,
        \\
        \\    pub fn bump(self: *Counter) void {
        \\        self.tally += 1;
        \\    }
        \\};
        \\
        \\pub const Mode = enum { slow, fast };
        \\
        \\pub fn run(mode: Mode, counter: Counter) void {
        \\    _ = .{ mode, counter };
        \\}
        \\
    , try fixture.applied(renamed, fixture.b, "tally"));
    try t.expectEqualStrings(
        \\const b = @import("b.zig");
        \\
        \\pub fn main() void {
        \\    var counter: b.Counter = .{};
        \\    counter.bump();
        \\    const total = counter.tally;
        \\    b.run(.slow, b.Counter{ .tally = total });
        \\    b.run(.fast, .{ .tally = 2 });
        \\}
        \\
    , try fixture.applied(renamed, fixture.a, "tally"));
    // From the struct literal's field, the same rename.
    const from_literal = try fixture.rename(fixture.a, ".count = 2", 1, "tally");
    try t.expectEqual(renamed.edits.len, from_literal.edits.len);
    try t.expectEqual(@as(usize, 5), renamed.edits.len);
}

test "an enum's tag renamed is renamed where an enum literal names it, by the type of its place" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const renamed = try fixture.rename(fixture.b, "slow", 0, "careful");
    try t.expectEqual(@as(usize, 2), renamed.edits.len);
    const a_after = try fixture.applied(renamed, fixture.a, "careful");
    try t.expect(std.mem.find(u8, a_after, "b.run(.careful, b.Counter") != null);
    try t.expect(std.mem.find(u8, try fixture.applied(renamed, fixture.b, "careful"), "enum { careful, fast }") != null);
}

test "references find a struct literal's field and an enum literal, by the type of their place" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const count = (try fixture.workspace.references(a, fixture.b, std.mem.find(u8, b_text, "count").?, false)).?.found;
    var in_literal = false;
    for (count) |each| in_literal = in_literal or (std.meta.eql(each.file, fixture.a) and each.start == std.mem.find(u8, a_text, ".count = 2").? + 1);
    try t.expect(in_literal);
    const slow = (try fixture.workspace.references(a, fixture.b, std.mem.find(u8, b_text, "slow").?, false)).?.found;
    try t.expectEqual(@as(usize, 1), slow.len);
    try t.expectEqual(std.mem.find(u8, a_text, ".slow").? + 1, slow[0].start);
}

test "a name Zig takes as no declaration's name is refused" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.refused(fixture.b, "count", 0, "u8", "no name Zig takes");
    try fixture.refused(fixture.b, "count", 0, "1x", "no name Zig takes");
    try fixture.refused(fixture.b, "count", 0, "fn", "no name Zig takes");
    try fixture.refused(fixture.b, "count", 0, "_", "no name Zig takes");
}

test "a rename onto a name its scope has, or that a scope holding it or held by it has, is refused" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    // A member of the same container.
    try fixture.refused(fixture.b, "count", 0, "bump", "would collide with the `bump` declared at line 4");
    // A local of the same block, then the file's own declaration the block's scope is in.
    try fixture.refused(fixture.a, "total", 0, "counter", "line 4");
    try fixture.refused(fixture.a, "total", 0, "b", "line 1");
    // A file's declaration onto a local of a function it holds.
    try fixture.refused(fixture.a, "const b", 6, "total", "line 6");
    // A field is no name a scope sees: a local of that name stays as it is.
    const renamed = try fixture.rename(fixture.b, "count", 0, "self");
    try t.expectEqual(@as(usize, 5), renamed.edits.len);
}

test "a declaration outside the project is refused" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const at = std.mem.find(u8, b_text, "count").?;
    try fixture.movedTo("/elsewhere");
    const renamed = (try fixture.workspace.rename(a, fixture.b, at, "tally")).?;
    try t.expect(std.mem.find(u8, renamed.refused, "outside the project") != null);
    const asked = (try fixture.workspace.renaming(a, fixture.b, at)).?;
    try t.expect(asked == .refused);
    try fixture.movedTo("/w");
    const allowed = (try fixture.workspace.renaming(a, fixture.a, std.mem.find(u8, a_text, "counter.count").? + 9)).?;
    try t.expectEqual([2]u32{ @intCast(std.mem.find(u8, a_text, "counter.count").? + 8), @intCast(std.mem.find(u8, a_text, "counter.count").? + 13) }, allowed.name);
}

test "a project's root spelled otherwise than its files' paths holds them: a rename there is no rename outside it" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const a = fixture.arena.allocator();
    const at = std.mem.find(u8, b_text, "count").?;
    for ([_][]const u8{ "/w/", "/w/.", "/w/./", "/x/../w" }) |root| {
        try fixture.movedTo(root);
        switch ((try fixture.workspace.rename(a, fixture.b, at, "tally")).?) {
            .edits => |edits| try t.expectEqual(@as(usize, 5), edits.len),
            .refused => |why| {
                std.debug.print("{s}: refused for \"{s}\"\n", .{ root, why });
                return error.TestUnexpectedResult;
            },
        }
        try t.expect((try fixture.workspace.renaming(a, fixture.b, at)).? == .name);
    }
}

test "a file that spells the name and does not parse refuses the rename" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.workspace.update(try fixture.c(), "const b = @import(\"b.zig\");\nconst x = count +;\n");
    try fixture.refused(fixture.b, "count", 0, "tally", try fixture.kept("c.zig", " does not parse"));
}

test "a member spelled where no type says what it names refuses a member's rename, and no local's" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.workspace.update(try fixture.c(), "pub fn read(holder: anytype) u32 {\n    return holder.count + holder.total;\n}\n");
    try fixture.refused(fixture.b, "count", 0, "tally", try fixture.kept("c.zig", ":2:19 spells `count`"));
    const renamed = try fixture.rename(fixture.a, "total", 0, "sum");
    try t.expectEqual(@as(usize, 2), renamed.edits.len);
    for (renamed.edits) |edit| try t.expect(std.meta.eql(edit.file, fixture.a));
}

test "a struct literal of a variable that writes its type is renamed with its field, with no compiled types" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const c = try fixture.c();
    try fixture.workspace.update(c, "const b = @import(\"b.zig\");\nvar held: b.Counter = .{ .count = 3 };\n");
    const renamed = try fixture.rename(fixture.b, "count", 0, "tally");
    try t.expectEqualStrings("const b = @import(\"b.zig\");\nvar held: b.Counter = .{ .tally = 3 };\n", try fixture.applied(renamed, c, "tally"));
}

test "a struct literal at a place no type is known for, an array's element, refuses its field's rename" {
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.workspace.update(try fixture.c(), "const b = @import(\"b.zig\");\nvar held: [1]b.Counter = .{.{ .count = 3 }};\n");
    try fixture.refused(fixture.b, "count", 0, "tally", try fixture.kept("c.zig", ":2:32 spells `count`"));
}
