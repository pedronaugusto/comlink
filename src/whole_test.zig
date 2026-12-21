//! A question about a whole package (references, rename) is answered over the whole package as it
//! is on disk: every file of it, though the editor opened one and no build named the rest, and
//! each file's text as it is now, though it changed since it was read.
const std = @import("std");
const Workspace = @import("Workspace.zig");
const t = std.testing;

const counter =
    \\pub const Counter = struct {
    \\    count: u32 = 0,
    \\    pub fn bump(self: *Counter) void {
    \\        self.count += 1;
    \\    }
    \\};
    \\
;

/// A package on disk, and a workspace whose editor has opened its `src/counter.zig` alone.
const Package = struct {
    workspace: Workspace,
    arena: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    root: []const u8,
    opened: Workspace.FileId,

    fn init(self: *Package, files: []const [2][]const u8) !void {
        self.tmp = t.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = .init(t.allocator);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        try self.tmp.dir.createDirPath(t.io, "src/deep");
        try self.write("build.zig", "");
        try self.write("src/counter.zig", counter);
        for (files) |each| try self.write(each[0], each[1]);
        self.root = try self.tmp.dir.realPathFileAlloc(t.io, ".", a);
        try self.workspace.init(t.allocator, t.io);
        errdefer self.workspace.deinit();
        self.opened = try self.workspace.file(try std.Io.Dir.path.join(a, &.{ self.root, "src/counter.zig" }));
        try self.workspace.update(self.opened, counter);
        self.workspace.record(self.opened).version = 1;
    }

    fn deinit(self: *Package) void {
        self.workspace.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn write(self: *Package, path: []const u8, text: []const u8) !void {
        try self.tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = text });
    }

    /// Each reference to the declaration `spelling` first names in the opened file, as
    /// `file:line`, in name order, `?` after one no type establishes.
    fn uses(self: *Package, spelling: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        try self.workspace.begin();
        const found = try self.workspace.references(a, self.opened, std.mem.find(u8, counter, spelling).?, false);
        const lines = try a.alloc([]const u8, found.len);
        for (lines, found) |*line, each| {
            const source = self.workspace.current(each.file).?.parse.source;
            line.* = try a.print("{s}:{d}{s}", .{ std.Io.Dir.path.basename(self.workspace.path(each.file)), std.zig.findLineColumn(source, each.start).line + 1, if (each.unsure) "?" else "" });
        }
        std.mem.sort([]const u8, lines, {}, struct {
            fn less(_: void, left: []const u8, right: []const u8) bool {
                return std.mem.order(u8, left, right) == .lt;
            }
        }.less);
        return std.mem.join(a, " ", lines);
    }

    /// The symbols `query` finds, each after its container's name.
    fn named(self: *Package, query: []const u8, root: ?[]const u8) ![]const u8 {
        const a = self.arena.allocator();
        try self.workspace.begin();
        const found = try self.workspace.symbols(a, query, root);
        const out = try a.alloc([]const u8, found.len);
        for (out, found) |*text, each| text.* = if (each.container) |container| try std.mem.concat(a, u8, &.{ container, ".", each.name }) else each.name;
        return std.mem.join(a, " ", out);
    }
};

test "references are found in every file of the package, though the editor opened one and no build named the rest" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/user.zig", "const c = @import(\"counter.zig\");\npub fn f(x: *c.Counter) void {\n    x.bump();\n}\n" },
        .{ "src/deep/other.zig", "const Counter = @import(\"../counter.zig\").Counter;\npub fn g(x: *Counter) void {\n    x.bump();\n}\n" },
    });
    defer package.deinit();
    try t.expectEqualStrings("other.zig:3 user.zig:3", try package.uses("bump"));
}

test "a file whose tests use an import still reads what it imports" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/user.zig", "const c = @import(\"counter.zig\");\npub fn f(x: *c.Counter) void {\n    x.bump();\n}\ntest \"bump\" {\n    var x: c.Counter = .{};\n    x.bump();\n}\n" },
    });
    defer package.deinit();
    try t.expectEqualStrings("user.zig:3 user.zig:7", try package.uses("bump"));
}

test "a file written, changed or deleted on disk since the last question is read as it is now" {
    var package: Package = undefined;
    const user = "const c = @import(\"counter.zig\");\npub fn f(x: *c.Counter) void {\n    x.bump();\n}\n";
    try package.init(&.{.{ "src/user.zig", user }});
    defer package.deinit();
    try t.expectEqualStrings("user.zig:3", try package.uses("bump"));
    try package.write("src/user.zig", "// A line more.\n" ++ user);
    try package.write("src/later.zig", user);
    try t.expectEqualStrings("later.zig:3 user.zig:4", try package.uses("bump"));
    try package.tmp.dir.deleteFile(t.io, "src/user.zig");
    try t.expectEqualStrings("later.zig:3", try package.uses("bump"));
}

test "a place that spells a member where no type says what it names is given, marked, and only for a member" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/user.zig", "pub fn f(x: anytype) void {\n    x.bump();\n    _ = x.self;\n}\n" },
    });
    defer package.deinit();
    try t.expectEqualStrings("user.zig:2?", try package.uses("bump"));
    // `self` is a parameter, which no member access names.
    try t.expectEqualStrings("counter.zig:4", try package.uses("self"));
}

test "a rename reaches every file of the package, and is refused where a use could be left behind" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/user.zig", "const c = @import(\"counter.zig\");\npub fn f(x: *c.Counter) void {\n    x.bump();\n}\n" },
    });
    defer package.deinit();
    const a = package.arena.allocator();
    const at = std.mem.find(u8, counter, "bump").?;
    try package.workspace.begin();
    const renamed = (try package.workspace.rename(a, package.opened, at, "raise", package.root)).?;
    try t.expectEqual(@as(usize, 2), renamed.edits.len);
    try package.write("src/loose.zig", "pub fn f(x: anytype) void {\n    x.bump();\n}\n");
    try package.workspace.begin();
    const refused = (try package.workspace.rename(a, package.opened, at, "raise", package.root)).?.refused;
    try t.expect(std.mem.find(u8, refused, "loose.zig:2:7") != null);
}

test "a file of the package that cannot be read refuses the question, and says which" {
    var package: Package = undefined;
    // More bytes than comlink reads of a file: there, and not read.
    try package.init(&.{});
    defer package.deinit();
    const huge = try package.tmp.dir.createFile(t.io, "src/huge.zig", .{});
    defer huge.close(t.io);
    try huge.setLength(t.io, Workspace.max_file + 1);
    try t.expectError(error.PackageFileNotRead, package.uses("bump"));
    try t.expect(std.mem.endsWith(u8, package.workspace.names.get(package.workspace.missed.?), "huge.zig"));
}

test "a symbol is found by a part of its name in every file of the package, the names equal to it first, and by its container" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/user.zig", "pub fn bumpTwice() void {}\nconst Other = struct {\n    fn bump() void {}\n};\ntest \"a bump\" {}\n" },
    });
    defer package.deinit();
    try t.expectEqualStrings("Counter.bump Other.bump bumpTwice test \"a bump\"", try package.named("BUMP", null));
    try t.expectEqualStrings("Other.bump", try package.named("other.bump", null));
    try t.expectEqualStrings("bumpTwice", try package.named("user.bump", null));
    try t.expectEqualStrings("", try package.named("nothing", null));
    // No document open: the package at the session's root.
    package.workspace.record(package.opened).version = null;
    try t.expectEqualStrings("", try package.named("bump", null));
    try t.expectEqualStrings("Counter.bump Other.bump bumpTwice test \"a bump\"", try package.named("bump", package.root));
}

test "a function's callers are what its calls are written in, whatever file, and one no type establishes is apart" {
    var package: Package = undefined;
    try package.init(&.{
        .{
            "src/user.zig",
            \\const c = @import("counter.zig");
            \\fn twice(x: *c.Counter) void {
            \\    x.bump();
            \\    x.bump();
            \\}
            \\fn passes() void {
            \\    take(c.Counter.bump);
            \\}
            \\fn take(f: anytype) void {
            \\    _ = f;
            \\}
            \\fn loose(x: anytype) void {
            \\    x.bump();
            \\}
            \\test "bump" {
            \\    var x: c.Counter = .{};
            \\    x.bump();
            \\}
            \\
        },
    });
    defer package.deinit();
    const a = package.arena.allocator();
    try package.workspace.begin();
    const at = std.mem.find(u8, counter, "bump").?;
    try t.expectEqualStrings("bump", (try package.workspace.callable(a, package.opened, at)).?.name);
    try t.expect(try package.workspace.callable(a, package.opened, std.mem.find(u8, counter, "count").?) == null);
    try t.expectEqualStrings("twice:2 test \"bump\":1 loose:1?", try spelled(a, try package.workspace.callers(a, package.opened, at)));
}

test "a function's callees are what the calls in it name, and a call no type establishes is where it is written" {
    var package: Package = undefined;
    const user =
        \\const c = @import("counter.zig");
        \\const start = first();
        \\fn first() u32 {
        \\    return 1;
        \\}
        \\fn all(x: *c.Counter, y: anytype) void {
        \\    _ = first() + first();
        \\    x.bump();
        \\    y.gone();
        \\    const Local = struct {
        \\        fn inner() void {
        \\            _ = first();
        \\        }
        \\    };
        \\    Local.inner();
        \\}
        \\
    ;
    try package.init(&.{.{ "src/user.zig", user }});
    defer package.deinit();
    const a = package.arena.allocator();
    try package.workspace.begin();
    const id = try package.workspace.file(try std.Io.Dir.path.join(a, &.{ package.root, "src/user.zig" }));
    try t.expectEqualStrings("first:2 bump:1 inner:1 gone:1?", try spelled(a, try package.workspace.callees(a, id, std.mem.find(u8, user, "all").?)));
    // A call in no function is the declaration's whose value it is.
    try t.expectEqualStrings("start:1 all:2 inner:1", try spelled(a, try package.workspace.callers(a, id, std.mem.find(u8, user, "first() u32").?)));
}

/// Each as `name:calls`, `?` after one no type establishes.
fn spelled(a: std.mem.Allocator, calls: []const Workspace.Calls) ![]const u8 {
    const out = try a.alloc([]const u8, calls.len);
    for (out, calls) |*text, each| text.* = try a.print("{s}:{d}{s}", .{ each.item.name, each.at.len, if (each.unsure) "?" else "" });
    return std.mem.join(a, " ", out);
}
