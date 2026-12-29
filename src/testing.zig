//! The tests of a file, and one of them run as the package's build runs it: the build compiles the
//! test's program for this machine, and the program, which speaks Zig's test protocol
//! (`std.zig.Server`, `--listen=-`), is asked for the one test. Nothing else of the build is run.
const std = @import("std");
const builtin = @import("builtin");
const aegis = @import("aegis");
const building = @import("building.zig");
const faults = @import("faults.zig");
const Ast = std.zig.Ast;
const C = building.Configuration;
const Message = std.zig.Server.Message;
const log = std.log.scoped(.comlink);

/// A test declaration: its `test` token, and its name in its file as the compiler gives it, after
/// the containers it is in: `test.it adds`, `decltest.add`, `S.test_0` for the first of no name.
pub const Test = struct { token: Ast.TokenIndex, name: []const u8 };

/// The tests of the file and of the containers its declarations name, in its order. One in a
/// container of no such name (a function's, a field's) is left out: the compiler numbers those.
pub fn of(a: std.mem.Allocator, tree: *const Ast) std.mem.Allocator.Error![]const Test {
    if (tree.mode == .zon) return &.{};
    const Within = struct { prefix: []const u8, members: []const Ast.Node.Index };
    var out: std.ArrayList(Test) = .empty;
    var left: std.ArrayList(Within) = .empty;
    try left.append(a, .{ .prefix = "", .members = tree.rootDecls() });
    while (left.pop()) |within| {
        var unnamed: u32 = 0;
        for (within.members) |member| {
            if (tree.nodeTag(member) == .test_decl) {
                const named, _ = tree.nodeData(member).opt_token_and_node;
                const name = if (named.unwrap()) |token| try nameOf(a, tree, token) orelse continue else numbered: {
                    defer unnamed += 1;
                    break :numbered try a.print("test_{d}", .{unnamed});
                };
                try out.append(a, .{ .token = tree.nodeMainToken(member), .name = try std.mem.concat(a, u8, &.{ within.prefix, name }) });
                continue;
            }
            const declared = tree.fullVarDecl(member) orelse continue;
            var buffer: [2]Ast.Node.Index = undefined;
            const container = tree.fullContainerDecl(&buffer, declared.ast.init_node.unwrap() orelse continue) orelse continue;
            const name = try identifier(a, tree.tokenSlice(declared.ast.mut_token + 1)) orelse continue;
            // The members may be in `buffer`.
            try left.append(a, .{ .prefix = try a.print("{s}{s}.", .{ within.prefix, name }), .members = try a.dupe(Ast.Node.Index, container.ast.members) });
        }
    }
    std.mem.sort(Test, out.items, {}, struct {
        fn less(_: void, one: Test, other: Test) bool {
            return one.token < other.token;
        }
    }.less);
    return out.items;
}

/// The compiler's name of the test `token` names, by a string or by the declaration it is of.
fn nameOf(a: std.mem.Allocator, tree: *const Ast, token: Ast.TokenIndex) std.mem.Allocator.Error!?[]const u8 {
    const written = tree.tokenSlice(token);
    if (tree.tokenTag(token) == .string_literal) return try a.print("test.{s}", .{try string(a, written) orelse return null});
    return try a.print("decltest.{s}", .{try identifier(a, written) orelse return null});
}

fn identifier(a: std.mem.Allocator, written: []const u8) std.mem.Allocator.Error!?[]const u8 {
    return if (std.mem.startsWith(u8, written, "@\"")) string(a, written[1..]) else written;
}

/// What the literal `written` says; null for one Zig refuses, and for one no message could carry, as
/// it is no Unicode.
fn string(a: std.mem.Allocator, written: []const u8) std.mem.Allocator.Error!?[]const u8 {
    const said = std.zig.string_literal.parseAlloc(a, written) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidLiteral => return null,
    };
    return if (std.unicode.utf8ValidateSlice(said)) said else null;
}

/// A test asked for, and the build that makes its program.
pub const Asked = struct {
    /// The package's build (`compiling.command`).
    argv: []const []const u8,
    /// The package's directory, absolute, as the session spells it.
    root: []const u8,
    /// The build's local cache, absolute.
    cache: []const u8,
    /// The test's file, absolute, and its name in it (`Test.name`).
    file: []const u8,
    name: []const u8,
    /// The build's environment; null inherits the server's.
    environ: ?*const std.process.Environ.Map = null,
};

/// What came of a test asked for.
pub const Outcome = union(enum) {
    passed,
    skipped,
    /// It ran and did not pass: why, and the end of what it wrote.
    failed: struct { why: []const u8, wrote: []const u8 },
    /// It did not run, and why.
    refused: []const u8,
};

/// Builds the program that holds the test and runs the test in it, its answer on `a`. Cancelling it
/// ends the build and the program, whichever runs.
pub fn run(gpa: std.mem.Allocator, a: std.mem.Allocator, io: std.Io, asked: Asked) !Outcome {
    var build: building.Program = undefined;
    const argv = try std.mem.concat(a, []const u8, &.{ asked.argv, &.{ "--listen=-", "--cache-dir", asked.cache } });
    try build.start(gpa, io, .{ .argv = argv, .root = asked.root, .cache = asked.cache, .environ = asked.environ });
    defer build.end();
    const configuration = switch (try build.configuration(a)) {
        .configured => |configuration| configuration,
        .refused => |bundle| return .{ .refused = try a.print("the package's build does not configure: {s}", .{try firstError(a, bundle) orelse "it says no error"}) },
    };
    const directory: building.Directory = .{ .spelled = asked.root, .real = try building.realPath(a, io, asked.root) };
    const programs = try holding(a, &configuration, directory, asked);
    var refused: ?[]const u8 = null;
    for (programs) |program| {
        if (program.own) {
            refused = refused orelse "the build gives this test's program arguments, an input or a directory it makes, which comlink does not: run it with `zig build`";
            continue;
        }
        const binary = switch (try made(a, &build, program)) {
            .binary => |path| path,
            .refused => |why| {
                refused = refused orelse why;
                continue;
            },
        };
        const name = try fullName(a, program.base, asked.file, asked.name);
        if (try ask(gpa, a, io, program, binary, asked.cache, name)) |outcome| return outcome;
    }
    return .{ .refused = refused orelse if (programs.len == 0)
        "no test the build runs has its root file in this file's directory or in one above it"
    else
        "none of the tests the build runs hold this one: none of their files imports its file or names its container, or a filter leaves it out" };
}

/// Has the build make the program: its path, or why there is none.
fn made(a: std.mem.Allocator, build: *building.Program, program: Candidate) !union(enum) { binary: []const u8, refused: []const u8 } {
    const ended = try build.make(a, &.{program.compile});
    for (ended) |step| if (step.index == program.compile and step.status == .success) {
        return .{ .binary = step.file(program.binary) orelse return error.TestProgramNotNamed };
    };
    // Its own error, or that of a step it needs.
    for (ended) |step| if (try firstError(a, step.errors)) |why| return .{ .refused = try a.print("the test does not compile: {s}", .{why}) };
    return .{ .refused = "the test does not compile, and the build says no error" };
}

/// The first error of a bundle, and where it is; null for a bundle of none.
fn firstError(a: std.mem.Allocator, bundle: []const u8) std.mem.Allocator.Error!?[]const u8 {
    const found = faults.read(a, bundle) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.MalformedErrorBundle => return null,
    };
    if (found.len == 0) return null;
    const message = try readable(a, found[0].message);
    const place = found[0].place orelse return message;
    return try a.print("{s}:{d}: {s}", .{ try readable(a, place.path), @as(u64, place.line) + 1, message });
}

/// `bytes` with U+FFFD for what is no Unicode in them.
fn readable(a: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error![]const u8 {
    return a.print("{f}", .{std.unicode.fmtUtf8(bytes)});
}

/// A test's program the build runs: the compile that makes it and how it is run.
const Candidate = struct {
    compile: building.StepIndex,
    binary: C.GeneratedFileIndex,
    /// The directory of its root file, which its tests are named from, and whether that is the file
    /// asked about.
    base: []const u8,
    is_root: bool,
    /// How near its compile is to this machine's Debug build.
    suits: u8,
    /// Where it runs, and its environment, null for the server's own.
    cwd: []const u8,
    environ: ?*const std.process.Environ.Map,
    /// Whether the build gives it more than comlink does.
    own: bool,

    /// Which of two programs of one root is asked: one comlink can run, then one of this machine.
    fn rank(program: Candidate) u8 {
        return if (program.own) program.suits else program.suits + 4;
    }
};

/// The programs the build runs with Zig's test protocol whose root file is in the directory of
/// the test's file or one above it, the likeliest to hold the file first: the one it is the root of, then
/// those of the nearest directory, one of each root, for this machine where one is.
fn holding(a: std.mem.Allocator, c: *const C, directory: building.Directory, asked: Asked) std.mem.Allocator.Error![]const Candidate {
    var roots: std.array_hash_map.String(Candidate) = .empty;
    for (c.steps) |step| {
        const how = step.extended.cast(c, C.Step.Run) orelse continue;
        if (how.flags.stdio != .zig_test) continue;
        const compile = how.producer.value orelse continue;
        const test_program = compile.ptr(c).extended.cast(c, C.Step.Compile) orelse continue;
        const module = test_program.root_module.get(c);
        const root = try building.sourcePath(a, c, module.root_source_file.unwrap() orelse continue, directory) orelse continue;
        const base = std.Io.Dir.path.dirname(root) orelse continue;
        if (!building.below(base, asked.file)) continue;
        const cwd: ?[]const u8 = if (how.cwd.value) |source| try building.sourcePath(a, c, source, directory) else directory.spelled;
        const program: Candidate = .{
            .compile = compile,
            .binary = test_program.generated_bin.value orelse continue,
            .base = base,
            .is_root = std.mem.eql(u8, root, asked.file),
            .suits = suited(c, module),
            .cwd = cwd orelse directory.spelled,
            .environ = try environment(a, c, &how) orelse asked.environ,
            // The program itself is its one argument.
            .own = cwd == null or how.args.slice.len != 1 or how.flags.stdin != .none,
        };
        const kept = try roots.getOrPut(a, root);
        if (kept.found_existing and kept.value_ptr.rank() >= program.rank()) continue;
        kept.value_ptr.* = program;
    }
    std.mem.sort(Candidate, roots.values(), {}, struct {
        fn less(_: void, one: Candidate, other: Candidate) bool {
            if (one.is_root != other.is_root) return one.is_root;
            return one.base.len > other.base.len;
        }
    }.less);
    return roots.values();
}

fn suited(c: *const C, module: C.Module) u8 {
    const here = if (module.resolved_target.get(c)) |target| here: {
        const flags = target.result.get(c).flags;
        break :here std.mem.eql(u8, @tagName(flags.cpu_arch), @tagName(builtin.target.cpu.arch)) and std.mem.eql(u8, @tagName(flags.os_tag), @tagName(builtin.target.os.tag));
    } else true;
    const debug = module.flags.optimize == .debug or module.flags.optimize == .default;
    var suits: u8 = 0;
    if (here) suits += 2;
    if (debug) suits += 1;
    return suits;
}

/// The environment the build gives the program; null where it names none.
fn environment(a: std.mem.Allocator, c: *const C, how: *const C.Step.Run) std.mem.Allocator.Error!?*const std.process.Environ.Map {
    const given = (how.environ_map.value orelse return null).get(c);
    const map = try a.create(std.process.Environ.Map);
    map.* = .init(a);
    for (given.keys.slice(c), given.values.slice(c)) |key, value| try map.put(key.slice(c), value.slice(c));
    return map;
}

/// The name the compiler gives the test `name` of `file` in a program whose root file is in `base`:
/// after its file's path from there, without its extension, each separator a `.`.
fn fullName(a: std.mem.Allocator, base: []const u8, file: []const u8, name: []const u8) std.mem.Allocator.Error![]const u8 {
    aegis.assert.invariant(building.below(base, file), "a program is a candidate only where the file is below its base");
    const within = file[base.len + 1 ..];
    const stem = if (std.mem.endsWith(u8, within, ".zig")) within[0 .. within.len - ".zig".len] else within;
    const full = try std.mem.concat(a, u8, &.{ stem, ".", name });
    for (full[0..stem.len]) |*byte| {
        if (std.Io.Dir.path.isSep(byte.*)) byte.* = '.';
    }
    return full;
}

/// Runs the test named `name` in the program at `binary`; null for a program that holds none.
fn ask(gpa: std.mem.Allocator, a: std.mem.Allocator, io: std.Io, how: Candidate, binary: []const u8, cache: []const u8, name: []const u8) !?Outcome {
    var program: building.Program = undefined;
    const argv = [_][]const u8{ binary, try a.print("--cache-dir={s}", .{cache}), "--listen=-" };
    try program.start(gpa, io, .{ .argv = &argv, .root = how.cwd, .environ = how.environ });
    defer program.end();
    const found = (converse(a, &program, name) catch |err| switch (err) {
        // It ended before it answered, or before it was asked: a panic, a crash, an exit.
        error.EndOfStream, error.BrokenPipe => return .{ .failed = .{ .why = "ended its program", .wrote = try readable(a, try program.said()) } },
        // Its runner answers on the output it wrote to.
        error.UnexpectedTestMessage, error.MalformedTestMessage => return .{ .failed = .{ .why = "wrote to its standard output, which its runner answers on", .wrote = "" } },
        else => |other| return other,
    }) orelse {
        try program.finish();
        return null;
    };
    const why: []const u8 = switch (found.status) {
        0 => if (found.leaks != 0)
            try a.print("leaked {d} allocations", .{found.leaks})
        else if (found.logged != 0)
            try a.print("logged {d} errors", .{found.logged})
        else
            return .passed,
        2 => return .skipped,
        else => "failed",
    };
    program.ask(.exit) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => log.debug("the test's program ended by itself ({t})", .{err}),
    };
    return .{ .failed = .{ .why = why, .wrote = try readable(a, try program.said()) } };
}

/// A test's result as the program gives it (`Message.TestResults`): 0 it passed, 1 it failed, 2 it was skipped.
const Result = struct { status: u2, logged: u30, leaks: u31 };

fn converse(a: std.mem.Allocator, program: *building.Program, name: []const u8) !?Result {
    try program.ask(.query_test_metadata);
    const index = found: while (true) {
        const next = try program.header();
        const bytes = try program.body(a, next);
        switch (next.tag) {
            .zig_version => {},
            .test_metadata => break :found try indexOf(bytes, name) orelse return null,
            else => return error.UnexpectedTestMessage,
        }
    };
    try program.runTest(index);
    while (true) {
        const next = try program.header();
        const bytes = try program.body(a, next);
        switch (next.tag) {
            .test_started => {},
            .test_results => return try resultOf(bytes),
            else => return error.UnexpectedTestMessage,
        }
    }
}

/// The index of the test named `name` in a `Message.TestMetadata`, its counts held to its bytes.
fn indexOf(bytes: []const u8, name: []const u8) error{MalformedTestMessage}!?u32 {
    const head = @sizeOf(Message.TestMetadata);
    if (bytes.len < head) return error.MalformedTestMessage;
    const strings_len = std.mem.readInt(u32, bytes[0..4], .little);
    const count = std.mem.readInt(u32, bytes[4..8], .little);
    // A name's place and a panic's message for each test, then the strings.
    if (bytes.len - head != (@as(u64, count) * 8) + strings_len) return error.MalformedTestMessage;
    const strings = bytes[bytes.len - strings_len ..];
    for (0..count) |index| {
        const at = std.mem.readInt(u32, bytes[head + (index * 4) ..][0..4], .little);
        if (at >= strings.len) return error.MalformedTestMessage;
        const end = std.mem.findScalarPos(u8, strings, at, 0) orelse return error.MalformedTestMessage;
        if (std.mem.eql(u8, strings[at..end], name)) return @intCast(index); // safe: below a u32's count
    }
    return null;
}

fn resultOf(bytes: []const u8) error{MalformedTestMessage}!Result {
    if (bytes.len != @sizeOf(Message.TestResults)) return error.MalformedTestMessage;
    // `Flags`: the status in two bits, whether it is a fuzz test in one, then the two counts.
    const flags = std.mem.readInt(u64, bytes[4..12], .little);
    const status: u2 = @truncate(flags); // safe: the lowest two bits are the status
    if (status == 3) return error.MalformedTestMessage;
    return .{
        .status = status,
        .logged = @truncate(flags >> 3), // safe: the thirty bits after the fuzz bit
        .leaks = @truncate(flags >> 33), // safe: the last thirty-one
    };
}

fn testsIn(a: std.mem.Allocator, source: [:0]const u8) ![]const Test {
    const tree = try a.create(Ast);
    tree.* = try .parse(a, source, .{ .mode = .zig });
    return of(a, tree);
}

test "a file's tests have the names the compiler gives them" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = try testsIn(a,
        \\test "it adds" {}
        \\test {}
        \\const S = struct {
        \\    test {}
        \\    const @"a b" = union(enum) {
        \\        x,
        \\        test "in \x41" {}
        \\    };
        \\};
        \\fn add() void {}
        \\test add {}
        \\test {}
        \\fn made() type {
        \\    return struct {
        \\        test "of no name" {}
        \\    };
        \\}
    );
    const expected = [_][]const u8{ "test.it adds", "test_0", "S.test_0", "S.a b.test.in A", "decltest.add", "test_1" };
    try std.testing.expectEqual(expected.len, found.len);
    for (expected, found) |name, each| try std.testing.expectEqualStrings(name, each.name);
}

test "a test is named after its file's path from its program's root" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("root.test.x", try fullName(a, "/p/src", "/p/src/root.zig", "test.x"));
    try std.testing.expectEqualStrings("net.http.S.test.a/b.zig", try fullName(a, "/p/src", "/p/src/net/http.zig", "S.test.a/b.zig"));
}

/// A `Message.TestMetadata` of `names`, no test expecting a panic.
fn metadata(a: std.mem.Allocator, names: []const []const u8) ![]const u8 {
    var places: std.Io.Writer.Allocating = .init(a);
    var strings: std.Io.Writer.Allocating = .init(a);
    try strings.writer.writeByte(0);
    for (names) |name| {
        try places.writer.writeInt(u32, @intCast(strings.written().len), .little); // safe: a few names
        try strings.writer.print("{s}\x00", .{name});
    }
    for (names) |_| try places.writer.writeInt(u32, 0, .little);
    var out: std.Io.Writer.Allocating = .init(a);
    try out.writer.writeInt(u32, @intCast(strings.written().len), .little); // safe: a few names
    try out.writer.writeInt(u32, @intCast(names.len), .little); // safe: a few names
    try out.writer.writeAll(places.written());
    try out.writer.writeAll(strings.written());
    return out.written();
}

test "a program's tests are looked up by their whole names, and a message that lies about itself is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bytes = try metadata(a, &.{ "root.test.a", "root.test.ab" });
    try std.testing.expectEqual(1, (try indexOf(bytes, "root.test.ab")).?);
    try std.testing.expectEqual(null, try indexOf(bytes, "root.test"));
    try std.testing.expectEqual(null, try indexOf(try metadata(a, &.{}), "x"));
    for (0..bytes.len) |len| try std.testing.expectError(error.MalformedTestMessage, indexOf(bytes[0..len], "x"));
    const lying = try a.dupe(u8, bytes);
    std.mem.writeInt(u32, lying[4..8], std.math.maxInt(u32), .little);
    try std.testing.expectError(error.MalformedTestMessage, indexOf(lying, "x"));
    // A name past the strings.
    @memcpy(lying, bytes);
    std.mem.writeInt(u32, lying[8..12], 1 << 30, .little);
    try std.testing.expectError(error.MalformedTestMessage, indexOf(lying, "x"));
}

test "a result is read as the protocol packs it" {
    const Results = Message.TestResults;
    const given: Results.Flags = .{ .status = .fail, .fuzz = true, .log_err_count = 5, .leak_count = 7 };
    var bytes: [@sizeOf(Results)]u8 = @splat(0);
    std.mem.writeInt(u64, bytes[4..12], @bitCast(given), .little);
    try std.testing.expectEqual(Result{ .status = 1, .logged = 5, .leaks = 7 }, try resultOf(&bytes));
    bytes[4] |= 3;
    try std.testing.expectError(error.MalformedTestMessage, resultOf(&bytes));
    try std.testing.expectError(error.MalformedTestMessage, resultOf(bytes[0..8]));
}
