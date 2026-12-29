//! The package's compile against a real Zig: a package that declares the step glint names, and
//! ones that never heard of it, compiled as the session starts and after a save, their binaries
//! read into the workspace's types; and one of a package's tests built and run.
const std = @import("std");
const glint = @import("glint");
const compiling = @import("compiling.zig");
const Workspace = @import("Workspace.zig");
const hints = @import("hints.zig");
const testing = @import("testing.zig");
const test_paths = @import("test_paths");

const build_text =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const object = b.addObject(.{
    \\        .name = "shapes",
    \\        .root_module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = .Debug }),
    \\        .use_llvm = false,
    \\        .use_lld = false,
    \\    });
    \\    const roots = b.step("compiled-roots", "Compile the roots glint reads types from");
    \\    roots.dependOn(&b.addInstallFileWithDir(object.getEmittedBin(), .prefix, "compiled-roots/shapes.o").step);
    \\}
    \\
;

// `inner`'s type is no source's: only the instance `Box(Point)` gives it, so its `sum` is the
// compilation's to find.
const root_text =
    \\pub const Point = struct {
    \\    x: i32,
    \\    y: i32,
    \\
    \\    /// Both coordinates added.
    \\    pub fn sum(p: Point) i32 {
    \\        return p.x + p.y;
    \\    }
    \\};
    \\
    \\pub fn Box(comptime T: type) type {
    \\    return struct {
    \\        item: T,
    \\
    \\        pub fn get(self: @This()) T {
    \\            return self.item;
    \\        }
    \\    };
    \\}
    \\
    \\export fn total() i32 {
    \\    const boxed: Box(Point) = .{ .item = .{ .x = 1, .y = 2 } };
    \\    const inner = boxed.get();
    \\    return inner.sum();
    \\}
    \\
    \\pub const Line = struct { len: u32 };
    \\
    \\export fn measure(first: u32) usize {
    \\    var lines: [2]Line = .{ .{ .len = first }, .{ .len = 2 } };
    \\    lines[0].len += 1;
    \\    const some: []Line = lines[0..first];
    \\    return lines.len + some.len + some[0].len;
    \\}
    \\
;

const Sink = struct {
    queue: *std.Io.Queue(compiling.Update),
    io: std.Io,

    pub fn update(sink: Sink, given: compiling.Update) void {
        sink.queue.putOne(sink.io, given) catch |err| {
            given.discard();
            if (err == error.Canceled) sink.io.recancel();
        };
    }
};

/// The session, whose end ends any wait for its next build: a session that ends fails the test
/// (what the build wrote logged by the session) rather than hangs it.
fn session(gpa: std.mem.Allocator, io: std.Io, options: compiling.Options, saves: *std.Io.Queue(compiling.Saved), sink: Sink) anyerror!void {
    defer sink.queue.close(io);
    return compiling.run(gpa, io, options, saves, sink);
}

/// The environment the tests' builds take: this one, with the global cache of the build that
/// compiled the test, where Zig's build runner already is. One the environment names may hold
/// none, and compiling it takes minutes on a hosted runner, past `build_deadline`.
fn buildEnviron(gpa: std.mem.Allocator, io: std.Io) !std.process.Environ.Map {
    try needHostZig(io);
    const global_cache = try std.Io.Dir.cwd().realPathFileAlloc(io, test_paths.global_cache, gpa);
    defer gpa.free(global_cache);
    var environ = try std.testing.environ.createMap(gpa);
    errdefer environ.deinit();
    try environ.put("ZIG_GLOBAL_CACHE_DIR", global_cache);
    return environ;
}

/// Skips a test that runs the Zig which built the tests, with its global cache, where neither is
/// there: a run inside a virtual machine (FreeBSD under KVM, riscv64 under QEMU) reaches no host
/// path, and the host's Zig would not run there.
pub fn needHostZig(io: std.Io) !void {
    std.Io.Dir.cwd().access(io, test_paths.zig, .{}) catch return error.SkipZigTest;
    std.Io.Dir.cwd().access(io, test_paths.global_cache, .{}) catch return error.SkipZigTest;
}

/// How long one build may take: a cold cache builds the build runner first.
const build_deadline: std.Io.Duration = .fromSeconds(100);

/// Ends the waits for builds once a build has taken past `build_deadline`.
const Deadline = struct {
    queue: *std.Io.Queue(compiling.Update),
    passed: bool = false,

    fn run(deadline: *Deadline, io: std.Io) std.Io.Cancelable!void {
        try io.sleep(build_deadline, .awake);
        deadline.passed = true;
        deadline.queue.close(io);
    }
};

/// What the next build gives, past its start, within `build_deadline`.
fn nextBuilt(queue: *std.Io.Queue(compiling.Update), io: std.Io) !compiling.Built {
    var deadline: Deadline = .{ .queue = queue };
    var timing = try io.concurrent(Deadline.run, .{ &deadline, io });
    defer timing.cancel(io) catch {};
    while (true) switch (queue.getOne(io) catch |err| switch (err) {
        error.Closed => return if (deadline.passed) error.BuildPastDeadline else error.BuildSessionEnded,
        error.Canceled => return error.Canceled,
    }) {
        .started => {},
        .built => |built| return built,
        .failed => return error.BuildSaidNothing,
    };
}

test "a member only a type function's instance types is found from the compiled roots, and a save is compiled again" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = build_text });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/root.zig", .data = root_text });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const source = try std.Io.Dir.path.join(gpa, &.{ root, "src", "root.zig" });
    defer gpa.free(source);
    const cache = try std.Io.Dir.path.join(gpa, &.{ root, "cache" });
    defer gpa.free(cache);
    var environ = try buildEnviron(gpa, io);
    defer environ.deinit();

    var storage: [8]compiling.Update = undefined;
    var queue: std.Io.Queue(compiling.Update) = .init(&storage);
    var slot: [1]compiling.Saved = undefined;
    var saves: std.Io.Queue(compiling.Saved) = .init(&slot);
    // `--verbose` names each command the build runs, so a build that fails names, in the
    // session's log, the last one it reached.
    const argv: []const []const u8 = &.{ test_paths.zig, "build", "--verbose" };
    const options: compiling.Options = .{ .argv = argv, .root = root, .cache = cache, .environ = &environ };
    var task = try io.concurrent(session, .{ gpa, io, options, &saves, Sink{ .queue = &queue, .io = io } });
    var ended = false;
    defer {
        if (!ended) task.cancel(io) catch {};
        var rest: [8]compiling.Update = undefined;
        const taken = queue.getUncancelable(io, &rest, 0) catch 0;
        for (rest[0..taken]) |update| update.discard();
    }
    const first = try nextBuilt(&queue, io);
    defer first.discard();
    // The build configured into the session's own cache, whatever `ZIG_LOCAL_CACHE_DIR` names.
    var configurations = try tmp.dir.openDir(io, "cache/c", .{ .iterate = true });
    defer configurations.close(io);
    var each = configurations.iterate();
    try std.testing.expect(try each.next(io) != null);

    var workspace: Workspace = undefined;
    try workspace.init(gpa, io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var folder: Workspace.Folder = undefined;
    try workspace.openFolder(&folder, root);
    defer workspace.closeFolder(&folder);
    const id = try workspace.file(source);
    try workspace.update(id, root_text);
    const use = std.mem.find(u8, root_text, "inner.sum").? + "inner.".len;
    const inner = std.mem.find(u8, root_text, "inner.sum").?;

    // Without the compilation: no source writes `inner`'s type, so neither `sum` nor its type.
    try std.testing.expect(try workspace.definition(a, id, use) == null);
    try std.testing.expect(std.mem.find(u8, (try workspace.hover(a, id, inner)).?.text, "Point") == null);

    // With it: `Point.sum`, the compilation's, not a written type.
    folder.compiled = first.compilation.?.roots;
    const found = (try workspace.definition(a, id, use)).?;
    try std.testing.expectEqual(std.mem.find(u8, root_text, "sum(").?, found.start);
    try std.testing.expect(!found.written);
    const shown = (try workspace.hover(a, id, inner)).?;
    try std.testing.expect(std.mem.find(u8, shown.text, "```zig\nconst inner = boxed.get()\n```") != null);
    try std.testing.expect(std.mem.find(u8, shown.text, "Point`") != null);
    try std.testing.expect(!shown.written);
    // `sum`'s own hover: its first line and its doc comment.
    const declared = (try workspace.hover(a, id, std.mem.find(u8, root_text, "sum(").?)).?;
    try std.testing.expect(std.mem.find(u8, declared.text, "```zig\npub fn sum(p: Point) i32\n```") != null);
    try std.testing.expect(std.mem.endsWith(u8, declared.text, "\n\nBoth coordinates added."));

    // An array's own `len` and a slice's are no use of the `len` of what they hold; an element's is.
    const len = (try workspace.references(a, id, std.mem.find(u8, root_text, "len: u32").?, false)).?;
    const own = [_]usize{ std.mem.find(u8, root_text, "lines.len").? + "lines.".len, std.mem.find(u8, root_text, "some.len").? + "some.".len };
    for ([_][]const Workspace.Location{ len.found, len.unsure }) |places| for (places) |place|
        try std.testing.expect(std.mem.findScalar(usize, &own, place.start) == null);
    const element = std.mem.find(u8, root_text, "some[0].len").? + "some[0].".len;
    for (len.found) |place| {
        if (place.start == element) break;
    } else return error.ElementNotFound;

    // A file whose text the compilation does not hold reads no compiled type.
    try folder.stale.put(gpa, id, {});
    try std.testing.expect(try workspace.definition(a, id, use) == null);
    _ = folder.stale.remove(id);

    // Nor does a document opened with a text its file does not hold.
    try workspace.opened(id, root_text ++ "// Not saved.\n", 1);
    try std.testing.expect(try workspace.definition(a, id, use) == null);

    // Nor does one read from disk that changed there since the build began, which asks for another.
    workspace.close(id);
    folder.compiled_began = .zero;
    try std.testing.expect(try workspace.definition(a, id, use) == null);
    try std.testing.expect(folder.behind != null);
    // One older than the build does.
    folder.compiled_began = .now(io, .real);
    try std.testing.expectEqual(found.start, (try workspace.definition(a, id, use)).?.start);

    // A save: the session builds again, and the new roots hold the moved lines.
    const moved = "//! Moved down a line.\n" ++ root_text;
    try tmp.dir.writeFile(io, .{ .sub_path = "src/root.zig", .data = moved });
    try saves.putOne(io, .saved);
    const second = try nextBuilt(&queue, io);
    defer second.discard();
    folder.compiled = second.compilation.?.roots;
    try workspace.update(id, moved);
    const again = (try workspace.definition(a, id, std.mem.find(u8, moved, "inner.sum").? + "inner.".len)).?;
    try std.testing.expectEqual(std.mem.find(u8, moved, "sum(").?, again.start);
    try std.testing.expect(!again.written);

    // Ended with the session: cancelled, which is no failure of the build's to report.
    ended = true;
    try std.testing.expectError(error.Canceled, task.cancel(io));
}

// A program and its tests: the one says nothing of `Point.sum`, which only a test calls. Neither
// declares anything for comlink, and `install` and `run` are steps of the user's.
const plain_build =
    \\const std = @import("std");
    \\
    \\pub fn build(b: *std.Build) void {
    \\    const target = b.standardTargetOptions(.{});
    \\    const module = b.createModule(.{ .root_source_file = b.path("src/main.zig"), .target = target, .optimize = .Debug });
    \\    const program = b.addExecutable(.{ .name = "plain", .root_module = module });
    \\    b.installArtifact(program);
    \\    b.step("run", "Run the program").dependOn(&b.addRunArtifact(program).step);
    \\    const tests = b.addTest(.{ .root_module = module });
    \\    b.step("test", "Run the tests").dependOn(&b.addRunArtifact(tests).step);
    \\}
    \\
;

const plain_text =
    \\const Point = struct {
    \\    x: i32,
    \\    y: i32,
    \\
    \\    fn sum(p: Point) i32 {
    \\        return p.x + p.y;
    \\    }
    \\};
    \\
    \\fn Box(comptime T: type) type {
    \\    return struct {
    \\        item: T,
    \\
    \\        fn get(self: @This()) T {
    \\            return self.item;
    \\        }
    \\    };
    \\}
    \\
    \\pub fn main() void {}
    \\
    \\test "a box gives what it holds" {
    \\    const boxed: Box(Point) = .{ .item = .{ .x = 1, .y = 2 } };
    \\    const inner = boxed.get();
    \\    if (inner.sum() != 3) return error.Wrong;
    \\}
    \\
;

test "a package whose build declares nothing for it is compiled for its types, its tests among them, and nothing is installed" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = plain_build });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = plain_text });
    var building: Building = undefined;
    try building.start(gpa, io, tmp.dir);
    defer building.end();
    const built = try nextBuilt(&building.queue, io);
    defer built.discard();
    try std.testing.expectEqual(0, built.errors.files.len);
    const compilation = built.compilation.?;
    try std.testing.expectEqual(2, compilation.roots.len);

    var workspace: Workspace = undefined;
    try workspace.init(gpa, io);
    defer workspace.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const id = try workspace.file(try std.Io.Dir.path.join(arena.allocator(), &.{ building.root, "src", "main.zig" }));
    try workspace.update(id, plain_text);
    var folder: Workspace.Folder = undefined;
    try workspace.openFolder(&folder, building.root);
    defer workspace.closeFolder(&folder);
    folder.compiled = compilation.roots;
    const use = std.mem.find(u8, plain_text, "inner.sum").? + "inner.".len;
    const found = (try workspace.definition(arena.allocator(), id, use)).?;
    try std.testing.expectEqual(std.mem.find(u8, plain_text, "sum(").?, found.start);
    try std.testing.expect(!found.written);
    // The type `inner` does not write is hinted, and none of `boxed`, which writes its own; there it
    // is `Box`'s parameter that is.
    const inner_end = std.mem.find(u8, plain_text, "const inner").? + "const inner".len;
    const hinted = try hints.of(&workspace, arena.allocator(), id, 0, plain_text.len);
    try std.testing.expectEqual(2, hinted.len);
    try std.testing.expectEqual(.parameter, hinted[0].kind);
    try std.testing.expectEqualStrings("T", hinted[0].text);
    try std.testing.expectEqual(.type, hinted[1].kind);
    try std.testing.expectEqual(inner_end, hinted[1].at);
    try std.testing.expectStringEndsWith(hinted[1].text, "Point");
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(io, "zig-out", .{}));
    // Built again as it is, it gives the binaries it gave, which are not read again.
    try building.saves.putOne(io, .saved);
    const same = try nextBuilt(&building.queue, io);
    defer same.discard();
    try std.testing.expectEqualSlices(*const glint.Compiled, compilation.roots, same.compilation.?.roots);
}

test "a build that takes no target, and one with nothing of the package's to compile, end with no types and stay open to a save" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    // A build that takes a target, and one that refuses the option.
    for ([_][]const u8{
        "pub fn build(b: *@import(\"std\").Build) void {\n    _ = b.standardTargetOptions(.{});\n}\n",
        "pub fn build(_: *@import(\"std\").Build) void {}\n",
    }) |script| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = script });
        var building: Building = undefined;
        try building.start(gpa, io, tmp.dir);
        defer building.end();
        for (0..2) |_| {
            const built = try nextBuilt(&building.queue, io);
            defer built.discard();
            try std.testing.expectEqual(null, built.compilation);
            try std.testing.expectEqual(0, built.errors.files.len);
            try building.saves.putOne(io, .saved);
        }
    }
}

// An error of its own line, and one Zig's library reports of a format string the fourth line writes.
const wrong_text =
    \\const std = @import("std");
    \\pub fn main() void {
    \\    const count: u8 = 300;
    \\    std.debug.print("{d}", .{"text"});
    \\    _ = count;
    \\}
    \\
;

test "the compile's errors come with its types: on the line that is wrong, and gone once a save mends it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = plain_build });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = wrong_text });
    var building: Building = undefined;
    try building.start(gpa, io, tmp.dir);
    defer building.end();
    {
        const built = try nextBuilt(&building.queue, io);
        defer built.discard();
        // The program's is refused; the tests', which never reach `main`, give their types.
        try std.testing.expectEqual(1, built.compilation.?.roots.len);
        try std.testing.expectEqual(1, built.errors.files.len);
        const file = built.errors.files[0];
        try std.testing.expectStringEndsWith(file.path, "main.zig");
        try std.testing.expectEqualStrings(wrong_text, file.text);
        const own = for (file.shown) |each| {
            if (std.mem.find(u8, each.message, "300") != null) break each;
        } else return error.ErrorNotFound;
        try std.testing.expectEqualStrings("300", wrong_text[own.start..own.end]);
    }
    // The first refusal keeps the compiler from the second: mended, the library's is shown at the
    // line that led to it.
    const mended = try std.mem.replaceOwned(u8, gpa, wrong_text, "300", "30");
    defer gpa.free(mended);
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = mended });
    try building.saves.putOne(io, .saved);
    {
        const built = try nextBuilt(&building.queue, io);
        defer built.discard();
        const shown = built.errors.files[0].shown[0];
        const line = std.mem.find(u8, built.errors.files[0].text, "    std.debug.print").?;
        try std.testing.expect(shown.start >= line and shown.end <= line + std.mem.findScalar(u8, built.errors.files[0].text[line..], '\n').?);
        try std.testing.expect(shown.notes.len != 0);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = plain_text });
    try building.saves.putOne(io, .saved);
    const built = try nextBuilt(&building.queue, io);
    defer built.discard();
    try std.testing.expectEqual(0, built.errors.files.len);
    try std.testing.expect(built.compilation != null);
}

test "a build script the compiler refuses has its errors shown in it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "build.zig", .data = "pub fn build(b: *@import(\"std\").Build) void {\n    b.noSuchThing();\n}\n" });
    var building: Building = undefined;
    try building.start(gpa, io, tmp.dir);
    defer building.end();
    const built = try nextBuilt(&building.queue, io);
    defer built.discard();
    try std.testing.expectEqual(1, built.errors.files.len);
    try std.testing.expectStringEndsWith(built.errors.files[0].path, "build.zig");
}

/// A session of the package in a directory, for a test.
const Building = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    root: [:0]const u8,
    cache: []const u8,
    environ: std.process.Environ.Map,
    storage: [16]compiling.Update,
    queue: std.Io.Queue(compiling.Update),
    slot: [1]compiling.Saved,
    saves: std.Io.Queue(compiling.Saved),
    task: std.Io.Future(anyerror!void),

    fn start(b: *Building, gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir) !void {
        b.gpa = gpa;
        b.io = io;
        b.environ = try buildEnviron(gpa, io);
        errdefer b.environ.deinit();
        b.root = try dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(b.root);
        b.cache = try std.Io.Dir.path.join(gpa, &.{ b.root, "cache" });
        errdefer gpa.free(b.cache);
        b.queue = .init(&b.storage);
        b.saves = .init(&b.slot);
        const options: compiling.Options = .{ .argv = &.{ test_paths.zig, "build" }, .root = b.root, .cache = b.cache, .environ = &b.environ };
        b.task = try io.concurrent(session, .{ gpa, io, options, &b.saves, Sink{ .queue = &b.queue, .io = io } });
    }

    fn end(b: *Building) void {
        b.task.cancel(b.io) catch |err| std.debug.assert(err == error.Canceled);
        var rest: [16]compiling.Update = undefined;
        const taken = b.queue.getUncancelable(b.io, &rest, 0) catch 0;
        for (rest[0..taken]) |update| update.discard();
        b.environ.deinit();
        b.gpa.free(b.root);
        b.gpa.free(b.cache);
        b.* = undefined;
    }
};

test "one test of a package is built and run, and what comes of it is told" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    for ([_][2][]const u8{
        .{
            "build.zig",
            \\const std = @import("std");
            \\pub fn build(b: *std.Build) void {
            \\    const tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path("src/root.zig"), .target = b.graph.host }) });
            \\    b.step("test", "").dependOn(&b.addRunArtifact(tests).step);
            \\}
        },
        .{
            "src/root.zig",
            \\const std = @import("std");
            \\test "passes" {}
            \\test "skips" {
            \\    return error.SkipZigTest;
            \\}
            \\test "fails" {
            \\    std.debug.print("why it fails\n", .{});
            \\    return error.No;
            \\}
            \\test "panics" {
            \\    @panic("why it panics");
            \\}
            \\test {
            \\    _ = @import("in.zig");
            \\}
        },
        .{ "src/in.zig", "test \"passes\" {}\n" },
        .{ "src/alone.zig", "test \"passes\" {}\n" },
    }) |file| try tmp.dir.writeFile(io, .{ .sub_path = file[0], .data = file[1] });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const environ = try buildEnviron(a, io);
    const project: Project = .{ .a = a, .root = root, .environ = &environ };
    try std.testing.expectEqual(.passed, std.meta.activeTag(try project.run("root.zig", "test.passes")));
    try std.testing.expectEqual(.passed, std.meta.activeTag(try project.run("in.zig", "test.passes")));
    try std.testing.expectEqual(.skipped, std.meta.activeTag(try project.run("root.zig", "test.skips")));
    const failed = (try project.run("root.zig", "test.fails")).failed;
    try std.testing.expectEqualStrings("failed", failed.why);
    try std.testing.expect(std.mem.find(u8, failed.wrote, "why it fails") != null);
    const panicked = (try project.run("root.zig", "test.panics")).failed;
    try std.testing.expectEqualStrings("ended its program", panicked.why);
    try std.testing.expect(std.mem.find(u8, panicked.wrote, "why it panics") != null);
    // No test of the package reaches it.
    try std.testing.expectEqual(.refused, std.meta.activeTag(try project.run("alone.zig", "test.passes")));
}

/// A package whose tests are run one at a time.
const Project = struct {
    a: std.mem.Allocator,
    root: []const u8,
    environ: *const std.process.Environ.Map,

    fn run(project: Project, file: []const u8, name: []const u8) !testing.Outcome {
        const a = project.a;
        return testing.run(std.testing.allocator, a, std.testing.io, .{
            .argv = &.{ test_paths.zig, "build" },
            .root = project.root,
            .cache = try std.Io.Dir.path.join(a, &.{ project.root, "cache" }),
            .file = try std.Io.Dir.path.join(a, &.{ project.root, "src", file }),
            .name = name,
            .environ = project.environ,
        });
    }
};
