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
    /// The folder open, once `openAt` opened one.
    folder: ?Workspace.Folder,
    arena: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    root: []const u8,
    opened: Workspace.FileId,

    fn init(self: *Package, files: []const [2][]const u8) !void {
        self.folder = null;
        self.tmp = t.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.arena = .init(t.allocator);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        try self.tmp.dir.createDirPath(t.io, "src/deep");
        try self.tmp.dir.createDirPath(t.io, "zig-pkg/dep");
        try self.write("build.zig", "");
        try self.write("src/counter.zig", counter);
        for (files) |each| try self.write(each[0], each[1]);
        self.root = try self.tmp.dir.realPathFileAlloc(t.io, ".", a);
        try self.workspace.init(t.allocator, t.io);
        errdefer self.workspace.deinit();
        self.opened = try self.workspace.file(try std.Io.Dir.path.join(a, &.{ self.root, "src/counter.zig" }));
        try self.workspace.opened(self.opened, counter, 1);
    }

    fn deinit(self: *Package) void {
        if (self.folder) |*folder| self.workspace.closeFolder(folder);
        self.workspace.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    /// The session's one folder at `root`, or none.
    fn openAt(self: *Package, root: ?[]const u8) !void {
        if (self.folder) |*folder| self.workspace.closeFolder(folder);
        self.folder = null;
        const given = root orelse return;
        self.folder = .{ .root = "" };
        try self.workspace.openFolder(&self.folder.?, given);
    }

    fn write(self: *Package, path: []const u8, text: []const u8) !void {
        try self.tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = text });
    }

    /// Each reference to the declaration `spelling` first names in the opened file, as
    /// `file:line`, in name order, `?` after one no type establishes.
    fn uses(self: *Package, spelling: []const u8) ![]const u8 {
        return self.usesFrom("src/counter.zig", spelling);
    }

    fn id(self: *Package, path: []const u8) !Workspace.FileId {
        return self.workspace.file(try std.Io.Dir.path.join(self.arena.allocator(), &.{ self.root, path }));
    }

    /// The file at `path`, read, and where `text` first is in it.
    fn place(self: *Package, path: []const u8, text: []const u8) !struct { Workspace.FileId, usize } {
        const file = try self.id(path);
        try t.expect(try self.workspace.ensureRead(file));
        return .{ file, std.mem.find(u8, self.workspace.current(file).?.parse.source, text).? };
    }

    /// `uses` of what the first `spelling` in the file at `path` names; `unknown` where nothing
    /// says what that is.
    fn usesFrom(self: *Package, path: []const u8, spelling: []const u8) ![]const u8 {
        const a = self.arena.allocator();
        try self.workspace.begin();
        const from, const at = try self.place(path, spelling);
        const found = try self.workspace.references(a, from, at, false) orelse return "unknown";
        var lines: std.ArrayList([]const u8) = .empty;
        for ([_][]const Workspace.Location{ found.found, found.unsure }, [_][]const u8{ "", "?" }) |list, mark| for (list) |each| {
            const source = self.workspace.current(each.file).?.parse.source;
            try lines.append(a, try a.print("{s}:{d}{s}", .{ std.Io.Dir.path.basename(self.workspace.path(each.file)), std.zig.findLineColumn(source, each.start).line + 1, mark }));
        };
        std.mem.sort([]const u8, lines.items, {}, struct {
            fn less(_: void, left: []const u8, right: []const u8) bool {
                return std.mem.order(u8, left, right) == .lt;
            }
        }.less);
        return std.mem.join(a, " ", lines.items);
    }

    /// Why what the first `spelling` in the file at `path` names is not renamed; null where it is.
    fn refused(self: *Package, path: []const u8, spelling: []const u8) !?[]const u8 {
        try self.workspace.begin();
        const from, const at = try self.place(path, spelling);
        return switch ((try self.workspace.rename(self.arena.allocator(), from, at, "another")).?) {
            .refused => |why| why,
            .edits => null,
        };
    }

    /// The symbols `query` finds, each after its container's name; `nowhere` with nothing to search.
    fn named(self: *Package, query: []const u8, root: ?[]const u8) ![]const u8 {
        const a = self.arena.allocator();
        try self.workspace.begin();
        try self.openAt(root);
        const found = try self.workspace.symbols(a, query) orelse return "nowhere";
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

test "an import that only a file's tests use is read" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/user.zig", "const c = @import(\"counter.zig\");\ntest \"bump\" {\n    var x: c.Counter = .{};\n    x.bump();\n}\n" },
    });
    defer package.deinit();
    try t.expectEqualStrings("user.zig:4", try package.uses("bump"));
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
    try package.openAt(package.root);
    const renamed = (try package.workspace.rename(a, package.opened, at, "raise")).?;
    try t.expectEqual(@as(usize, 2), renamed.edits.len);
    try package.write("src/loose.zig", "pub fn f(x: anytype) void {\n    x.bump();\n}\n");
    try package.workspace.begin();
    const refused = (try package.workspace.rename(a, package.opened, at, "raise")).?.refused;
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
    try t.expectEqualStrings("bumpTwice test \"a bump\"", try package.named("user.bump", null));
    // What holds the container as well, to the file.
    try t.expectEqualStrings("Counter.bump", try package.named("counter.Counter.bump", null));
    try t.expectEqualStrings("", try package.named("user.Counter.bump", null));
    try t.expectEqualStrings("", try package.named("nothing", null));
    // No document open: the package at the session's root.
    package.workspace.close(package.opened);
    try t.expectEqualStrings("nowhere", try package.named("bump", null));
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
    try t.expectEqualStrings("twice:2 test \"bump\":1 loose:1?", try spelled(a, (try package.workspace.callers(a, package.opened, at)).?));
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
    try t.expectEqualStrings("start:1 all:2 inner:1", try spelled(a, (try package.workspace.callers(a, id, std.mem.find(u8, user, "first() u32").?)).?));
}

test "a member's name given to a builtin as a string is a place that may name it" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/user.zig", "const c = @import(\"counter.zig\");\npub fn f(x: *c.Counter, p: *u32) void {\n    @field(x, \"count\") = 1;\n    _ = @as(*c.Counter, @fieldParentPtr(\"count\", p));\n    _ = @hasField(c.Counter, \"count\");\n    say(\"count\");\n}\nfn say(_: []const u8) void {}\n" },
    });
    defer package.deinit();
    try t.expectEqualStrings("counter.zig:4 user.zig:3? user.zig:4? user.zig:5?", try package.uses("count"));
    try t.expect(std.mem.find(u8, (try package.refused("src/counter.zig", "count")).?, "user.zig:3") != null);
}

test "a quoted name is the name it quotes" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/user.zig", "const c = @import(\"counter.zig\");\npub fn f(x: *c.Counter) void {\n    x.@\"bump\"();\n}\npub const @\"void\" = 1;\n" },
        .{ "src/other.zig", "const user = @import(\"user.zig\");\nconst one = user.void;\n" },
    });
    defer package.deinit();
    try t.expectEqualStrings("user.zig:3", try package.uses("bump"));
    try t.expectEqualStrings("other.zig:2", try package.usesFrom("src/user.zig", "@\"void\""));
}

test "a place in a file that does not parse, and one whose name comes through such a file, may name the member" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/broken.zig", "pub const Alias = @import(\"counter.zig\").Counter;\nconst a = ;\n" },
        .{ "src/user.zig", "const Alias = @import(\"broken.zig\").Alias;\npub fn f(x: *Alias) void {\n    x.bump();\n}\n" },
        .{ "src/written.zig", "fn f(x: anytype) void {\n    x.bump(;\n}\n" },
    });
    defer package.deinit();
    try t.expectEqualStrings("user.zig:3? written.zig:2?", try package.uses("bump"));
    try t.expect(try package.refused("src/counter.zig", "bump") != null);
}

test "an enum's tag and the field of a union it tags are one name written twice" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/tag.zig", "pub const Tag = enum { one, two };\npub const Tagged = union(Tag) {\n    one: u32,\n    two,\n};\npub const Apart = union(enum) {\n    one,\n};\n" },
    });
    defer package.deinit();
    try t.expectEqualStrings("tag.zig:3?", try package.usesFrom("src/tag.zig", "one"));
    try t.expect(try package.refused("src/tag.zig", "one: u32") != null);
}

test "a member of a container that a build picks among others may be the other's" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/os.zig", "const tag = @import(\"builtin\").os.tag;\nconst Linux = struct {\n    pub fn start(_: *Linux) void {}\n};\nconst Darwin = struct {\n    pub fn start(_: *Darwin) void {}\n};\npub const Impl = switch (tag) {\n    .linux => Linux,\n    else => Darwin,\n};\npub fn go(x: *Impl) void {\n    x.start();\n}\n" },
    });
    defer package.deinit();
    try t.expectEqualStrings("os.zig:13?", try package.usesFrom("src/os.zig", "start"));
    try t.expect(try package.refused("src/os.zig", "start") != null);
}

test "the variable an assembly's output writes may be a local's use" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/user.zig", "pub fn f() u32 {\n    var got: u32 = 0;\n    asm volatile (\"\"\n        : [out] \"=r\" (got),\n    );\n    return got;\n}\n" },
    });
    defer package.deinit();
    try t.expectEqualStrings("user.zig:4? user.zig:6", try package.usesFrom("src/user.zig", "got"));
}

test "a ZON file's names are the fields of the type its import gives it" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/user.zig", "const c = @import(\"counter.zig\");\nconst set: c.Counter = @import(\"set.zon\");\nconst loose = @import(\"loose.zon\");\n" },
        .{ "src/set.zon", ".{ .count = 3 }\n" },
        .{ "src/loose.zon", ".{ .count = 3 }\n" },
    });
    defer package.deinit();
    try t.expectEqualStrings("counter.zig:4 set.zon:1?", try package.uses("count"));
}

test "a slice's own len is not a member of what it holds" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/list.zig", "pub const List = struct { len: u32 = 0 };\npub fn f(many: []List, one: *List) usize {\n    _ = @as([]List, many).len;\n    _ = @as(*const []List, &many).len;\n    _ = many.len;\n    return one.len;\n}\n" },
    });
    defer package.deinit();
    // A parameter written as a slice has no type until a build gives it one.
    try t.expectEqualStrings("list.zig:5? list.zig:6", try package.usesFrom("src/list.zig", "len"));
}

test "a name no type establishes has no answer, not an empty one" {
    var package: Package = undefined;
    try package.init(&.{.{ "src/user.zig", "pub fn f(x: anytype) void {\n    x.bump();\n}\n" }});
    defer package.deinit();
    try t.expectEqualStrings("unknown", try package.usesFrom("src/user.zig", "bump"));
}

test "a source file named build.zig is no package's root under a manifest" {
    var package: Package = undefined;
    const user = "const c = @import(\"../counter.zig\");\npub fn f(x: *c.Counter) void {\n    x.bump();\n}\n";
    try package.init(&.{
        .{ "build.zig.zon", ".{ .name = .p, .version = \"0.1.0\" }\n" },
        .{ "src/build.zig", "" },
        .{ "src/deep/build.zig", "" },
        .{ "src/deep/user.zig", user },
        .{ "user.zig", "const c = @import(\"src/counter.zig\");\npub fn f(x: *c.Counter) void {\n    x.bump();\n}\n" },
    });
    defer package.deinit();
    try t.expectEqualStrings("user.zig:3 user.zig:3", try package.uses("bump"));
}

test "a package under the session's root that depends on the declaration's by path is read, and no other" {
    var package: Package = undefined;
    try package.init(&.{.{ "src/build.zig.zon", ".{ .name = .src, .version = \"0.1.0\" }\n" }});
    defer package.deinit();
    try package.tmp.dir.deleteFile(t.io, "build.zig");
    const user = "pub fn f(x: @import(\"src\").Counter) void {\n    x.bump();\n}\n";
    inline for (.{ "user", "further", "apart" }, .{ "../src", "../user", "../elsewhere" }) |name, path| {
        try package.tmp.dir.createDirPath(t.io, name);
        try package.write(name ++ "/build.zig.zon", ".{ .name = ." ++ name ++ ", .dependencies = .{ .it = .{ .path = \"" ++ path ++ "\" } } }\n");
        try package.write(name ++ "/" ++ name ++ ".zig", user);
    }
    // Asked with no root, the package is all there is.
    try t.expectEqualStrings("", try package.uses("bump"));
    try package.openAt(package.root);
    try t.expectEqualStrings("further.zig:2? user.zig:2?", try package.uses("bump"));
    try t.expect(try package.refused("src/counter.zig", "bump") != null);
}

test "with no session root, only the package asked from is changed" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/build.zig.zon", ".{ .name = .src, .version = \"0.1.0\" }\n" },
        .{ "src/user.zig", "const outside = @import(\"../outside.zig\");\nconst x = outside.name;\n" },
        .{ "outside.zig", "pub const name = 1;\n" },
    });
    defer package.deinit();
    try package.tmp.dir.deleteFile(t.io, "build.zig");
    try t.expect(std.mem.endsWith(u8, (try package.refused("src/user.zig", "name")).?, "outside the project"));
}

test "a file linked into the package is a file of it" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // A link there needs a privilege.
    var package: Package = undefined;
    try package.init(&.{.{ "real.txt", "const c = @import(\"counter.zig\");\npub fn f(x: *c.Counter) void {\n    x.bump();\n}\n" }});
    defer package.deinit();
    try package.tmp.dir.symLink(t.io, "../real.txt", "src/linked.zig", .{});
    try package.tmp.dir.symLink(t.io, "nothing.txt", "src/dangling.zig", .{});
    try t.expectEqualStrings("linked.zig:3", try package.uses("bump"));
}

test "an open document another program wrote is read from disk, unless it holds edits not saved" {
    var package: Package = undefined;
    try package.init(&.{});
    defer package.deinit();
    try t.expectEqualStrings("counter.zig:4", try package.uses("count"));
    try package.write("src/counter.zig", "// A line more.\n" ++ counter);
    try t.expectEqualStrings("counter.zig:5", try package.uses("count"));
    // The editor's edits are still counted in the text it holds.
    try t.expectEqualStrings(counter, package.workspace.textGiven(package.opened).?);
    try package.workspace.give(package.opened, "// Two.\n// Lines more.\n" ++ counter, 2);
    try package.write("src/counter.zig", counter);
    try t.expectEqualStrings("counter.zig:6", try package.uses("count"));
}

test "a build read again gives every file its module anew, a dependency's among them" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/user.zig", "pub const part = @import(\"part.zig\");\n" },
        .{ "src/part.zig", "const first = @import(\"first\");\nconst second = @import(\"second\");\npub const a = first.one;\npub const b = second.two;\n" },
        .{ "src/first.zig", "pub const one = 1;\n" },
        .{ "src/second.zig", "pub const two = 2;\n" },
        .{ "zig-pkg/dep/root.zig", "pub const inner = @import(\"inner.zig\");\n" },
        .{ "zig-pkg/dep/inner.zig", "const first = @import(\"first\");\npub const c = first.one;\n" },
    });
    defer package.deinit();
    const a = package.arena.allocator();
    const workspace = &package.workspace;
    const root = struct {
        fn of(in: *Package, path: []const u8) !@FieldType(Workspace.Module, "root") {
            return try in.workspace.names.intern(in.workspace.path(try in.id(path)));
        }
    }.of;
    // The dependency's files are read before any build names it.
    const inner, const one_in_inner = try package.place("zig-pkg/dep/inner.zig", "one");
    _ = try package.place("zig-pkg/dep/root.zig", "inner");
    try workspace.configure(&.{
        .{ .root = try root(&package, "src/user.zig"), .imports = &.{.{ .name = "first", .module = 1 }} },
        .{ .root = try root(&package, "src/first.zig"), .imports = &.{} },
    });
    try workspace.indexProject(package.root);
    const part, const one = try package.place("src/part.zig", "one");
    const two = (try package.place("src/part.zig", "two"))[1];
    try t.expectEqual(try package.id("src/first.zig"), (try workspace.definition(a, part, one)).?.file);
    try t.expect(try workspace.definition(a, part, two) == null);
    // `build.zig` names another module and a dependency, and the table's places move.
    try workspace.configure(&.{
        .{ .root = try root(&package, "src/first.zig"), .imports = &.{} },
        .{ .root = try root(&package, "src/second.zig"), .imports = &.{} },
        .{ .root = try root(&package, "zig-pkg/dep/root.zig"), .imports = &.{.{ .name = "first", .module = 0 }} },
        .{ .root = try root(&package, "src/user.zig"), .imports = &.{ .{ .name = "first", .module = 0 }, .{ .name = "second", .module = 1 } } },
    });
    try workspace.indexProject(package.root);
    try t.expectEqual(try package.id("src/first.zig"), (try workspace.definition(a, part, one)).?.file);
    try t.expectEqual(try package.id("src/second.zig"), (try workspace.definition(a, part, two)).?.file);
    try t.expectEqual(try package.id("src/first.zig"), (try workspace.definition(a, inner, one_in_inner)).?.file);
}

test "a file that is the root of a library and of its tests reaches what the tests import, whichever the build names last" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/root.zig", "test {\n    _ = @import(\"checks\").one;\n}\n" },
        .{ "src/checks.zig", "pub const one = 1;\n" },
    });
    defer package.deinit();
    const a = package.arena.allocator();
    const workspace = &package.workspace;
    const root = try workspace.names.intern(workspace.path(try package.id("src/root.zig")));
    const checks = try workspace.names.intern(workspace.path(try package.id("src/checks.zig")));
    const library: Workspace.Module = .{ .root = root, .imports = &.{} };
    const tests: Workspace.Module = .{ .root = root, .imports = &.{.{ .name = "checks", .module = 2 }} };
    for ([_][3]Workspace.Module{
        .{ library, tests, .{ .root = checks, .imports = &.{} } },
        .{ tests, library, .{ .root = checks, .imports = &.{} } },
    }) |modules| {
        try workspace.configure(&modules);
        try workspace.indexProject(package.root);
        const from, const one = try package.place("src/root.zig", "one");
        try t.expectEqual(try package.id("src/checks.zig"), (try workspace.definition(a, from, one)).?.file);
    }
}

test "a file read before anything imports it reaches its module's imports once something does, and so do those it imports" {
    var package: Package = undefined;
    try package.init(&.{
        .{ "src/main.zig", "pub const none = 0;\n" },
        .{ "src/dep.zig", "pub const one = 1;\n" },
        .{ "src/new.zig", "const dep = @import(\"dep\");\nconst deeper = @import(\"deep/er.zig\");\npub const y = dep.one;\n" },
        .{ "src/deep/er.zig", "const dep = @import(\"dep\");\npub const z = dep.one;\n" },
    });
    defer package.deinit();
    const a = package.arena.allocator();
    const workspace = &package.workspace;
    const names = &workspace.names;
    try workspace.configure(&.{
        .{ .root = try names.intern(workspace.path(try package.id("src/main.zig"))), .imports = &.{.{ .name = "dep", .module = 1 }} },
        .{ .root = try names.intern(workspace.path(try package.id("src/dep.zig"))), .imports = &.{} },
    });
    try workspace.indexProject(package.root);
    const deeper, const one_in_deeper = try package.place("src/deep/er.zig", "one");
    const new, const one = try package.place("src/new.zig", "one");
    try t.expect(try workspace.definition(a, new, one) == null);
    try workspace.update(try package.id("src/main.zig"), "pub const new = @import(\"new.zig\");\n");
    const dep = try package.id("src/dep.zig");
    try t.expectEqual(dep, (try workspace.definition(a, new, one)).?.file);
    try t.expectEqual(dep, (try workspace.definition(a, deeper, one_in_deeper)).?.file);
}

test "a save over what another program wrote is the document's text again" {
    var package: Package = undefined;
    try package.init(&.{});
    defer package.deinit();
    try package.write("src/counter.zig", "// A line more.\n" ++ counter);
    try t.expectEqualStrings("counter.zig:5", try package.uses("count"));
    try package.write("src/counter.zig", counter);
    try package.workspace.savedAs(package.opened);
    try t.expectEqualStrings("counter.zig:4", try package.uses("count"));
}

test "a save another program wrote over before it was told of is read as the file is" {
    var package: Package = undefined;
    try package.init(&.{});
    defer package.deinit();
    const edited = counter ++ "pub const more  = 1;\n";
    const formatted = counter ++ "pub const more = 1;\n";
    try package.workspace.give(package.opened, edited, 2);
    try package.write("src/counter.zig", formatted);
    try package.workspace.savedAs(package.opened);
    try package.workspace.begin();
    try t.expectEqualStrings(formatted, package.workspace.current(package.opened).?.parse.source);
    try t.expect(package.workspace.apart(package.opened));
    try t.expectEqualStrings(edited, package.workspace.textGiven(package.opened).?);
}

test "a document holds edits only while its text is not the disk's, as it is opened and at each question" {
    var package: Package = undefined;
    try package.init(&.{});
    defer package.deinit();
    const record = package.workspace.record(package.opened);
    try t.expect(!record.edited);
    // Another program wrote the file, and the editor loaded it again.
    const longer = "// A line more.\n" ++ counter;
    try package.write("src/counter.zig", longer);
    try package.workspace.give(package.opened, longer, 2);
    try t.expect(record.edited);
    try package.workspace.begin();
    try t.expect(!record.edited);
    // Opened with a text the disk does not hold: an editor that kept it from its last session.
    package.workspace.close(package.opened);
    try package.workspace.opened(package.opened, counter, 1);
    try t.expect(record.edited);
}

test "a document whose text cannot be taken has none to answer from, not the one before" {
    var package: Package = undefined;
    try package.init(&.{});
    defer package.deinit();
    const untaken = "const @\"\\q\" = 1;\n";
    try t.expectError(error.InvalidIdentifier, package.workspace.give(package.opened, untaken, 2));
    try package.workspace.begin();
    try t.expect(!try package.workspace.ensureRead(package.opened));
    // Its next edit is counted in it all the same.
    try t.expectEqualStrings(untaken, package.workspace.textGiven(package.opened).?);
    try package.workspace.give(package.opened, counter, 3);
    try t.expectEqualStrings("counter.zig:4", try package.uses("count"));
}

test "a file another program wrote so that it cannot be taken is read again once it can" {
    var package: Package = undefined;
    try package.init(&.{});
    defer package.deinit();
    try package.write("src/counter.zig", "const @\"\\q\" = 1;\n");
    try package.workspace.begin();
    try t.expect(!try package.workspace.ensureRead(package.opened));
    try t.expectEqualStrings(counter, package.workspace.textGiven(package.opened).?);
    try package.write("src/counter.zig", "// A line more.\n" ++ counter);
    try t.expectEqualStrings("counter.zig:5", try package.uses("count"));
}

test "a call through another name of a function is a call of it" {
    var package: Package = undefined;
    const user = "const raise = @import(\"counter.zig\").Counter.bump;\nfn f(x: anytype) void {\n    raise(x);\n}\n";
    try package.init(&.{.{ "src/user.zig", user }});
    defer package.deinit();
    const a = package.arena.allocator();
    try package.workspace.begin();
    const from, const at = try package.place("src/user.zig", "raise(x)");
    try t.expectEqualStrings("bump", (try package.workspace.callable(a, from, at)).?.name);
    try t.expectEqualStrings("f:1", try spelled(a, (try package.workspace.callers(a, package.opened, std.mem.find(u8, counter, "bump").?)).?));
}

/// Each as `name:calls`, `?` after one no type establishes.
fn spelled(a: std.mem.Allocator, calls: Workspace.Calling) ![]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for ([_][]const Workspace.Calls{ calls.found, calls.unsure }, [_][]const u8{ "", "?" }) |list, mark| for (list) |each|
        try out.append(a, try a.print("{s}:{d}{s}", .{ each.item.name, each.at.len, mark }));
    return std.mem.join(a, " ", out.items);
}
