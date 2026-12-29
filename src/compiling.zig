//! The package compiled as its files are saved, for what the compiler says of it: the errors it
//! gives and the types its binaries state, both of one build. Any package with a `build.zig` is, and
//! none declares anything for it. The build (`bay dev` for a package bay develops, `zig build` for
//! another) is asked over its protocol (`building`) for the compiles of the package's own source among
//! its steps, once as the session starts and again after each save, one build at a time: a save made
//! while one runs stops it, as what it would say is of a text that is gone. Only compiles are made, and
//! what they read (generated files, dependencies): nothing is installed, and no program of the
//! package's is run.
//! Which compiles, and which of them state types: `chosen`; why one build a save and not the
//! protocol's watched session: `docs/design.md`, "The builds".
//! The build is not incremental (`-fincremental`): Zig's incremental linker leaves the line of
//! what only moved, and a package's gate builds none either.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const glint = @import("glint");
const building = @import("building.zig");
const faults = @import("faults.zig");
const seam = @import("input.zig");
const Workspace = @import("Workspace.zig");
const Parse = Workspace.Parse;
const C = building.Configuration;
const Directory = building.Directory;
const log = std.log.scoped(.comlink);
/// A build's time and its binaries' reading, as logged.
const Elapsed = aegis.units.Duration(.nanosecond, i96);

/// The types one binary states: held by the compilation of each build that gave it, and by the session
/// for the next build.
pub const Binary = aegis.Shared(glint.Compiled, glint.Compiled.deinit);

/// The types one completed build gave, on `gpa`: each binary it made that glint reads, with its
/// files named under the package's directory; `roots` is what `glint.Typed.compiled` takes, and
/// holds one at least.
pub const Compilation = struct {
    gpa: std.mem.Allocator,
    loaded: []Binary,
    roots: []*const glint.Compiled,

    pub fn destroy(self: *Compilation) void {
        const gpa = self.gpa;
        for (self.loaded) |*each| each.release();
        gpa.free(self.loaded);
        gpa.free(self.roots);
        gpa.destroy(self);
    }
};

/// What one completed build gave: its types, where a compile made a binary glint reads, and the
/// errors of the ones that failed, by the file each is shown in, on `arena`.
pub const Built = struct {
    compilation: ?*Compilation,
    errors: Errors,

    pub fn discard(built: Built) void {
        if (built.compilation) |compilation| compilation.destroy();
        built.errors.deinit();
    }
};

/// The errors of one build, all on `arena`.
pub const Errors = struct {
    arena: std.heap.ArenaAllocator,
    files: []const faults.File = &.{},
    /// Who says them, as a diagnostic names it: the compiler, and the machine it compiled for where
    /// that is not this one, as an error may be that machine's alone.
    source: []const u8 = "zig",

    pub fn deinit(errors: Errors) void {
        errors.arena.deinit();
    }
};

/// What the session reports, in the order its builds run.
pub const Update = union(enum) {
    /// A build began, at this time of the real clock: it compiles each file as it was before then.
    started: std.Io.Timestamp,
    /// The build that began last ran to its end: what it gave is the receiver's.
    built: Built,
    /// The build that began last said nothing of the package: a save stopped it, or it did not run.
    failed,

    /// Lets go of an update no one takes.
    pub fn discard(update: Update) void {
        switch (update) {
            .built => |built| built.discard(),
            .started, .failed => {},
        }
    }
};

pub const Options = struct {
    /// The package's build, to which the session adds its options: `bay dev`, or `zig build`.
    argv: []const []const u8,
    /// The package's directory, absolute, as the session spells it: where the build runs, and what
    /// the binaries name files under.
    root: []const u8,
    /// The build's local cache, absolute (`--cache-dir`): comlink's own, kept from one build to
    /// the next, and shared by the sessions on a project as Zig's own is. Not the one
    /// `ZIG_LOCAL_CACHE_DIR` names, which other builds write and prune: a configuration the build
    /// cached there and reads back (`c/<digest>`) went missing under it on CI.
    cache: []const u8,
    /// The build's environment; null inherits the server's, as an editor's session does.
    environ: ?*const std.process.Environ.Map = null,
};

/// A save told to the session: a queue of one holds as many as came while a build started.
pub const Saved = enum(u8) { saved };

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

/// Compiles the package now, and again after the saves `saves` tells of, telling
/// `sink.update(Update)` each build, until cancelled or `saves` closes. A save made while a build
/// runs ends it, and the next begins at once.
pub fn run(gpa: std.mem.Allocator, io: std.Io, options: Options, saves: *std.Io.Queue(Saved), sink: anytype) !void {
    var session: Session = .{ .gpa = gpa, .io = io, .options = options };
    defer letGoOf(gpa, &session.binaries);
    while (true) {
        sink.update(.{ .started = .now(io, .real) });
        const ended = session.untilSaved(saves) catch |err| switch (err) {
            error.Closed => return,
            else => |other| return other,
        };
        sink.update(if (ended.built) |built| .{ .built = built } else .failed);
        if (ended.saved) continue;
        _ = saves.getOne(io) catch |err| switch (err) {
            error.Closed => return,
            error.Canceled => |e| return e,
        };
    }
}

/// The machine a compile's types are read of: the one whose binaries Zig's own x86_64 backend
/// writes, with the types glint reads (`glint.Compiled.load`).
const typed_target = "x86_64-linux";
/// Whether this machine is that one: a build for it then takes no `-Dtarget`, and finds the
/// system's libraries as the user's own build does.
const on_typed_target = builtin.target.cpu.arch == .x86_64 and builtin.target.os.tag == .linux;

/// How far an error in a dependency or in Zig's library is followed back to a line of the package's.
const reference_trace = "-freference-trace=32";

/// A binary, and its file as it was read.
const Held = struct { binary: Binary, stamp: Workspace.Stamp };

/// Binaries by their path.
const Binaries = std.array_hash_map.String(Held);

fn letGoOf(gpa: std.mem.Allocator, given: *Binaries) void {
    for (given.keys(), given.values()) |path, *held| {
        gpa.free(path);
        held.binary.release();
    }
    given.deinit(gpa);
}

const Session = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    options: Options,
    /// Whether the build takes a target (`b.standardTargetOptions`), as far as the last one said.
    targeted: bool = true,
    /// Those of the last build that gave types: one the next build leaves as it is is not read again.
    binaries: Binaries = .empty,

    /// The two ends a build has: its own, or a save that makes it needless.
    const End = union(enum) {
        built: anyerror!?Built,
        saved: (std.Io.QueueClosedError || std.Io.Cancelable)!Saved,
    };

    /// One build, ended by a save where one comes first: what it gave (null where it said nothing,
    /// logged), and whether a save came.
    fn untilSaved(s: *Session, saves: *std.Io.Queue(Saved)) !struct { built: ?Built, saved: bool } {
        var storage: [2]End = undefined;
        var racing: std.Io.Select(End) = .init(s.io, &storage);
        errdefer while (racing.cancel()) |late| switch (late) {
            .built => |result| letGo(result),
            .saved => {},
        };
        try racing.concurrent(.built, buildOnce, .{s});
        try racing.concurrent(.saved, std.Io.Queue(Saved).getOne, .{ saves, s.io });
        var given: anyerror!?Built = @as(?Built, null);
        var saved = false;
        var closed = false;
        // The first to end ends the other, which may have ended by itself as well.
        var end: ?End = try racing.await();
        while (end) |each| : (end = racing.cancel()) switch (each) {
            .built => |result| given = result,
            .saved => |result| if (result) |_| {
                saved = true;
            } else |err| {
                if (err == error.Closed) closed = true;
            },
        };
        if (closed) {
            letGo(given);
            return error.Closed;
        }
        const built: ?Built = given catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            // Stopped by the save.
            error.Canceled => null,
            else => none: {
                log.warn("the package's build did not run ({t}): what the last one said of it stays", .{err});
                break :none null;
            },
        };
        return .{ .built = built, .saved = saved };
    }

    fn letGo(result: anyerror!?Built) void {
        const given = result catch |err| return log.debug("a build ended with the session: {t}", .{err});
        if (given) |built| built.discard();
    }

    /// One build: configured for the machine types are read of where the build takes a target, and
    /// for its own where it does not. Of a package that does not configure, `build.zig`'s errors; null
    /// where there are none, which is logged.
    fn buildOnce(s: *Session) anyerror!?Built {
        var arena: std.heap.ArenaAllocator = .init(s.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const both = [_]bool{ true, false };
        // A build that takes no target refuses the option before it configures.
        const tries: []const bool = if (on_typed_target or !s.targeted) both[1..] else &both;
        const directory: Directory = .{ .spelled = s.options.root, .real = try building.realPath(a, s.io, s.options.root) };
        for (tries, 1..) |targeted, count| {
            var asked: building.Program = undefined;
            try asked.start(s.gpa, s.io, .{ .argv = try s.command(a, targeted), .root = s.options.root, .cache = s.options.cache, .environ = s.options.environ });
            defer asked.end();
            // A build given an option it does not take writes so and ends: over the protocol it says nothing.
            const answer: ?building.Said = asked.configuration(a) catch |err| if (err == error.EndOfStream) null else return err;
            if (answer) |said| switch (said) {
                .configured => |configuration| {
                    s.targeted = targeted or takesTarget(&configuration);
                    var built = s.compile(a, &asked, &configuration, directory) catch |err| switch (err) {
                        error.OutOfMemory, error.Canceled => |halt| return halt,
                        else => |other| {
                            log.warn("the package's build stopped; it wrote:\n{s}", .{try asked.said()});
                            return other;
                        },
                    };
                    if (targeted) built.errors.source = "zig (" ++ typed_target ++ ")";
                    return built;
                },
                .refused => |bundle| {
                    const errors = try s.gather(directory, &.{bundle});
                    // A build script the compiler refuses is refused for any machine.
                    if (errors.files.len != 0) return .{ .compilation = null, .errors = errors };
                    errors.deinit();
                },
            };
            if (count == tries.len)
                log.warn("the package's build did not configure: what the last one said of it stays; it wrote:\n{s}", .{try asked.said()});
        }
        return null;
    }

    fn command(s: *const Session, a: std.mem.Allocator, targeted: bool) std.mem.Allocator.Error![]const []const u8 {
        const own: []const []const u8 = &.{ "--listen=-", "--cache-dir", s.options.cache, reference_trace };
        const target: []const []const u8 = if (targeted) &.{"-Dtarget=" ++ typed_target} else &.{};
        return std.mem.concat(a, []const u8, &.{ s.options.argv, own, target });
    }

    /// Has the configured build make the compiles `chosen` picks, and reads the errors and the
    /// binaries they give.
    fn compile(s: *Session, a: std.mem.Allocator, asked: *building.Program, c: *const C, directory: Directory) !Built {
        const began: std.Io.Timestamp = .now(s.io, .awake);
        const compiles = try chosen(a, c, directory);
        const steps = try a.alloc(building.StepIndex, compiles.len);
        for (steps, compiles) |*step, each| step.* = each.step;
        const ended: []const building.Step = if (steps.len == 0) &.{} else try asked.make(a, steps);
        // What was made is told by now: how the build runner itself ends says nothing of it
        // (`docs/design.md`, "The builds").
        asked.finish() catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => log.debug("the build runner did not end by itself ({t})", .{err}),
        };
        const built: Elapsed = .fromIoDuration(began.untilNow(s.io, .awake), .exact);
        const reading: std.Io.Timestamp = .now(s.io, .awake);
        var bundles: std.ArrayList([]const u8) = .empty;
        // A step made for another, a dependency's compile among them, fails that one with it.
        for (ended) |step| if (step.errors.len != 0) try bundles.append(a, step.errors);
        const errors = try s.gather(directory, bundles.items);
        errdefer errors.deinit();
        const compilation = try s.load(try binaries(a, compiles, ended));
        const read: Elapsed = .fromIoDuration(reading.untilNow(s.io, .awake), .exact);
        log.info("compiled: {d} of the package's compiles in {f}, {d} read for types in {f}, errors in {d} files", .{ compiles.len, built, if (compilation) |made| made.roots.len else 0, read, errors.files.len });
        return .{ .compilation = compilation, .errors = errors };
    }

    /// The errors in `bundles` by the file of the package each is shown in.
    fn gather(s: *Session, directory: Directory, bundles: []const []const u8) !Errors {
        var errors: Errors = .{ .arena = .init(s.gpa) };
        errdefer errors.deinit();
        const a = errors.arena.allocator();
        var gathered: faults.Gathered = .{ .a = a };
        for (bundles) |bundle| {
            const found = faults.read(a, try a.dupe(u8, bundle)) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.MalformedErrorBundle => {
                    log.warn("a step's errors are no error bundle of this Zig's", .{});
                    continue;
                },
            };
            try gathered.add(found, Placing{ .io = s.io, .directory = directory });
        }
        errors.files = try gathered.result();
        return errors;
    }

    /// Each binary at `paths` glint reads types from. One it does not read (another machine's, one
    /// LLVM wrote) gives none, which is no failure of the build's.
    fn load(s: *Session, paths: []const []const u8) !?*Compilation {
        var now: Binaries = .empty;
        errdefer letGoOf(s.gpa, &now);
        for (paths) |path| {
            if (now.contains(path)) continue;
            var held = s.binaryAt(path) catch |err| switch (err) {
                error.Canceled, error.OutOfMemory => |halt| return halt,
                else => {
                    log.info("{s} gives no types ({t})", .{ path, err });
                    continue;
                },
            };
            errdefer held.binary.release();
            const kept = try s.gpa.dupe(u8, path);
            errdefer s.gpa.free(kept);
            try now.put(s.gpa, kept, held);
        }
        if (now.count() == 0) {
            now.deinit(s.gpa);
            return null;
        }
        const compilation = try s.gpa.create(Compilation);
        errdefer s.gpa.destroy(compilation);
        const loaded = try s.gpa.alloc(Binary, now.count());
        errdefer s.gpa.free(loaded);
        const roots = try s.gpa.alloc(*const glint.Compiled, now.count());
        for (loaded, roots, now.values()) |*each, *root, *held| {
            each.* = held.binary.retain();
            root.* = each.get();
        }
        compilation.* = .{ .gpa = s.gpa, .loaded = loaded, .roots = roots };
        letGoOf(s.gpa, &s.binaries);
        s.binaries = now;
        return compilation;
    }

    /// The binary at `path`: the one held, where its file is as it was when that was read.
    fn binaryAt(s: *Session, path: []const u8) !Held {
        const stamp: Workspace.Stamp = .of(try std.Io.Dir.cwd().statFile(s.io, path, .{}));
        if (s.binaries.getPtr(path)) |held| if (std.meta.eql(held.stamp, stamp)) return .{ .binary = held.binary.retain(), .stamp = stamp };
        var made = try glint.Compiled.load(s.gpa, s.io, path, s.options.root);
        errdefer made.deinit();
        return .{ .binary = try Binary.create(s.gpa, made), .stamp = stamp };
    }
};

/// The package's files as the errors of its compile are put in them (`faults.Gathered.add`).
const Placing = struct {
    io: std.Io,
    directory: Directory,

    /// The compiler names a file from the directory it runs in, or by its whole path.
    pub fn path(placing: Placing, a: std.mem.Allocator, given: []const u8) std.mem.Allocator.Error![]const u8 {
        return building.spelled(a, placing.directory.spelled, placing.directory.real, try std.Io.Dir.path.resolveAlloc(a, &.{ placing.directory.spelled, given }));
    }

    pub fn own(placing: Placing, file: []const u8) bool {
        return packaged(placing.directory, file);
    }

    /// What the file holds now: the text the compiler read, but where another program wrote it
    /// since, which its line then says (`faults.spanIn`).
    pub fn text(placing: Placing, a: std.mem.Allocator, file: []const u8) (std.mem.Allocator.Error || std.Io.Cancelable)!?[]const u8 {
        return seam.file(placing.io, file, a, .fromRaw(Workspace.max_file)) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => error.Canceled,
            else => null,
        };
    }

    pub fn unplaced(_: Placing, message: []const u8) void {
        log.warn("the package's compile: {s}", .{message});
    }
};

/// Whether the configured build has a `target` option.
fn takesTarget(c: *const C) bool {
    for (c.available_options) |option| if (std.mem.eql(u8, option.name.slice(c), "target")) return true;
    return false;
}

/// The binary of each compile in `compiles` that ended well and made one glint could read: a
/// static library is an archive of objects, which it does not.
fn binaries(a: std.mem.Allocator, compiles: []const Compile, ended: []const building.Step) std.mem.Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (compiles) |each| for (ended) |step| {
        if (step.index != each.step or step.status != .success) continue;
        const path = step.file(each.binary orelse continue) orelse continue;
        const extension = std.Io.Dir.path.extension(path);
        if (std.mem.eql(u8, extension, ".a") or std.mem.eql(u8, extension, ".lib")) continue;
        try out.append(a, path);
    };
    return out.items;
}

/// A compile step of the package's own source, and the binary it makes, if it makes one
/// (`-fno-emit-bin` does not: such a step gives errors and no types).
const Compile = struct { step: building.StepIndex, binary: ?C.GeneratedFileIndex };

/// The steps a user's builds start from by custom, whose compiles are the package's: the one plain
/// `zig build` makes is `Configuration.default_step`.
const entrances = [_][]const u8{ "check", "test" };

/// The compiles that say what the package's source is, each once: where the build declares the
/// step glint names (`glint.Compiled.step_name`), the ones it is made of, as a gate reads those
/// and an editor then shows the types the gate decides with. In any other build, the ones the
/// default step and `entrances` reach whose root is a file of the package's. A test that expects
/// errors is left out. A build may compile one root for many machines and modes: one compile of
/// each root is made, tests apart from the rest, the one whose types can be read first.
fn chosen(a: std.mem.Allocator, c: *const C, directory: Directory) std.mem.Allocator.Error![]const Compile {
    var reached: std.array_hash_map.Auto(building.StepIndex, void) = .empty;
    const declared = stepNamed(c, glint.Compiled.step_name);
    if (declared) |step| try reached.put(a, step, {}) else {
        try reached.put(a, c.default_step, {});
        for (entrances) |each| if (stepNamed(c, each)) |step| try reached.put(a, step, {});
    }
    var next: usize = 0;
    while (next < reached.count()) : (next += 1) for (reached.keys()[next].ptr(c).deps.slice(c)) |step| try reached.put(a, step, {});

    const Kept = struct { compile: Compile, suits: u8 };
    var roots: std.array_hash_map.String(Kept) = .empty;
    for (reached.keys()) |index| {
        const each = index.ptr(c).extended.cast(c, C.Step.Compile) orelse continue;
        if (each.flags4.expect_errors != .none) continue;
        const module = each.root_module.get(c);
        const own = try ownSource(a, c, module.root_source_file, directory);
        if (declared == null and own == null) continue;
        const kind: []const u8 = if (each.flags3.kind.isTest()) "test" else "program";
        // Every compile of the declared step is one the gate reads: none stands for another.
        const key = if (declared != null) try a.print("{d}", .{@backingInt(index)}) else try a.print("{s} {s}", .{ kind, own.? });
        const suits = suited(c, module, each.generated_bin.value != null);
        const found = try roots.getOrPut(a, key);
        if (found.found_existing and found.value_ptr.suits >= suits) continue;
        found.value_ptr.* = .{ .compile = .{ .step = index, .binary = each.generated_bin.value }, .suits = suits };
    }
    const out = try a.alloc(Compile, roots.count());
    for (out, roots.values()) |*compile, kept| compile.* = kept.compile;
    return out;
}

/// How far a compile of `module` can give types: a binary before none, then the machine they are
/// read of, then a Debug build, which Zig's own backend makes.
fn suited(c: *const C, module: C.Module, emitted: bool) u8 {
    const of_target = if (module.resolved_target.get(c)) |target| target: {
        const flags = target.result.get(c).flags;
        break :target flags.cpu_arch == .x86_64 and flags.os_tag == .linux;
    } else false;
    const debug = module.flags.optimize == .debug or module.flags.optimize == .default;
    var suits: u8 = 0;
    if (emitted) suits += 4;
    if (of_target) suits += 2;
    if (debug) suits += 1;
    return suits;
}

/// The path of a module's root file where it is one of the package's own: below its directory, and
/// no copy of a dependency there (`zig-pkg`) or a file of a cache. Null for any other, and for one
/// the build generates.
fn ownSource(a: std.mem.Allocator, c: *const C, index: C.LazyPath.OptionalIndex, directory: Directory) std.mem.Allocator.Error!?[]const u8 {
    const path = try building.sourcePath(a, c, index.unwrap() orelse return null, directory) orelse return null;
    return if (packaged(directory, path)) path else null;
}

fn packaged(directory: Directory, path: []const u8) bool {
    const base = for ([_][]const u8{ directory.spelled, directory.real }) |each| {
        if (building.below(each, path)) break each;
    } else return false;
    var parts = std.mem.tokenizeAny(u8, path[base.len..], if (builtin.target.os.tag == .windows) "/\\" else "/");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "zig-pkg") or std.mem.eql(u8, part, ".zig-cache")) return false;
    }
    return true;
}

/// The top-level step of `c` named `wanted`.
fn stepNamed(c: *const C, wanted: []const u8) ?building.StepIndex {
    for (c.steps, 0..) |step, index| {
        if (step.extended.cast(c, C.Step.TopLevel) == null) continue;
        if (std.mem.eql(u8, step.name.slice(c), wanted)) return @fromBackingInt(@intCast(index)); // safe: steps are counted in u32
    }
    return null;
}

test "a source below the package's directory is its own, and one of a dependency's copy or a cache is not" {
    if (builtin.target.os.tag == .windows) return error.SkipZigTest; // The paths are POSIX's.
    const directory: Directory = .{ .spelled = "/tmp/p", .real = "/private/tmp/p" };
    for ([_]struct { []const u8, bool }{
        .{ "/tmp/p/src/root.zig", true },
        .{ "/private/tmp/p/src/root.zig", true },
        .{ "/tmp/pair/src/root.zig", false },
        .{ "/tmp/p/zig-pkg/x-1.0/src/root.zig", false },
        .{ "/tmp/p/.zig-cache/o/1/options.zig", false },
        .{ "/zig/lib/std/std.zig", false },
    }) |case| try std.testing.expectEqual(case[1], packaged(directory, case[0]));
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
