//! The package's compiled roots, kept current as its files are saved: one build that stays open
//! (`bay dev --listen=-` for a package bay develops, `zig build --listen=-` for another),
//! configured for x86_64 Linux, asked once over the build protocol for the
//! package's `preflight-compiled-roots` step with its files watched. The step is the gate's own:
//! preflight declares it, and its lint reads the same objects, so a type the editor shows is the
//! type the lint decides with. Each build the session completes installs the roots under
//! `prefix/compiled-roots`, each read into a `glint.Compiled`; a build.zig change configures the
//! build again, and the session asks again. A package whose build has no such step has no
//! compiled roots: its types are the ones its source writes. The build is not incremental
//! (`-fincremental`): Zig's incremental linker lays DWARF out apart (units with gaps between
//! them, names by `strx` index), which glint does not read, and the gate's objects are not
//! incremental either.
const std = @import("std");
const aegis = @import("aegis");
const conduit = @import("conduit");
const glint = @import("glint");
const build = @import("gantry.zig").build;
const seam = @import("input.zig");
const C = std.Build.Configuration;
const log = std.log.scoped(.comlink);
/// A build's time and its roots' reading, as logged.
const Elapsed = aegis.units.Duration(.nanosecond, i96);

/// The step that compiles the roots, as preflight names it (`preflight/src/compiled.zig`).
pub const step_name = "preflight-compiled-roots";
/// Where under the install prefix the step puts the roots, each `<name>.o`.
pub const directory = "compiled-roots";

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

/// What the session reports, in the order the build does.
pub const Update = union(enum) {
    /// A build began: it compiles each file as it was saved before now.
    started,
    /// The build that began last ended with its roots, the receiver's to `destroy`.
    built: *Compilation,
    /// The build that began last ended without roots (the step failed, or one did not load).
    failed,
};

pub const Options = struct {
    /// The build that serves its protocol on standard output: `bay dev --listen=-`, or `zig
    /// build --listen=-`.
    argv: []const []const u8,
    /// The package's directory, absolute: where the build runs, and what the roots name files under.
    root: []const u8,
    /// The install prefix, absolute: the session's own, cleared as it starts.
    prefix: []const u8,
    /// The build's local cache, absolute (`--cache-dir`): the session's, kept from one session
    /// to the next. Not the one `ZIG_LOCAL_CACHE_DIR` names, which other builds write and
    /// prune: a configuration the build cached there and reads back (`c/<digest>`) went
    /// missing under it on CI.
    cache: []const u8,
    /// The build's environment; null inherits the server's, as an editor's session does.
    environ: ?*const std.process.Environ.Map = null,
};

/// The command that serves a package's build protocol: `bay dev` when its manifest declares
/// development dependencies (bay's, where preflight is one), else `zig build`.
pub fn command(a: std.mem.Allocator, manifest: ?[]const u8, zig: []const u8, bay: []const u8) ![]const []const u8 {
    const developed = if (manifest) |bytes| try developedWithBay(a, bytes) else false;
    return if (developed) a.dupe([]const u8, &.{ bay, "dev", "--listen=-" }) else a.dupe([]const u8, &.{ zig, "build", "--listen=-" });
}

/// Whether the manifest `bytes` declares `.dev_dependencies`.
pub fn developedWithBay(a: std.mem.Allocator, bytes: []const u8) !bool {
    const source = try a.dupeSentinel(u8, bytes, 0);
    defer a.free(source);
    var tree = try std.zig.Ast.parse(a, source, .{ .mode = .zon });
    defer tree.deinit(a);
    var buffer: [2]std.zig.Ast.Node.Index = undefined;
    const fields = (tree.fullStructInit(&buffer, tree.nodeData(.root).node) orelse return false).ast.fields;
    for (fields) |field| {
        if (std.mem.eql(u8, tree.tokenSlice(tree.firstToken(field) - 2), "dev_dependencies")) return true;
    }
    return false;
}

/// Runs the session until it is cancelled or the build ends, telling `sink.update(Update)`
/// each build. `error.NoCompiledRootsStep`: the build declares no `preflight-compiled-roots`.
pub fn watch(gpa: std.mem.Allocator, io: std.Io, options: Options, sink: anytype) !void {
    std.Io.Dir.cwd().deleteTree(io, options.prefix) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => log.warn("the compiled roots' prefix {s} was not cleared ({t}): a root since removed may load", .{ options.prefix, err }),
    };
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.appendSlice(gpa, options.argv);
    try argv.appendSlice(gpa, &.{ "-Dtarget=x86_64-linux", "--prefix", options.prefix, "--cache-dir", options.cache });
    var child = try conduit.Child.spawn(gpa, io, .{
        .argv = argv.items,
        .cwd = options.root,
        .environ = options.environ,
        .descendants = .contain,
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .pipe } },
    });
    // The build, and every compiler it started, ends with the session, however it ends.
    defer child.deinit(io);
    var stdin = child.takeStdin() orelse return error.BuildProtocolPipe;
    defer stdin.deinit(io);
    var stdout = child.takeStdout() orelse return error.BuildProtocolPipe;
    defer stdout.deinit(io);
    var stderr = child.takeStderr() orelse return error.BuildProtocolPipe;
    defer stderr.deinit(io);
    // What the build writes to stderr is why it did not configure, build or go on: its end is
    // kept, and logged where the session says so.
    var said: Said = .{};
    var draining = try io.concurrent(drain, .{ stderr.borrow().*, io, &said });
    defer draining.cancel(io);
    var in_buffer: [64 * 1024]u8 = undefined;
    var from = seam.build(io, stdout.borrow().*, &in_buffer);
    const r = &from.interface;
    var out_buffer: [64]u8 = undefined;
    var to = stdin.borrow().writerStreaming(io, &out_buffer);
    var session: Session = .{ .gpa = gpa, .io = io, .options = options, .to = &to.interface, .said = &said };
    // A read that fails says why on the reader (`error.Canceled` as the session ends), not in
    // the error it returns.
    while (true) {
        const header = r.takeStruct(std.zig.Server.Message.Header, .little) catch |err| return session.ended(from.err orelse err);
        session.message(r, header, sink) catch |err| return session.ended(from.err orelse err);
    }
}

/// The end of what the build wrote to stderr, kept as it writes it.
const Said = struct {
    kept: aegis.Guarded(Tail) = .init(.{}),

    const size = 8 * 1024;
    /// The last bytes written, the oldest first.
    const Tail = struct { bytes: [size]u8 = undefined, len: usize = 0 };

    fn keep(said: *Said, io: std.Io, chunk: []const u8) void {
        var guard = said.kept.acquireYieldingUncancelable(io);
        defer guard.deinit();
        const tail = guard.value();
        const fresh = chunk[chunk.len -| size..];
        const kept = @min(tail.len, size - fresh.len);
        @memmove(tail.bytes[0..kept], tail.bytes[tail.len - kept .. tail.len]);
        @memcpy(tail.bytes[kept..][0..fresh.len], fresh);
        tail.len = kept + fresh.len;
    }

    /// What is kept, copied to `out`.
    fn copy(said: *Said, io: std.Io, out: *[size]u8) []const u8 {
        var guard = said.kept.acquireYieldingUncancelable(io);
        defer guard.deinit();
        const tail = guard.value();
        @memcpy(out[0..tail.len], tail.bytes[0..tail.len]);
        return out[0..tail.len];
    }
};

/// Reads the build's stderr into `said` until it ends.
fn drain(file: std.Io.File, io: std.Io, said: *Said) void {
    var buffer: [4096]u8 = undefined;
    var reader = seam.buildErrors(io, file, &buffer);
    while (true) {
        const got = reader.interface.peekGreedy(1) catch |err| switch (err) {
            // The build closed it as it ended.
            error.EndOfStream => return,
            // Cancelled with the session, or not readable: nothing more of it is kept.
            error.ReadFailed => return log.debug("the build's stderr is read no further: {t}", .{reader.err orelse err}),
        };
        said.keep(io, got);
        reader.interface.toss(got.len);
    }
}

const Session = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    options: Options,
    to: *std.Io.Writer,
    /// Whether the build watches files (its handshake says): without, each build is asked for.
    watching: bool = false,
    /// The step asked for, in the configuration the build last named.
    step: ?C.Step.Index = null,
    /// How the step ended in the build running, once it has.
    status: ?std.zig.Server.Message.BuildStepCompleted.Status = null,
    /// When the build running began: each build's time and its roots' reading are logged.
    began: ?std.Io.Timestamp = null,
    said: *Said,

    /// Logs what the build last wrote to stderr, after `why`.
    fn tell(s: *Session, comptime why: []const u8, args: anytype) void {
        var out: [Said.size]u8 = undefined;
        log.warn(why ++ "; the build wrote:\n{s}", args ++ .{s.said.copy(s.io, &out)});
    }

    /// The session's end with `err`: a cancel is the caller's, and a build without the step is
    /// no failure of the build's; any other is said with what the build wrote.
    fn ended(s: *Session, err: anyerror) anyerror {
        switch (err) {
            error.Canceled, error.NoCompiledRootsStep => {},
            else => s.tell("the build's session ended ({t})", .{err}),
        }
        return err;
    }

    fn message(s: *Session, r: *std.Io.Reader, header: std.zig.Server.Message.Header, sink: anytype) !void {
        switch (header.tag) {
            .bsp_handshake => {
                if (header.bytes_len < @sizeOf(std.zig.Server.Message.Handshake)) return error.MalformedBuildHandshake;
                const hello = try r.takeStruct(std.zig.Server.Message.Handshake, .little);
                if (hello.version != std.zig.Server.build_system_version) return error.UnsupportedBuildProtocol;
                s.watching = hello.flags.file_system_watch_supported;
                try r.discardAll(header.bytes_len - @sizeOf(std.zig.Server.Message.Handshake));
            },
            // The first configuration, or one made again after build.zig changed: the build
            // waits to be asked for steps.
            .bsp_configuration => {
                if (header.bytes_len == 0 or header.bytes_len > max_path) return error.MalformedConfigurationPath;
                const named = try r.take(header.bytes_len);
                s.step = try s.configured(named);
                try s.ask();
            },
            .bsp_configuration_failed => {
                // The build waits for build.zig to change, and configures again.
                try r.discardAll(header.bytes_len);
                s.tell("the build did not configure: the compiled roots wait for build.zig to change", .{});
            },
            .bsp_build_started => {
                try r.discardAll(header.bytes_len);
                s.status = null;
                s.began = .now(s.io, .awake);
                sink.update(.started);
            },
            .bsp_step_completed => {
                if (header.bytes_len < @sizeOf(std.zig.Server.Message.BuildStepCompleted)) return error.MalformedStepCompleted;
                const completed = try r.takeStruct(std.zig.Server.Message.BuildStepCompleted, .little);
                try r.discardAll(header.bytes_len - @sizeOf(std.zig.Server.Message.BuildStepCompleted));
                if (s.step) |step| if (completed.step_index == step) {
                    s.status = completed.status;
                };
            },
            .bsp_build_completed => {
                try r.discardAll(header.bytes_len);
                const status = s.status orelse .skipped;
                s.status = null;
                if (status != .success) {
                    s.tell("the compiled roots did not build ({t}): types stay as the last build left them", .{status});
                    return sink.update(.failed);
                }
                const built: Elapsed = .fromIoDuration(if (s.began) |began| began.untilNow(s.io, .awake) else .zero, .exact);
                const reading: std.Io.Timestamp = .now(s.io, .awake);
                const compilation = s.load() catch |err| switch (err) {
                    error.Canceled, error.OutOfMemory => |e| return e,
                    else => {
                        log.warn("the compiled roots did not load ({t}): types stay as the last build left them", .{err});
                        return sink.update(.failed);
                    },
                };
                const read: Elapsed = .fromIoDuration(reading.untilNow(s.io, .awake), .exact);
                log.info("compiled roots: {d} built in {f}, read in {f}", .{ compilation.roots.len, built, read });
                sink.update(.{ .built = compilation });
            },
            else => try r.discardAll(header.bytes_len),
        }
    }

    /// The step's index in the configuration at `named` (from the package's directory).
    fn configured(s: *Session, named: []const u8) !C.Step.Index {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try std.Io.Dir.path.resolveAlloc(a, &.{ s.options.root, named });
        const bytes = try seam.file(s.io, path, a, .fromRaw(256 * 1024 * 1024));
        const configuration = try build.load(a, bytes);
        return stepNamed(&configuration, step_name) orelse error.NoCompiledRootsStep;
    }

    /// Asks the build for the step, watched where it can watch.
    fn ask(s: *Session) !void {
        const step = s.step.?;
        try s.to.writeStruct(std.zig.Client.Message.Header{
            .tag = .bsp_build_steps,
            .bytes_len = @sizeOf(std.zig.Client.Message.BuildSteps) + @sizeOf(C.Step.Index),
        }, .little);
        try s.to.writeStruct(std.zig.Client.Message.BuildSteps{ .step_count = 1, .flags = .{ .watch = s.watching } }, .little);
        try s.to.writeInt(u32, @backingInt(step), .little);
        try s.to.flush();
    }

    /// The roots the build installed, each read.
    fn load(s: *Session) !*Compilation {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const installed = try std.Io.Dir.path.join(a, &.{ s.options.prefix, directory });
        const paths = try seam.directoryFiles(s.io, installed, a, ".o");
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

/// The top-level step of `c` named `wanted`.
fn stepNamed(c: *const C, wanted: []const u8) ?C.Step.Index {
    for (c.steps, 0..) |step, index| {
        if (step.extended.cast(c, C.Step.TopLevel) == null) continue;
        if (std.mem.eql(u8, step.name.slice(c), wanted)) return @fromBackingInt(@intCast(index));
    }
    return null;
}

test "a manifest with development dependencies is bay's" {
    const a = std.testing.allocator;
    try std.testing.expect(try developedWithBay(a, ".{ .name = .x, .version = \"0.1.0\", .dev_dependencies = .{} }"));
    try std.testing.expect(!try developedWithBay(a, ".{ .name = .x, .version = \"0.1.0\", .dependencies = .{} }"));
    const argv = try command(a, ".{ .dev_dependencies = .{} }", "zig", "bay");
    defer a.free(argv);
    try std.testing.expectEqualStrings("bay", argv[0]);
    const plain = try command(a, null, "zig", "bay");
    defer a.free(plain);
    try std.testing.expectEqualStrings("zig", plain[0]);
}
