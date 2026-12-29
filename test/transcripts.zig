//! comlink's transcripts: the built program over pipes, as an editor drives it. Each transcript
//! is a file of lines: `> ` a message sent, `< ` the next message the program must write, byte
//! for byte, `exit <status>` the status it must end with once its input is closed, and `#` a
//! comment. Before a line is sent or compared, `$ROOT` becomes the fixtures' directory and
//! `$ZIGLIB` Zig's library directory, each as the `file:` URI comlink writes for it (so a
//! transcript holds on Windows, and under a path with a space), and `$VERSION` comlink's
//! version. Nothing may follow the last reply.
//!
//! Usage: comlink-transcripts <comlink> <zig> <version> <transcripts dir> <fixtures dir>
const std = @import("std");
const builtin = @import("builtin");
const comlink = @import("comlink");
const conduit = @import("conduit");
const transcripts_options = @import("transcripts_options");

/// How long one transcript may take before the program is taken as stuck, by the program's mode,
/// which is this driver's (build.zig builds both in `-Dtranscripts-optimize`). Debug answers each
/// transcript about 7 times slower: measured 12-06 on an M-series Mac, lint.lsp 11.0-13.4 s in
/// Debug against 1.7-1.9 s in ReleaseSafe and navigate.lsp 8.4 s against 1.15 s, nearly all of it
/// AstGen of the std files a query reads; a hosted macOS runner (3 cores) took past 20 s. Built
/// for another architecture than the build's host, the driver runs under an emulator (riscv64
/// under QEMU), which is slower again: lint.lsp and navigate.lsp passed 20 s there in ReleaseSafe,
/// so it takes Debug's bound.
const deadline: std.Io.Duration = .fromSeconds(if (builtin.optimize == .debug or transcripts_options.emulated) 120 else 20);

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const args = try init.minimal.args.toSlice(a);
    if (args.len != 6) {
        std.debug.print("usage: comlink-transcripts <comlink> <zig> <version> <transcripts dir> <fixtures dir>\n", .{});
        return 2;
    }
    const cwd = std.Io.Dir.cwd();
    const lib = try comlink.toolchain.libDir(a, io, args[2]);
    const names: Names = .{
        .root = try comlink.uri.fromPath(a, try cwd.realPathFileAlloc(io, args[5], a)),
        .zig_lib = try comlink.uri.fromPath(a, std.mem.trimEnd(u8, lib, "/\\")),
        .version = args[3],
    };
    var dir = try cwd.openDir(io, args[4], .{ .iterate = true });
    defer dir.close(io);
    var files: std.ArrayList([]const u8) = .empty;
    var each = dir.iterate();
    while (try each.next(io)) |entry| {
        if (entry.kind == .file and std.mem.endsWith(u8, entry.name, ".lsp")) try files.append(a, try a.dupe(u8, entry.name));
    }
    std.mem.sortUnstable([]const u8, files.items, {}, struct {
        fn less(_: void, left: []const u8, right: []const u8) bool {
            return std.mem.order(u8, left, right) == .lt;
        }
    }.less);
    if (files.items.len == 0) {
        std.debug.print("comlink-transcripts: no transcript in {s}\n", .{args[4]});
        return 1;
    }
    var failed: usize = 0;
    for (files.items) |file_name| {
        const text = try dir.readFileAlloc(io, file_name, a, .limited(1 << 20));
        replay(gpa, io, args[1], args[2], names, text) catch |err| {
            std.debug.print("transcript {s}: {s}\n", .{ file_name, @errorName(err) });
            failed += 1;
            continue;
        };
    }
    std.debug.print("comlink-transcripts: {d} of {d} transcripts replayed\n", .{ files.items.len - failed, files.items.len });
    return if (failed == 0) 0 else 1;
}

/// What a transcript's placeholders stand for: the two directories as `file:` URIs.
const Names = struct {
    root: []const u8,
    zig_lib: []const u8,
    version: []const u8,

    fn expand(names: Names, a: std.mem.Allocator, line: []const u8) ![]const u8 {
        const rooted = try std.mem.replaceOwned(u8, a, line, "$ROOT", names.root);
        const libbed = try std.mem.replaceOwned(u8, a, rooted, "$ZIGLIB", names.zig_lib);
        return std.mem.replaceOwned(u8, a, libbed, "$VERSION", names.version);
    }
};

/// One transcript, on a program of its own. A transcript that fails says what the program
/// wrote to stderr, its logs: why it stopped answering, where it says.
fn replay(gpa: std.mem.Allocator, io: std.Io, program: []const u8, zig: []const u8, names: Names, text: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var child = try conduit.Child.spawn(gpa, io, .{
        .argv = &.{ program, "--zig", zig },
        .stdio = .{ .streams = .{ .stdin = .pipe, .stdout = .pipe, .stderr = .pipe } },
    });
    defer child.deinit(io);
    var said: Said = .{};
    var capturing = try io.concurrent(capture, .{ child.stderrFile().?, io, &said });
    var reaped = false;
    converse(a, io, &child, names, text, &reaped) catch |err| {
        // A transcript that fails part way leaves the program reading: it is ended and reaped
        // here, as `deinit` leaves a child to its own end; its stderr then ends.
        if (!reaped) {
            child.kill(io, .kill) catch {};
            _ = child.wait(io) catch {};
        }
        capturing.await(io);
        std.debug.print("the program's stderr{s}:\n{s}\n", .{ if (said.cut) " (its first 64 KiB)" else "", said.bytes[0..said.len] });
        return err;
    };
    capturing.await(io);
}

/// The program's stderr, as far as it fits; the rest is read and dropped, so the program never
/// waits on a full pipe.
const Said = struct {
    bytes: [64 * 1024]u8 = undefined,
    len: usize = 0,
    cut: bool = false,
};

fn capture(file: std.Io.File, io: std.Io, said: *Said) void {
    var buffer: [4096]u8 = undefined;
    var reader = file.readerStreaming(io, &buffer);
    while (true) {
        const room = said.bytes[said.len..];
        if (room.len == 0) {
            said.cut = true;
            _ = reader.interface.discardRemaining() catch return;
            return;
        }
        const n = reader.interface.readSliceShort(room) catch return;
        if (n == 0) return;
        said.len += n;
    }
}

/// The transcript's lines against the running program, then its end and its exit status.
fn converse(a: std.mem.Allocator, io: std.Io, child: *conduit.Child, names: Names, text: []const u8, reaped: *bool) !void {
    // A reply that never comes ends the program, so the read below ends too.
    var watching = try io.concurrent(watch, .{ child, io });
    defer watching.cancel(io) catch {};
    var in_buffer: [64 * 1024]u8 = undefined;
    var input = child.stdinWriter(io, &in_buffer).?;
    var out_buffer: [64 * 1024]u8 = undefined;
    var output = child.stdoutReader(io, &out_buffer).?;
    var status: ?u32 = null;
    var number: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        number += 1;
        if (line.len == 0 or line[0] == '#') continue;
        if (std.mem.startsWith(u8, line, "> ")) {
            try comlink.rpc.write(&input.interface, try names.expand(a, line[2..]));
        } else if (std.mem.startsWith(u8, line, "< ")) {
            const want = try names.expand(a, line[2..]);
            const got = comlink.rpc.read(&output.interface, a) catch |err| {
                std.debug.print("line {d}: expected\n  {s}\nbut the program wrote nothing more ({s})\n", .{ number, want, @errorName(err) });
                return error.ReplyMissing;
            };
            if (!std.mem.eql(u8, want, got)) {
                std.debug.print("line {d}: expected\n  {s}\ngot\n  {s}\n", .{ number, want, got });
                return error.ReplyDiffers;
            }
        } else if (std.mem.startsWith(u8, line, "exit ")) {
            status = try std.fmt.parseInt(u32, line["exit ".len..], 10);
        } else {
            std.debug.print("line {d}: not a transcript line: {s}\n", .{ number, line });
            return error.InvalidTranscript;
        }
    }
    child.closeStdin(io);
    // Nothing follows the last reply.
    if (comlink.rpc.read(&output.interface, a)) |extra| {
        std.debug.print("after the last line, the program wrote\n  {s}\n", .{extra});
        return error.ReplyUnexpected;
    } else |err| switch (err) {
        error.EndOfStream => {},
        else => return err,
    }
    const term = try child.wait(io);
    reaped.* = true;
    const want = status orelse return error.NoExitLine;
    const code = conduit.Child.exitCode(term) orelse return error.ProgramKilled;
    if (code != want) {
        std.debug.print("the program ended with {d}, the transcript says {d}\n", .{ code, want });
        return error.ExitDiffers;
    }
}

/// Kills the program once the deadline passes.
fn watch(child: *conduit.Child, io: std.Io) std.Io.Cancelable!void {
    try io.sleep(deadline, .awake);
    std.debug.print("the program did not finish its transcript within {d} s: killed\n", .{deadline.toSeconds()});
    child.kill(io, .kill) catch {};
}
