//! The package's compiled roots, kept current as its files are saved: the package's build
//! (`bay dev` for a package bay develops, `zig build` for another) run for its
//! `compiled-roots` step, configured for x86_64 Linux, once as the session starts and again
//! after each save, each run to its end. The step is glint's (`glint.Compiled.step_name`): a
//! build declares it by glint's `addCompiledRoots`, or by preflight's gate, whose lint reads the
//! same objects, so a type the editor shows is the type the lint decides with. Each build that
//! succeeds installs the roots under `prefix/compiled-roots`, each read into a `glint.Compiled`;
//! a build.zig saved configures again in the next build, cached otherwise. A package whose build
//! has no such step has no compiled roots: its types are the ones its source writes. Why one
//! build a save and not the build protocol's watched session, and the condition for going back
//! to one: `docs/design.md`, "The compiled roots' builds".
//! The build is not incremental (`-fincremental`): Zig's incremental linker lays DWARF out apart
//! (units with gaps between them, names by `strx` index), which glint does not read, and the
//! gate's objects are not incremental either.
const std = @import("std");
const aegis = @import("aegis");
const conduit = @import("conduit");
const glint = @import("glint");
const build = @import("gantry").zig_build;
const seam = @import("input.zig");
const Parse = @import("Workspace.zig").Parse;
const C = std.Build.Configuration;
const log = std.log.scoped(.comlink);
/// A build's time and its roots' reading, as logged.
const Elapsed = aegis.units.Duration(.nanosecond, i96);

/// The longest path the build names its configuration by.
const max_path = 32 * 1024;

/// One completed build's roots, on `gpa`, each read with its files named under the package's
/// directory; `roots` is what `glint.Typed.compiled` takes.
pub const Compilation = struct {
    gpa: std.mem.Allocator,
    loaded: []glint.Compiled,
    roots: []*const glint.Compiled,

    pub fn destroy(self: *Compilation) void {
        const gpa = self.gpa;
        for (self.loaded) |*each| each.deinit();
        gpa.free(self.loaded);
        gpa.free(self.roots);
        gpa.destroy(self);
    }
};

/// What the session reports, in the order its builds run.
pub const Update = union(enum) {
    /// A build began, at this time of the real clock: it compiles each file as it was before then.
    started: std.Io.Timestamp,
    /// The build that began last ended with its roots, the receiver's to `destroy`.
    built: *Compilation,
    /// The build that began last ended without roots (the step failed, or one did not load).
    failed,
};

pub const Options = struct {
    /// The package's build, to which the session adds the step and its options: `bay dev`, or
    /// `zig build`.
    argv: []const []const u8,
    /// The package's directory, absolute: where the build runs, and what the roots name files under.
    root: []const u8,
    /// The install prefix, absolute: the session's own (`Prefix`), cleared as each build starts.
    prefix: []const u8,
    /// The build's local cache, absolute (`--cache-dir`): the session's, kept from one build
    /// to the next. Not the one `ZIG_LOCAL_CACHE_DIR` names, which other builds write and
    /// prune: a configuration the build cached there and reads back (`c/<digest>`) went
    /// missing under it on CI.
    cache: []const u8,
    /// The build's environment; null inherits the server's, as an editor's session does.
    environ: ?*const std.process.Environ.Map = null,
};

/// An install prefix no other session on the project has: the first free of `compiled-roots`,
/// `compiled-roots-1` and on in one directory, each held by a lock on the file beside it, which
/// the system lets go of when the process ends. What a session that ended left there is cleared by
/// the first build into it.
pub const Prefix = struct {
    path: []const u8,
    lock: aegis.own.File,

    /// The most sessions on one project at once.
    const most = 64;

    /// Takes one in `directory`, made where it is missing; its path is on `a`.
    pub fn take(io: std.Io, a: std.mem.Allocator, directory: []const u8) !Prefix {
        try std.Io.Dir.cwd().createDirPath(io, directory);
        for (0..most) |index| {
            const own = if (index == 0) try a.dupe(u8, "compiled-roots") else try a.print("compiled-roots-{d}", .{index});
            const path = try std.Io.Dir.path.join(a, &.{ directory, own });
            const lock = std.Io.Dir.cwd().createFile(io, try a.print("{s}.lock", .{path}), .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
                error.WouldBlock => continue, // Another session's.
                else => |e| return e,
            };
            return .{ .path = path, .lock = .init(lock) };
        }
        return error.TooManySessions;
    }

    pub fn release(prefix: *Prefix, io: std.Io) void {
        prefix.lock.deinit(io);
    }
};

/// A save told to the session: a queue of one holds as many as came while a build ran.
pub const Saved = enum(u8) { saved };

/// The most of a build's standard output and error kept, the end of each: what it wrote last, the
/// step that failed and the summary, is logged when it fails, and its configuration's path is read
/// from its output.
const max_output = 64 * 1024;

/// The lists of a manifest that name what the package is developed with, which bay reads and Zig
/// does not: `.dev_dependencies`, the libraries its tests compile against, and `.tools`, the
/// programs and build helpers its development build runs. preflight may be in either.
const development_lists = [_][]const u8{ "dev_dependencies", "tools" };

/// The command that builds a package: `bay dev` when its manifest declares one of
/// `development_lists`, else `zig build`.
pub fn command(a: std.mem.Allocator, manifest: ?[]const u8, zig: []const u8, bay: []const u8) ![]const []const u8 {
    const developed = if (manifest) |bytes| try developedWithBay(a, bytes) else false;
    return if (developed) a.dupe([]const u8, &.{ bay, "dev" }) else a.dupe([]const u8, &.{ zig, "build" });
}

/// Whether the manifest `bytes` declares one of `development_lists`; false for one that is no
/// manifest, past glint's limits among them.
pub fn developedWithBay(a: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error!bool {
    var parse: Parse = Parse.initWithLowering(a, bytes, .{}, false, .zon) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SourceTooLarge, error.SourceTooComplex => return false,
    };
    defer parse.deinit();
    const tree = &parse.tree;
    if (tree.errors.len != 0) return false;
    var buffer: [2]std.zig.Ast.Node.Index = undefined;
    const fields = (tree.fullStructInit(&buffer, tree.nodeData(.root).node) orelse return false).ast.fields;
    for (fields) |field| {
        const name = tree.tokenSlice(tree.firstToken(field) - 2);
        for (development_lists) |list| if (std.mem.eql(u8, name, list)) return true;
    }
    return false;
}

/// Builds the roots now, and again after the saves `saves` tells of, telling
/// `sink.update(Update)` each build, until cancelled or `saves` closes. The saves made while a
/// build runs ask for one build after it, however many they are: `saves` holds one.
/// `error.NoCompiledRootsStep`: the build declares no `compiled-roots` step.
pub fn run(gpa: std.mem.Allocator, io: std.Io, options: Options, saves: *std.Io.Queue(Saved), sink: anytype) !void {
    const session: Session = .{ .gpa = gpa, .io = io, .options = options };
    while (true) {
        sink.update(.{ .started = .now(io, .real) });
        if (try session.buildOnce()) |compilation| sink.update(.{ .built = compilation }) else sink.update(.failed);
        _ = saves.getOne(io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => |e| return e,
        };
    }
}

const Session = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    options: Options,

    /// One build of the step: its roots, or null where it failed (said, with what it wrote).
    fn buildOnce(s: Session) !?*Compilation {
        std.Io.Dir.cwd().deleteTree(s.io, s.options.prefix) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => log.warn("the compiled roots' prefix {s} was not cleared ({t}): a root since removed may load", .{ s.options.prefix, err }),
        };
        const began: std.Io.Timestamp = .now(s.io, .awake);
        var ran = try s.runBuild(&.{ glint.Compiled.step_name, "-Dtarget=x86_64-linux" });
        defer ran.deinit();
        if (!ran.succeeded) {
            // A build without the step fails as any other does: its configuration says which.
            if (try s.declaresStep()) |declared| if (!declared) return error.NoCompiledRootsStep;
            ran.tell("the compiled roots did not build ({f}): types stay as the last build left them", .{ran.term()});
            return null;
        }
        const built: Elapsed = .fromIoDuration(began.untilNow(s.io, .awake), .exact);
        const reading: std.Io.Timestamp = .now(s.io, .awake);
        const compilation = s.load() catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => |e| return e,
            else => {
                log.warn("the compiled roots did not load ({t}): types stay as the last build left them", .{err});
                return null;
            },
        };
        const read: Elapsed = .fromIoDuration(reading.untilNow(s.io, .awake), .exact);
        log.info("compiled roots: {d} built in {f}, read in {f}", .{ compilation.roots.len, built, read });
        return compilation;
    }

    /// Whether the build's configuration declares the step; null where it did not configure,
    /// which the build's own failure says. Asked without a target: a build that takes none
    /// refuses the option before it configures.
    fn declaresStep(s: Session) !?bool {
        var ran = try s.runBuild(&.{"--print-configuration-path"});
        defer ran.deinit();
        if (!ran.succeeded) return null;
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const named = std.mem.trim(u8, ran.stdout.written(), " \t\r\n");
        if (named.len == 0 or named.len > max_path) return error.MalformedConfigurationPath;
        const path = try std.Io.Dir.path.resolveAlloc(a, &.{ s.options.root, named });
        const bytes = try seam.file(s.io, path, a, .fromRaw(256 * 1024 * 1024));
        const configuration = try build.load(a, bytes, .{});
        return stepNamed(&configuration, glint.Compiled.step_name) != null;
    }

    /// The build run to its end with `extra` after its command, and the session's options. A
    /// run cancelled is said, with what the build wrote, before the cancel goes on.
    fn runBuild(s: Session, extra: []const []const u8) !Ran {
        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(s.gpa);
        try argv.appendSlice(s.gpa, s.options.argv);
        try argv.appendSlice(s.gpa, extra);
        try argv.appendSlice(s.gpa, &.{ "--prefix", s.options.prefix, "--cache-dir", s.options.cache });
        var child = try conduit.Child.spawn(s.gpa, s.io, .{
            .argv = argv.items,
            .cwd = s.options.root,
            .environ = s.options.environ,
            // The build, and every compiler it started, ends with the run, however it ends.
            .descendants = .contain,
            // Piped, all three: the server's own are the editor's.
            .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .pipe } },
        });
        defer child.deinit(s.io);
        var ran: Ran = try .init(s.gpa);
        errdefer ran.deinit();
        // Each writer keeps the end of its stream, so none of it is dropped before them.
        ran.ended = child.exchangeInto(s.io, "", .{ .stdout = &ran.stdout.writer, .stderr = &ran.stderr.writer }, .{ .max_bytes = .fromRaw(std.math.maxInt(usize)) }) catch |err| {
            if (err == error.Canceled) ran.tell("the compiled roots' build was cancelled", .{});
            return err;
        };
        ran.succeeded = switch (ran.ended.term) {
            .exited => |code| code == 0,
            else => false,
        };
        return ran;
    }

    /// The roots the build installed, each read; `error.NoCompiledRoots` where there are none, as
    /// where something cleared them since.
    fn load(s: Session) !*Compilation {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const installed = try std.Io.Dir.path.join(a, &.{ s.options.prefix, glint.Compiled.directory });
        const paths = try seam.directoryFiles(s.io, installed, a, ".o");
        if (paths.len == 0) return error.NoCompiledRoots;
        const compilation = try s.gpa.create(Compilation);
        errdefer s.gpa.destroy(compilation);
        const loaded = try s.gpa.alloc(glint.Compiled, paths.len);
        errdefer s.gpa.free(loaded);
        const roots = try s.gpa.alloc(*const glint.Compiled, paths.len);
        errdefer s.gpa.free(roots);
        for (paths, loaded, roots, 0..) |path, *each, *pointer, at| {
            each.* = glint.Compiled.load(s.gpa, s.io, path, s.options.root) catch |err| {
                for (loaded[0..at]) |*made| made.deinit();
                return err;
            };
            pointer.* = each;
        }
        compilation.* = .{ .gpa = s.gpa, .loaded = loaded, .roots = roots };
        return compilation;
    }
};

/// One run of the build: what it wrote, and how it ended.
const Ran = struct {
    stdout: Tail,
    stderr: Tail,
    ended: conduit.Child.Ended = undefined,
    succeeded: bool = false,

    fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Ran {
        var stdout: Tail = try .init(gpa);
        errdefer stdout.deinit();
        return .{ .stdout = stdout, .stderr = try .init(gpa) };
    }

    fn deinit(ran: *Ran) void {
        ran.stdout.deinit();
        ran.stderr.deinit();
    }

    /// How the build ended, as said.
    fn term(ran: *const Ran) Term {
        return .{ .term = ran.ended.term };
    }

    /// Logs `why` and what the build wrote to stderr: the end of it, said to be, where it wrote
    /// more than is kept.
    fn tell(ran: *Ran, comptime why: []const u8, args: anytype) void {
        log.warn(why ++ "; {s}:\n{s}", args ++ .{ if (ran.stderr.cut()) "the build wrote more, and last" else "the build wrote", ran.stderr.written() });
    }
};

/// A writer that keeps the last `max_output` bytes written to it.
const Tail = struct {
    gpa: std.mem.Allocator,
    writer: std.Io.Writer,
    /// The bytes kept, a ring: the one written `n`th is at `n` past whole turns.
    held: []u8,
    count: u64 = 0,

    fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Tail {
        // Unbuffered: every write reaches `drain`.
        return .{ .gpa = gpa, .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} }, .held = try gpa.alloc(u8, max_output) };
    }

    fn deinit(tail: *Tail) void {
        tail.gpa.free(tail.held);
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const tail: *Tail = @alignCast(@fieldParentPtr("writer", w));
        const before = tail.count;
        for (data[0 .. data.len - 1]) |bytes| tail.keep(bytes);
        for (0..splat) |_| tail.keep(data[data.len - 1]);
        return @intCast(tail.count - before); // safe: what `data` holds is counted in usize
    }

    fn keep(tail: *Tail, bytes: []const u8) void {
        const last = bytes[bytes.len -| tail.held.len..];
        tail.count += bytes.len - last.len;
        const at: usize = @intCast(tail.count % tail.held.len);
        const first = @min(last.len, tail.held.len - at);
        @memcpy(tail.held[at..][0..first], last[0..first]);
        @memcpy(tail.held[0 .. last.len - first], last[first..]);
        tail.count += last.len;
    }

    /// Whether more was written than is kept.
    fn cut(tail: *const Tail) bool {
        return tail.count > tail.held.len;
    }

    /// What is kept, in the order it was written.
    fn written(tail: *Tail) []const u8 {
        if (!tail.cut()) return tail.held[0..@intCast(tail.count)];
        std.mem.rotate(u8, tail.held, @intCast(tail.count % tail.held.len));
        // The ring starts at a whole turn now.
        tail.count = 2 * @as(u64, tail.held.len);
        return tail.held;
    }
};

/// A build's end, as a log line says it.
const Term = struct {
    term: conduit.Child.Term,

    pub fn format(t: Term, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (t.term) {
            .exited => |code| try w.print("exit {d}", .{code}),
            .signal => |signal| try w.print("signal {t}", .{signal}),
            .stopped => |signal| try w.print("stopped by {t}", .{signal}),
            .unknown => |code| try w.print("ended {d}", .{code}),
        }
    }
};

/// The top-level step of `c` named `wanted`.
fn stepNamed(c: *const C, wanted: []const u8) ?C.Step.Index {
    for (c.steps, 0..) |step, index| {
        if (step.extended.cast(c, C.Step.TopLevel) == null) continue;
        if (std.mem.eql(u8, step.name.slice(c), wanted)) return @fromBackingInt(@intCast(index));
    }
    return null;
}

test "a package with preflight in either development list is built by bay, and one with it in neither by zig" {
    const a = std.testing.allocator;
    const cases = [_]struct { list: []const u8, program: []const u8, step: []const u8 }{
        .{ .list = "dev_dependencies", .program = "bay", .step = "dev" },
        .{ .list = "tools", .program = "bay", .step = "dev" },
        .{ .list = "dependencies", .program = "zig", .step = "build" },
    };
    for (cases) |case| {
        const manifest = try a.print(".{{ .name = .x, .version = \"0.1.0\", .{s} = .{{ .preflight = .{{ .path = \"../preflight\" }} }} }}", .{case.list});
        defer a.free(manifest);
        const argv = try command(a, manifest, "zig", "bay");
        defer a.free(argv);
        try std.testing.expectEqual(2, argv.len);
        try std.testing.expectEqualStrings(case.program, argv[0]);
        try std.testing.expectEqualStrings(case.step, argv[1]);
    }
}

test "two sessions on one project have a prefix each, and one that ended leaves its own to the next" {
    const io = std.testing.io;
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const directory = try std.Io.Dir.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "comlink" });
    var first: Prefix = try .take(io, a, directory);
    var second: Prefix = try .take(io, a, directory);
    defer second.release(io);
    try std.testing.expect(!std.mem.eql(u8, first.path, second.path));
    first.release(io);
    var third: Prefix = try .take(io, a, directory);
    defer third.release(io);
    try std.testing.expectEqualStrings(first.path, third.path);
}

test "of what a build wrote, the end is kept" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // The build is a shell script.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    // More than is kept, and than a pipe holds. The name after the script is its $0, and ends the shell's own
    // options: FreeBSD's reads those the run adds, `--prefix` first, as its own without one.
    const script = "dd if=/dev/zero bs=1000 count=100 >&2 2>/dev/null; echo LAST LINE >&2; exit 1";
    const session: Session = .{ .gpa = std.testing.allocator, .io = io, .options = .{ .argv = &.{ "/bin/sh", "-c", script, "sh" }, .root = root, .prefix = root, .cache = root } };
    var ran = try session.runBuild(&.{});
    defer ran.deinit();
    const count = ran.stderr.count;
    const kept = ran.stderr.written();
    errdefer std.debug.print("the build's end: {f}; it wrote {d} bytes, the last of them \"{f}\"\n", .{ ran.term(), count, std.ascii.hexEscape(kept[kept.len -| 200..], .lower) });
    try std.testing.expectEqual(conduit.Child.Term{ .exited = 1 }, ran.ended.term);
    try std.testing.expect(!ran.succeeded);
    try std.testing.expectEqual(100_000 + "LAST LINE\n".len, count);
    try std.testing.expect(ran.stderr.cut());
    try std.testing.expectEqual(max_output, kept.len);
    try std.testing.expectStringEndsWith(kept, "\x00LAST LINE\n");
    try std.testing.expectEqualStrings("", ran.stdout.written());
}

test "a build that left no roots to read is no compilation" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    const session: Session = .{ .gpa = std.testing.allocator, .io = io, .options = .{ .argv = &.{}, .root = root, .prefix = root, .cache = root } };
    try std.testing.expectError(error.NoCompiledRoots, session.load());
}

test "a manifest with development dependencies is bay's" {
    const a = std.testing.allocator;
    try std.testing.expect(try developedWithBay(a, ".{ .name = .x, .version = \"0.1.0\", .dev_dependencies = .{} }"));
    try std.testing.expect(!try developedWithBay(a, ".{ .name = .x, .version = \"0.1.0\", .dependencies = .{} }"));
    // Nested past what a parser's stack holds, it is no manifest.
    const deep = try a.alloc(u8, 1 << 20);
    defer a.free(deep);
    for (deep, 0..) |*byte, index| byte.* = if (index % 2 == 0) '.' else '{';
    try std.testing.expect(!try developedWithBay(a, deep));
    const argv = try command(a, ".{ .dev_dependencies = .{} }", "zig", "bay");
    defer a.free(argv);
    try std.testing.expectEqualStrings("bay", argv[0]);
    try std.testing.expectEqualStrings("dev", argv[1]);
    try std.testing.expectEqual(2, argv.len);
    const plain = try command(a, null, "zig", "bay");
    defer a.free(plain);
    try std.testing.expectEqualStrings("zig", plain[0]);
}
