//! The `comlink` program: the language server on stdin and stdout, on reactor's evented `std.Io`.
const std = @import("std");
const comlink = @import("comlink");
const ensign = @import("ensign");
const reactor = @import("reactor");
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

/// Each task's stack: a query or a lint lowers and reads every file it reaches on its task, where
/// std's parser and AstGen and glint recurse once per level of nesting and once per operator of a
/// chain, up to glint's limits (`File.Limits`: 256 levels, 1024 tokens an expression). A Debug
/// build's frames are large (about 13 KiB each on x86_64), and reactor's default 1 MiB overflowed
/// on std itself; deep.lsp lints a file at those limits. A task costs the pages it touches.
const task_stack: @FieldType(reactor.Runtime.Options, "stack_size") = .fromRaw(16 << 20);
/// The tasks at once: the reader, a query or a lint, the build's configuring and its compile
/// session, and the children they wait on. Each reserves `task_stack` of address space.
const max_tasks = 256;

pub fn main(init: std.process.Init) !void {
    const cli = ensign.parseOrExit(Cli, init);
    const gpa = init.gpa;
    const runtime = try gpa.create(reactor.Runtime);
    defer gpa.destroy(runtime);
    try runtime.init(gpa, .{ .environ = init.minimal.environ, .stack_size = task_stack, .max_tasks = max_tasks });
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
    var input_buffer: [64 * 1024]u8 = undefined;
    var input = comlink.input.editor(io, &input_buffer);
    var output_buffer: [64 * 1024]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(io, &output_buffer);
    var server: comlink.Server = undefined;
    try server.init(gpa, io, &output.interface, .{ .version = options.version, .zig_lib = zig_lib, .zig = cli.zig, .bay = cli.bay });
    defer server.deinit();
    const status = try server.run(&input.interface);
    std.process.exit(status);
}
