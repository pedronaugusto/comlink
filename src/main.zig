//! The `comlink` program: the language server on stdin and stdout, on reactor's evented `std.Io`.
const std = @import("std");
const comlink = @import("comlink");
const ensign = @import("ensign");
const reactor = @import("reactor");
const aegis = @import("aegis");
const options = @import("comlink_options");
const log = std.log.scoped(.comlink);

const Cli = struct {
    zig: []const u8 = "zig",
    bay: []const u8 = "bay",
    pub const spec: ensign.Spec(@This()) = .{
        .name = comlink.name,
        .version = options.version,
        .about = "A language server for Zig, on stdin and stdout",
        .options = .{
            .zig = .{ .value_name = "PROGRAM", .help = "The Zig whose standard library `std` names" },
            .bay = .{ .value_name = "PROGRAM", .help = "The bay that builds a package with development dependencies, for its compiled roots" },
        },
    };
};

/// The stack of a task that answers a query or lints (`Server.Options.answer_stack`): it reads
/// and lowers every file it reaches, where std's parser and AstGen and glint recurse once per
/// level of nesting and once per operator of a chain, up to glint's limits (`File.Limits`: 256
/// levels, 1024 tokens an expression). A Debug build's frames are large (about 13 KiB each on
/// x86_64), and reactor's default 1 MiB overflowed on std itself; deep.lsp lints a file at those
/// limits. Every other task keeps the default. A task costs the pages it touches.
const answer_stack: aegis.units.Bytes(usize) = .fromRaw(16 << 20);

pub fn main(init: std.process.Init) !void {
    const cli = ensign.parseOrExit(Cli, init);
    const gpa = init.gpa;
    const runtime = try gpa.create(reactor.Runtime);
    defer gpa.destroy(runtime);
    try runtime.init(gpa, .{
        .environ = init.minimal.environ,
        .stack_classes = &.{.{ .size = answer_stack, .count = comlink.Server.answer_stacks }},
    });
    defer runtime.deinit();
    try runtime.start();
    const io = runtime.io();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // Without Zig's library, `std` names nothing; everything else still answers.
    const zig_lib = comlink.toolchain.libDir(arena.allocator(), io, cli.zig) catch |err| blk: {
        log.warn("`{s} env` named no library directory ({t}): `std` names nothing", .{ cli.zig, err });
        break :blk null;
    };
    if (zig_lib) |lib| log.info("std from {s}", .{lib});
    log.info("probe: stdin handle {any}, stdout {any}", .{ std.Io.File.stdin().handle, std.Io.File.stdout().handle });
    var input_buffer: [64 * 1024]u8 = undefined;
    var input = comlink.input.editor(io, &input_buffer);
    var output_buffer: [64 * 1024]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(io, &output_buffer);
    var server: comlink.Server = undefined;
    try server.init(gpa, io, &output.interface, .{ .version = options.version, .zig_lib = zig_lib, .zig = cli.zig, .bay = cli.bay, .answer_stack = answer_stack });
    defer server.deinit();
    log.info("probe: server initialized", .{});
    const status = try server.run(&input.interface);
    std.process.exit(status);
}
