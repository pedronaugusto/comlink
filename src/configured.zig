//! The configured build's module table, from the build itself: `zig build --listen=-` (`bay dev
//! --listen=-` for a package bay develops) configures the project, names its
//! `std.Build.Configuration` over the build protocol, and gantry's reader turns that into modules,
//! each a root file and the module each import name reaches.
const std = @import("std");
const aegis = @import("aegis");
const build = @import("gantry").zig_build;
const building = @import("building.zig");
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

/// Configures the build at `root` with `argv` (`zig build --listen=-`, or bay's) and reads its
/// modules; `zig_lib` names Zig's own library, where `std` and test runners are.
pub fn read(gpa: std.mem.Allocator, io: std.Io, root: []const u8, argv: []const []const u8, zig_lib: ?[]const u8) !Configured {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    var asked: building.Program = undefined;
    try asked.start(gpa, io, .{ .argv = argv, .root = root });
    defer asked.end();
    const configuration = switch (try asked.configuration(a)) {
        .configured => |configuration| configuration,
        .refused => return error.BuildConfigurationFailed,
    };
    try asked.finish();
    const read_modules = try build.modules(a, &configuration, .{ .zig_lib = zig_lib, .generated = generated });
    // Each root absolute: `zig build` names the package's files from the directory it runs in,
    // bay's development build by the package's real path, which `root` may reach through a link.
    const real = try building.realPath(a, io, root);
    const modules = try a.alloc(build.Module, read_modules.len);
    for (modules, read_modules) |*module, given| {
        module.* = given;
        if (given.root) |named| module.root = try building.spelled(a, root, real, try std.Io.Dir.path.resolveAlloc(a, &.{ root, named }));
    }
    return .{ .arena = arena, .modules = modules };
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
