//! The `comlink` program: the language server on stdin and stdout, on reactor's evented `std.Io`.
const std = @import("std");
const comlink = @import("comlink");
const ensign = @import("ensign");
const reactor = @import("reactor");
const conduit = @import("conduit");
const options = @import("comlink_options");

const Cli = struct {
    zig: []const u8 = "zig",
    pub const spec: ensign.Spec(@This()) = .{
        .name = comlink.name,
        .version = options.version,
        .about = "A language server for Zig, on stdin and stdout",
        .options = .{
            .zig = .{ .value_name = "PROGRAM", .help = "The Zig whose standard library `std` names" },
        },
    };
};

pub fn main(init: std.process.Init) !void {
    const cli = ensign.parseOrExit(Cli, init);
    const gpa = init.gpa;
    const runtime = try gpa.create(reactor.Runtime);
    defer gpa.destroy(runtime);
    try runtime.init(gpa, .{ .environ = init.minimal.environ });
    defer runtime.deinit();
    try runtime.start();
    const io = runtime.io();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // Without Zig's library, `std` names nothing; everything else still answers.
    const zig_lib = zigLib(arena.allocator(), io, cli.zig) catch null;
    var input_buffer: [64 * 1024]u8 = undefined;
    var input = std.Io.File.stdin().readerStreaming(io, &input_buffer);
    var output_buffer: [64 * 1024]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(io, &output_buffer);
    var server: comlink.Server = undefined;
    try server.init(gpa, io, &output.interface, .{ .version = options.version, .zig_lib = zig_lib, .zig = cli.zig });
    defer server.deinit();
    const status = try server.run(&input.interface);
    std.process.exit(status);
}

/// Zig's library directory, from `zig env`'s `lib_dir`.
fn zigLib(a: std.mem.Allocator, io: std.Io, zig: []const u8) ![]const u8 {
    var child = try conduit.Child.spawn(a, io, .{ .argv = &.{ zig, "env" }, .stdio = .{ .streams = .{ .stdin = .ignore, .stdout = .pipe, .stderr = .ignore } } });
    defer child.deinit(io);
    var result = try child.output(a, io, .{});
    defer result.deinit();
    const text = result.stdout();
    const key = ".lib_dir = \"";
    const start = (std.mem.find(u8, text, key) orelse return error.NoStdDir) + key.len;
    const end = std.mem.findScalarPos(u8, text, start, '"') orelse return error.NoStdDir;
    return std.zig.string_literal.parseAlloc(a, text[start - 1 .. end + 1]);
}
