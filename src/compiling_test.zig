//! The compiled roots' build against a real Zig: a package whose build declares the step as
//! preflight's does, watched, its roots read into the workspace's types.
const std = @import("std");
const compiling = @import("compiling.zig");
const Workspace = @import("Workspace.zig");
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
    \\    const roots = b.step("preflight-compiled-roots", "Compile the roots glint reads types from");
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
;

const Sink = struct {
    queue: *std.Io.Queue(compiling.Update),
    io: std.Io,

    pub fn update(sink: Sink, given: compiling.Update) void {
        sink.queue.putOne(sink.io, given) catch switch (given) {
            .built => |compilation| compilation.destroy(),
            .started, .failed => {},
        };
    }
};

/// The session, whose end ends any wait for its next build: a build that exits or never
/// configures fails the test (its stderr logged by the session) rather than hangs it.
fn watched(gpa: std.mem.Allocator, io: std.Io, options: compiling.Options, sink: Sink) anyerror!void {
    defer sink.queue.close(io);
    return compiling.watch(gpa, io, options, sink);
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

/// The next build's roots, past its start, within `build_deadline`.
fn nextBuilt(queue: *std.Io.Queue(compiling.Update), io: std.Io) !*compiling.Compilation {
    var deadline: Deadline = .{ .queue = queue };
    var timing = try io.concurrent(Deadline.run, .{ &deadline, io });
    defer timing.cancel(io) catch {};
    while (true) switch (queue.getOne(io) catch |err| switch (err) {
        error.Closed => return if (deadline.passed) error.BuildPastDeadline else error.BuildSessionEnded,
        error.Canceled => return error.Canceled,
    }) {
        .started => {},
        .built => |compilation| return compilation,
        .failed => return error.CompiledRootsFailed,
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
    const prefix = try std.Io.Dir.path.join(gpa, &.{ root, "prefix" });
    defer gpa.free(prefix);
    const source = try std.Io.Dir.path.join(gpa, &.{ root, "src", "root.zig" });
    defer gpa.free(source);
    const cache = try std.Io.Dir.path.join(gpa, &.{ root, "cache" });
    defer gpa.free(cache);
    // The global cache of the build that compiled this test, where Zig's build runner already
    // is: one the environment names may hold none, and compiling it takes minutes on a hosted
    // runner, past `build_deadline`. `--verbose` names each command the build runs, so a build
    // that fails names, in the session's log, the last one it reached.
    const global_cache = try std.Io.Dir.cwd().realPathFileAlloc(io, test_paths.global_cache, gpa);
    defer gpa.free(global_cache);
    var environ = try std.testing.environ.createMap(gpa);
    defer environ.deinit();
    try environ.put("ZIG_GLOBAL_CACHE_DIR", global_cache);

    var storage: [8]compiling.Update = undefined;
    var queue: std.Io.Queue(compiling.Update) = .init(&storage);
    const argv: []const []const u8 = &.{ test_paths.zig, "build", "--verbose", "--listen=-" };
    const options: compiling.Options = .{ .argv = argv, .root = root, .prefix = prefix, .cache = cache, .environ = &environ };
    var task = try io.concurrent(watched, .{ gpa, io, options, Sink{ .queue = &queue, .io = io } });
    var ended = false;
    defer {
        if (!ended) task.cancel(io) catch {};
        var rest: [8]compiling.Update = undefined;
        const taken = queue.getUncancelable(io, &rest, 0) catch 0;
        for (rest[0..taken]) |update| switch (update) {
            .built => |compilation| compilation.destroy(),
            .started, .failed => {},
        };
    }
    const first = try nextBuilt(&queue, io);
    defer first.destroy();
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
    const id = try workspace.file(source);
    try workspace.update(id, root_text);
    const use = std.mem.find(u8, root_text, "inner.sum").? + "inner.".len;
    const inner = std.mem.find(u8, root_text, "inner.sum").?;

    // Without the compilation: no source writes `inner`'s type, so neither `sum` nor its type.
    try std.testing.expect(try workspace.definition(a, id, use) == null);
    try std.testing.expect(std.mem.find(u8, (try workspace.hover(a, id, inner)).?.text, "Point") == null);

    // With it: `Point.sum`, the compilation's, not a written type.
    workspace.compiled = first.roots;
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

    // A file whose text the compilation does not hold reads no compiled type.
    try workspace.stale.put(gpa, id, {});
    try std.testing.expect(try workspace.definition(a, id, use) == null);
    _ = workspace.stale.remove(id);

    // A save: the build compiles it again, and the new roots hold the moved lines.
    const moved = "//! Moved down a line.\n" ++ root_text;
    try tmp.dir.writeFile(io, .{ .sub_path = "src/root.zig", .data = moved });
    const second = try nextBuilt(&queue, io);
    defer second.destroy();
    workspace.compiled = second.roots;
    try workspace.update(id, moved);
    const again = (try workspace.definition(a, id, std.mem.find(u8, moved, "inner.sum").? + "inner.".len)).?;
    try std.testing.expectEqual(std.mem.find(u8, moved, "sum(").?, again.start);
    try std.testing.expect(!again.written);

    // Ended with the session: cancelled, which is no failure of the build's to report.
    ended = true;
    try std.testing.expectError(error.Canceled, task.cancel(io));
}

test "a build that exits at once ends the wait for its next build, rather than hangs it" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const prefix = try std.Io.Dir.path.join(gpa, &.{ root, "prefix" });
    defer gpa.free(prefix);
    var storage: [8]compiling.Update = undefined;
    var queue: std.Io.Queue(compiling.Update) = .init(&storage);
    // No build: `zig version` writes its version, less than one message, and exits.
    const options: compiling.Options = .{ .argv = &.{ test_paths.zig, "version" }, .root = root, .prefix = prefix, .cache = prefix };
    var task = try io.concurrent(watched, .{ gpa, io, options, Sink{ .queue = &queue, .io = io } });
    try std.testing.expectError(error.BuildSessionEnded, nextBuilt(&queue, io));
    try std.testing.expectError(error.EndOfStream, task.await(io));
}
