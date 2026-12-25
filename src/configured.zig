//! The configured build's module table, from the build itself: `zig build --listen=-` (`bay dev
//! --listen=-` for a package bay develops) configures the project, names its
//! `std.Build.Configuration` over the build protocol, and gantry's reader turns that into modules,
//! each a root file and the module each import name reaches.
const std = @import("std");
const aegis = @import("aegis");
const conduit = @import("conduit");
const build = @import("gantry").zig_build;
const seam = @import("input.zig");

/// The modules of one configuration, on `arena`, each root an absolute path.
pub const Configured = struct {
    arena: std.heap.ArenaAllocator,
    modules: []const build.Module,

    pub fn deinit(self: *Configured) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Where generated roots (an options step's file) are named, under the project: no file is
/// written there, the text is the module's `contents`.
pub const generated = ".comlink-generated";

/// The longest frame the build sends before its configuration: its handshake and the path.
const max_frame = 64 * 1024;

/// Configures the build at `root` with `argv` (`zig build --listen=-`, or bay's) and reads its
/// modules; `zig_lib` names Zig's own library, where `std` and test runners are.
pub fn read(gpa: std.mem.Allocator, io: std.Io, root: []const u8, argv: []const []const u8, zig_lib: ?[]const u8) !Configured {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var child = try conduit.Child.spawn(a, io, .{
        .argv = argv,
        .cwd = root,
        // The build and what it started end with the read, however it ends.
        .descendants = .contain,
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .ignore } },
    });
    defer child.deinit(io);
    var stdin = child.takeStdin() orelse return error.BuildProtocolPipe;
    defer stdin.deinit(io);
    var stdout = child.takeStdout() orelse return error.BuildProtocolPipe;
    defer stdout.deinit(io);
    var buffer: [4096]u8 = undefined;
    var from = seam.build(io, stdout.borrow().*, &buffer);
    var protocol: std.Io.Writer.Allocating = .init(a);
    // A read that fails says why on the reader (`error.Canceled` as the session ends), not in
    // the error it returns.
    while (true) {
        const header = from.interface.takeStruct(std.zig.Server.Message.Header, .little) catch |err| return from.err orelse err;
        if (header.bytes_len > max_frame) return error.ProtocolFrameTooLong;
        try protocol.writer.writeStruct(header, .little);
        from.interface.streamExact(&protocol.writer, header.bytes_len) catch |err| return from.err orelse err;
        switch (header.tag) {
            .bsp_handshake => continue,
            .bsp_configuration_failed => return error.BuildConfigurationFailed,
            .bsp_configuration => break,
            else => return error.UnexpectedBuildProtocolMessage,
        }
    }
    var frames = std.Io.Reader.fixed(protocol.written());
    const path = try build.notification(a, &frames);
    // A poisoned configuration is deleted when the build exits: it is read while the build waits.
    const resolved = try std.Io.Dir.path.resolveAlloc(a, &.{ root, path });
    const bytes = try seam.file(io, resolved, a, .fromRaw(256 * 1024 * 1024));
    const configuration = try build.load(a, bytes, .{});
    var out_buffer: [16]u8 = undefined;
    var to = stdin.borrow().writerStreaming(io, &out_buffer);
    try to.interface.writeStruct(std.zig.Client.Message.Header{ .tag = .exit, .bytes_len = 0 }, .little);
    try to.interface.flush();
    _ = try child.wait(io);
    const read_modules = try build.modules(a, &configuration, .{ .zig_lib = zig_lib, .generated = generated });
    // Each root absolute: `zig build` names the package's files from the directory it runs in,
    // bay's development build by the package's real path, which `root` may reach through a link.
    const real: []const u8 = std.Io.Dir.cwd().realPathFileAlloc(io, root, a) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |halt| return halt,
        else => root,
    };
    const modules = try a.alloc(build.Module, read_modules.len);
    for (modules, read_modules) |*module, given| {
        module.* = given;
        if (given.root) |named| module.root = try spelled(a, root, real, try std.Io.Dir.path.resolveAlloc(a, &.{ root, named }));
    }
    return .{ .arena = arena, .modules = modules };
}

/// `path` as the session spells it: under `root` where it is under `real`, the directory `root`
/// is. A file has one name, the one its document has.
fn spelled(a: std.mem.Allocator, root: []const u8, real: []const u8, path: []const u8) std.mem.Allocator.Error![]const u8 {
    if (below(root, path) or !below(real, path)) return path;
    return std.mem.concat(a, u8, &.{ root, path[real.len..] });
}

/// Whether `path` is below `directory`.
fn below(directory: []const u8, path: []const u8) bool {
    return path.len > directory.len and std.mem.startsWith(u8, path, directory) and std.Io.Dir.path.isSep(path[directory.len]);
}

test "a module's root is spelled as the session spells the project, whichever path the build names it by" {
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

/// A build that writes its process's number to `pid` in the directory it runs in, and then nothing.
fn readSilent(gpa: std.mem.Allocator, io: std.Io, root: []const u8) anyerror!Configured {
    return read(gpa, io, root, &.{ "/bin/sh", "-c", "echo $$ > written && mv written pid && exec sleep 600" }, null);
}

/// The process's number in the file `pid` of the directory `root`, once it is there.
fn silentPid(io: std.Io, root: []const u8) !i32 {
    const between: aegis.units.Duration(.millisecond, u32) = .fromRaw(5);
    const gpa = std.testing.allocator;
    const path = try std.Io.Dir.path.join(gpa, &.{ root, "pid" });
    defer gpa.free(path);
    for (0..2000) |_| {
        const text = seam.file(io, path, gpa, .fromRaw(32)) catch |err| switch (err) {
            error.FileNotFound => {
                try io.sleep(between.toIoDuration(), .awake);
                continue;
            },
            else => |other| return other,
        };
        defer gpa.free(text);
        return std.fmt.parseInt(i32, std.mem.trim(u8, text, " \n"), 10);
    }
    return error.BuildNotStarted;
}

test "a read cancelled ends the build it started" {
    const Watch = @import("Watch.zig");
    if (!Watch.supported) return error.SkipZigTest; // No process is looked for by its number there.
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    var reading = try io.concurrent(readSilent, .{ std.testing.allocator, io, root });
    const started = silentPid(io, root);
    const running = if (started) |pid| Watch.alive(pid) else |_| false;
    try std.testing.expectError(error.Canceled, reading.cancel(io));
    try std.testing.expect(running);
    try std.testing.expect(!Watch.alive(try started));
}
