//! A conversation with a package's build, over Zig's build protocol (`std.zig.Server`,
//! `zig build --listen=-`): the build is started, configures the package and names its
//! `std.Build.Configuration`, and then makes the steps it is asked for, each one's errors and files
//! told as it ends. `configured` reads the modules of a configuration, `compiling` asks for the
//! compiles in one, and `testing` for a test's, whose program answers in the same frames.
//! Nothing of it installs or runs what the package's user did not ask for: only steps named here
//! are made, with what they depend on.
const std = @import("std");
const aegis = @import("aegis");
const conduit = @import("conduit");
const build = @import("gantry").zig_build;
const seam = @import("input.zig");
const Message = std.zig.Server.Message;
const log = std.log.scoped(.comlink);

pub const Configuration = std.Build.Configuration;
pub const StepIndex = Configuration.Step.Index;

/// The longest frame read before the configuration, which is its path; past it the build speaks
/// something else.
const max_path = 32 * 1024;
/// The longest frame read of a build at work: a step's errors, each with its lines and notes.
const max_frame = 256 * 1024 * 1024;
/// The largest configuration read.
const max_configuration: aegis.units.Bytes(u64) = .fromRaw(256 * 1024 * 1024);

/// How a program is started: a build, or a test's.
pub const Options = struct {
    /// The program and its options, `--listen=-` among them.
    argv: []const []const u8,
    /// The package's directory, absolute: where the build runs, and what its paths are from.
    root: []const u8,
    /// The build's local cache where `argv` gives one (`--cache-dir`), absolute: what a file
    /// named under it is resolved with.
    cache: ?[]const u8 = null,
    /// The build's environment; null inherits the server's, as an editor's session does.
    environ: ?*const std.process.Environ.Map = null,
};

/// What a build that was started says first.
pub const Said = union(enum) {
    configured: Configuration,
    /// `build.zig` did not compile, or did not run to its end: the bytes of the error bundle the
    /// build sent (`faults.read`), which holds no error where it only ran and failed.
    refused: []const u8,
};

/// A step the build ended, in the order they ended.
pub const Step = struct {
    index: StepIndex,
    status: Message.BuildStepCompleted.Status,
    /// The bytes of the step's error bundle, as `faults.read` takes them; empty for none.
    errors: []const u8,
    files: []const File,

    /// A file the step made: the configuration's index of it, and its path, absolute.
    pub const File = struct { index: Configuration.GeneratedFileIndex, path: []const u8 };

    /// The path of the file the step made as `index`, if it says it made one.
    pub fn file(step: Step, index: Configuration.GeneratedFileIndex) ?[]const u8 {
        for (step.files) |each| if (each.index == index) return each.path;
        return null;
    }
};

/// A program that was started and speaks the protocol's frames: a build, which is asked for its
/// `configuration` and to `make` steps, or a test's. It stays where `start` made it: its reader and
/// the task that keeps its standard error point into it.
pub const Program = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    options: Options,
    child: conduit.Child,
    stdin: conduit.OwnedFile,
    stdout: conduit.OwnedFile,
    stderr: conduit.OwnedFile,
    buffer: [4096]u8,
    from: std.Io.File.Reader,
    /// The end of what the build wrote to its standard error, whole once `keeping` ended.
    wrote: Tail,
    keeping: ?std.Io.Future(void),

    /// Starts the program. `end` ends it and what it started, whatever it was doing.
    pub fn start(b: *Program, gpa: std.mem.Allocator, io: std.Io, options: Options) !void {
        b.gpa = gpa;
        b.io = io;
        b.options = options;
        b.child = try conduit.Child.spawn(gpa, io, .{
            .argv = options.argv,
            .cwd = options.root,
            .environ = options.environ,
            // The build, and every compiler it started, ends with the conversation, however it ends.
            .descendants = .contain,
            // Piped, all three: the server's own are the editor's.
            .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .pipe } },
        });
        errdefer b.child.deinit(io);
        b.stdin = b.child.takeStdin() orelse return error.BuildProtocolPipe;
        errdefer b.stdin.deinit(io);
        b.stdout = b.child.takeStdout() orelse return error.BuildProtocolPipe;
        errdefer b.stdout.deinit(io);
        b.stderr = b.child.takeStderr() orelse return error.BuildProtocolPipe;
        errdefer b.stderr.deinit(io);
        b.from = seam.child(io, b.stdout.borrow().*, &b.buffer);
        b.wrote = try .init(gpa);
        errdefer b.wrote.deinit();
        // Read while the build runs: a build that fills the pipe stops there.
        b.keeping = try io.concurrent(keep, .{b});
    }

    /// Ends the program, and every process it started.
    pub fn end(b: *Program) void {
        if (b.keeping) |*task| task.cancel(b.io);
        b.stdin.deinit(b.io);
        b.stdout.deinit(b.io);
        b.stderr.deinit(b.io);
        b.child.deinit(b.io);
        b.wrote.deinit();
        b.* = undefined;
    }

    fn keep(b: *Program) void {
        var buffer: [4096]u8 = undefined;
        var reader = seam.child(b.io, b.stderr.borrow().*, &buffer);
        _ = reader.interface.streamRemaining(&b.wrote.writer) catch |err|
            log.debug("the build's standard error was read no further ({t})", .{err});
    }

    /// Reads the configuration the build names, on `a`, or the errors that kept it from one. What
    /// it says before is a handshake of this Zig's build protocol.
    pub fn configuration(b: *Program, a: std.mem.Allocator) !Said {
        var protocol: std.Io.Writer.Allocating = .init(a);
        while (true) {
            const next = try b.header();
            switch (next.tag) {
                .bsp_handshake, .bsp_configuration => {
                    if (next.bytes_len > max_path) return error.ProtocolFrameTooLong;
                    try protocol.writer.writeStruct(next, .little);
                    b.from.interface.streamExact(&protocol.writer, next.bytes_len) catch |err| return b.from.err orelse err;
                    if (next.tag == .bsp_configuration) break;
                },
                .bsp_configuration_failed => return .{ .refused = try b.body(a, next) },
                else => return error.UnexpectedBuildProtocolMessage,
            }
        }
        var frames = std.Io.Reader.fixed(protocol.written());
        const named = try build.notification(a, &frames);
        // A poisoned configuration is deleted when the build exits: it is read while the build waits.
        const path = try std.Io.Dir.path.resolveAlloc(a, &.{ b.options.root, named });
        const bytes = try seam.file(b.io, path, a, max_configuration);
        return .{ .configured = try build.load(a, bytes, .{}) };
    }

    /// Has the build make `steps` and what they depend on, and gives every step that ended, on `a`.
    pub fn make(b: *Program, a: std.mem.Allocator, steps: []const StepIndex) ![]const Step {
        var buffer: [256]u8 = undefined;
        var to = b.stdin.borrow().writerStreaming(b.io, &buffer);
        const client: std.zig.Client = .{ .in = &b.from.interface, .out = &to.interface };
        client.serveBuildSteps(steps, .{ .watch = false }) catch |err| return to.err orelse err;
        var out: std.ArrayList(Step) = .empty;
        while (true) {
            const next = try b.header();
            switch (next.tag) {
                .bsp_step_completed => try out.append(a, try completed(a, try b.body(a, next), b.options)),
                .bsp_build_completed => return out.items,
                // A step begun, and what a later protocol of this version adds, says nothing used here.
                else => b.from.interface.discardAll(next.bytes_len) catch |err| return b.from.err orelse err,
            }
        }
    }

    /// Lets the build end by itself, once nothing more is asked of it.
    pub fn finish(b: *Program) !void {
        try b.ask(.exit);
        _ = try b.child.wait(b.io);
    }

    /// Asks for what `tag` names, a message of no body.
    pub fn ask(b: *Program, tag: std.zig.Client.Message.Tag) !void {
        var buffer: [16]u8 = undefined;
        var to = b.stdin.borrow().writerStreaming(b.io, &buffer);
        const client: std.zig.Client = .{ .in = &b.from.interface, .out = &to.interface };
        client.serveBodylessMessage(tag) catch |err| return to.err orelse err;
    }

    /// Asks a test's program to run its test of this index.
    pub fn runTest(b: *Program, index: u32) !void {
        var buffer: [16]u8 = undefined;
        var to = b.stdin.borrow().writerStreaming(b.io, &buffer);
        const client: std.zig.Client = .{ .in = &b.from.interface, .out = &to.interface };
        client.serveRunTest(index) catch |err| return to.err orelse err;
    }

    /// The end of what the program wrote to its standard error: all of it from one that ends within
    /// `leaving`, as one that gave up does, and what came so far from one that goes on.
    pub fn said(b: *Program) std.Io.Cancelable![]const u8 {
        const ended = if (b.child.waitTimeout(b.io, .{ .duration = .{ .raw = leaving, .clock = .awake } })) |term| term != null else |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => false,
        };
        if (b.keeping) |*task| {
            if (ended) task.await(b.io) else task.cancel(b.io);
            b.keeping = null;
        }
        return b.wrote.written();
    }

    /// How long a program that failed is given to write why and end.
    const leaving: std.Io.Duration = .fromSeconds(2);

    /// The next frame's header. A read that fails says why on the reader (`error.Canceled` as the
    /// session ends), not in the error it returns.
    pub fn header(b: *Program) !Message.Header {
        return b.from.interface.takeStruct(Message.Header, .little) catch |err| return b.from.err orelse err;
    }

    /// The bytes of the frame `of` heads, on `a`.
    pub fn body(b: *Program, a: std.mem.Allocator, of: Message.Header) ![]const u8 {
        if (of.bytes_len > max_frame) return error.ProtocolFrameTooLong;
        return b.from.interface.readAllocAll(a, of.bytes_len) catch |err| switch (err) {
            error.ReadFailed => b.from.err orelse err,
            else => |other| other,
        };
    }
};

/// A `bsp_step_completed` body (`std.zig.Server.Message.BuildStepCompleted`), its counts held to the
/// bytes there are. A file under a directory the caller was not told of (Zig's own, the global
/// cache's) is left out.
fn completed(a: std.mem.Allocator, bytes: []const u8, options: Options) !Step {
    var reader: std.Io.Reader = .fixed(bytes);
    // Word by word: a status the protocol does not name is no value of its enum.
    var head: [5]u32 = undefined;
    comptime std.debug.assert(@sizeOf(Message.BuildStepCompleted) == @sizeOf(@TypeOf(head)));
    for (&head) |*word| word.* = reader.takeInt(u32, .little) catch return error.MalformedBuildStep;
    const step_index, const status, const extra_len, const string_len, const files_count = head;
    const bundle = @sizeOf(Message.ErrorBundle);
    const errors_len = @as(u64, extra_len) * 4 + string_len;
    const files_len = @as(u64, files_count) * @sizeOf(Message.GeneratedFile);
    if (errors_len > reader.bufferedLen() or files_len > reader.bufferedLen() - errors_len) return error.MalformedBuildStep;
    // The bundle's bytes as a message of its own has them: its two counts, then what they count.
    const errors: []const u8 = if (errors_len == 0) &.{} else errors: {
        const made = try a.alloc(u8, bundle + @as(usize, @intCast(errors_len))); // safe: no more than the bytes held
        std.mem.writeInt(u32, made[0..4], extra_len, .little);
        std.mem.writeInt(u32, made[4..8], string_len, .little);
        reader.readSliceAll(made[bundle..]) catch return error.MalformedBuildStep;
        break :errors made;
    };
    const listed = try a.alloc(Message.GeneratedFile, files_count);
    for (listed) |*each| each.* = reader.takeStruct(Message.GeneratedFile, .little) catch return error.MalformedBuildStep;
    var files: std.ArrayList(Step.File) = .empty;
    for (listed) |each| {
        const prefix = reader.takeByte() catch return error.MalformedBuildStep;
        const sub_path = reader.take(each.path_len) catch return error.MalformedBuildStep;
        const base = switch (std.enums.fromInt(Message.PathPrefix, prefix) orelse return error.MalformedBuildStep) {
            .cwd, .build_root => options.root,
            .local_cache => options.cache orelse continue,
            .zig_lib, .global_cache => continue,
        };
        try files.append(a, .{ .index = each.index, .path = try std.Io.Dir.path.resolveAlloc(a, &.{ base, sub_path }) });
    }
    return .{
        .index = @fromBackingInt(step_index),
        .status = std.enums.fromInt(Message.BuildStepCompleted.Status, status) orelse return error.MalformedBuildStep,
        .errors = errors,
        .files = files.items,
    };
}

/// The directory `root` as the system spells it, links followed; `root` itself where that cannot be
/// told.
pub fn realPath(a: std.mem.Allocator, io: std.Io, root: []const u8) (std.mem.Allocator.Error || std.Io.Cancelable)![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(io, root, a) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => root,
    };
}

/// `path` as the session spells it: under `root` where it is under `real`, the directory `root`
/// is. A file has one name, the one its document has.
pub fn spelled(a: std.mem.Allocator, root: []const u8, real: []const u8, path: []const u8) std.mem.Allocator.Error![]const u8 {
    if (below(root, path) or !below(real, path)) return path;
    return std.mem.concat(a, u8, &.{ root, path[real.len..] });
}

/// A package's directory, as the session spells it and as the system does.
pub const Directory = struct { spelled: []const u8, real: []const u8 };

/// Where a configuration's `source` is, as the session spells it: null for one a step makes, and for
/// one the configuration names from a directory it does not say (Zig's own).
pub fn sourcePath(a: std.mem.Allocator, c: *const Configuration, source: Configuration.LazyPath.Index, directory: Directory) std.mem.Allocator.Error!?[]const u8 {
    const from: []const []const u8 = switch (source.get(c)) {
        .source_path => |named| if (named.owner.get(c)) |package|
            &.{ directory.spelled, package.root_path.slice(c), named.sub_path.slice(c) }
        else
            &.{ directory.spelled, named.sub_path.slice(c) },
        .relative => |named| switch (named.flags.base) {
            // The build runs in the package's directory.
            .cwd, .build_root => &.{ directory.spelled, named.sub_path.slice(c) },
            else => return null,
        },
        .generated => return null,
    };
    return try spelled(a, directory.spelled, directory.real, try std.Io.Dir.path.resolveAlloc(a, from));
}

/// Whether `path` is below `directory`.
pub fn below(directory: []const u8, path: []const u8) bool {
    return path.len > directory.len and std.mem.startsWith(u8, path, directory) and std.Io.Dir.path.isSep(path[directory.len]);
}

/// The most of a build's standard error kept, the end of it: what it wrote last names the step that
/// failed.
const max_output = 64 * 1024;

/// A writer that keeps the last `max_output` bytes written to it.
pub const Tail = struct {
    gpa: std.mem.Allocator,
    writer: std.Io.Writer,
    /// The bytes kept, a ring: the one written `n`th is at `n` past whole turns.
    held: []u8,
    count: u64 = 0,

    pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Tail {
        // Unbuffered: every write reaches `drain`.
        return .{ .gpa = gpa, .writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} }, .held = try gpa.alloc(u8, max_output) };
    }

    pub fn deinit(tail: *Tail) void {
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
        const at: usize = @intCast(tail.count % tail.held.len); // safe: below the ring's length
        const first = @min(last.len, tail.held.len - at);
        @memcpy(tail.held[at..][0..first], last[0..first]);
        @memcpy(tail.held[0 .. last.len - first], last[first..]);
        tail.count += last.len;
    }

    /// Whether more was written than is kept.
    pub fn cut(tail: *const Tail) bool {
        return tail.count > tail.held.len;
    }

    /// What is kept, in the order it was written.
    pub fn written(tail: *Tail) []const u8 {
        if (!tail.cut()) return tail.held[0..@intCast(tail.count)]; // safe: no more than is held
        std.mem.rotate(u8, tail.held, @intCast(tail.count % tail.held.len)); // safe: below the ring's length
        // The ring starts at a whole turn now.
        tail.count = 2 * @as(u64, tail.held.len);
        return tail.held;
    }
};

test "of what a build wrote, the end is kept, in the order it was written" {
    var tail: Tail = try .init(std.testing.allocator);
    defer tail.deinit();
    try tail.writer.writeAll("first");
    try std.testing.expect(!tail.cut());
    try std.testing.expectEqualStrings("first", tail.written());
    for (0..100) |_| try tail.writer.splatByteAll(0, 1000);
    try tail.writer.writeAll("LAST LINE\n");
    try std.testing.expect(tail.cut());
    try std.testing.expectEqual(max_output, tail.written().len);
    try std.testing.expectStringEndsWith(tail.written(), "\x00LAST LINE\n");
}

/// A step completed as a build sends it: failed, an error bundle of one word and three string bytes,
/// and two files, one in the local cache and one in Zig's library.
fn writeStep(w: *std.Io.Writer) !void {
    try w.writeStruct(Message.BuildStepCompleted{
        .step_index = @fromBackingInt(7),
        .status = .failure,
        .error_bundle = .{ .extra_len = 1, .string_bytes_len = 3 },
        .generated_files_len = 2,
    }, .little);
    try w.writeInt(u32, 0xaabbccdd, .little);
    try w.writeAll("ab\x00");
    try w.writeStruct(Message.GeneratedFile{ .index = @fromBackingInt(3), .path_len = 5 }, .little);
    try w.writeStruct(Message.GeneratedFile{ .index = @fromBackingInt(4), .path_len = 1 }, .little);
    try w.writeByte(@backingInt(Message.PathPrefix.local_cache));
    try w.writeAll("o/x/a");
    try w.writeByte(@backingInt(Message.PathPrefix.zig_lib));
    try w.writeAll("b");
}

test "a step the build ended is read with its errors and the files it made, and one cut short is refused" {
    if (@import("builtin").target.os.tag == .windows) return error.SkipZigTest; // The paths are POSIX's.
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bytes: std.Io.Writer.Allocating = .init(a);
    try writeStep(&bytes.writer);
    const options: Options = .{ .argv = &.{}, .root = "/w", .cache = "/w/cache" };
    const step = try completed(a, bytes.written(), options);
    try std.testing.expectEqual(@as(u32, 7), @backingInt(step.index));
    try std.testing.expectEqual(.failure, step.status);
    try std.testing.expectEqualSlices(u8, "\x01\x00\x00\x00\x03\x00\x00\x00\xdd\xcc\xbb\xaaab\x00", step.errors);
    try std.testing.expectEqual(1, step.files.len);
    try std.testing.expectEqualStrings("/w/cache/o/x/a", step.file(@fromBackingInt(3)).?);
    try std.testing.expectEqual(null, step.file(@fromBackingInt(4)));
    for (0..bytes.written().len) |len| try std.testing.expectError(error.MalformedBuildStep, completed(a, bytes.written()[0..len], options));
}

test "a step whose counts are past what a frame holds is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][3]u32{ .{ std.math.maxInt(u32), std.math.maxInt(u32), 0 }, .{ 0, 0, std.math.maxInt(u32) }, .{ 0, 1, 0 } }) |counts| {
        var bytes: std.Io.Writer.Allocating = .init(a);
        try bytes.writer.writeStruct(Message.BuildStepCompleted{
            .step_index = @fromBackingInt(0),
            .status = .success,
            .error_bundle = .{ .extra_len = counts[0], .string_bytes_len = counts[1] },
            .generated_files_len = counts[2],
        }, .little);
        try std.testing.expectError(error.MalformedBuildStep, completed(a, bytes.written(), .{ .argv = &.{}, .root = "/w" }));
    }
}

test "a file of the build is spelled as the session spells the project, whichever path the build names it by" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][4][]const u8{
        .{ "/tmp/p", "/private/tmp/p", "/private/tmp/p/src/root.zig", "/tmp/p/src/root.zig" },
        .{ "/tmp/p", "/private/tmp/p", "/tmp/p/src/root.zig", "/tmp/p/src/root.zig" },
        // Another directory's file, one of a longer name among them.
        .{ "/tmp/p", "/private/tmp/p", "/private/tmp/pair/root.zig", "/private/tmp/pair/root.zig" },
        .{ "/tmp/p", "/private/tmp/p", "/zig/lib/std/std.zig", "/zig/lib/std/std.zig" },
        // A link to the directory it is in.
        .{ "/a/link", "/a", "/a/src/root.zig", "/a/link/src/root.zig" },
        .{ "/a/link", "/a", "/a/link/src/root.zig", "/a/link/src/root.zig" },
        .{ "/w", "/w", "/w/root.zig", "/w/root.zig" },
    }) |case| try std.testing.expectEqualStrings(case[3], try spelled(arena.allocator(), case[0], case[1], case[2]));
}
