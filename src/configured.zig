//! The configured build's module table, from the build itself: `zig build --listen=-` (`bay dev
//! --listen=-` for a package bay develops) configures the project, names its
//! `std.Build.Configuration` over the build protocol, and gantry's reader turns that into modules,
//! each a root file and the module each import name reaches.
const std = @import("std");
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
    const configuration = try build.load(a, bytes);
    var out_buffer: [16]u8 = undefined;
    var to = stdin.borrow().writerStreaming(io, &out_buffer);
    try to.interface.writeStruct(std.zig.Client.Message.Header{ .tag = .exit, .bytes_len = 0 }, .little);
    try to.interface.flush();
    _ = try child.wait(io);
    const read_modules = try build.modules(a, &configuration, .{ .zig_lib = zig_lib, .generated = generated });
    // Each root absolute: a build names its packages from the directory it runs in, which is the
    // project's for bay's development build too.
    const modules = try a.alloc(build.Module, read_modules.len);
    for (modules, read_modules) |*module, given| {
        module.* = given;
        if (given.root) |relative| module.root = try std.Io.Dir.path.resolveAlloc(a, &.{ root, relative });
    }
    return .{ .arena = arena, .modules = modules };
}

/// A build that writes its process's number to `pid` in the directory it runs in, and then nothing.
fn readSilent(gpa: std.mem.Allocator, io: std.Io, root: []const u8) anyerror!Configured {
    return read(gpa, io, root, &.{ "/bin/sh", "-c", "echo $$ > written && mv written pid && exec sleep 600" }, null);
}

/// The process's number in the file `pid` of `dir`, once it is there.
fn silentPid(io: std.Io, dir: std.Io.Dir) !i32 {
    for (0..2000) |_| {
        var buffer: [32]u8 = undefined;
        const text = dir.readFile(io, "pid", &buffer) catch |err| switch (err) {
            error.FileNotFound => {
                try io.sleep(.fromMilliseconds(5), .awake);
                continue;
            },
            else => |other| return other,
        };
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
    const started = silentPid(io, tmp.dir);
    const running = if (started) |pid| Watch.alive(pid) else |_| false;
    try std.testing.expectError(error.Canceled, reading.cancel(io));
    try std.testing.expect(running);
    try std.testing.expect(!Watch.alive(try started));
}
