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
    command: ?union(enum) {
        hook: struct {
            event: comlink.hook.Event,
            pub const spec: ensign.Spec(@This()) = .{
                .about = "Run a Claude Code hook: its input on stdin, what the session is told on stdout",
                .options = .{ .event = .{ .positional = true, .help = "session-start, bash (after a Bash command) or edit (after Edit or Write)" } },
            };
        },
        watch: struct {
            claude: comlink.Watch.Pid,
            root: []const u8,
            pub const spec: ensign.Spec(@This()) = .{
                .about = "Watch a Claude Code session's tree for its hooks, until its claude process ends (the session-start hook starts it)",
                .options = .{
                    .claude = .{ .value_name = "PID", .help = "The session's claude process" },
                    .root = .{ .value_name = "DIR", .help = "The session's directory, absolute" },
                },
            };
        },
    } = null,
    pub const spec: ensign.Spec(@This()) = .{
        .name = comlink.name,
        .version = options.version,
        .about = "A language server for Zig, on stdin and stdout",
        .options = .{
            .zig = .{ .value_name = "PROGRAM", .help = "The Zig whose standard library `std` names" },
            .bay = .{ .value_name = "PROGRAM", .help = "The bay that builds a package with development dependencies or tools, for its modules and its types" },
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
    const io = runtime.io();
    if (cli.command) |command| switch (command) {
        .hook => |h| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            return hook(gpa, io, arena.allocator(), h.event, init.environ_map);
        },
        .watch => |w| {
            var arena: std.heap.ArenaAllocator = .init(gpa);
            defer arena.deinit();
            var path_buffer: [comlink.Watch.max_path]u8 = undefined;
            const path = comlink.Watch.socketPath(&path_buffer, try sockets(arena.allocator(), init.environ_map), w.claude) orelse {
                log.err("no directory of the user's own for the watcher's socket: XDG_RUNTIME_DIR and HOME name none, or one too long", .{});
                return error.NoSocketDirectory;
            };
            return comlink.Watch.serve(gpa, io, path, w.root, w.claude);
        },
    };
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    // Without Zig's library, `std` names nothing; everything else still answers.
    const zig_lib = comlink.toolchain.libDir(arena.allocator(), io, cli.zig) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => blk: {
            log.warn("`{s} env` named no library directory ({t}): `std` names nothing", .{ cli.zig, err });
            break :blk null;
        },
    };
    if (zig_lib) |lib| log.info("std from {s}", .{lib});
    var input_buffer: [64 * 1024]u8 = undefined;
    var input = comlink.input.editor(io, &input_buffer);
    var output_buffer: [64 * 1024]u8 = undefined;
    var output = std.Io.File.stdout().writerStreaming(io, &output_buffer);
    var server: comlink.Server = undefined;
    try server.init(gpa, io, &output.interface, .{ .version = options.version, .zig_lib = zig_lib, .zig = cli.zig, .bay = cli.bay, .answer_stack = answer_stack });
    defer server.deinit();
    const status = try server.run(.fromFile(&input));
    std.process.exit(status);
}

/// The directory a session's watcher and its hooks meet in, by the environment both are given.
fn sockets(a: std.mem.Allocator, environ: *const std.process.Environ.Map) std.mem.Allocator.Error!?[]const u8 {
    return comlink.Watch.directory(a, environ.get("XDG_RUNTIME_DIR"), environ.get("HOME"));
}

/// A Claude Code hook: what it is given on stdin, what the session is told on stdout. The
/// session's claude process is `CLAUDE_PID`, which Claude Code gives the processes it starts.
fn hook(gpa: std.mem.Allocator, io: std.Io, a: std.mem.Allocator, event: comlink.hook.Event, environ: *const std.process.Environ.Map) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    const given = comlink.input.hook(io, a, comlink.hook.max_given) catch |err| switch (err) {
        error.StreamTooLong => {
            try comlink.hook.write(&stdout.interface, event, try comlink.hook.unread(a, @errorName(err)));
            return stdout.interface.flush();
        },
        else => |other| return other,
    };
    const claude: ?comlink.Watch.Pid = if (environ.get("CLAUDE_PID")) |text| std.fmt.parseInt(comlink.Watch.Pid, text, 10) catch null else null;
    const program: ?[]const u8 = std.process.executablePathAlloc(io, a) catch |err| switch (err) {
        error.Canceled => |e| return e,
        // Not told its own path, the hook starts no watcher.
        else => null,
    };
    const told = try comlink.hook.run(gpa, io, a, event, given, claude, try sockets(a, environ), .{ .program = program });
    try comlink.hook.write(&stdout.interface, event, told);
    try stdout.interface.flush();
}
